defmodule Lasso.Core.Streaming.StreamCoordinator do
  @moduledoc """
  Per-key coordinator that owns continuity (markers, dedupe) and orchestrates failover.

  Receives upstream events from UpstreamSubscriptionPool and provider health signals.
  Establishes a replacement before bounded replay and merges buffered live events
  through the stream dedupe state. Exhausted recovery terminates downstream
  subscriptions instead of silently continuing an incomplete stream.
  """

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.GapFiller
  alias Lasso.Events.Subscription
  alias Lasso.Providers.{Catalog, ChainIdentity}

  alias Lasso.RPC.{Channel, ExecutionEnvelope, Selection}

  alias Lasso.Core.Streaming.{
    Backfill,
    ClientSubscriptionRegistry,
    ContinuityBudget,
    HeadFeed,
    Ingress,
    ReplayWindow,
    StreamState
  }

  @type key :: {:newHeads} | {:logs, map()}

  # Circuit breaker defaults
  @default_max_failover_attempts 3
  @max_dynamic_failover_attempts 11
  @failover_cooldown_ms 5_000
  @max_event_buffer 100
  @default_max_event_bytes 4 * 1_024 * 1_024
  @degraded_mode_retry_delay_ms 60_000
  @default_recovery_timeout_ms 30_000

  @spec start_link({String.t(), pos_integer(), term(), keyword()}) :: GenServer.on_start()
  def start_link({profile, chain_id, key, opts})
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.start_link(__MODULE__, {profile, chain_id, key, opts},
      name: via(profile, chain_id, key)
    )
  end

  @spec via(String.t(), pos_integer(), term()) :: {:via, Registry, {atom(), tuple()}}
  def via(profile, chain_id, key)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    {:via, Registry, {Lasso.Registry, {:stream_coordinator, profile, chain_id, key}}}
  end

  # API called by UpstreamSubscriptionPool

  @spec upstream_event(
          String.t(),
          pos_integer(),
          term(),
          String.t(),
          String.t() | nil,
          term(),
          integer()
        ) ::
          :ok | {:error, atom()}
  def upstream_event(profile, chain_id, key, provider_id, upstream_id, payload, received_at)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    Ingress.send(
      via(profile, chain_id, key),
      {:upstream_event, provider_id, upstream_id, payload, received_at},
      :cast
    )
  end

  @spec provider_unhealthy(String.t(), pos_integer(), term(), String.t(), String.t() | nil) :: :ok
  def provider_unhealthy(profile, chain_id, key, failed_id, proposed_new_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.cast(via(profile, chain_id, key), {:provider_unhealthy, failed_id, proposed_new_id})
  end

  @spec upstream_established(String.t(), pos_integer(), term(), String.t()) :: :ok
  def upstream_established(profile, chain_id, key, provider_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and
             is_binary(provider_id) do
    GenServer.cast(via(profile, chain_id, key), {:upstream_established, provider_id})
  end

  @doc """
  Moves the stream from a provider that still works to a better one, replaying the missed blocks
  through `source`. The provider left isn't counted as failed, so it can take the stream back. A
  stream that has already left it stays where it is.
  """
  @spec move(String.t(), pos_integer(), term(), String.t(), String.t(), Channel.t()) :: :ok
  def move(profile, chain_id, key, from, to, %Channel{} = source),
    do: GenServer.cast(via(profile, chain_id, key), {:move, from, to, source})

  @doc """
  The last block delivered to the stream's clients, or nil before the first. A stream that is
  recovering has no settled answer.
  """
  @spec last_delivered(String.t(), pos_integer(), term()) ::
          {:ok, non_neg_integer() | nil} | {:error, :recovering | :unavailable}
  def last_delivered(profile, chain_id, key) do
    GenServer.call(via(profile, chain_id, key), :last_delivered, 1_000)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # GenServer callbacks

  @impl true
  def init({profile, chain_id, key, opts}) do
    opts = profile_failover_options(profile, chain_id, opts)
    max_backfill_blocks = Keyword.get(opts, :max_backfill_blocks, 32)

    admission =
      Keyword.get_lazy(opts, :profile_admission, fn -> ConfigStore.profile_admission(profile) end)

    state = %{
      profile: profile,
      profile_admission: admission,
      chain_id: chain_id,
      key: key,
      primary_provider_id: Keyword.get(opts, :primary_provider_id),
      state:
        StreamState.new(
          dedupe_max_items: Keyword.get(opts, :dedupe_max_items, 256),
          dedupe_max_age_ms: Keyword.get(opts, :dedupe_max_age_ms, 30_000),
          history_blocks: max_backfill_blocks,
          history_max_items: Keyword.get(opts, :history_max_items, 4_096)
        ),
      # Backfill config
      max_backfill_blocks: max_backfill_blocks,
      backfill_timeout: Keyword.get(opts, :backfill_timeout, 30_000),
      continuity_policy: Keyword.get(opts, :continuity_policy, :strict_abort),
      backfill_requester:
        Keyword.get(opts, :backfill_requester, fn scope, chain, method, params, request_opts ->
          Lasso.RPC.RequestPipeline.execute_owned(scope, chain, method, params, %{
            request_opts
            | profile_admission: admission
          })
        end),
      backfill_provider_selector:
        Keyword.get_lazy(opts, :backfill_provider_selector, fn ->
          &pick_failover_http_provider(&1, &2, &3, &4, backfill_methods(key), admission)
        end),
      live_backfill_provider_selector:
        Keyword.get_lazy(opts, :live_backfill_provider_selector, fn ->
          Keyword.get_lazy(opts, :backfill_provider_selector, fn ->
            &pick_backfill_http_provider(&1, &2, &3, &4, backfill_methods(key), admission)
          end)
        end),
      replacement_requester:
        Keyword.get(
          opts,
          :replacement_requester,
          &request_pool_replacement(&1, &2, &3, &4, &5, admission)
        ),
      # Failover state machine
      failover_status: :active,
      failover_context: nil,
      failover_history: [],
      max_failover_attempts: Keyword.get(opts, :max_failover_attempts),
      failover_cooldown_ms: Keyword.get(opts, :failover_cooldown_ms, @failover_cooldown_ms),
      max_event_buffer:
        Keyword.get(opts, :max_event_buffer, max(@max_event_buffer, max_backfill_blocks + 1)),
      max_replay_buffer:
        Keyword.get(
          opts,
          :max_replay_buffer,
          max(Keyword.get(opts, :history_max_items, 4_096), max_backfill_blocks + 1)
        ),
      max_event_bytes:
        Keyword.get(
          opts,
          :max_event_bytes,
          Application.get_env(
            :lasso,
            :websocket_continuity_event_byte_limit,
            @default_max_event_bytes
          )
        ),
      continuity_budget: Keyword.get(opts, :continuity_budget, ContinuityBudget),
      recovery_timeout_ms: Keyword.get(opts, :recovery_timeout_ms, @default_recovery_timeout_ms),
      recovery_deadline_us: nil,
      recovery_started_at_ms: nil,
      minimum_head: nil,
      recovery_attempts: 0
    }

    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    cancel_backfill_owner(state)
    ContinuityBudget.release_owner(state.continuity_budget)
    :ok
  end

  @impl true
  def handle_call(:last_delivered, _from, state) do
    reply =
      if state.failover_status == :active,
        do: {:ok, continuity_marker(state)},
        else: {:error, :recovering}

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:stream_ingress, token, message}, state) do
    Ingress.consume(token, fn -> handle_cast(message, state) end)
  end

  def handle_cast({:upstream_event, provider_id, _upstream_id, payload, _received_at}, state) do
    case state.failover_status do
      :active ->
        if is_nil(state.primary_provider_id) or provider_id == state.primary_provider_id do
          process_event_normal(state, provider_id, payload)
        else
          drop_stale_provider_event(state, provider_id)
        end

      :backfilling ->
        if provider_id == state.failover_context.new_provider_id do
          buffer_event(state, payload)
        else
          drop_stale_provider_event(state, provider_id)
        end

      :switching ->
        if provider_id == state.failover_context.new_provider_id do
          buffer_event(state, payload)
        else
          drop_stale_provider_event(state, provider_id)
        end

      :degraded ->
        # Circuit breaker triggered, drop events
        :telemetry.execute(
          [:lasso, :stream, :dropped_event],
          %{count: 1},
          %{chain_id: state.chain_id, reason: :degraded_mode}
        )

        # Info level (not debug) so degraded-mode drops are visible to ops
        # without enabling debug logging globally. Bounded volume since the
        # coordinator stays in :degraded with retry-cooldown gating.
        Logger.info("Dropping event in degraded mode",
          chain_id: state.chain_id,
          profile: state.profile,
          key: inspect(state.key)
        )

        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:provider_unhealthy, failed_id, proposed_new_id}, state) do
    cond do
      state.failover_status == :active ->
        initiate_failover(state, failed_id, proposed_new_id)

      state.failover_status in [:switching, :backfilling] and
          failed_id == state.failover_context.new_provider_id ->
        unless Map.has_key?(state.failover_context, :route_loss) do
          :telemetry.execute([:lasso, :subs, :recovery, :route_lost], %{count: 1}, %{
            chain_id: state.chain_id,
            recovery_kind: Map.get(state.failover_context, :recovery_kind, :failover)
          })
        end

        context = Map.put(state.failover_context, :route_loss, {failed_id, proposed_new_id})
        {:noreply, %{state | failover_context: context}}

      true ->
        Logger.debug("Ignoring provider_unhealthy signal outside the completing route",
          chain_id: state.chain_id,
          current_status: state.failover_status,
          provider_id: failed_id
        )

        {:noreply, state}
    end
  end

  # A move that arrives while the stream recovers on the provider it leaves waits for that.
  def handle_cast({:move, from, to, source}, state) do
    current =
      if state.failover_status == :active,
        do: state.primary_provider_id,
        else: state.failover_context && state.failover_context.new_provider_id

    cond do
      state.failover_status == :degraded or current != from ->
        {:noreply, state}

      state.failover_status == :active ->
        initiate_failover(state, nil, to, source)

      true ->
        {:noreply, put_in(state.failover_context[:move_to], {to, source})}
    end
  end

  @impl true
  def handle_cast({:upstream_established, provider_id}, %{failover_status: :active} = state) do
    {:noreply, %{state | primary_provider_id: provider_id}}
  end

  def handle_cast({:upstream_established, _provider_id}, state), do: {:noreply, state}

  # Subscription confirmation from Pool. Each replacement `logs` subscription reads its own
  # boundary from the replacement's socket, and each takes its own coverage start. A `newHeads`
  # replay ends at the HTTP head, since the held heads past it link or fill a gap by number.
  @impl true
  def handle_info({:subscription_confirmed, provider_id, upstream_id}, state) do
    if state.failover_status == :switching do
      boundary =
        case subscription_key(state.key) do
          {:newHeads} -> :http_head
          {:logs, _filter} -> {:socket, provider_id}
        end

      backfill_context = %{
        state.failover_context.backfill_context
        | boundary: boundary,
          coverage_start: nil
      }

      state
      |> put_in([:failover_context, :backfill_context], backfill_context)
      |> start_backfill_after_replacement(provider_id, upstream_id)
    else
      Logger.warning("Unexpected subscription_confirmed in status #{state.failover_status}",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:retry_replacement, deadline}, state) do
    if state.recovery_deadline_us == deadline and recovery_remaining_ms(deadline) > 0 do
      case state.failover_status do
        :switching ->
          retry_replacement(state)

        :backfilling when is_nil(state.failover_context.backfill_owner_pid) ->
          start_backfill_after_replacement(state, state.failover_context.new_provider_id, nil)

        _ ->
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  # Subscription failure from Pool
  @impl true
  def handle_info({:subscription_failed, reason}, state) do
    if state.failover_status == :switching do
      handle_resubscribe_failure(state, reason)
    else
      Logger.warning("Unexpected subscription_failed in status #{state.failover_status}",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:stream_ingress, token, message}, state) do
    Ingress.consume(token, fn -> handle_info(message, state) end)
  end

  def handle_info(
        {:backfill_event, owner_id, owner_pid, _provider_id, payload, _received_at, event_ref},
        %{failover_status: :backfilling, failover_context: context} = state
      )
      when context.backfill_owner_id == owner_id and context.backfill_owner_pid == owner_pid do
    {:noreply, next_state} = result = buffer_replay_event(state, payload)

    outcome =
      if next_state.failover_status == :backfilling,
        do: :ok,
        else: {:error, :continuity_exhausted}

    send(owner_pid, {:backfill_event_ack, event_ref, outcome})
    result
  end

  def handle_info(
        {:backfill_event, _owner_id, owner_pid, _provider_id, _payload, _at, event_ref},
        state
      ) do
    send(owner_pid, {:backfill_event_ack, event_ref, {:error, :stale_backfill}})
    {:noreply, state}
  end

  # The boundary a replacement's backfill settled on is kept for its retries on other HTTP
  # sources.
  def handle_info(
        {:replay_boundary, owner_id, owner_pid, boundary, minimum_head},
        %{failover_status: :backfilling, failover_context: context} = state
      )
      when context.backfill_owner_id == owner_id and context.backfill_owner_pid == owner_pid do
    backfill_context = %{
      context.backfill_context
      | boundary: boundary,
        minimum_head: minimum_head
    }

    {:noreply, %{state | failover_context: %{context | backfill_context: backfill_context}}}
  end

  @impl true
  def handle_info(
        {:backfill_result, owner_id, owner_pid, result},
        %{failover_status: :backfilling, failover_context: context} = state
      )
      when context.backfill_owner_id == owner_id and context.backfill_owner_pid == owner_pid do
    Process.demonitor(context.backfill_owner_ref, [:flush])

    case result do
      {:ok, start, boundary} ->
        complete_failover(state, context.new_provider_id, {start, boundary})

      {:error, reason} ->
        handle_backfill_failure(state, reason)
    end
  end

  def handle_info({:backfill_result, _owner_id, _owner_pid, _result}, state),
    do: {:noreply, state}

  @impl true
  def handle_info({ref, :backfill_complete}, state) when is_reference(ref),
    do: {:noreply, state}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    if state.failover_context &&
         Map.get(state.failover_context, :backfill_owner_ref) == ref &&
         Map.get(state.failover_context, :backfill_owner_pid) == pid do
      Logger.error("Backfill owner crashed: #{inspect(reason)}",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      handle_backfill_failure(state, reason)
    else
      {:noreply, state}
    end
  end

  # Retry from degraded mode
  @impl true
  def handle_info(:retry_from_degraded, state) do
    if state.failover_status == :degraded do
      Logger.info("Retrying failover from degraded mode",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      # Clear history and try again with priority selection
      case pick_next_provider(state, []) do
        {:ok, provider_id} ->
          new_state = %{state | failover_status: :active, failover_history: []}
          initiate_failover(new_state, nil, provider_id)

        {:error, _} ->
          # Still no providers, retry after delay
          Process.send_after(self(), :retry_from_degraded, @degraded_mode_retry_delay_ms)
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:failover_deadline, deadline_us}, state) do
    if state.recovery_deadline_us == deadline_us and
         state.failover_status in [:switching, :backfilling] do
      enter_degraded_mode(state, failover_budget(state), deadline_reason(state))
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # Internal implementation

  defp process_event_normal(state, provider_id, payload) do
    case subscription_key(state.key) do
      {:newHeads} ->
        case StreamState.new_head_continuity(state.state, payload) do
          :continuous ->
            ingest_new_head(state, payload)

          :duplicate ->
            {:noreply, state}

          {:discontinuous, details} ->
            initiate_live_reorg_repair(state, provider_id, payload, details)

          {:error, :invalid_header} ->
            continuity_resource_exhausted(
              state,
              :invalid_header,
              StreamState.event_bytes(payload)
            )
        end

      {:logs, _filter} ->
        case StreamState.log_continuity(state.state, payload) do
          :continuous ->
            ingest_log(state, payload)

          {:discontinuous, details} ->
            initiate_live_reorg_repair(state, provider_id, payload, details)

          {:error, :invalid_log} ->
            continuity_resource_exhausted(state, :invalid_log, StreamState.event_bytes(payload))
        end
    end
  end

  defp ingest_new_head(state, payload) do
    case StreamState.ingest_new_head(state.state, payload) do
      {stream_state, :emit} ->
        retain_and_dispatch(state, stream_state, payload)

      {stream_state, :skip} ->
        {:noreply, %{state | state: stream_state}}
    end
  end

  defp ingest_log(state, payload) do
    case StreamState.ingest_log(state.state, payload) do
      {stream_state, :emit} ->
        retain_and_dispatch(state, stream_state, payload)

      {stream_state, :skip} ->
        {:noreply, %{state | state: stream_state}}
    end
  end

  defp reserve_retained_bytes(state, stream_state, buffered_bytes) do
    ContinuityBudget.set_stream_bytes(
      state.continuity_budget,
      self(),
      StreamState.retained_bytes(stream_state) + buffered_bytes
    )
  end

  defp buffer_event(state, payload) do
    buffer_recovery_event(state, payload, :live)
  end

  defp buffer_replay_event(state, payload) do
    buffer_recovery_event(state, payload, :replay)
  end

  defp buffer_recovery_event(state, payload, kind) do
    if state.failover_context do
      context = state.failover_context
      live_buffer = context.event_buffer
      replay_buffer = Map.get(context, :replay_buffer, [])
      live_count = Map.get(context, :event_buffer_count, length(live_buffer))
      replay_count = Map.get(context, :replay_buffer_count, length(replay_buffer))

      live_bytes = Map.get(context, :event_buffer_bytes, event_buffer_bytes(live_buffer))

      replay_bytes =
        Map.get(context, :replay_buffer_bytes, event_buffer_bytes(replay_buffer))

      payload_bytes = StreamState.event_bytes(payload)

      retained_bytes =
        StreamState.retained_bytes(state.state) + live_bytes + replay_bytes + payload_bytes

      cond do
        payload_bytes > state.max_event_bytes ->
          continuity_resource_exhausted(state, :event_too_large, payload_bytes)

        recovery_buffer_full?(state, kind, live_count, replay_count) ->
          buffer_limit = recovery_buffer_limit(state, kind)

          Logger.error("Event buffer full, entering degraded mode",
            chain_id: state.chain_id,
            key: inspect(state.key),
            buffer_kind: kind,
            buffer_limit: buffer_limit
          )

          :telemetry.execute(
            [:lasso, :stream, :event_buffer_overflow],
            %{count: 1},
            %{
              chain_id: state.chain_id,
              profile: state.profile,
              key: inspect(state.key),
              buffer_kind: kind,
              buffer_limit: buffer_limit
            }
          )

          enter_degraded_mode(state, failover_budget(state))

        true ->
          case reserve_retained_bytes(
                 state,
                 state.state,
                 live_bytes + replay_bytes + payload_bytes
               ) do
            :ok ->
              updated_context = put_recovery_event(context, kind, payload, payload_bytes)
              if kind == :live, do: telemetry_event_held(state, payload)
              {:noreply, %{state | failover_context: updated_context}}

            {:error, reason} ->
              continuity_resource_exhausted(state, reason, retained_bytes)
          end
      end
    else
      {:noreply, state}
    end
  end

  defp telemetry_event_held(state, payload) do
    :telemetry.execute([:lasso, :subs, :recovery, :event_held], %{count: 1}, %{
      profile: state.profile,
      chain_id: state.chain_id,
      subscription_type: Subscription.subscription_type(state.key),
      block_number: head_number(payload)
    })
  end

  defp put_recovery_event(context, :live, payload, payload_bytes) do
    count = Map.get(context, :event_buffer_count, length(context.event_buffer))
    bytes = Map.get(context, :event_buffer_bytes, event_buffer_bytes(context.event_buffer))

    context
    |> Map.put(:event_buffer, [payload | context.event_buffer])
    |> Map.put(:event_buffer_count, count + 1)
    |> Map.put(:event_buffer_bytes, bytes + payload_bytes)
  end

  defp put_recovery_event(context, :replay, payload, payload_bytes) do
    context
    |> Map.put(:replay_buffer, [payload | Map.get(context, :replay_buffer, [])])
    |> Map.update(:replay_buffer_count, 1, &(&1 + 1))
    |> Map.update(:replay_buffer_bytes, payload_bytes, &(&1 + payload_bytes))
  end

  defp recovery_buffer_full?(state, :live, live_count, _replay_count),
    do: live_count >= state.max_event_buffer

  defp recovery_buffer_full?(state, :replay, _live_count, replay_count),
    do: replay_count >= state.max_replay_buffer

  defp recovery_buffer_limit(state, :live), do: state.max_event_buffer
  defp recovery_buffer_limit(state, :replay), do: state.max_replay_buffer

  defp drop_stale_provider_event(state, provider_id) do
    :telemetry.execute(
      [:lasso, :stream, :dropped_event],
      %{count: 1},
      %{
        chain_id: state.chain_id,
        reason: :stale_provider,
        provider_id: provider_id,
        primary_provider_id: state.primary_provider_id
      }
    )

    {:noreply, state}
  end

  # Standard failover initiation with empty buffer
  defp initiate_failover(state, old_provider_id, new_provider_id, source \\ nil) do
    state = refresh_failover_config(state)

    deadline_us =
      System.monotonic_time(:microsecond) + state.recovery_timeout_ms * 1_000

    state = %{
      state
      | recovery_deadline_us: deadline_us,
        recovery_started_at_ms: System.monotonic_time(:millisecond),
        minimum_head: nil,
        recovery_attempts: 0
    }

    if is_binary(new_provider_id || old_provider_id) do
      begin_failover(state, old_provider_id, new_provider_id || old_provider_id, [], source)
    else
      enter_degraded_mode(state, failover_budget(state))
    end
  end

  defp profile_failover_options(profile, chain_id, opts) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, %{websocket: %{failover: config}} = chain} ->
        opts
        |> Keyword.put(
          :max_backfill_blocks,
          ReplayWindow.effective_blocks(
            config.max_backfill_blocks,
            chain.block_time_ms,
            config.backfill_timeout_ms
          )
        )
        |> Keyword.put(:backfill_timeout, config.backfill_timeout_ms)

      _ ->
        opts
    end
  end

  defp refresh_failover_config(state) do
    opts =
      profile_failover_options(state.profile, state.chain_id,
        max_backfill_blocks: state.max_backfill_blocks,
        backfill_timeout: state.backfill_timeout
      )

    %{
      state
      | max_backfill_blocks: opts[:max_backfill_blocks],
        backfill_timeout: opts[:backfill_timeout],
        state: %{state.state | history_blocks: opts[:max_backfill_blocks]}
    }
  end

  # Replay must reach the highest block of the events that revealed the discontinuity. Replay
  # reads a head's block again at or above its height, but HTTP may not serve a log's branch
  # yet, so logs are also held to merge after replay.
  defp initiate_live_reorg_repair(state, provider_id, payload, details) when is_map(payload) do
    initiate_live_reorg_repair(state, provider_id, [payload], details)
  end

  defp initiate_live_reorg_repair(state, provider_id, pending_events, details) do
    state = if state.failover_status == :active, do: refresh_failover_config(state), else: state
    recovery_budget = failover_budget(state)
    recovery_attempts = state.recovery_attempts + 1
    held = held_repair_events(state.key, pending_events)
    held_bytes = event_buffer_bytes(held)
    retained_bytes = StreamState.retained_bytes(state.state) + held_bytes
    preferred_provider_id = state.primary_provider_id || provider_id

    state = %{
      state
      | recovery_attempts: recovery_attempts,
        recovery_started_at_ms:
          state.recovery_started_at_ms || System.monotonic_time(:millisecond),
        minimum_head: max(state.minimum_head || 0, max_pending_head(pending_events))
    }

    cond do
      recovery_attempts > recovery_budget.attempts ->
        Logger.error("Connected reorg repair attempt budget exhausted",
          chain_id: state.chain_id,
          key: inspect(state.key),
          attempts: recovery_attempts,
          attempts_budget: recovery_budget.attempts
        )

        enter_degraded_mode(state, recovery_budget)

      length(held) > state.max_event_buffer ->
        continuity_resource_exhausted(state, :event_buffer_overflow, retained_bytes)

      Enum.any?(held, &(StreamState.event_bytes(&1) > state.max_event_bytes)) ->
        continuity_resource_exhausted(state, :event_too_large, retained_bytes)

      true ->
        case reserve_retained_bytes(state, state.state, held_bytes) do
          :ok ->
            start_live_reorg_with_provider(state, preferred_provider_id, held, details)

          {:error, reason} ->
            continuity_resource_exhausted(state, reason, retained_bytes)
        end
    end
  end

  defp held_repair_events(key, pending_events) do
    case subscription_key(key) do
      {:newHeads} -> []
      {:logs, _filter} -> pending_events
    end
  end

  defp start_live_reorg_with_provider(state, provider_id, pending_events, details) do
    case select_backfill_provider(
           state.live_backfill_provider_selector,
           state.profile,
           state.chain_id,
           provider_id,
           []
         ) do
      {:ok, channel} ->
        start_live_reorg_backfill(state, provider_id, channel, pending_events, details)

      {:error, reason} ->
        failover_uncertified_live_provider(state, provider_id, pending_events, reason)
    end
  end

  defp failover_uncertified_live_provider(state, provider_id, held_logs, reason) do
    Logger.error("Live WebSocket provider cannot supply canonical HTTP reconciliation",
      chain_id: state.chain_id,
      key: inspect(state.key),
      provider_id: provider_id,
      reason: inspect(reason)
    )

    case pick_next_provider(state, [provider_id], include_half_open: false) do
      {:ok, next_provider_id} ->
        started_at_ms = state.recovery_started_at_ms || System.monotonic_time(:millisecond)

        deadline_us =
          state.recovery_deadline_us ||
            System.monotonic_time(:microsecond) + state.recovery_timeout_ms * 1_000

        state = %{
          state
          | recovery_deadline_us: deadline_us,
            recovery_started_at_ms: started_at_ms
        }

        begin_failover(state, provider_id, next_provider_id, held_logs)

      {:error, :no_providers} ->
        enter_degraded_mode(state, failover_budget(state), deadline_reason(state))
    end
  end

  defp start_live_reorg_backfill(state, provider_id, channel, pending_events, details) do
    http_provider = channel.provider_id
    started_at_us = System.monotonic_time(:microsecond)

    deadline_us =
      state.recovery_deadline_us || started_at_us + state.recovery_timeout_ms * 1_000

    remaining_ms = recovery_remaining_ms(deadline_us)

    if remaining_ms > 0 do
      Process.send_after(self(), {:failover_deadline, deadline_us}, remaining_ms)

      plan =
        GapFiller.Plan.new(
          state.profile,
          state.chain_id,
          channel,
          self(),
          min(state.backfill_timeout, remaining_ms),
          deadline_us: deadline_us,
          requester: state.backfill_requester
        )

      backfill_context = %Backfill.Context{
        profile: state.profile,
        chain_id: state.chain_id,
        max_backfill: state.max_backfill_blocks,
        backfill_timeout: state.backfill_timeout,
        continuity_policy: state.continuity_policy,
        excluded_providers: [http_provider],
        allow_head_regression: true,
        minimum_head: state.minimum_head,
        plan: plan
      }

      context = %{
        old_provider_id: provider_id,
        new_provider_id: provider_id,
        http_provider_id: http_provider,
        backfill_owner_id: nil,
        backfill_owner_pid: nil,
        backfill_owner_ref: nil,
        backfill_task_ref: nil,
        backfill_plan: plan,
        backfill_context: backfill_context,
        continuity_marker: continuity_marker(state),
        continuity_snapshot: StreamState.continuity_snapshot(state.state),
        started_at: div(started_at_us, 1_000),
        held_logs: pending_events,
        event_buffer: Enum.reverse(pending_events),
        event_buffer_count: length(pending_events),
        event_buffer_bytes: event_buffer_bytes(pending_events),
        replay_buffer: [],
        replay_buffer_count: 0,
        replay_buffer_bytes: 0,
        recovery_kind: :live_reorg,
        attempt_count: 1
      }

      telemetry_live_reorg_started(
        state.profile,
        state.chain_id,
        state.key,
        provider_id,
        http_provider,
        details
      )

      state
      |> Map.put(:failover_status, :backfilling)
      |> Map.put(:failover_context, context)
      |> Map.put(:recovery_deadline_us, deadline_us)
      |> start_backfill_after_replacement(provider_id, nil)
    else
      enter_degraded_mode(state, failover_budget(state), deadline_reason(state))
    end
  end

  # A live repair's triggering logs stay held through every replacement attempt of this
  # recovery, since replay cannot rebuild a branch the HTTP source does not serve.
  # A move names the HTTP `source` it proved able to replay.
  defp begin_failover(state, old_provider_id, new_provider_id, held_logs \\ [], source \\ nil) do
    Logger.info("Initiating failover: #{old_provider_id} -> #{new_provider_id}",
      chain_id: state.chain_id,
      key: inspect(state.key)
    )

    # Check circuit breaker
    recent_failures = count_recent_failures(state.failover_history, state.failover_cooldown_ms)

    budget = failover_budget(state)
    max_failover_attempts = budget.attempts

    if recent_failures >= max_failover_attempts do
      Logger.error(
        "Circuit breaker triggered: #{recent_failures}/#{max_failover_attempts} attempts in #{state.failover_cooldown_ms}ms",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      enter_degraded_mode(state, budget)
    else
      selected =
        if source do
          {:ok, source}
        else
          failed = failed_providers(state, old_provider_id, new_provider_id)

          replay_source(state, failed, &select_failover_source(state, new_provider_id, &1))
        end

      case selected do
        {:ok, channel} ->
          start_replacement(
            state,
            old_provider_id,
            new_provider_id,
            channel,
            held_logs,
            recent_failures,
            budget
          )

        {:error, reason} ->
          Logger.error("Unable to select an HTTP provider for backfill: #{inspect(reason)}",
            chain_id: state.chain_id,
            key: inspect(state.key)
          )

          enter_degraded_mode(state, budget, deadline_reason(state))
      end
    end
  end

  defp start_replacement(
         state,
         old_provider_id,
         new_provider_id,
         channel,
         held_logs,
         recent_failures,
         budget
       ) do
    started_at_us = System.monotonic_time(:microsecond)
    remaining_ms = recovery_remaining_ms(state.recovery_deadline_us)

    Process.send_after(
      self(),
      {:failover_deadline, state.recovery_deadline_us},
      remaining_ms
    )

    plan =
      GapFiller.Plan.new(
        state.profile,
        state.chain_id,
        channel,
        self(),
        min(state.backfill_timeout, remaining_ms),
        started_at_us: started_at_us,
        requester: state.backfill_requester
      )

    continuity_marker = continuity_marker(state)

    # Replay reaches at least the delivered head, so a replacement behind the delivered stream
    # is awaited until the canonical hash there proves the splice; the recovery deadline
    # bounds it.
    backfill_ctx = %Backfill.Context{
      profile: state.profile,
      chain_id: state.chain_id,
      max_backfill: state.max_backfill_blocks,
      backfill_timeout: state.backfill_timeout,
      continuity_policy: state.continuity_policy,
      allow_head_regression: false,
      minimum_head: max(state.minimum_head || 0, continuity_marker || 0),
      excluded_providers: [],
      failed_providers: failed_providers(state, old_provider_id, new_provider_id),
      plan: plan
    }

    continuity_snapshot = StreamState.continuity_snapshot(state.state)

    failover_context = %{
      old_provider_id: old_provider_id,
      new_provider_id: new_provider_id,
      http_provider_id: channel.provider_id,
      backfill_owner_id: nil,
      backfill_owner_pid: nil,
      backfill_owner_ref: nil,
      backfill_task_ref: nil,
      backfill_plan: plan,
      backfill_context: backfill_ctx,
      continuity_marker: continuity_marker,
      continuity_snapshot: continuity_snapshot,
      started_at: div(started_at_us, 1_000),
      held_logs: held_logs,
      event_buffer: Enum.reverse(held_logs),
      event_buffer_count: length(held_logs),
      event_buffer_bytes: event_buffer_bytes(held_logs),
      replay_buffer: [],
      replay_buffer_count: 0,
      replay_buffer_bytes: 0,
      recovery_kind: :failover,
      attempt_count: recent_failures + 1
    }

    new_history =
      if old_provider_id do
        [
          %{provider_id: old_provider_id, failed_at: System.monotonic_time(:millisecond)}
          | state.failover_history
        ]
      else
        state.failover_history
      end

    telemetry_failover_initiated(
      state.chain_id,
      state.key,
      old_provider_id,
      new_provider_id,
      recent_failures,
      budget
    )

    broadcast_subscription_event(state, %Subscription.Failover{
      ts: System.system_time(:millisecond),
      chain_id: state.chain_id,
      subscription_type: Subscription.subscription_type(state.key),
      from_provider_id: old_provider_id,
      to_provider_id: new_provider_id
    })

    state.replacement_requester.(
      state.profile,
      state.chain_id,
      state.key,
      new_provider_id,
      self()
    )

    telemetry_resubscribe_initiated(state.chain_id, state.key, new_provider_id)

    {:noreply,
     %{
       state
       | failover_status: :switching,
         failover_context: failover_context,
         failover_history: new_history
     }}
  end

  defp start_backfill_after_replacement(state, provider_id, _upstream_id) do
    context = state.failover_context

    minimum_head = max(state.minimum_head || 0, context.backfill_context.minimum_head || 0)

    backfill_context = %{context.backfill_context | minimum_head: minimum_head}
    context = %{context | backfill_context: backfill_context}
    owner_id = make_ref()
    coordinator_pid = self()
    key = state.key

    {owner_pid, owner_ref} =
      spawn_monitor(fn ->
        result =
          Backfill.run(
            context.backfill_context,
            key,
            context.continuity_marker,
            context.continuity_snapshot,
            owner_id,
            &select_backfill_retry(&1, &2, &3, &4, backfill_methods(key), state.profile_admission)
          )

        send(coordinator_pid, {:backfill_result, owner_id, self(), result})
      end)

    updated_context = %{
      context
      | new_provider_id: provider_id,
        backfill_owner_id: owner_id,
        backfill_owner_pid: owner_pid,
        backfill_owner_ref: owner_ref,
        backfill_task_ref: owner_ref
    }

    {:noreply, %{state | failover_status: :backfilling, failover_context: updated_context}}
  end

  defp complete_failover(state, provider_id, replayed) do
    recovery_kind = Map.get(state.failover_context, :recovery_kind, :failover)

    case drain_event_buffer(state, replayed) do
      {:ok, %{failover_context: %{route_loss: {failed, proposed}}} = new_state} ->
        context = %{
          new_state.failover_context
          | continuity_marker: continuity_marker(new_state),
            continuity_snapshot: StreamState.continuity_snapshot(new_state.state),
            held_logs: [],
            event_buffer: [],
            event_buffer_bytes: 0,
            event_buffer_count: 0,
            replay_buffer: [],
            replay_buffer_bytes: 0,
            replay_buffer_count: 0
        }

        context = Map.delete(context, :route_loss)

        if is_binary(proposed) and proposed != failed do
          begin_failover(
            %{new_state | failover_status: :active, failover_context: nil},
            failed,
            proposed
          )
        else
          context =
            if is_binary(proposed), do: %{context | new_provider_id: proposed}, else: context

          handle_resubscribe_failure(%{new_state | failover_context: context}, :route_lost)
        end

      {:ok, new_state} ->
        Logger.info("WebSocket continuity recovery complete",
          chain_id: state.chain_id,
          key: inspect(state.key),
          provider_id: provider_id,
          recovery_kind: recovery_kind
        )

        final_state = %{
          new_state
          | primary_provider_id: provider_id,
            failover_status: :active,
            failover_context: nil,
            failover_history: [],
            recovery_deadline_us: nil,
            recovery_started_at_ms: nil,
            minimum_head: nil,
            recovery_attempts: 0
        }

        duration_ms =
          System.monotonic_time(:millisecond) -
            (state.recovery_started_at_ms || state.failover_context.started_at)

        telemetry_recovery_completed(
          recovery_kind,
          final_state.profile,
          final_state.chain_id,
          final_state.key,
          duration_ms
        )

        case state.failover_context do
          %{move_to: {next, source}} when next != provider_id ->
            initiate_failover(final_state, nil, next, source)

          _settled ->
            {:noreply, final_state}
        end

      # Replay through the gap's top fills the missing heights by number, as replay through the
      # boundary does, without spending a recovery attempt.
      {:gap, new_state, pending_events, top} ->
        context = new_state.failover_context

        context = %{
          context
          | event_buffer: Enum.reverse(pending_events),
            event_buffer_count: length(pending_events),
            event_buffer_bytes: event_buffer_bytes(pending_events),
            replay_buffer: [],
            replay_buffer_count: 0,
            replay_buffer_bytes: 0,
            continuity_marker: continuity_marker(new_state),
            continuity_snapshot: StreamState.continuity_snapshot(new_state.state),
            backfill_context: %{
              context.backfill_context
              | minimum_head: top,
                boundary: :http_head
            }
        }

        start_backfill_after_replacement(
          %{new_state | failover_context: context},
          provider_id,
          nil
        )

      # The highest held log stands in for the replacement's head, so replay runs once more
      # from the same coverage start through that log's whole block.
      {:owed, new_state, start, owed} ->
        context = new_state.failover_context

        context = %{
          context
          | replay_buffer: [],
            replay_buffer_count: 0,
            replay_buffer_bytes: 0,
            backfill_context: %{
              context.backfill_context
              | boundary: :fixed,
                minimum_head: owed,
                coverage_start: start
            }
        }

        start_backfill_after_replacement(
          %{new_state | failover_context: context},
          provider_id,
          nil
        )

      {:repair, new_state, pending_events, details} ->
        restart_state = %{
          new_state
          | primary_provider_id: provider_id,
            failover_status: :active,
            failover_context: nil
        }

        case initiate_live_reorg_repair(restart_state, provider_id, pending_events, details) do
          {:noreply, %{failover_status: :backfilling} = restarted} ->
            context =
              Map.put(
                restarted.failover_context,
                :route_loss,
                Map.get(state.failover_context, :route_loss)
              )

            {:noreply, %{restarted | failover_context: context}}

          result ->
            result
        end

      {:error, reason, retained_bytes} ->
        continuity_resource_exhausted(state, reason, retained_bytes)
    end
  end

  # Replay reached the recovery's boundary, so the held live events merge once through the
  # dedupe and the stream goes live.
  defp drain_event_buffer(state, replayed) do
    context = state.failover_context || %{}
    live_buffer = context |> Map.get(:event_buffer, []) |> Enum.reverse()
    replay_buffer = context |> Map.get(:replay_buffer, []) |> Enum.reverse()

    Logger.debug("Draining WebSocket continuity buffers",
      chain_id: state.chain_id,
      key: inspect(state.key),
      replay_events: length(replay_buffer),
      live_events: length(live_buffer)
    )

    result =
      case subscription_key(state.key) do
        {:newHeads} -> drain_head_buffers(state, replay_buffer, live_buffer)
        {:logs, _filter} -> drain_log_buffers(state, replay_buffer, live_buffer, replayed)
      end

    case result do
      {:ok, new_state} ->
        admit_drained_state(new_state, 0)

      {:gap, new_state, pending_events, _top} = gap ->
        with {:ok, _} <- admit_drained_state(new_state, event_buffer_bytes(pending_events)),
             do: gap

      other ->
        other
    end
  catch
    {:stream_ingress_exhausted, reason} ->
      {:error, reason, StreamState.retained_bytes(state.state)}
  end

  defp drain_head_buffers(state, replay_buffer, live_buffer) do
    stream_state =
      replay_buffer
      |> Enum.sort_by(&decode_hex(Map.get(&1, "number", "0x0")))
      |> Enum.reduce(state.state, &ingest_and_dispatch_head(&2, &1, state))

    case merge_live_heads(stream_state, live_buffer, state) do
      {:ok, stream_state} ->
        {:ok, %{state | state: stream_state}}

      {:gap, stream_state, pending_events, top} ->
        {:gap, %{state | state: stream_state}, pending_events, top}

      {:repair, stream_state, pending_events, details} ->
        {:repair, %{state | state: stream_state}, pending_events, details}

      {:error, reason, stream_state} ->
        {:error, reason, StreamState.retained_bytes(stream_state)}
    end
  end

  # A held head at a merged height with the same hash is a duplicate, and one with another hash
  # is a branch conflict that starts a repair. A held head past a height gap waits for replay
  # through the gap.
  defp merge_live_heads(stream_state, [], _state), do: {:ok, stream_state}

  defp merge_live_heads(stream_state, [payload | rest], state) do
    case StreamState.new_head_continuity(stream_state, payload) do
      :continuous ->
        stream_state
        |> ingest_and_dispatch_head(payload, state)
        |> merge_live_heads(rest, state)

      :duplicate ->
        merge_live_heads(stream_state, rest, state)

      {:discontinuous, details} when details.observed_number > details.latest_number + 1 ->
        {:gap, stream_state, [payload | rest], details.observed_number - 1}

      {:discontinuous, details} ->
        {:repair, stream_state, [payload | rest], details}

      {:error, :invalid_header} ->
        {:error, :invalid_header, stream_state}
    end
  end

  defp ingest_and_dispatch_head(stream_state, payload, state) do
    case StreamState.ingest_new_head(stream_state, payload) do
      {next_stream_state, :emit} ->
        dispatch_buffered_event(state, payload)
        next_stream_state

      {next_stream_state, :skip} ->
        next_stream_state
    end
  end

  defp drain_log_buffers(state, replay_buffer, live_buffer, {start, boundary}) do
    case owed_log_block(state.failover_context.backfill_context, live_buffer, boundary) do
      nil -> merge_log_buffers(state, replay_buffer, live_buffer)
      owed -> {:owed, state, start, owed}
    end
  end

  # Without a socket head, the highest block of a held log event above the replayed boundary
  # stands in for the replacement's head: its subscription delivers what lies above, and replay
  # through that whole block covers whatever lies below, whichever held event marks its start.
  defp owed_log_block(%{boundary: :no_socket_head}, live_buffer, boundary) do
    live_buffer
    |> Enum.map(&head_number/1)
    |> Enum.filter(&(&1 > boundary))
    |> Enum.max(fn -> nil end)
  end

  defp owed_log_block(_backfill_context, _live_buffer, _start), do: nil

  defp merge_log_buffers(state, replay_buffer, live_buffer) do
    stream_state =
      replay_buffer
      |> Kernel.++(live_buffer)
      |> order_recovery_logs()
      |> Enum.reduce(state.state, fn payload, stream_state ->
        case StreamState.ingest_log(stream_state, payload) do
          {next_stream_state, :emit} ->
            dispatch_buffered_event(state, payload)
            next_stream_state

          {next_stream_state, :skip} ->
            next_stream_state
        end
      end)

    {:ok, %{state | state: stream_state}}
  end

  defp order_recovery_logs(events) do
    {rollbacks, additions} =
      events
      |> Enum.group_by(&log_identity/1)
      |> Enum.map(fn {_identity, lifecycle} ->
        {trailing_additions, rollback} =
          lifecycle
          |> Enum.reverse()
          |> Enum.split_while(&(Map.get(&1, "removed", false) != true))

        {Enum.reverse(rollback), Enum.reverse(trailing_additions)}
      end)
      |> Enum.unzip()

    rollback_events =
      rollbacks
      |> Enum.reject(&(&1 == []))
      |> Enum.sort_by(&log_order_key(hd(&1)))
      |> List.flatten()

    final_additions = additions |> List.flatten() |> Enum.sort_by(&log_order_key/1)
    rollback_events ++ final_additions
  end

  defp log_order_key(log) do
    {decode_hex(Map.get(log, "blockNumber", "0x0")),
     decode_hex(Map.get(log, "transactionIndex", "0x0")),
     decode_hex(Map.get(log, "logIndex", "0x0")), log_identity(log)}
  end

  defp log_identity(log) do
    {Map.get(log, "blockHash"), Map.get(log, "transactionHash"), Map.get(log, "logIndex")}
  end

  defp dispatch_buffered_event(state, payload) do
    case ClientSubscriptionRegistry.dispatch(state.profile, state.chain_id, state.key, payload) do
      :ok -> :ok
      {:error, reason} -> throw({:stream_ingress_exhausted, reason})
    end
  end

  defp admit_drained_state(state, buffered_bytes) do
    retained_bytes = StreamState.retained_bytes(state.state) + buffered_bytes

    case reserve_retained_bytes(state, state.state, buffered_bytes) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason, retained_bytes}
    end
  end

  defp retain_and_dispatch(state, stream_state, payload) do
    payload_bytes = StreamState.event_bytes(payload)
    retained_bytes = StreamState.retained_bytes(stream_state)

    if payload_bytes > state.max_event_bytes do
      continuity_resource_exhausted(state, :event_too_large, payload_bytes)
    else
      case reserve_retained_bytes(state, stream_state, 0) do
        :ok ->
          case ClientSubscriptionRegistry.dispatch(
                 state.profile,
                 state.chain_id,
                 state.key,
                 payload
               ) do
            :ok -> {:noreply, %{state | state: stream_state}}
            {:error, reason} -> continuity_resource_exhausted(state, reason, retained_bytes)
          end

        {:error, reason} ->
          continuity_resource_exhausted(state, reason, retained_bytes)
      end
    end
  end

  defp continuity_resource_exhausted(state, reason, retained_bytes) do
    :telemetry.execute(
      [:lasso, :stream, :continuity_resource_exhausted],
      %{count: 1, retained_bytes: retained_bytes},
      %{
        chain_id: state.chain_id,
        profile: state.profile,
        subscription_type: Subscription.subscription_type(state.key),
        reason: reason,
        limit_bytes: continuity_limit(state, reason)
      }
    )

    Logger.error("WebSocket continuity resource bound exhausted",
      chain_id: state.chain_id,
      profile: state.profile,
      key: inspect(state.key),
      reason: reason,
      retained_bytes: retained_bytes
    )

    enter_degraded_mode(state, failover_budget(state))
  end

  defp event_buffer_bytes(buffer) do
    Enum.reduce(buffer, 0, fn payload, bytes -> bytes + StreamState.event_bytes(payload) end)
  end

  defp max_pending_head(events), do: events |> Enum.map(&head_number/1) |> Enum.max(fn -> 0 end)

  defp head_number(event),
    do: event |> Map.get("number", Map.get(event, "blockNumber", "0x0")) |> decode_hex()

  defp continuity_limit(state, :event_too_large), do: state.max_event_bytes

  defp continuity_limit(state, reason) when reason in [:node_limit, :stream_limit] do
    stats = ContinuityBudget.stats(state.continuity_budget)
    Map.get(stats, reason, 0)
  end

  defp continuity_limit(_state, _reason), do: 0

  defp handle_resubscribe_failure(state, reason)
       when reason in [
              :not_connected,
              :connection_unknown,
              :provider_disconnected,
              :connection_replaced
            ] do
    Process.send_after(self(), {:retry_replacement, state.recovery_deadline_us}, 100)
    {:noreply, discard_attempt_events(state)}
  end

  defp handle_resubscribe_failure(state, %Lasso.JSONRPC.Error{
         source: :transport,
         retriable?: true
       }) do
    handle_resubscribe_failure(state, :not_connected)
  end

  defp handle_resubscribe_failure(state, reason) do
    Logger.error("Resubscription failed: #{inspect(reason)}",
      chain_id: state.chain_id,
      key: inspect(state.key)
    )

    # Check if we should cascade to another provider
    recent_failures = count_recent_failures(state.failover_history, state.failover_cooldown_ms)

    budget = failover_budget(state)
    max_failover_attempts = budget.attempts

    if recent_failures >= max_failover_attempts do
      Logger.error("Max failover attempts reached, entering degraded mode",
        chain_id: state.chain_id,
        key: inspect(state.key)
      )

      enter_degraded_mode(state, budget)
    else
      # Try next provider, excluding all previously failed providers
      excluded =
        [
          state.failover_context.new_provider_id
          | Enum.map(state.failover_history, & &1.provider_id)
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      case pick_next_provider(state, excluded, include_half_open: false) do
        {:ok, next_provider_id} ->
          Logger.info("Cascading to next provider: #{next_provider_id}",
            chain_id: state.chain_id,
            key: inspect(state.key)
          )

          state = discard_attempt_events(state)
          reset_state = %{state | failover_status: :active, failover_context: nil}

          begin_failover(
            reset_state,
            state.failover_context.new_provider_id,
            next_provider_id,
            state.failover_context.held_logs
          )

        {:error, :no_providers} when reason == :route_lost ->
          Process.send_after(self(), {:retry_replacement, state.recovery_deadline_us}, 100)
          {:noreply, %{state | failover_status: :switching}}

        {:error, :no_providers} ->
          Logger.error("No more providers available",
            chain_id: state.chain_id,
            key: inspect(state.key)
          )

          enter_degraded_mode(state, budget, deadline_reason(state))
      end
    end
  end

  # A failed attempt's own held events are dropped unseen, so replay owes the client their
  # height. A live repair's triggering logs stay held.
  defp discard_attempt_events(state) do
    context = state.failover_context

    %{
      state
      | minimum_head: max(state.minimum_head || 0, max_pending_head(context.event_buffer)),
        failover_context: %{
          context
          | event_buffer: Enum.reverse(context.held_logs),
            event_buffer_count: length(context.held_logs),
            event_buffer_bytes: event_buffer_bytes(context.held_logs)
        }
    }
  end

  defp retry_replacement(state) do
    proposal = state.failover_context.new_provider_id

    case pick_next_provider(state, [proposal], include_half_open: false) do
      {:ok, provider_id} ->
        state = discard_attempt_events(state)

        begin_failover(
          %{state | failover_status: :active, failover_context: nil},
          proposal,
          provider_id,
          state.failover_context.held_logs
        )

      {:error, :no_providers} ->
        state = discard_attempt_events(state)

        if recovery_remaining_ms(state.recovery_deadline_us) > 0 do
          state.replacement_requester.(state.profile, state.chain_id, state.key, proposal, self())
        end

        {:noreply, state}
    end
  end

  defp handle_backfill_failure(state, reason) do
    Logger.warning("Backfill task failed: #{inspect(reason)}",
      chain_id: state.chain_id,
      key: inspect(state.key),
      provider_id: state.failover_context.http_provider_id
    )

    case retry_backfill_with_fallback(state, reason) do
      {:ok, next_state} ->
        start_backfill_after_replacement(
          next_state,
          next_state.failover_context.new_provider_id,
          nil
        )

      {:retry, next_state} ->
        Process.send_after(self(), {:retry_replacement, state.recovery_deadline_us}, 100)
        {:noreply, next_state}

      {:error, :no_http_provider} ->
        handle_resubscribe_failure(state, :backfill_failed)
    end
  end

  defp retry_backfill_with_fallback(state, reason) do
    context = state.failover_context

    retryable? = match?({:connection_admission, _}, reason)
    previous = context.backfill_context

    capture =
      backfill_capture(
        state.profile,
        state.chain_id,
        backfill_methods(state.key),
        state.profile_admission
      )

    # A failure counts against the instance that failed. When a later publication has withdrawn
    # it and no source remains, the range waits for a current one within the recovery deadline.
    withdrawn? = withdrawn?(capture, previous.plan.channel)
    failed = {previous.plan.channel.provider_id, previous.plan.channel.instance_id}

    retries = Enum.reject(previous.admission_retries, &(&1 == context.http_provider_id))
    retries = if retryable?, do: retries ++ [context.http_provider_id], else: retries

    excluded =
      if retryable?,
        do: previous.excluded_providers,
        else: Enum.uniq([failed | previous.excluded_providers])

    queued = Enum.uniq(excluded ++ retries)

    selection =
      replay_source(state, previous.failed_providers, fn failed ->
        excluded = queued ++ failed
        backfill_source(capture, context.new_provider_id, excluded, excluded)
      end)

    # A queued source may have left the backfill routes since it was queued, so the delayed
    # retry takes the first one the same capture still allows.
    {selection, delayed?} =
      case {selection, retries} do
        {{:error, :no_http_provider}, [_ | _]} ->
          {Enum.find_value(retries, selection, fn provider_id ->
             with {:error, _} <- backfill_source(capture, provider_id, [], nil), do: nil
           end), true}

        _ ->
          {selection, false}
      end

    with remaining_ms when remaining_ms > 0 <- recovery_remaining_ms(state.recovery_deadline_us),
         {:ok, channel} <- selection do
      provider_id = channel.provider_id

      plan =
        GapFiller.Plan.new(
          state.profile,
          state.chain_id,
          channel,
          self(),
          min(state.backfill_timeout, remaining_ms),
          deadline_us: state.recovery_deadline_us,
          requester: state.backfill_requester
        )

      backfill_context = %{
        context.backfill_context
        | excluded_providers: excluded,
          admission_retries: retries,
          plan: plan
      }

      failover_context = %{
        context
        | http_provider_id: provider_id,
          backfill_plan: plan,
          backfill_context: backfill_context,
          backfill_owner_id: nil,
          backfill_owner_pid: nil,
          backfill_owner_ref: nil,
          backfill_task_ref: nil,
          replay_buffer: [],
          replay_buffer_count: 0,
          replay_buffer_bytes: 0
      }

      retained_bytes =
        StreamState.retained_bytes(state.state) + failover_context.event_buffer_bytes

      case ContinuityBudget.set_stream_bytes(state.continuity_budget, self(), retained_bytes) do
        :ok ->
          Logger.warning("Retrying continuity backfill with alternate HTTP provider",
            chain_id: state.chain_id,
            key: inspect(state.key),
            provider_id: provider_id
          )

          outcome = if delayed?, do: :retry, else: :ok
          {outcome, %{state | failover_context: failover_context}}

        {:error, _reason} ->
          {:error, :no_http_provider}
      end
    else
      {:error, :no_http_provider} when withdrawn? ->
        {:retry, put_in(state.failover_context.backfill_owner_pid, nil)}

      _ ->
        {:error, :no_http_provider}
    end
  end

  defp withdrawn?({:ok, %{generation: generation}, _} = capture, %Channel{} = channel)
       when generation != channel.route_generation do
    instance = channel.instance_id

    not match?(
      {:ok, _, %{instance_id: ^instance}, _},
      Selection.provider(capture, channel.provider_id)
    )
  end

  defp withdrawn?(_capture, _channel), do: false

  defp enter_degraded_mode(state, budget, reason \\ nil) do
    cancel_backfill_owner(state)
    ContinuityBudget.release_owner(state.continuity_budget)

    ClientSubscriptionRegistry.terminate(
      state.profile,
      state.chain_id,
      state.key,
      :continuity_exhausted,
      state.profile_admission
    )

    tried_providers =
      state.failover_history
      |> Enum.map(& &1.provider_id)
      |> Enum.uniq()

    last_error =
      case state.failover_history do
        [%{reason: reason} | _] -> reason
        _ -> nil
      end

    Logger.error("Entering degraded mode — dropping events until retry",
      chain_id: state.chain_id,
      profile: state.profile,
      key: inspect(state.key),
      attempts: length(state.failover_history),
      attempts_budget: budget.attempts,
      tried_providers: inspect(tried_providers),
      last_error: inspect(last_error),
      retry_delay_ms: @degraded_mode_retry_delay_ms
    )

    # Schedule retry after cooldown
    Process.send_after(self(), :retry_from_degraded, @degraded_mode_retry_delay_ms)

    telemetry_failover_degraded(state.chain_id, state.key, budget, reason)

    {:noreply,
     %{
       state
       | failover_status: :degraded,
         state: StreamState.clear(state.state),
         failover_context: nil,
         failover_history: [],
         recovery_deadline_us: nil,
         recovery_started_at_ms: nil,
         minimum_head: nil,
         recovery_attempts: 0
     }}
  end

  # A deadline, expired-repair or no-provider close with less time left than a request needs
  # ended at its deadline. One still waiting at a fixed boundary before replay sent anything had an HTTP
  # source that never reached the replacement's head.
  defp deadline_reason(%{recovery_deadline_us: deadline_us} = state)
       when is_integer(deadline_us) do
    cond do
      recovery_remaining_ms(deadline_us) >= ExecutionEnvelope.minimum_attempt_ms() -> nil
      waiting_at_fixed_boundary?(state) -> :boundary_unreached
      true -> :recovery_deadline
    end
  end

  defp deadline_reason(_state), do: nil

  defp waiting_at_fixed_boundary?(%{
         failover_status: :backfilling,
         failover_context: %{backfill_context: %{boundary: :fixed}, replay_buffer_count: 0}
       }),
       do: true

  defp waiting_at_fixed_boundary?(_state), do: false

  defp count_recent_failures(history, window_ms) do
    now = System.monotonic_time(:millisecond)
    cutoff = now - window_ms

    Enum.count(history, fn entry -> entry.failed_at > cutoff end)
  end

  # Providers in the order `HeadFeed.prefer_live/1` gives: live, then recently quiet, then any.
  defp pick_next_provider(state, excluded, opts \\ []) do
    {quiet, rejected} = doubtful_providers(state)

    [quiet ++ rejected, rejected, []]
    |> Enum.uniq()
    |> Enum.find_value({:error, :no_providers}, fn doubtful ->
      with {:error, _none} <- select_next_provider(state, doubtful ++ excluded, opts), do: nil
    end)
  end

  defp doubtful_providers(state) do
    with {:newHeads} <- subscription_key(state.key),
         {:ok, _snapshot, plan} <-
           Selection.capture(state.profile, state.chain_id, state.profile_admission) do
      rejected =
        for %{id: id, instance_id: instance_id} <- plan.providers,
            ChainIdentity.check(instance_id, :ws) != :ok,
            do: id

      quiet =
        for %{id: id, instance_id: instance_id} <- plan.providers,
            id not in rejected,
            HeadFeed.recently_quiet?(Catalog.ws_socket_id(instance_id)),
            do: id

      {quiet, rejected}
    else
      _logs_or_withdrawn -> {[], []}
    end
  end

  defp select_next_provider(state, excluded, opts) do
    include_half_open = Keyword.get(opts, :include_half_open, true)

    case Selection.select_provider(
           state.profile,
           state.chain_id,
           "eth_subscribe",
           profile_admission: state.profile_admission,
           strategy: :priority,
           protocol: :ws,
           include_half_open: include_half_open,
           exclude: excluded,
           requires_subscribe_new_heads: subscription_key(state.key) == {:newHeads}
         ) do
      {:ok, provider_id} -> {:ok, provider_id}
      _ -> {:error, :no_providers}
    end
  end

  defp subscription_key({:route, _route, key}), do: key
  defp subscription_key(key), do: key

  defp continuity_marker(state) do
    case subscription_key(state.key) do
      {:newHeads} -> StreamState.last_block_num(state.state)
      {:logs, _filter} -> StreamState.last_log_block(state.state)
    end
  end

  defp failover_budget(%{max_failover_attempts: override})
       when is_integer(override) and override > 0,
       do: %{attempts: override, provider_count: nil, source: :override}

  defp failover_budget(state) do
    provider_count = ws_provider_count(state.profile, state.chain_id, state.profile_admission)

    if provider_count > 0 do
      attempts = min(provider_count * 2 + 1, @max_dynamic_failover_attempts)
      %{attempts: attempts, provider_count: provider_count, source: :dynamic}
    else
      %{
        attempts: @default_max_failover_attempts,
        provider_count: provider_count,
        source: :default
      }
    end
  end

  defp ws_provider_count(profile, chain_id, admission) do
    profile
    |> Selection.capture(chain_id, admission)
    |> Selection.route("eth_subscribe")
    |> Selection.providers()
    |> Enum.count(&(:ws in &1.transports))
  end

  defp failed_providers(state, old_provider_id, new_provider_id) do
    [old_provider_id | Enum.map(state.failover_history, & &1.provider_id)]
    |> Enum.reject(&(&1 in [nil, new_provider_id]))
    |> Enum.uniq()
  end

  # A provider that failed a `newHeads` stream replays it only when no other can: one whose socket
  # dropped may still serve HTTP, and its blocks have to link by hash to the last one delivered.
  defp replay_source(state, failed, select) do
    with {:error, _reason} = none <- select.(failed) do
      if subscription_key(state.key) == {:newHeads}, do: select.([]), else: none
    end
  end

  defp select_failover_source(state, preferred, failed) do
    select_backfill_provider(
      state.backfill_provider_selector,
      state.profile,
      state.chain_id,
      preferred,
      failed ++ [preferred]
    )
  end

  defp select_backfill_provider(selector, profile, chain_id, preferred, excluded) do
    case :erlang.fun_info(selector, :arity) do
      {:arity, 4} ->
        selector.(profile, chain_id, preferred, Enum.reject(excluded, &(&1 == preferred)))

      {:arity, 3} ->
        selector.(profile, chain_id, excluded)
    end
  end

  defp select_backfill_retry(profile, chain_id, preferred, excluded, methods, admission),
    do:
      backfill_source(
        backfill_capture(profile, chain_id, methods, admission),
        preferred,
        excluded,
        excluded
      )

  defp pick_failover_http_provider(profile, chain_id, preferred, excluded, methods, admission),
    do:
      backfill_source(
        backfill_capture(profile, chain_id, methods, admission),
        preferred,
        excluded,
        Enum.uniq([preferred | excluded])
      )

  @doc false
  @spec pick_backfill_http_provider(String.t(), pos_integer(), String.t(), [String.t()], [
          String.t()
        ]) ::
          {:ok, Channel.t()} | {:error, :no_http_provider}
  def pick_backfill_http_provider(
        profile,
        chain_id,
        preferred,
        excluded,
        methods \\ ["eth_getBlockByNumber"]
      ),
      do:
        pick_backfill_http_provider(
          profile,
          chain_id,
          preferred,
          excluded,
          methods,
          ConfigStore.profile_admission(profile)
        )

  defp pick_backfill_http_provider(profile, chain_id, preferred, excluded, methods, admission),
    do:
      backfill_source(
        backfill_capture(profile, chain_id, methods, admission),
        preferred,
        excluded,
        nil
      )

  # A backfill sends every one of its methods over one channel: log streams also replay
  # eth_getLogs. A selection attempt takes one capture, narrowed to the providers each of
  # those methods' routes allows, for every choice it makes.
  defp backfill_capture(profile, chain_id, methods, admission),
    do: profile |> Selection.capture(chain_id, admission) |> Selection.route_all(methods)

  # The ranked choice, then the preferred provider. A nil ranking exclusion takes the
  # preferred provider alone.
  defp backfill_source(capture, preferred, excluded, ranked_exclusion) do
    excluded = current_exclusions(capture, excluded)
    ranked_exclusion = ranked_exclusion && current_exclusions(capture, ranked_exclusion)

    with :none <- ranked_backfill_source(capture, ranked_exclusion),
         false <- preferred in excluded,
         {:ok, %Channel{}} = selected <- Selection.channel(capture, preferred, :http) do
      selected
    else
      {:ok, %Channel{}} = selected -> selected
      _ -> {:error, :no_http_provider}
    end
  end

  # A provider ID stays excluded for the whole recovery. A failed source, kept as its provider
  # ID and instance, stays excluded only while the capture still resolves that provider to the
  # instance that failed, so a replacement under the same ID is selectable.
  defp current_exclusions(capture, excluded) do
    Enum.flat_map(excluded, fn
      {provider_id, instance} ->
        case Selection.provider(capture, provider_id) do
          {:ok, _, %{instance_id: ^instance}, _} -> [provider_id]
          _ -> []
        end

      provider_id ->
        [provider_id]
    end)
  end

  defp ranked_backfill_source({:ok, _snapshot, plan} = capture, excluded)
       when is_list(excluded) do
    case Selection.select_channels(plan.profile, plan.chain_id, "eth_getBlockByNumber",
           strategy: :fastest,
           transport: :http,
           exclude: excluded,
           include_half_open: false,
           request_origin: :system,
           limit: 1,
           captured_selection: capture
         ) do
      [channel | _] -> {:ok, channel}
      [] -> :none
    end
  end

  defp ranked_backfill_source(_capture, _excluded), do: :none

  defp backfill_methods(key) do
    case subscription_key(key) do
      {:logs, _filter} -> ["eth_getBlockByNumber", "eth_getLogs"]
      _new_heads -> ["eth_getBlockByNumber"]
    end
  end

  defp request_pool_replacement(profile, chain_id, key, provider_id, coordinator_pid, admission) do
    pool_ref = Lasso.Core.Streaming.UpstreamSubscriptionPool.via(profile, chain_id)
    GenServer.cast(pool_ref, {:resubscribe, key, provider_id, coordinator_pid, admission})
  end

  defp decode_hex(nil), do: 0
  defp decode_hex("0x" <> rest), do: String.to_integer(rest, 16)
  defp decode_hex(num) when is_integer(num), do: num
  defp decode_hex(_), do: 0

  defp recovery_remaining_ms(deadline_us) do
    max(div(deadline_us - System.monotonic_time(:microsecond) + 999, 1_000), 0)
  end

  defp cancel_backfill_owner(%{failover_context: context}) when is_map(context) do
    owner_ref = Map.get(context, :backfill_owner_ref)
    owner_pid = Map.get(context, :backfill_owner_pid)

    if is_reference(owner_ref), do: Process.demonitor(owner_ref, [:flush])
    if is_pid(owner_pid) and Process.alive?(owner_pid), do: Process.exit(owner_pid, :kill)
    :ok
  end

  defp cancel_backfill_owner(_state), do: :ok

  # Telemetry helpers

  defp broadcast_subscription_event(state, event) do
    topic = Lasso.Topics.subscription_event(state.profile, state.chain_id)
    Phoenix.PubSub.broadcast(Lasso.PubSub, topic, event)
  end

  defp telemetry_failover_initiated(chain_id, key, old_id, new_id, recent_failures, budget) do
    :telemetry.execute([:lasso, :subs, :failover, :initiated], %{count: 1}, %{
      chain_id: chain_id,
      key: inspect(key),
      old_provider: inspect(old_id),
      new_provider: inspect(new_id),
      recent_failures: recent_failures,
      failover_budget: budget.attempts,
      provider_count: budget.provider_count,
      budget_source: budget.source
    })
  end

  defp telemetry_resubscribe_initiated(chain_id, key, provider_id) do
    :telemetry.execute([:lasso, :subs, :failover, :resubscribe_initiated], %{count: 1}, %{
      chain_id: chain_id,
      key: inspect(key),
      provider_id: provider_id
    })
  end

  defp telemetry_failover_completed(chain_id, key, duration_ms) do
    :telemetry.execute([:lasso, :subs, :failover, :completed], %{duration_ms: duration_ms}, %{
      chain_id: chain_id,
      key: inspect(key)
    })
  end

  defp telemetry_recovery_completed(:live_reorg, profile, chain_id, key, duration_ms) do
    :telemetry.execute(
      [:lasso, :subs, :reorg_repair, :completed],
      %{duration_ms: duration_ms},
      %{profile: profile, chain_id: chain_id, key: inspect(key)}
    )
  end

  defp telemetry_recovery_completed(_kind, _profile, chain_id, key, duration_ms) do
    telemetry_failover_completed(chain_id, key, duration_ms)
  end

  defp telemetry_live_reorg_started(
         profile,
         chain_id,
         key,
         provider_id,
         http_provider,
         details
       ) do
    :telemetry.execute([:lasso, :subs, :reorg_repair, :started], %{count: 1}, %{
      profile: profile,
      chain_id: chain_id,
      key: inspect(key),
      provider_id: provider_id,
      http_provider_id: http_provider,
      latest_number: details.latest_number,
      observed_number: details.observed_number
    })
  end

  defp telemetry_failover_degraded(chain_id, key, budget, reason) do
    :telemetry.execute([:lasso, :subs, :failover, :degraded], %{count: 1}, %{
      chain_id: chain_id,
      key: inspect(key),
      reason: reason,
      failover_budget: budget.attempts,
      provider_count: budget.provider_count,
      budget_source: budget.source
    })
  end
end
