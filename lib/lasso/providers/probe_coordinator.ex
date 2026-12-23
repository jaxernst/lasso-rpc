defmodule Lasso.Providers.ProbeCoordinator do
  @moduledoc """
  Per-chain health probe coordinator. One GenServer per unique chain.

  Cycles through all unique provider instances for a chain, probing each via
  HTTP `eth_chainId`. Results are written directly to `:lasso_instance_state` ETS.

  ## Probe Cycle

  With a 200ms tick interval and N unique instances for a chain:
  - Each instance follows the shortest enabled chain-identity interval across references
  - An interval of zero skips periodic chain-identity probes
  - An instance no profile references, as while a profile is published or retired,
    is not probed
  - Exponential backoff per-instance on failure (2s base, 30s max, ±20% jitter)
  - Rate-limited providers back off to 30s
  - Auth-failed providers (401/402) back off to 120s
  - An instance has at most one probe in flight
  - An instance whose request timed out is probed on the next tick, beside the
    scheduled visit, in the order instances were marked due
  - After a successful due probe, the instance's next due probe waits its chain-identity
    interval, at least 2s and at most 60s; a scheduled probe or a failure starts no such wait
  - Two consecutive probe timeouts open the instance's HTTP circuit; probes never
    close a circuit or count toward its probation
  - An instance that timed out on a read another instance answered is probed with that read,
    replayed with its method's timeout, until the replay answers. That timeout and a replay's
    hold its HTTP circuit open, and only a replay's answer closes it
  - A probe refused locally before it is sent stays due

  ## ETS Write Partitioning

  Each ETS key is exclusively owned by one writer:

  - `{:health_probe, id}` — ProbeCoordinator (this module)
  - `{:health_block_sync, id}` — HttpStrategy (block sync polling)
  - `{:health_routing, id}` — Observability (real request outcomes)
  - `{:ws_status, id}` — WebSocket Connection
  - `{:rate_limit, id, transport}` — Observability + ProbeCoordinator (write-if-earlier)
  """

  use GenServer
  require Logger

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Discovery.ErrorClassifier
  alias Lasso.Providers.{Catalog, ChainIdentity, InstanceState, ObservationPolicy, RestartCounter}
  alias Lasso.RPC.Transport.HTTP.Client.Finch, as: BoundedHTTP

  @tick_interval_ms 200
  @default_timeout_ms 5_000
  @base_backoff_ms 2_000
  @max_backoff_ms 30_000
  @rate_limit_backoff_ms 30_000
  @auth_backoff_ms 120_000
  @jitter_percent 0.2
  @probe_timeouts_to_open 2
  @max_due_spacing_ms 60_000
  @read_hold_ms 60_000

  @type instance_state :: %{
          instance_id: String.t(),
          consecutive_failures: non_neg_integer(),
          last_probe_monotonic: integer() | nil,
          current_backoff_ms: non_neg_integer(),
          cached_interval_ms: non_neg_integer() | nil,
          cached_at: integer() | nil,
          probe_ref: reference() | nil,
          probe_timeouts: non_neg_integer(),
          due_sent_monotonic: integer() | nil,
          read: {String.t(), term(), pos_integer()} | nil
        }

  defstruct [
    :chain_id,
    :tick_ref,
    instances: %{},
    probe_order: [],
    probe_index: 0,
    due: [],
    last_reload_at: 0,
    subscribed_instances: [],
    restart_count_cleared: false
  ]

  @spec start_link(pos_integer()) :: GenServer.on_start()
  def start_link(chain_id) when is_integer(chain_id) and chain_id > 0 do
    GenServer.start_link(__MODULE__, chain_id, name: via_name(chain_id))
  end

  @doc """
  Tells the coordinator to reload its instance list from the catalog.
  """
  @spec reload_instances(pos_integer()) :: :ok
  def reload_instances(chain_id) when is_integer(chain_id) and chain_id > 0 do
    GenServer.cast(via_name(chain_id), :reload_instances)
  end

  @doc """
  Probes an instance on the coordinator's next tick, after a request to it timed out. The verdict
  comes from a probe with its own fixed budget rather than from what was left of one request's.
  It keeps to the scheduler's pacing: one probe of an instance at a time, one due probe per tick
  beside the scheduled one, and none within the failure backoff or a rate-limit cooldown. A due
  instance whose probe is in flight stays queued.
  """
  @spec probe_soon(pos_integer(), String.t() | nil) :: :ok
  def probe_soon(chain_id, instance_id),
    do: GenServer.cast(via_name(chain_id), {:probe_soon, instance_id})

  @doc """
  As `probe_soon/2`, without the spacing after a due probe's success. A far-ahead head asks
  again only until a verdict, so its probes need no spacing of their own.
  """
  @spec probe_identity_soon(pos_integer(), String.t()) :: :ok
  def probe_identity_soon(chain_id, instance_id),
    do: GenServer.cast(via_name(chain_id), {:probe_identity_soon, instance_id})

  @doc "As `probe_soon/2`, probing with `{method, params, timeout_ms}` until it answers."
  def probe_read(chain_id, instance_id, read),
    do: GenServer.cast(via_name(chain_id), {:probe_read, instance_id, read})

  @impl true
  def init(chain_id) do
    state = %__MODULE__{chain_id: chain_id, last_reload_at: System.monotonic_time(:millisecond)}
    {:ok, state, {:continue, :deferred_start}}
  end

  @impl true
  def handle_continue(:deferred_start, state) do
    backoff = RestartCounter.backoff_for(RestartCounter.bump({:probe_coord, state.chain_id}))
    Process.send_after(self(), :load_instances, backoff)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:reload_instances, state) do
    {:noreply, do_reload_instances(state)}
  end

  # Due instances wait in arrival order, so a provider that keeps timing out cannot keep another
  # one's probe waiting.
  def handle_cast({:probe_soon, instance_id}, state) do
    due = if instance_id in state.due, do: state.due, else: state.due ++ [instance_id]
    {:noreply, %{state | due: due}}
  end

  def handle_cast({:probe_read, instance_id, read}, state) do
    set = fn
      %{probe_ref: nil} = inst ->
        %{inst | read: inst.read || read, probe_timeouts: max(inst.probe_timeouts, 1)}

      inst ->
        inst
    end

    instances = Map.replace_lazy(state.instances, instance_id, set)
    handle_cast({:probe_soon, instance_id}, %{state | instances: instances})
  end

  def handle_cast({:probe_identity_soon, instance_id}, state) do
    instances = Map.replace_lazy(state.instances, instance_id, &%{&1 | due_sent_monotonic: nil})
    handle_cast({:probe_soon, instance_id}, %{state | instances: instances})
  end

  @impl true
  def handle_info(:instance_config_updated, state) do
    {:noreply, %{state | last_reload_at: System.monotonic_time(:millisecond)}}
  end

  @impl true
  def handle_info(:load_instances, state) do
    state = do_reload_instances(state)
    tick_ref = schedule_tick()
    {:noreply, %{state | tick_ref: tick_ref}}
  end

  @impl true
  def handle_info(:tick, state) do
    state = do_tick(state)
    tick_ref = schedule_tick()
    {:noreply, %{state | tick_ref: tick_ref}}
  end

  @impl true
  def handle_info({ref, {instance_id, result}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    handle_probe_result(instance_id, result, state)
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    instances =
      Map.new(state.instances, fn
        {id, %{probe_ref: ^ref} = inst} -> {id, %{inst | probe_ref: nil, due_sent_monotonic: nil}}
        entry -> entry
      end)

    {:noreply, %{state | instances: instances}}
  end

  defp handle_probe_result(instance_id, result, state) do
    case Map.get(state.instances, instance_id) do
      nil ->
        {:noreply, state}

      inst ->
        updated =
          case result do
            :refused ->
              inst

            :success ->
              %{inst | consecutive_failures: 0, current_backoff_ms: 0}

            {:rate_limited, _status} ->
              %{inst | current_backoff_ms: max(inst.current_backoff_ms, @rate_limit_backoff_ms)}

            {:auth_failed, _status} ->
              %{inst | current_backoff_ms: @auth_backoff_ms}

            {:failure, _reason} when inst.read != nil ->
              inst

            {:failure, _reason} ->
              new_failures = inst.consecutive_failures + 1
              backoff = compute_backoff(new_failures)
              %{inst | consecutive_failures: new_failures, current_backoff_ms: backoff}
          end

        updated = %{
          updated
          | probe_ref: nil,
            probe_timeouts: probe_timeouts(inst, result),
            due_sent_monotonic: due_wait_from(inst, result),
            read: if(timeout?(result) or result == :refused, do: inst.read)
        }

        # The breaker's own state, not the routing view: a restarted breaker reads as half-open
        # to routing while it stays open with its recovery deadline. A replayed read's timeouts
        # renew the hold instead, so nothing but its answer ends it.
        breaker = {instance_id, :http}
        open? = match?({:ok, %{state: :open}}, Snapshot.lookup(breaker))
        streak? = updated.probe_timeouts >= @probe_timeouts_to_open and timeout?(result)
        if inst.read && result == :success && open?, do: CircuitBreaker.close(breaker)

        if streak? and (inst.read || not open?),
          do: CircuitBreaker.open(breaker, inst.read && @read_hold_ms)

        state =
          state
          |> Map.put(:instances, Map.put(state.instances, instance_id, updated))
          |> requeue_refused(instance_id, result)
          |> Map.update!(
            :due,
            &if(updated.read, do: List.delete(&1, instance_id) ++ [instance_id], else: &1)
          )
          |> maybe_clear_restart_count(result)

        {:noreply, state}
    end
  end

  # A request timeout never counts against a circuit and asks for a probe instead, because a
  # probe's budget is the same for every profile sharing the route. The probe-timeout streak
  # opens a circuit that is not already open, so it takes a hung provider out of a half-open
  # route but leaves an open circuit's recovery deadline in place. Any other outcome shows the
  # upstream answered and ends the streak; a local refusal sent nothing and leaves it.
  defp probe_timeouts(inst, :refused), do: inst.probe_timeouts

  defp probe_timeouts(inst, result),
    do: if(timeout?(result), do: inst.probe_timeouts + 1, else: 0)

  # Only a due probe's success starts the due wait. A due send stamps both times alike, and any
  # later send moves the last probe time past the stamp.
  defp due_wait_from(%{due_sent_monotonic: sent, last_probe_monotonic: sent}, :success), do: sent
  defp due_wait_from(_inst, _result), do: nil

  defp timeout?({:failure, %Finch.TransportError{reason: :timeout}}), do: true
  defp timeout?(_result), do: false

  # A local refusal sent nothing, so the instance stays owed its probe at the queue's front.
  defp requeue_refused(state, instance_id, :refused),
    do: %{state | due: [instance_id | List.delete(state.due, instance_id)]}

  defp requeue_refused(state, _instance_id, _result), do: state

  # First successful probe after a (re)start clears the restart
  # counter. A coordinator that crashes before any provider responds
  # keeps its count (genuine flap signal).
  defp maybe_clear_restart_count(%{restart_count_cleared: true} = state, _result), do: state

  defp maybe_clear_restart_count(state, :success) do
    RestartCounter.clear({:probe_coord, state.chain_id})
    %{state | restart_count_cleared: true}
  end

  defp maybe_clear_restart_count(state, _result), do: state

  defp do_reload_instances(state) do
    instance_ids = Catalog.list_instances_for_chain(state.chain_id)
    now = System.monotonic_time(:millisecond)

    new_instances =
      Map.new(instance_ids, fn id ->
        existing = Map.get(state.instances, id)

        inst_state =
          existing ||
            %{
              instance_id: id,
              consecutive_failures: 0,
              last_probe_monotonic: nil,
              current_backoff_ms: 0,
              cached_interval_ms: nil,
              cached_at: nil,
              probe_ref: nil,
              probe_timeouts: 0,
              due_sent_monotonic: nil,
              read: nil
            }

        {id, inst_state}
      end)

    state = manage_instance_subscriptions(state, instance_ids)

    %{
      state
      | instances: new_instances,
        probe_order: instance_ids,
        probe_index: 0,
        last_reload_at: now
    }
  end

  defp manage_instance_subscriptions(state, new_instance_ids) do
    old_subscribed = state.subscribed_instances
    added = new_instance_ids -- old_subscribed
    removed = old_subscribed -- new_instance_ids

    for id <- added do
      Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.instance_config_updated(id))
    end

    for id <- removed do
      Phoenix.PubSub.unsubscribe(Lasso.PubSub, Lasso.Topics.instance_config_updated(id))
    end

    %{state | subscribed_instances: new_instance_ids}
  end

  # A due probe never takes the scheduled visit's place, so a provider whose reads keep timing out
  # cannot hold back the chain's other probes.
  defp do_tick(state), do: state |> due_tick() |> scheduled_tick()

  # The oldest eligible instance is probed; the others keep their place until they are eligible.
  # An instance no profile references leaves the queue.
  defp due_tick(state) do
    now = System.monotonic_time(:millisecond)
    due = Enum.filter(state.due, &(Map.has_key?(state.instances, &1) and referenced?(&1, state)))

    case Enum.find(due, &due?(state, Map.fetch!(state.instances, &1), now)) do
      nil ->
        %{state | due: due}

      instance_id ->
        state = %{state | due: List.delete(due, instance_id)}
        inst = %{Map.fetch!(state.instances, instance_id) | due_sent_monotonic: now}
        probe_instance(state, instance_id, inst, now)
    end
  end

  defp due?(_state, %{probe_ref: ref}, _now) when is_reference(ref), do: false

  # Requests to an upstream that answers probes but times out on reads would otherwise keep
  # sending a due probe every few seconds. Only a due probe's success starts the wait, so the
  # first timeout after a scheduled success is probed at once, and the cap keeps a hang that
  # starts after a due success from waiting out a long identity interval.
  defp due?(state, inst, now) do
    due_spacing_ms =
      min(effective_probe_interval_ms(state, inst.instance_id) || 0, @max_due_spacing_ms)

    not InstanceState.read_rate_limit(inst.instance_id, :http).rate_limited and
      elapsed?(inst.last_probe_monotonic, max(@base_backoff_ms, inst.current_backoff_ms), now) and
      elapsed?(inst.due_sent_monotonic, due_spacing_ms, now)
  end

  defp elapsed?(nil, _spacing_ms, _now), do: true
  defp elapsed?(sent_at, spacing_ms, now), do: now - sent_at >= spacing_ms

  defp scheduled_tick(state) do
    case state.probe_order do
      [] ->
        state

      order ->
        index = rem(state.probe_index, length(order))
        instance_id = Enum.at(order, index)
        now = System.monotonic_time(:millisecond)

        inst = Map.get(state.instances, instance_id)

        {probe?, effective_ms} = should_probe?(inst, now, state)

        state =
          cond do
            probe? ->
              probe_instance(state, instance_id, inst, now)

            not is_nil(effective_ms) and not is_nil(inst) and
                (is_nil(inst.cached_interval_ms) or
                   is_nil(inst.cached_at) or
                   inst.cached_at < state.last_reload_at) ->
              updated_inst = %{inst | cached_interval_ms: effective_ms, cached_at: now}
              %{state | instances: Map.put(state.instances, instance_id, updated_inst)}

            true ->
              state
          end

        %{state | probe_index: index + 1}
    end
  end

  defp should_probe?(nil, _now, _state), do: {false, nil}
  defp should_probe?(%{probe_ref: ref}, _now, _state) when is_reference(ref), do: {false, nil}

  # A cached interval can outlive the references it was computed from.
  defp should_probe?(inst, now, state) do
    effective = effective_probe_interval_ms(state, inst.instance_id)

    case {recheck_interval(effective, inst.instance_id), inst.last_probe_monotonic} do
      {nil, _last} ->
        {false, nil}

      {0, _last} ->
        {false, 0}

      {interval, last} ->
        {elapsed?(last, max(inst.current_backoff_ms, interval), now) and
           referenced?(inst.instance_id, state), effective}
    end
  end

  # A rejected identity is rechecked even with periodic probes off, so a refusal can end.
  defp recheck_interval(interval, instance_id) do
    recheck_ms = Application.get_env(:lasso, :identity_recheck_ms, 300_000)
    rejected? = ChainIdentity.check(instance_id, :http) != :ok
    if rejected? and interval not in 1..recheck_ms//1, do: recheck_ms, else: interval
  end

  defp referenced?(instance_id, state),
    do: ObservationPolicy.references(instance_id, state.chain_id) != []

  defp effective_probe_interval_ms(state, instance_id) do
    inst = Map.get(state.instances, instance_id)

    cached_valid =
      not is_nil(inst) and
        not is_nil(inst.cached_interval_ms) and
        not is_nil(inst.cached_at) and
        inst.cached_at >= state.last_reload_at

    if cached_valid do
      inst.cached_interval_ms
    else
      compute_interval(state, instance_id)
    end
  end

  defp compute_interval(state, instance_id) do
    policies = ObservationPolicy.references(instance_id, state.chain_id) |> Enum.map(&elem(&1, 2))

    case policies do
      [] -> nil
      _ -> ObservationPolicy.coalesce(policies, false).chain_identity_interval_ms
    end
  end

  defp probe_instance(state, instance_id, inst, now) do
    chain_id = state.chain_id
    snapshot = Catalog.snapshot()

    case snapshot && Catalog.get_instance(snapshot, instance_id) do
      {:ok, %{mock?: true}} ->
        state

      {:ok, %{url: url} = instance} when is_binary(url) ->
        headers = Map.get(instance, :headers, [{"content-type", "application/json"}])

        observation = ChainIdentity.capture(instance_id, snapshot)

        task =
          Task.Supervisor.async_nolink(Lasso.TaskSupervisor, fn ->
            do_http_probe(instance_id, url, chain_id, headers, observation, inst.read)
          end)

        mark_probe_attempt(state, instance_id, %{inst | probe_ref: task.ref}, now)

      _ ->
        state
    end
  end

  defp mark_probe_attempt(state, instance_id, inst, now) do
    effective_ms = effective_probe_interval_ms(state, instance_id)

    updated_inst = %{
      inst
      | last_probe_monotonic: now,
        cached_interval_ms: effective_ms,
        cached_at: now
    }

    %{state | instances: Map.put(state.instances, instance_id, updated_inst)}
  end

  defp do_http_probe(instance_id, url, chain_id, headers, observation, read) do
    {method, params, timeout_ms} = read || {"eth_chainId", [], @default_timeout_ms}
    body = Jason.encode!(%{"jsonrpc" => "2.0", "method" => method, "params" => params, "id" => 1})

    request = Finch.build(:post, url, headers, body)

    result =
      run_probe_request(fn ->
        BoundedHTTP.bounded_request(
          request,
          [
            receive_timeout: timeout_ms,
            upstream_instance_id: instance_id,
            request_budget:
              case Catalog.get_instance(instance_id) do
                {:ok, config} -> Map.get(config, :request_budget_handle)
                _ -> nil
              end
          ],
          &if(read,
            do: {instance_id, read_result(&1)},
            else: handle_probe_response_with_cooldown(&1, instance_id, chain_id, observation)
          )
        )
      end)

    # Only the response handler returns a tagged result; any error before it is a local refusal
    # that sent nothing, and an exit is a probe that may have reached the upstream.
    case result do
      {^instance_id, _probed} -> result
      {:error, {:request_exit, _} = reason} -> {instance_id, {:failure, reason}}
      {:error, _refused} -> {instance_id, :refused}
    end
  end

  defp read_result({:ok, %{status: status}}) when status in 200..299, do: :success
  defp read_result(response), do: {:failure, elem(response, 1)}

  defp handle_probe_response_with_cooldown(response, instance_id, chain_id, observation) do
    result = handle_http_probe_response(response, instance_id, chain_id, observation)

    case {result, response} do
      {{^instance_id, {:rate_limited, _}}, {:ok, payload}} ->
        InstanceState.record_rate_limit(instance_id, :http, probe_cooldown_ms(payload))

      _ ->
        :ok
    end

    result
  end

  # The upstream's own retry hint bounds the cooldown; without one it matches a client 429's.
  defp probe_cooldown_ms(payload) do
    case ErrorClassifier.parse_retry_after(Map.get(payload, :headers), Map.get(payload, :body)) do
      retry_after when is_integer(retry_after) and retry_after > 0 ->
        min(retry_after, 2_147_483_647)

      _none ->
        @rate_limit_backoff_ms
    end
  end

  defp handle_http_probe_response(response, instance_id, chain_id, observation) do
    case response do
      {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
        case classify_response_body(resp_body, chain_id) do
          :ok ->
            ChainIdentity.record(observation, :verified)
            write_probe_success(instance_id)
            {instance_id, :success}

          {:rate_limited, reason} ->
            write_probe_success(instance_id)
            {instance_id, {:rate_limited, reason}}

          {:identity_error, reason} ->
            ChainIdentity.record(observation, :rejected)
            write_probe_failure(instance_id, {:json_rpc_error, reason})
            {instance_id, {:failure, {:json_rpc_error, reason}}}

          {:error, reason} ->
            write_probe_failure(instance_id, {:json_rpc_error, reason})
            {instance_id, {:failure, {:json_rpc_error, reason}}}
        end

      {:ok, %{status: status}} when status in [401, 402] ->
        write_probe_auth_failure(instance_id, status)
        {instance_id, {:auth_failed, status}}

      {:ok, %{status: status}} when status in [403, 429] ->
        write_probe_success(instance_id)
        {instance_id, {:rate_limited, status}}

      {:ok, %{status: status, body: resp_body}} when status in 500..599 ->
        if rate_limit_in_body?(resp_body) do
          write_probe_success(instance_id)
          {instance_id, {:rate_limited, status}}
        else
          write_probe_failure(instance_id, {:http_status, status})
          {instance_id, {:failure, {:http_status, status}}}
        end

      {:ok, %{status: status}} ->
        write_probe_failure(instance_id, {:http_status, status})
        {instance_id, {:failure, {:http_status, status}}}

      {:error, reason} ->
        write_probe_failure(instance_id, reason)
        {instance_id, {:failure, reason}}
    end
  end

  @doc false
  @spec run_probe_request((-> term())) :: term()
  def run_probe_request(request_fun) when is_function(request_fun, 0) do
    request_fun.()
  catch
    :exit, reason -> {:error, {:request_exit, reason}}
  end

  @rate_limit_codes [-32_005, -32_007, -32_029]

  defp classify_response_body(body, chain_id) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => code, "message" => msg}}} when code in @rate_limit_codes ->
        {:rate_limited, "#{code}: #{msg}"}

      {:ok, %{"error" => %{"code" => code, "message" => msg}}} ->
        {:error, "#{code}: #{msg}"}

      {:ok, %{"error" => %{"message" => msg}}} ->
        {:error, msg}

      # Only a readable chain ID can prove the wrong chain; a malformed answer is an ordinary
      # failure, which leaves admission unchanged.
      {:ok, %{"result" => result}} ->
        case ChainIdentity.validate(result, chain_id) do
          :ok -> :ok
          {:wrong_chain, reason} -> {:identity_error, reason}
          {:error, reason} -> {:error, reason}
        end

      {:ok, _} ->
        {:error, "unexpected JSON-RPC response shape"}

      {:error, _} ->
        {:error, "invalid JSON response"}
    end
  end

  defp classify_response_body(_, _chain_id), do: {:error, "empty response body"}

  defp rate_limit_in_body?(body) when is_binary(body) do
    lower = String.downcase(body)
    String.contains?(lower, "rate limit") or String.contains?(lower, "too many requests")
  end

  defp rate_limit_in_body?(_), do: false

  defp write_probe_success(instance_id) do
    existing = read_existing_probe(instance_id)

    :ets.insert(
      :lasso_instance_state,
      {{:health_probe, instance_id},
       Map.merge(existing, %{
         status: :healthy,
         http_status: :healthy,
         last_health_check: System.system_time(:millisecond),
         consecutive_failures: 0,
         last_error: nil
       })}
    )
  end

  defp write_probe_failure(instance_id, reason) do
    existing = read_existing_probe(instance_id)
    probe_failures = Map.get(existing, :consecutive_failures, 0) + 1

    :ets.insert(
      :lasso_instance_state,
      {{:health_probe, instance_id},
       Map.merge(existing, %{
         status: if(probe_failures >= 3, do: :unhealthy, else: :degraded),
         http_status: if(probe_failures >= 3, do: :unhealthy, else: :degraded),
         last_health_check: System.system_time(:millisecond),
         consecutive_failures: probe_failures,
         last_error: reason
       })}
    )
  end

  defp write_probe_auth_failure(instance_id, status) do
    existing = read_existing_probe(instance_id)
    probe_failures = Map.get(existing, :consecutive_failures, 0) + 1

    :ets.insert(
      :lasso_instance_state,
      {{:health_probe, instance_id},
       Map.merge(existing, %{
         status: :misconfigured,
         http_status: :misconfigured,
         last_health_check: System.system_time(:millisecond),
         consecutive_failures: probe_failures,
         last_error: {:auth_failed, status}
       })}
    )

    Logger.warning("Provider auth failure",
      instance_id: instance_id,
      http_status: status
    )
  end

  defp read_existing_probe(instance_id) do
    case :ets.lookup(:lasso_instance_state, {:health_probe, instance_id}) do
      [{_, data}] -> data
      [] -> %{}
    end
  end

  defp compute_backoff(failure_count) do
    base = @base_backoff_ms * trunc(:math.pow(2, min(failure_count - 1, 4)))
    capped = min(base, @max_backoff_ms)
    jitter = trunc(capped * @jitter_percent * (:rand.uniform() * 2 - 1))
    max(0, capped + jitter)
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, @tick_interval_ms)
  end

  @spec via_name(pos_integer()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(chain_id) when is_integer(chain_id) and chain_id > 0 do
    {:via, Registry, {Lasso.Registry, {:probe_coordinator, chain_id}}}
  end
end
