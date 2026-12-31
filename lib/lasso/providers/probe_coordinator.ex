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
  - Auth-failed providers (401) back off to 120s
  - An instance has at most one probe in flight
  - An instance whose request timed out is probed on the next tick, beside the
    scheduled visit, in the order instances were marked due
  - After a successful due probe, the instance's next due probe waits its chain-identity
    interval, at least 2s and at most 60s; a scheduled probe or a failure starts no such wait
  - Two consecutive timeouts open the instance's HTTP circuit: two probes, or an HTTP request
    and a probe that ends after it. HTTP probes never close a circuit or count toward its
    probation
  - A probe refused locally before it is sent stays due
  - A request that timed out over a WebSocket is probed at once over that socket instead (see
    `probe_ws_soon/2`), and the HTTP route is left to its own probes
  - `Lasso.Providers.ProbeTelemetry` reports each probe that was sent over HTTP

  ## ETS Write Partitioning

  Each ETS key is exclusively owned by one writer:

  - `{:health_probe, id}` — ProbeCoordinator (this module)
  - `{:health_block_sync, id}` — HttpStrategy (block sync polling)
  - `{:health_routing, id}` — Observability (real request outcomes)
  - `{:ws_status, id}` — WebSocket Connection
  - `{:rest, id, transport}` — `InstanceState.rest/4`, for every source of a refusal or answer
  """

  use GenServer
  require Logger

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Core.Support.ErrorClassifier, as: ClientErrorClassifier
  alias Lasso.Discovery.ErrorClassifier
  alias Lasso.Providers.{Catalog, ChainIdentity, InstanceState, ObservationPolicy}
  alias Lasso.Providers.{ProbeTelemetry, RestartCounter, SocketSupervisor}
  alias Lasso.RPC.Transport.HTTP.Client.Finch, as: BoundedHTTP
  alias Lasso.RPC.Transport.WebSocket.Connection
  alias LassoCore.Classify
  alias LassoCore.Classify.RetryAfter

  @tick_interval_ms 200
  @default_timeout_ms 5_000
  @base_backoff_ms 2_000
  @max_backoff_ms 30_000
  @rate_limit_backoff_ms 30_000
  @auth_backoff_ms 120_000
  @jitter_percent 0.2
  @timeouts_to_open 2
  @max_due_spacing_ms 60_000

  @type instance_state :: %{
          instance_id: String.t(),
          consecutive_failures: non_neg_integer(),
          last_probe_monotonic: integer() | nil,
          current_backoff_ms: non_neg_integer(),
          cached_interval_ms: non_neg_integer() | nil,
          cached_at: integer() | nil,
          probe_ref: reference() | nil,
          timeouts: non_neg_integer(),
          due_sent_monotonic: integer() | nil
        }

  defstruct [
    :chain_id,
    :tick_ref,
    instances: %{},
    probe_order: [],
    probe_index: 0,
    due: [],
    ws_probes: %{},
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
  Probes an instance on the coordinator's next tick, after an HTTP request to it timed out. The verdict
  comes from a probe with its own fixed budget rather than from what was left of one request's.
  It keeps to the scheduler's pacing: one probe of an instance at a time, one due probe per tick
  beside the scheduled one, and none within the failure backoff or a rate-limit cooldown. A due
  instance whose probe is in flight stays queued.
  """
  @spec probe_soon(pos_integer(), String.t() | nil) :: :ok
  def probe_soon(chain_id, instance_id),
    do: GenServer.cast(via_name(chain_id), {:probe_soon, instance_id})

  @doc """
  Probes an instance over its WebSocket after a request to it timed out there: `eth_chainId` on
  the same connection. If the provider replies to nothing on that socket for the probe's five
  seconds, the socket's circuit opens. One probe of a socket at a time, none within 2s of the
  last one's end or while the route rests, and none for 60s after an answer, so a socket that
  answers probes while its reads time out is not probed every few seconds. A timeout inside
  those waits is dropped, and the next one asks again.

  Head checks bring back an HTTP route, but none runs over a WebSocket, and a half-open route
  ranks behind every closed one, so no read may ever reach it. After a silent probe the probes
  therefore go on until one is answered, and that one closes the circuit, or until a read has
  closed it. An answer to a probe sent before the circuit's last change closes nothing.
  """
  @spec probe_ws_soon(pos_integer(), String.t()) :: :ok
  def probe_ws_soon(chain_id, instance_id),
    do: GenServer.cast(via_name(chain_id), {:probe_ws_soon, instance_id})

  @doc """
  As `probe_soon/2`, without the spacing after a due probe's success. A far-ahead head asks
  again only until a verdict, so its probes need no spacing of their own.
  """
  @spec probe_identity_soon(pos_integer(), String.t()) :: :ok
  def probe_identity_soon(chain_id, instance_id),
    do: GenServer.cast(via_name(chain_id), {:probe_identity_soon, instance_id})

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

  # The request's timeout is the first in a row, however many requests time out, so the circuit
  # opens if the next probe to end, which may already be waiting, times out too. A far-ahead head
  # is no timeout.
  def handle_cast({:probe_soon, instance_id}, state),
    do: {:noreply, mark_due(state, instance_id, &%{&1 | timeouts: max(&1.timeouts, 1)})}

  def handle_cast({:probe_identity_soon, instance_id}, state),
    do: {:noreply, mark_due(state, instance_id, &%{&1 | due_sent_monotonic: nil})}

  def handle_cast({:probe_ws_soon, instance_id}, state),
    do: {:noreply, probe_ws(state, Catalog.ws_socket_id(instance_id), [instance_id])}

  # Due instances wait in arrival order, so a provider that keeps timing out cannot keep another
  # one's probe waiting.
  defp mark_due(state, instance_id, update) do
    due = if instance_id in state.due, do: state.due, else: state.due ++ [instance_id]
    %{state | due: due, instances: Map.replace_lazy(state.instances, instance_id, update)}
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
  def handle_info({:probe_ws, socket_id}, state) do
    case {Snapshot.lookup({socket_id, :ws}), state.ws_probes} do
      {{:ok, %{state: :closed}}, %{^socket_id => probe}} ->
        {:noreply, put_in(state.ws_probes[socket_id], %{probe | recovering?: false})}

      _still_recovering ->
        {:noreply, probe_ws(state, socket_id, SocketSupervisor.attached(socket_id, []))}
    end
  end

  @impl true
  def handle_info({ref, {:ws_probe, socket_id, result}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case state.ws_probes do
      %{^socket_id => %{ref: ^ref} = probe} ->
        {:noreply, handle_ws_probe_result(state, socket_id, probe, result)}

      _removed_since ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:probe_result, instance_id, result}, state),
    do: handle_probe_result(instance_id, result, state)

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    instances =
      Map.new(state.instances, fn
        {id, %{probe_ref: ^ref} = inst} -> {id, %{inst | probe_ref: nil, due_sent_monotonic: nil}}
        entry -> entry
      end)

    ws_probes = Map.reject(state.ws_probes, fn {_id, probe} -> probe.ref == ref end)
    {:noreply, %{state | instances: instances, ws_probes: ws_probes}}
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

            {:failure, _reason} ->
              new_failures = inst.consecutive_failures + 1
              backoff = compute_backoff(new_failures)
              %{inst | consecutive_failures: new_failures, current_backoff_ms: backoff}
          end

        updated = %{
          updated
          | probe_ref: nil,
            timeouts: timeouts(inst, result),
            due_sent_monotonic: due_wait_from(inst, result)
        }

        if updated.timeouts >= @timeouts_to_open and timeout?(result),
          do: open_circuit(Snapshot.lookup({instance_id, :http}))

        state =
          state
          |> Map.put(:instances, Map.put(state.instances, instance_id, updated))
          |> requeue_refused(instance_id, result)
          |> maybe_clear_restart_count(result)

        {:noreply, state}
    end
  end

  # The breaker's own state, not the routing view: a restarted breaker reads as half-open to
  # routing while it stays open with its recovery deadline. A transition since the snapshot wins
  # over the open. With no snapshot there is no state to judge, and no request is admitted either.
  # The streak stands in both cases, so the next timeout asks again from a fresh snapshot.
  defp open_circuit({:ok, %{state: state} = snapshot}) when state != :open,
    do: CircuitBreaker.open_if_unchanged(snapshot)

  defp open_circuit(_open_or_missing), do: :ok

  # A request timeout never counts against a circuit and asks for a probe instead, because a
  # probe's budget is the same for every profile sharing the route. The timeout streak
  # opens a circuit that is not already open, so it takes a hung provider out of a half-open
  # route but leaves an open circuit's recovery deadline in place. Any other outcome shows the
  # upstream answered and ends the streak; a local refusal sent nothing and leaves it.
  defp timeouts(inst, :refused), do: inst.timeouts
  defp timeouts(inst, result), do: if(timeout?(result), do: inst.timeouts + 1, else: 0)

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
              timeouts: 0,
              due_sent_monotonic: nil
            }

        {id, inst_state}
      end)

    state = manage_instance_subscriptions(state, instance_ids)

    %{
      state
      | instances: new_instances,
        ws_probes: Map.take(state.ws_probes, Enum.map(instance_ids, &Catalog.ws_socket_id/1)),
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

  # One probe per socket, whichever of its instances asked. A recovery probe due while every
  # instance on the socket rests is put off.
  defp probe_ws(state, socket_id, instance_ids) do
    now = System.monotonic_time(:millisecond)
    idle = %{ref: nil, quiet_until: now, recovering?: false, circuit: nil}
    probe = Map.get(state.ws_probes, socket_id, idle)
    instance_id = Enum.find(instance_ids, &(not InstanceState.resting?(&1, :ws)))

    cond do
      is_nil(socket_id) or probe.ref != nil or now < probe.quiet_until ->
        state

      instance_id ->
        circuit = Snapshot.lookup({socket_id, :ws})

        task =
          Task.Supervisor.async_nolink(Lasso.TaskSupervisor, fn ->
            {:ws_probe, socket_id, do_ws_probe(instance_id, socket_id)}
          end)

        put_in(state.ws_probes[socket_id], %{probe | ref: task.ref, circuit: circuit})

      probe.recovering? ->
        quiet_ws_probe(state, socket_id, probe, @base_backoff_ms)

      true ->
        state
    end
  end

  defp do_ws_probe(instance_id, socket_id) do
    sent_ms = System.monotonic_time(:millisecond)
    result = Connection.probe(socket_id, instance_id, @default_timeout_ms)

    with {:refused, _asked_ms} <- result,
         do: InstanceState.rest(instance_id, :ws, result, sent_ms)

    result
  end

  # The request's timeout was the first in a row, so one silent probe opens the circuit. A probe
  # closes it only after a silent one, and only once, so a socket that answers probes but holds
  # reads cannot make it flap. A result older than the circuit's last change neither closes it nor
  # opens it again once a read has closed it.
  defp handle_ws_probe_result(state, socket_id, probe, result) do
    circuit = Snapshot.lookup({socket_id, :ws})
    changed? = transition(circuit) != transition(probe.circuit)

    recovering? =
      case {result, circuit} do
        {:silent, {:ok, %{state: :closed}}} when changed? ->
          false

        {:silent, _circuit} ->
          open_circuit(circuit)
          true

        {:no_verdict, _circuit} ->
          probe.recovering?

        _outdated when changed? ->
          probe.recovering?

        _answered_or_refused ->
          if probe.recovering?, do: CircuitBreaker.close({socket_id, :ws})
          false
      end

    quiet_ms =
      if result == :answered and not recovering?,
        do: @max_due_spacing_ms,
        else: @base_backoff_ms

    quiet_ws_probe(state, socket_id, %{probe | recovering?: recovering?}, quiet_ms)
  end

  defp quiet_ws_probe(state, socket_id, probe, quiet_ms) do
    quiet_until = System.monotonic_time(:millisecond) + quiet_ms

    if probe.recovering?,
      do: Process.send_after(self(), {:probe_ws, socket_id}, quiet_until, abs: true)

    put_in(state.ws_probes[socket_id], %{probe | ref: nil, quiet_until: quiet_until})
  end

  defp transition({:ok, snapshot}), do: {snapshot.generation, snapshot.epoch}
  defp transition(missing), do: missing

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
        profiles = Catalog.get_instance_refs(snapshot, instance_id)
        coordinator = self()

        # The result is sent before its event, so a slow telemetry handler can't hold it up.
        {:ok, pid} =
          Task.Supervisor.start_child(Lasso.TaskSupervisor, fn ->
            request = probe_request(url, headers)
            budget = request_budget(instance_id)

            # The deadline starts here, once the request is ready to send.
            probe = ProbeTelemetry.start(instance_id, chain_id, profiles, @default_timeout_ms)
            result = do_http_probe(probe, request, budget, observation)
            send(coordinator, {:probe_result, instance_id, result})
            ProbeTelemetry.stop(probe, result)
          end)

        mark_probe_attempt(state, instance_id, %{inst | probe_ref: Process.monitor(pid)}, now)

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

  defp probe_request(url, headers) do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "method" => "eth_chainId", "params" => [], "id" => 1})

    Finch.build(:post, url, headers, body)
  end

  defp request_budget(instance_id) do
    case Catalog.get_instance(instance_id) do
      {:ok, config} -> Map.get(config, :request_budget_handle)
      _ -> nil
    end
  end

  defp do_http_probe(probe, request, budget, observation) do
    %{instance_id: instance_id, chain_id: chain_id, dispatch: dispatch} = probe
    sent_ms = System.monotonic_time(:millisecond)

    result =
      run_probe_request(fn ->
        BoundedHTTP.bounded_request(
          request,
          [
            deadline_us: dispatch.deadline_us,
            attempt_dispatch: dispatch,
            upstream_instance_id: instance_id,
            request_budget: budget
          ],
          &handle_probe_response_with_cooldown(&1, instance_id, chain_id, observation, sent_ms)
        )
      end)

    # Only the response handler returns a tagged result; any error before it is a local refusal
    # that sent nothing, and an exit is a probe that may have reached the upstream.
    case result do
      {^instance_id, probed} -> probed
      {:error, {:request_exit, _} = reason} -> {:failure, reason}
      {:error, _refused} -> :refused
    end
  end

  defp handle_probe_response_with_cooldown(response, instance_id, chain_id, observation, sent_ms) do
    result = handle_http_probe_response(response, instance_id, chain_id, observation)

    case {result, response} do
      {{^instance_id, {:rate_limited, _}}, {:ok, payload}} ->
        InstanceState.rest(instance_id, :http, {:refused, probe_rest_ms(payload)}, sent_ms)

      _ ->
        :ok
    end

    result
  end

  # A probe's refusal rests the provider by the same rule as a client read's.
  defp probe_rest_ms(%{status: status, body: body} = payload) do
    stated =
      payload
      |> Map.get(:headers)
      |> ErrorClassifier.parse_retry_after(body)

    {data, message} =
      case json_rpc_error(body) do
        %{} = error -> {error["data"], message(error)}
        nil -> {nil, body}
      end

    RetryAfter.asked_rest(:rate_limit, stated, status, data, message)
  end

  defp handle_http_probe_response(response, instance_id, chain_id, observation) do
    case response do
      {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
        case classify_response_body(resp_body, status, chain_id) do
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

      {:ok, %{status: 401 = status}} ->
        write_probe_auth_failure(instance_id, status)
        {instance_id, {:auth_failed, status}}

      {:ok, %{status: status}} when status in [402, 403, 429] ->
        write_probe_success(instance_id)
        {instance_id, {:rate_limited, status}}

      {:ok, %{status: status, body: resp_body}} when status in 500..599 ->
        if refusal_body?(resp_body, status) do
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

  defp classify_response_body(body, status, chain_id) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = error}} ->
        reason = error_reason(error)
        if refusal?(error, status), do: {:rate_limited, reason}, else: {:error, reason}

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

  defp classify_response_body(_, _status, _chain_id), do: {:error, "empty response body"}

  # An upstream can put any JSON value in these fields.
  defp error_reason(%{"code" => code, "message" => msg}) when is_integer(code) and is_binary(msg),
    do: "#{code}: #{msg}"

  defp error_reason(%{"message" => msg}) when is_binary(msg), do: msg
  defp error_reason(_error), do: "JSON-RPC error"

  # A probe's reply is a refusal by the same classifier as a client read's.
  defp refusal?(%{"code" => code} = error, status) when is_integer(code) do
    classification =
      ClientErrorClassifier.classify(code, message(error),
        data: error["data"],
        http_status: status,
        emit?: false
      )

    classification.control_category == :rate_limit
  end

  defp refusal?(error, _status), do: Classify.categorize(nil, message(error)) == :rate_limit

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(_error), do: nil

  defp refusal_body?(body, status) when is_binary(body) do
    case json_rpc_error(body) do
      %{} = error -> refusal?(error, status)
      nil -> Classify.categorize(nil, body) == :rate_limit
    end
  end

  defp refusal_body?(_body, _status), do: false

  defp json_rpc_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = error}} -> error
      _not_json_rpc_error -> nil
    end
  end

  defp json_rpc_error(_body), do: nil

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
