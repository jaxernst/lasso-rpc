defmodule Lasso.Core.Streaming.InstanceSubscriptionManager do
  @moduledoc """
  Per-instance manager for upstream WebSocket subscriptions.

  One manager per `instance_id`, living under InstanceSupervisor. Owns the upstream
  subscription lifecycle (eth_subscribe/eth_unsubscribe), connection tracking,
  staleness detection, and teardown grace period.

  Consumers (UpstreamSubscriptionPool, BlockSync.Worker) interact via the
  InstanceSubscriptionRegistry. Events are dispatched to all registered consumers.

  ## Message Flow

      WSConnection receives event
          │
          └─► PubSub broadcast to "ws:subs:instance:{instance_id}"
                  │
                  └─► InstanceSubscriptionManager
                          │
                          └─► InstanceSubscriptionRegistry.dispatch to consumers
  """

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.{InstanceEventBus, InstanceSubscriptionRegistry}
  alias Lasso.Events.Subscription
  alias Lasso.Observations.HeadObservation
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Response
  alias Lasso.RPC.Transport.WebSocket.Connection

  @cleanup_interval_ms 30_000
  @teardown_grace_period_ms 60_000
  @stale_connection_cleanup_ms 300_000
  @new_subscription_grace_ms 30_000
  @default_new_heads_staleness_threshold_ms 42_000

  @type sub_key :: {:newHeads} | {:logs, map()}

  defstruct [
    :instance_id,
    :chain_id,
    active_subscriptions: %{},
    retiring: %{},
    # The generation of a release distinguishes a withdrawn membership from a sub already idle at commit.
    members: %{},
    retirement_waiters: %{},
    upstream_index: %{},
    connection_state: nil,
    new_heads_staleness_threshold_ms: nil,
    orphan_event_count: 0
  ]

  # Client API

  @spec start_link({pos_integer(), String.t()} | {pos_integer(), String.t(), pos_integer()}) ::
          GenServer.on_start()
  def start_link({chain_id, instance_id})
      when is_integer(chain_id) and chain_id > 0 and is_binary(instance_id) do
    start_link({chain_id, instance_id, calculate_staleness_threshold(instance_id, chain_id)})
  end

  def start_link({chain_id, instance_id, timeout} = args)
      when is_integer(chain_id) and chain_id > 0 and is_binary(instance_id) and
             is_integer(timeout) and timeout > 0 do
    GenServer.start_link(__MODULE__, args, name: via(instance_id))
  end

  @spec via(String.t()) :: {:via, Registry, {atom(), tuple()}}
  def via(instance_id) when is_binary(instance_id) do
    {:via, Registry, {Lasso.Registry, {:instance_sub_manager, instance_id}}}
  end

  @doc """
  Ensure a subscription exists for this instance. Caller must separately
  register in InstanceSubscriptionRegistry.
  """
  @spec ensure_subscription(String.t(), sub_key()) ::
          {:ok, :new | :existing} | {:error, term()}
  def ensure_subscription(instance_id, sub_key) when is_binary(instance_id) do
    ensure_subscription(instance_id, sub_key, 15_000)
  end

  @spec ensure_subscription(String.t(), sub_key(), pos_integer()) ::
          {:ok, :new | :existing} | {:error, term()}
  def ensure_subscription(instance_id, sub_key, timeout_ms)
      when is_binary(instance_id) and is_integer(timeout_ms) and timeout_ms > 0 do
    GenServer.call(
      via(instance_id),
      {:ensure_subscription, sub_key, timeout_ms},
      timeout_ms + 100
    )
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @doc false
  @spec acquire(String.t(), sub_key(), tuple(), non_neg_integer(), pos_integer()) ::
          {:ok, :new | :existing} | {:error, term()}
  def acquire(instance, key, member, generation, timeout) do
    GenServer.call(via(instance), {:acquire, key, member, generation, timeout}, timeout + 100)
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @doc false
  @spec release(String.t(), term(), term(), non_neg_integer()) :: :ok
  def release(instance, slot, provider, generation) do
    GenServer.cast(via(instance), {:release, self(), slot, provider, generation})
  end

  @doc """
  Release a subscription. Subscription tears down after grace period if no consumers remain.
  """
  @spec release_subscription(String.t(), sub_key()) :: :ok
  def release_subscription(instance_id, sub_key) when is_binary(instance_id) do
    GenServer.cast(via(instance_id), {:check_teardown, sub_key})
  end

  @spec get_status(String.t()) :: map()
  def get_status(instance_id) when is_binary(instance_id) do
    GenServer.call(via(instance_id), :get_status)
  catch
    :exit, _ -> %{error: :not_running}
  end

  # GenServer Callbacks

  @impl true
  def init({chain_id, instance_id, new_heads_staleness_threshold_ms}) do
    InstanceEventBus.subscribe(Lasso.Topics.ws_subs_instance(instance_id))
    InstanceEventBus.subscribe(Lasso.Topics.ws_conn_instance(instance_id))
    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.instance_config_updated(instance_id))

    Process.send_after(self(), :cleanup_check, @cleanup_interval_ms)

    InstanceEventBus.broadcast(
      Lasso.Topics.instance_sub_manager_restarted(chain_id),
      {:instance_sub_manager_restarted, instance_id}
    )

    {:ok,
     %__MODULE__{
       instance_id: instance_id,
       chain_id: chain_id,
       new_heads_staleness_threshold_ms: new_heads_staleness_threshold_ms
     }}
  end

  @impl true
  def handle_call({:ensure_subscription, sub_key}, _from, state) do
    handle_subscription_call(state, sub_key, 15_000)
  end

  def handle_call({:ensure_subscription, sub_key, timeout_ms}, _from, state) do
    handle_subscription_call(state, sub_key, timeout_ms)
  end

  def handle_call({:acquire, key, {pool, _, _} = member, generation, timeout}, {caller, _}, state) do
    if Process.alive?(caller) and Process.alive?(pool) do
      case handle_subscription_call(state, key, timeout) do
        {:reply, {:ok, _} = result, state} ->
          identity = {key, state.active_subscriptions[key].upstream_id}
          members = Map.put(state.members, {member, identity, generation}, nil)
          {:reply, result, %{state | members: members}}

        reply ->
          reply
      end
    else
      {:reply, {:error, :owner_down}, state}
    end
  end

  def handle_call({:await_retirement, attachment, generation, detach?, deadline}, from, state) do
    waiter = {from, generation, detach?, deadline}

    {:noreply,
     advance_retirement(put_in(state.retirement_waiters[attachment], waiter), attachment)}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    status = %{
      instance_id: state.instance_id,
      chain_id: state.chain_id,
      connection_state: state.connection_state,
      active_subscriptions:
        Map.new(state.active_subscriptions, fn {sub_key, info} ->
          consumer_count =
            InstanceSubscriptionRegistry.count_consumers(state.instance_id, sub_key)

          {sub_key,
           %{
             upstream_id: info.upstream_id,
             connection_id: info.connection_id,
             created_at: info.created_at,
             marked_for_teardown: info.marked_for_teardown_at != nil,
             consumer_count: consumer_count
           }}
        end)
    }

    {:reply, status, state}
  end

  defp handle_subscription_call(state, sub_key, timeout_ms) do
    case state.connection_state do
      nil ->
        {:reply, {:error, :connection_unknown}, state}

      %{status: :disconnected} ->
        {:reply, {:error, :not_connected}, state}

      %{connection_id: current_conn_id} ->
        handle_subscription_request(state, sub_key, current_conn_id, timeout_ms)
    end
  end

  @impl true
  def handle_cast({:subscription_ingress_refused, generation, upstream_id}, state) do
    with sub_key when not is_nil(sub_key) <- Map.get(state.upstream_index, upstream_id),
         %{connection_id: ^generation} <- Map.get(state.active_subscriptions, sub_key) do
      {:noreply, shed_subscription(state, upstream_id)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:release, pool, slot, provider, generation}, state) do
    {members, released} =
      Enum.map_reduce(state.members, [], fn
        {{{^pool, ^slot, {_, _, id, _}}, {key, _}, _} = member, nil}, released
        when provider == :all or provider == id ->
          {{member, generation}, [key | released]}

        membership, released ->
          {membership, released}
      end)

    state = %{state | members: Map.new(members)}
    state = Enum.reduce(Enum.uniq(released), state, &mark_idle(&2, &1))
    {:noreply, advance_retirements(state)}
  end

  def handle_cast({:check_teardown, key}, state), do: {:noreply, mark_idle(state, key)}

  defp mark_idle(state, key) do
    case state.active_subscriptions[key] do
      %{upstream_id: id, marked_for_teardown_at: nil} ->
        if shared?(state, {key, id}),
          do: state,
          else: put_in(state.active_subscriptions[key].marked_for_teardown_at, now())

      _ ->
        state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def handle_info({:stream_ingress, token, message}, state) do
    Lasso.Core.Streaming.Ingress.consume(token, fn -> handle_info(message, state) end)
  end

  def handle_info({:subscription_event, instance_id, upstream_id, payload, received_at}, state)
      when instance_id == state.instance_id do
    case Map.get(state.upstream_index, upstream_id) do
      nil ->
        orphan_count = state.orphan_event_count + 1

        if orphan_count == 1 or rem(orphan_count, 100) == 0 do
          Logger.debug("Orphaned subscription events",
            instance_id: state.instance_id,
            count: orphan_count
          )
        end

        emit_telemetry(:orphaned_event, state, nil)
        {:noreply, %{state | orphan_event_count: orphan_count}}

      sub_key ->
        if semantically_live_event?(state, sub_key, payload) do
          case InstanceSubscriptionRegistry.dispatch(
                 state.instance_id,
                 sub_key,
                 {:instance_subscription_event, state.instance_id, sub_key, payload, received_at}
               ) do
            :ok ->
              {:noreply, update_subscription_liveness(state, sub_key, received_at)}

            {:error, refused} ->
              for {pid, meta} <- refused do
                send(
                  pid,
                  {:instance_subscription_invalidated, state.instance_id, sub_key,
                   :ingress_refused, meta.refusal_signal}
                )
              end

              GenServer.cast(self(), {:check_teardown, sub_key})
              {:noreply, update_subscription_liveness(state, sub_key, received_at)}
          end
        else
          emit_telemetry(:invalid_event, state, sub_key)
          {:noreply, state}
        end
    end
  end

  def handle_info(:instance_config_updated, state) do
    state =
      state
      |> Map.put(
        :new_heads_staleness_threshold_ms,
        calculate_staleness_threshold(state.instance_id, state.chain_id)
      )
      |> reschedule_new_heads_staleness()

    {:noreply, state}
  end

  def handle_info({:subscription_teardown, subscription, ref, result}, state) do
    case state.retiring[subscription] do
      ^ref ->
        {:noreply, state |> complete_teardown(subscription, result) |> advance_retirements()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:cleanup_check, state) do
    now = System.monotonic_time(:millisecond)

    state = Enum.reduce(Map.keys(state.active_subscriptions), state, &mark_idle(&2, &1))

    expired =
      for {key, info} <- state.active_subscriptions,
          info.marked_for_teardown_at != nil,
          now - info.marked_for_teardown_at >= @teardown_grace_period_ms,
          do: {key, info.upstream_id}

    state =
      Enum.reduce(
        expired ++ Map.keys(state.retiring),
        state,
        &start_teardown(&2, &1, now + 5_000)
      )

    connection =
      case state.connection_state do
        %{status: :disconnected, disconnected_at: at}
        when now - at >= @stale_connection_cleanup_ms ->
          nil

        other ->
          other
      end

    Process.send_after(self(), :cleanup_check, @cleanup_interval_ms)
    {:noreply, %{state | connection_state: connection}}
  end

  # Connection established - track state and invalidate stale subscriptions
  def handle_info({:ws_connected, instance_id, connection_id}, state)
      when instance_id == state.instance_id do
    stale_subs =
      Enum.filter(state.active_subscriptions, fn {_sub_key, info} ->
        info.connection_id != connection_id
      end)

    {new_subs, new_index} =
      if stale_subs == [] do
        {state.active_subscriptions, state.upstream_index}
      else
        Logger.debug("Invalidating stale subscriptions on new connection",
          instance_id: state.instance_id,
          new_connection_id: connection_id,
          stale_count: length(stale_subs)
        )

        Enum.each(stale_subs, fn {sub_key, info} ->
          if info.staleness_timer_ref, do: Process.cancel_timer(info.staleness_timer_ref)

          InstanceSubscriptionRegistry.dispatch(
            state.instance_id,
            sub_key,
            {:instance_subscription_invalidated, state.instance_id, sub_key, :connection_replaced}
          )
        end)

        subs =
          Enum.reduce(stale_subs, state.active_subscriptions, fn {key, _}, acc ->
            Map.delete(acc, key)
          end)

        index =
          Enum.reduce(stale_subs, state.upstream_index, fn {_key, info}, acc ->
            Map.delete(acc, info.upstream_id)
          end)

        {subs, index}
      end

    conn_state = %{
      connection_id: connection_id,
      status: :connected,
      connected_at: System.monotonic_time(:millisecond)
    }

    {:noreply,
     %{
       state
       | connection_state: conn_state,
         active_subscriptions: new_subs,
         upstream_index: new_index
     }}
  end

  def handle_info({:ws_disconnected, instance_id, _error}, state)
      when instance_id == state.instance_id do
    handle_disconnect(state)
  end

  def handle_info({:ws_closed, instance_id, _code, _error}, state)
      when instance_id == state.instance_id do
    handle_disconnect(state)
  end

  # Staleness timer - ignore for logs subscriptions
  def handle_info({:staleness_check, {:logs, _filter}, _timer_ref}, state) do
    {:noreply, state}
  end

  def handle_info({:staleness_check, sub_key, timer_ref}, state) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        {:noreply, state}

      %{staleness_timer_ref: current_ref} when current_ref != timer_ref ->
        {:noreply, state}

      %{marked_for_teardown_at: teardown_at} when not is_nil(teardown_at) ->
        {:noreply, state}

      sub_info ->
        handle_stale_subscription(state, sub_key, sub_info)
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Private helpers

  defp shed_subscription(state, upstream_id) do
    case Map.get(state.upstream_index, upstream_id) do
      nil ->
        state

      sub_key ->
        InstanceSubscriptionRegistry.dispatch(
          state.instance_id,
          sub_key,
          {:instance_subscription_invalidated, state.instance_id, sub_key, :ingress_refused}
        )

        start_teardown(state, {sub_key, upstream_id})
    end
  end

  defp handle_disconnect(state) do
    conn_state = %{
      connection_id: nil,
      status: :disconnected,
      disconnected_at: System.monotonic_time(:millisecond)
    }

    state =
      advance_retirements(%{state | connection_state: conn_state, retiring: %{}, members: %{}})

    affected = Map.to_list(state.active_subscriptions)

    if affected == [] do
      {:noreply, state}
    else
      Logger.info("Instance disconnected, invalidating subscriptions",
        instance_id: state.instance_id,
        affected_count: length(affected)
      )

      Enum.each(affected, fn {sub_key, info} ->
        if info.staleness_timer_ref, do: Process.cancel_timer(info.staleness_timer_ref)

        InstanceSubscriptionRegistry.dispatch(
          state.instance_id,
          sub_key,
          {:instance_subscription_invalidated, state.instance_id, sub_key, :provider_disconnected}
        )
      end)

      {:noreply, %{state | active_subscriptions: %{}, upstream_index: %{}}}
    end
  end

  defp handle_subscription_request(state, sub_key, current_conn_id, timeout_ms) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        create_new_subscription(state, sub_key, current_conn_id, timeout_ms)

      %{marked_for_teardown_at: nil, connection_id: ^current_conn_id} ->
        {:reply, {:ok, :existing}, state}

      %{marked_for_teardown_at: nil, connection_id: _stale_conn_id} = sub_info ->
        Logger.info("Detected stale subscription, recreating",
          instance_id: state.instance_id,
          sub_key: inspect(sub_key)
        )

        emit_telemetry(:stale_subscription_detected, state, sub_key)
        state = remove_subscription(state, sub_key, sub_info.upstream_id)
        create_new_subscription(state, sub_key, current_conn_id, timeout_ms)

      %{connection_id: ^current_conn_id} = sub_info ->
        Logger.debug("Cancelling teardown for subscription",
          instance_id: state.instance_id,
          sub_key: inspect(sub_key)
        )

        new_sub_info = %{sub_info | marked_for_teardown_at: nil}
        new_subs = Map.put(state.active_subscriptions, sub_key, new_sub_info)
        {:reply, {:ok, :existing}, %{state | active_subscriptions: new_subs}}

      %{upstream_id: upstream_id} ->
        state = remove_subscription(state, sub_key, upstream_id)
        create_new_subscription(state, sub_key, current_conn_id, timeout_ms)
    end
  end

  defp remove_subscription(state, sub_key, upstream_id) do
    case Map.get(state.active_subscriptions, sub_key) do
      %{staleness_timer_ref: ref} when not is_nil(ref) -> Process.cancel_timer(ref)
      _ -> :ok
    end

    new_subs = Map.delete(state.active_subscriptions, sub_key)
    new_index = Map.delete(state.upstream_index, upstream_id)
    %{state | active_subscriptions: new_subs, upstream_index: new_index}
  end

  defp create_new_subscription(state, sub_key, connection_id, timeout_ms) do
    case create_upstream_subscription(state.instance_id, sub_key, timeout_ms) do
      {:ok, upstream_id} ->
        now = System.monotonic_time(:millisecond)

        staleness_timer_ref =
          schedule_staleness_check(state, sub_key, first_event_threshold_ms(state))

        sub_info = %{
          upstream_id: upstream_id,
          connection_id: connection_id,
          created_at: now,
          marked_for_teardown_at: nil,
          last_event_at: now,
          event_received?: false,
          staleness_timer_ref: staleness_timer_ref
        }

        new_subs = Map.put(state.active_subscriptions, sub_key, sub_info)
        new_index = Map.put(state.upstream_index, upstream_id, sub_key)

        Logger.info("Created upstream subscription",
          instance_id: state.instance_id,
          sub_key: inspect(sub_key),
          upstream_id: upstream_id,
          connection_id: connection_id
        )

        emit_telemetry(:subscription_created, state, sub_key)

        {:reply, {:ok, :new},
         %{state | active_subscriptions: new_subs, upstream_index: new_index}}

      {:error, reason} ->
        Logger.debug("Failed to create upstream subscription",
          instance_id: state.instance_id,
          sub_key: inspect(sub_key),
          reason: inspect(reason)
        )

        {:reply, {:error, reason}, state}
    end
  end

  defp create_upstream_subscription(instance_id, sub_key, timeout_ms) do
    params = subscription_params(sub_key)

    case Connection.request(instance_id, "eth_subscribe", params, timeout_ms) do
      {:ok, %Response.Success{} = response} ->
        Response.Success.decode_result(response)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp subscription_params({:newHeads}), do: ["newHeads"]
  defp subscription_params({:logs, filter}), do: ["logs", filter]

  defp shared?(state, {key, _} = identity) do
    Enum.any?(state.members, fn
      {{{pool, _, _}, ^identity, _}, nil} -> Process.alive?(pool)
      _ -> false
    end) or InstanceSubscriptionRegistry.unmanaged_consumer?(state.instance_id, key)
  end

  defp retirement_members(state, attachment, generation, detach?) do
    for {{{pool, _, ^attachment}, identity, joined}, released} <- state.members,
        joined <= generation,
        is_nil(released) or released > generation,
        detach? or not is_nil(released) or Map.has_key?(state.retiring, identity),
        do: {identity, is_nil(released) and Process.alive?(pool) and detach?}
  end

  defp advance_retirements(state) do
    Enum.reduce(Map.keys(state.retirement_waiters), state, &advance_retirement(&2, &1))
  end

  defp advance_retirement(state, attachment) do
    {from, generation, detach?, deadline} = state.retirement_waiters[attachment]

    {state, pending?} =
      Enum.reduce(retirement_members(state, attachment, generation, detach?), {state, false}, fn
        {_identity, true}, {acc, _} ->
          {acc, true}

        {{key, id} = identity, false}, {acc, pending?} ->
          active = match?(%{upstream_id: ^id}, acc.active_subscriptions[key])

          if Map.has_key?(acc.retiring, identity) or (active and not shared?(acc, identity)),
            do: {start_teardown(acc, identity, deadline), true},
            else: {acc, pending?}
      end)

    cond do
      deadline <= now() ->
        update_in(state.retirement_waiters, &Map.delete(&1, attachment))

      pending? ->
        state

      true ->
        GenServer.reply(from, :ok)

        members =
          Map.reject(state.members, fn
            {{{pool, _, ^attachment}, _, joined}, released} ->
              joined <= generation and (not is_nil(released) or not Process.alive?(pool))

            _ ->
              false
          end)

        %{
          state
          | members: members,
            retirement_waiters: Map.delete(state.retirement_waiters, attachment)
        }
    end
  end

  defp start_teardown(
         state,
         {key, upstream_id} = subscription,
         deadline \\ System.monotonic_time(:millisecond) + 5_000
       ) do
    case Map.fetch(state.retiring, subscription) do
      {:ok, ref} when is_reference(ref) ->
        state

      pending ->
        ref = make_ref()
        manager = self()
        instance = state.instance_id

        Task.start(fn ->
          result =
            case deadline - System.monotonic_time(:millisecond) do
              remaining when remaining > 0 ->
                unsubscribe_upstream(instance, upstream_id, remaining)

              _ ->
                {:error, :timeout}
            end

          send(manager, {:subscription_teardown, subscription, ref, result})
        end)

        state =
          if pending == :error, do: remove_subscription(state, key, upstream_id), else: state

        put_in(state.retiring[subscription], ref)
    end
  end

  defp complete_teardown(state, {key, _} = subscription, :ok) do
    emit_telemetry(:subscription_destroyed, state, key)

    members = Map.reject(state.members, fn {{_, identity, _}, _} -> identity == subscription end)
    %{state | retiring: Map.delete(state.retiring, subscription), members: members}
  end

  defp complete_teardown(state, subscription, error) do
    waiters =
      Map.reject(state.retirement_waiters, fn {attachment, {from, generation, detach?, _}} ->
        if {subscription, false} in retirement_members(state, attachment, generation, detach?) do
          GenServer.reply(from, error)
          true
        else
          false
        end
      end)

    %{put_in(state.retiring[subscription], nil) | retirement_waiters: waiters}
  end

  defp unsubscribe_upstream(instance, upstream_id, timeout) do
    case Connection.request(instance, "eth_unsubscribe", [upstream_id], timeout) do
      {:ok, %Response.Success{} = success} ->
        case Response.Success.decode_result(success) do
          {:ok, true} -> :ok
          _ -> {:error, :invalid_unsubscribe_result}
        end

      {:error, _} = error ->
        error
    end
  end

  defp emit_telemetry(event, state, sub_key) do
    :telemetry.execute(
      [:lasso, :upstream_subscriptions, event],
      %{count: 1},
      %{instance_id: state.instance_id, chain_id: state.chain_id, sub_key: inspect(sub_key)}
    )
  end

  defp calculate_staleness_threshold(instance_id, chain_id) do
    case Catalog.get_instance_refs(instance_id) do
      [ref_profile | _] ->
        case ConfigStore.get_chain(ref_profile, chain_id) do
          {:ok, config} -> config.websocket.new_heads_timeout_ms
          _ -> @default_new_heads_staleness_threshold_ms
        end

      _ ->
        @default_new_heads_staleness_threshold_ms
    end
  end

  defp schedule_staleness_check(_state, {:logs, _filter}, _delay_ms), do: nil

  defp schedule_staleness_check(_state, sub_key, delay_ms) do
    timer_ref = make_ref()
    Process.send_after(self(), {:staleness_check, sub_key, timer_ref}, delay_ms)
    timer_ref
  end

  defp update_subscription_liveness(state, sub_key, received_at) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        state

      sub_info ->
        if sub_info.staleness_timer_ref do
          Process.cancel_timer(sub_info.staleness_timer_ref)
        end

        now = System.monotonic_time(:millisecond)
        last_event_at = min(now, max(sub_info.last_event_at, received_at))

        new_timer_ref =
          schedule_staleness_check(
            state,
            sub_key,
            max(0, state.new_heads_staleness_threshold_ms - (now - last_event_at))
          )

        updated_info = %{
          sub_info
          | last_event_at: last_event_at,
            event_received?: true,
            staleness_timer_ref: new_timer_ref
        }

        %{
          state
          | active_subscriptions: Map.put(state.active_subscriptions, sub_key, updated_info)
        }
    end
  end

  defp handle_stale_subscription(state, sub_key, sub_info) do
    now = System.monotonic_time(:millisecond)
    stale_duration_ms = now - sub_info.last_event_at
    threshold_ms = staleness_threshold_ms(state, sub_info)

    if stale_duration_ms < threshold_ms do
      timer_ref = schedule_staleness_check(state, sub_key, threshold_ms - stale_duration_ms)
      updated = %{sub_info | staleness_timer_ref: timer_ref}
      {:noreply, put_in(state.active_subscriptions[sub_key], updated)}
    else
      invalidate_stale_subscription(state, sub_key, sub_info, stale_duration_ms, threshold_ms)
    end
  end

  defp invalidate_stale_subscription(state, sub_key, sub_info, stale_duration_ms, threshold_ms) do
    Logger.warning("Subscription stale - no events received",
      instance_id: state.instance_id,
      sub_key: inspect(sub_key),
      stale_duration_ms: stale_duration_ms,
      threshold_ms: threshold_ms,
      upstream_id: sub_info.upstream_id
    )

    :telemetry.execute(
      [:lasso, :upstream_subscriptions, :staleness_detected],
      %{count: 1, stale_duration_ms: stale_duration_ms},
      %{instance_id: state.instance_id, chain_id: state.chain_id, sub_key: inspect(sub_key)}
    )

    # Fan out Subscription.Stale to all profiles referencing this instance
    broadcast_stale_to_profiles(state, sub_key, stale_duration_ms)

    InstanceSubscriptionRegistry.dispatch(
      state.instance_id,
      sub_key,
      {:instance_subscription_invalidated, state.instance_id, sub_key, :subscription_stale}
    )

    {:noreply, start_teardown(state, {sub_key, sub_info.upstream_id})}
  end

  defp semantically_live_event?(state, {:newHeads}, payload) when is_map(payload) do
    match?(
      {:ok, %HeadObservation{}},
      HeadObservation.new_head(
        state.chain_id,
        state.instance_id,
        payload,
        System.system_time(:millisecond)
      )
    )
  end

  defp semantically_live_event?(_state, {:newHeads}, _payload), do: false
  defp semantically_live_event?(_state, _sub_key, _payload), do: true

  defp reschedule_new_heads_staleness(state) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state.active_subscriptions, {:newHeads}) do
      nil ->
        state

      %{marked_for_teardown_at: teardown_at} when not is_nil(teardown_at) ->
        state

      sub_info ->
        if sub_info.staleness_timer_ref, do: Process.cancel_timer(sub_info.staleness_timer_ref)
        threshold_ms = staleness_threshold_ms(state, sub_info)
        elapsed_ms = max(0, now - sub_info.last_event_at)

        timer_ref =
          schedule_staleness_check(state, {:newHeads}, max(0, threshold_ms - elapsed_ms))

        put_in(state.active_subscriptions[{:newHeads}], %{
          sub_info
          | staleness_timer_ref: timer_ref
        })
    end
  end

  defp staleness_threshold_ms(state, sub_info) do
    if Map.get(sub_info, :event_received?, true),
      do: state.new_heads_staleness_threshold_ms,
      else: first_event_threshold_ms(state)
  end

  defp first_event_threshold_ms(state),
    do: max(@new_subscription_grace_ms, state.new_heads_staleness_threshold_ms)

  defp broadcast_stale_to_profiles(state, sub_key, stale_duration_ms) do
    profiles = Catalog.get_instance_refs(state.instance_id)

    for profile <- profiles do
      provider_id =
        Catalog.reverse_lookup_provider_id(profile, state.chain_id, state.instance_id) ||
          state.instance_id

      event = %Subscription.Stale{
        ts: System.system_time(:millisecond),
        chain_id: state.chain_id,
        provider_id: provider_id,
        subscription_type: Subscription.subscription_type(sub_key),
        stale_duration_ms: stale_duration_ms
      }

      topic = Lasso.Topics.subscription_event(profile, state.chain_id)
      Phoenix.PubSub.broadcast(Lasso.PubSub, topic, event)
    end
  end
end
