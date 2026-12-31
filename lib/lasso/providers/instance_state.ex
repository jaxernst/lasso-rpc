defmodule Lasso.Providers.InstanceState do
  @moduledoc """
  Centralized ETS access for shared instance state (`lasso_instance_state`).

  All health, circuit breaker, and rate limit state for provider instances
  is stored in a single ETS table. This module provides the canonical read
  functions with consistent default shapes and `ArgumentError` guards.
  """

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.Core.Support.CircuitBreaker.{ControlRing, Snapshot, Storage}
  alias LassoCore.Rest

  @default_probe %{
    status: nil,
    http_status: nil,
    last_health_check: nil,
    consecutive_failures: 0,
    last_error: nil
  }

  @default_routing %{
    status: nil,
    last_health_check: nil,
    consecutive_failures: 0,
    consecutive_successes: 0,
    last_error: nil
  }

  @default_circuit %{
    state: :unavailable,
    error: nil,
    recovery_deadline_ms: nil,
    control_health: :degraded
  }

  @status_severity %{
    nil => 0,
    :healthy => 1,
    :degraded => 2,
    :misconfigured => 3,
    :unhealthy => 4
  }

  @spec read_health(String.t(), keyword()) :: map()
  def read_health(instance_id, opts \\ []) when is_binary(instance_id) do
    probe = read_probe_health(instance_id)
    block_sync = read_block_sync_health(instance_id)

    routing =
      if Keyword.get(opts, :include_learned, true) do
        case Keyword.fetch(opts, :routing_states) do
          {:ok, states} ->
            merge_routing_states(states)

          :error ->
            read_routing_health(
              instance_id,
              Keyword.get(opts, :learned_scope),
              Keyword.get(opts, :learned_floor_us)
            )
        end
      else
        @default_routing
      end

    merge_health(probe, block_sync, routing)
  end

  @doc "Reads base and per-transport health for a routing candidate."
  @spec read_candidate_health(String.t(), map() | nil, map() | nil, boolean()) :: %{
          base: map(),
          http: map(),
          ws: map()
        }
  def read_candidate_health(instance_id, http_routing, ws_routing, include_learned?)
      when is_binary(instance_id) and is_boolean(include_learned?) do
    probe = read_probe_health(instance_id)
    block_sync = read_block_sync_health(instance_id)
    base = merge_health(probe, block_sync, @default_routing)

    %{
      base: base,
      http: merge_health(probe, block_sync, candidate_routing(http_routing, include_learned?)),
      ws: merge_health(probe, block_sync, candidate_routing(ws_routing, include_learned?))
    }
  end

  @spec read_probe_health(String.t()) :: map()
  def read_probe_health(instance_id) when is_binary(instance_id) do
    case safe_lookup({:health_probe, instance_id}) do
      [{_, data}] -> Map.merge(@default_probe, data)
      [] -> @default_probe
    end
  end

  @spec read_block_sync_health(String.t()) :: map()
  def read_block_sync_health(instance_id) when is_binary(instance_id) do
    case safe_lookup({:health_block_sync, instance_id}) do
      [{_, data}] -> data
      [] -> %{http_status: nil, last_health_check: nil}
    end
  end

  @spec read_routing_health(String.t()) :: map()
  def read_routing_health(instance_id) when is_binary(instance_id) do
    case safe_lookup({:health_routing, instance_id}) do
      [{_, data}] -> Map.merge(@default_routing, data)
      [] -> @default_routing
    end
  end

  defp read_routing_health(instance_id, nil, _floor_us), do: read_routing_health(instance_id)

  defp read_routing_health(instance_id, {profile, chain_id}, floor_us)
       when is_binary(profile) and is_integer(chain_id) do
    key = {:health_routing, profile, chain_id, instance_id}

    case safe_lookup(key) do
      [{^key, data}] ->
        if fresh_learned?(data, floor_us),
          do: Map.merge(@default_routing, data),
          else: @default_routing

      [] ->
        @default_routing
    end
  end

  defp merge_health(probe, block_sync, routing) do
    merged_status =
      case worse_status(probe.status, routing.status) do
        nil -> :connecting
        other -> other
      end

    http_status = worse_status(probe.http_status, block_sync.http_status)

    timestamps = [
      probe.last_health_check,
      block_sync.last_health_check,
      routing.last_health_check
    ]

    latest_check = timestamps |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

    last_error =
      case {routing.last_error, probe.last_error} do
        {nil, probe_err} ->
          probe_err

        {routing_err, nil} ->
          routing_err

        {routing_err, probe_err} ->
          routing_check = routing.last_health_check
          probe_check = probe.last_health_check
          if (routing_check || 0) >= (probe_check || 0), do: routing_err, else: probe_err
      end

    %{
      status: merged_status,
      http_status: http_status,
      last_health_check: latest_check,
      consecutive_failures: routing.consecutive_failures,
      consecutive_successes: routing.consecutive_successes,
      probe_consecutive_failures: probe.consecutive_failures,
      last_error: last_error
    }
  end

  defp candidate_routing(routing_state, true), do: merge_routing_states([routing_state])
  defp candidate_routing(_routing_state, false), do: @default_routing

  defp worse_status(a, b) do
    a_sev = Map.get(@status_severity, a, 0)
    b_sev = Map.get(@status_severity, b, 0)
    if a_sev >= b_sev, do: a, else: b
  end

  @spec read_circuit(String.t(), :http | :ws) :: map()
  def read_circuit(instance_id, transport)
      when is_binary(instance_id) and transport in [:http, :ws] do
    case live_circuit_snapshot(instance_id, transport) do
      {:ok, snapshot} ->
        %{
          state: effective_circuit_state(snapshot),
          error: nil,
          recovery_deadline_ms: recovery_deadline_ms(snapshot.recovery_deadline_us),
          control_health: snapshot.control_health
        }

      :unavailable ->
        @default_circuit
    end
  rescue
    ArgumentError -> @default_circuit
  end

  @doc "Reads compact circuit and rest state for one candidate transport."
  @spec read_candidate_gate(String.t(), :http | :ws) :: {atom(), boolean()}
  def read_candidate_gate(instance_id, transport)
      when is_binary(instance_id) and transport in [:http, :ws] do
    circuit_state =
      case live_circuit_snapshot(instance_id, transport) do
        {:ok, snapshot} -> effective_circuit_state(snapshot)
        :unavailable -> :unavailable
      end

    {circuit_state, resting?(instance_id, transport)}
  rescue
    ArgumentError -> {:unavailable, false}
  end

  @doc "Whether an instance transport rests now."
  @spec resting?(String.t(), :http | :ws) :: boolean()
  def resting?(instance_id, transport) when is_binary(instance_id) and transport in [:http, :ws],
    do: Rest.resting?(read_rest(instance_id, transport), now_ms())

  defp live_circuit_snapshot(instance_id, transport) do
    case Snapshot.lookup(CircuitBreaker.owner({instance_id, transport})) do
      {:ok, %{owner_pid: owner_pid, ready?: true} = snapshot} when is_pid(owner_pid) ->
        if Process.alive?(owner_pid), do: {:ok, snapshot}, else: :unavailable

      _other ->
        :unavailable
    end
  end

  defp effective_circuit_state(%{control_health: :degraded}), do: :half_open
  defp effective_circuit_state(snapshot), do: snapshot.state

  defp recovery_deadline_ms(nil), do: nil
  defp recovery_deadline_ms(deadline_us), do: div(deadline_us, 1_000)

  @doc "Reads the rest of one instance transport in the shape the dashboard shows."
  @spec read_rate_limit(String.t(), :http | :ws) :: map()
  def read_rate_limit(instance_id, transport)
      when is_binary(instance_id) and transport in [:http, :ws] do
    now_ms = now_ms()

    case read_rest(instance_id, transport) do
      {_from, until, _k} when until > now_ms ->
        %{rate_limited: true, remaining_ms: until - now_ms, expiry_ms: until}

      _not_resting ->
        %{rate_limited: false, remaining_ms: nil, expiry_ms: nil}
    end
  end

  @doc """
  Notes the monotonic millisecond an instance was added to the configuration. A restart of
  an instance still configured keeps the first time.
  """
  @spec added(String.t()) :: boolean()
  def added(instance_id) when is_binary(instance_id) do
    :ets.insert_new(:lasso_instance_state, {{:added_at, instance_id}, now_ms()})
  rescue
    ArgumentError -> false
  end

  @doc """
  Applies a refusal or an answer to the instance transport's one stored rest by
  `LassoCore.Rest.next/4`. `sent_ms` is the monotonic millisecond its request was sent.
  A reply to a request sent before the instance was added, or for an instance no longer
  configured, stores no rest.
  """
  @spec rest(String.t(), :http | :ws, Rest.event(), integer()) :: :ok
  def rest(instance_id, transport, event, sent_ms) when transport in [:http, :ws] do
    key = {:rest, instance_id, transport}

    {row, current} =
      case safe_lookup(key) do
        [{^key, current} = row] -> {row, current}
        [] -> {nil, nil}
      end

    stored? =
      case Rest.next(current, event, sent_ms, now_ms()) do
        nil -> store(key, row, nil)
        next -> store_while_added(key, row, next, instance_id, sent_ms)
      end

    if stored?, do: :ok, else: rest(instance_id, transport, event, sent_ms)
  rescue
    ArgumentError -> :ok
  end

  # Removal deletes the added time before the rests, so a write that still sees the same
  # added time after storing is either kept or deleted by that removal.
  defp store_while_added(key, row, next, instance_id, sent_ms) do
    case added_at(instance_id) do
      added_ms when is_integer(added_ms) and sent_ms >= added_ms ->
        stored? = store(key, row, next)
        if stored? and added_at(instance_id) != added_ms, do: store(key, {key, next}, nil)
        stored?

      _not_added ->
        true
    end
  end

  defp added_at(instance_id) do
    case safe_lookup({:added_at, instance_id}) do
      [{_key, added_ms}] -> added_ms
      [] -> nil
    end
  end

  # Each write replaces exactly the row it read, so a concurrent write makes it read again.
  defp store(_key, nil, nil), do: true
  defp store(key, nil, next), do: :ets.insert_new(:lasso_instance_state, {key, next})

  defp store(_key, row, nil),
    do: :ets.select_delete(:lasso_instance_state, [{row, [], [true]}]) == 1

  defp store(key, row, next),
    do: :ets.select_replace(:lasso_instance_state, [{row, [], [{:const, {key, next}}]}]) == 1

  defp read_rest(instance_id, transport) do
    case safe_lookup({:rest, instance_id, transport}) do
      [{_key, rest}] -> rest
      [] -> nil
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc "Notes that an upstream of a profile's chain refused for capacity."
  @spec note_refusal(String.t(), pos_integer()) :: true
  def note_refusal(profile, chain_id) do
    now_ms = System.monotonic_time(:millisecond)
    :ets.insert(:lasso_instance_state, {{:refused_at, profile, chain_id}, now_ms})
  end

  @doc "Whether an upstream of a profile's chain refused for capacity in the last `window_ms`."
  @spec refused_within?(String.t(), pos_integer(), pos_integer()) :: boolean()
  def refused_within?(profile, chain_id, window_ms) do
    case safe_lookup({:refused_at, profile, chain_id}) do
      [{_, at_ms}] -> System.monotonic_time(:millisecond) - at_ms < window_ms
      [] -> false
    end
  end

  defp fresh_learned?(_data, nil), do: true

  defp fresh_learned?(%{observed_at_us: observed_at_us}, floor_us)
       when is_integer(observed_at_us) and is_integer(floor_us),
       do: observed_at_us > floor_us

  defp fresh_learned?(_data, _floor_us), do: false

  defp merge_routing_states(states) when is_list(states) do
    states
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(@default_routing, fn state, merged ->
      last_health_check = monotonic_us_to_ms(Map.get(state, :observed_at_us))

      %{
        status: worse_status(merged.status, Map.get(state, :status)),
        last_health_check: latest(merged.last_health_check, last_health_check),
        consecutive_failures:
          max(merged.consecutive_failures, Map.get(state, :consecutive_failures, 0)),
        consecutive_successes:
          max(merged.consecutive_successes, Map.get(state, :consecutive_successes, 0)),
        last_error:
          case Map.get(state, :last_error_category) do
            nil -> merged.last_error
            category -> %{category: category}
          end
      }
    end)
  end

  defp monotonic_us_to_ms(nil), do: nil
  defp monotonic_us_to_ms(value), do: div(value, 1_000)

  defp latest(nil, right), do: right
  defp latest(left, nil), do: left
  defp latest(left, right), do: max(left, right)

  @default_ws_status %{
    status: :disconnected,
    reconnect_attempts: 0,
    last_event_ms: nil
  }

  @doc "Reads the connection status of the physical socket a published instance attaches to."
  @spec read_ws_status(String.t()) :: map()
  def read_ws_status(instance_id) when is_binary(instance_id),
    do: read_socket_status(Catalog.ws_socket_id(instance_id))

  @doc "Reads a physical socket's connection status by its socket ID."
  @spec read_socket_status(String.t() | nil) :: map()
  def read_socket_status(nil), do: @default_ws_status

  def read_socket_status(socket_id) do
    case safe_lookup({:ws_status, socket_id}) do
      [{_, data}] -> Map.merge(@default_ws_status, data)
      [] -> @default_ws_status
    end
  end

  @spec status_to_availability(atom() | nil) :: :up | :down | :limited
  def status_to_availability(:healthy), do: :up
  def status_to_availability(:connecting), do: :up
  def status_to_availability(:degraded), do: :limited
  def status_to_availability(:misconfigured), do: :down
  def status_to_availability(:unhealthy), do: :down
  def status_to_availability(:disconnected), do: :down
  def status_to_availability(_), do: :up

  @doc """
  Deletes every `:lasso_instance_state` row for the given `instance_id`.

  Called when the last `Catalog` reference to an instance is removed (instance
  is being torn down). Without this, deterministic-instance-id rebinding on
  re-activation would resurrect stale health/circuit/rate-limit verdicts —
  e.g. a previously-`:unhealthy` instance would start life unhealthy on the
  next activation, before any probe has run.
  """
  @spec clear(String.t()) :: :ok
  def clear(instance_id) when is_binary(instance_id) do
    keys = [
      {:added_at, instance_id},
      {:health_probe, instance_id},
      {:chain_identity, instance_id, :http},
      {:health_block_sync, instance_id},
      {:health_routing, instance_id},
      {:rest, instance_id, :http},
      {:rest, instance_id, :ws}
    ]

    Enum.each(keys, fn key ->
      try do
        :ets.delete(:lasso_instance_state, key)
      rescue
        ArgumentError -> :ok
      end
    end)

    clear_scoped_routing_state(instance_id)

    clear_breaker({instance_id, :http})
  end

  @doc """
  Deletes a retired socket's connection status and WS breaker state. Withdrawing one
  attached instance leaves both as they were; they clear only when the socket retires.
  """
  @spec clear_socket(String.t()) :: :ok
  def clear_socket(socket_id) when is_binary(socket_id) do
    clear_row(:lasso_instance_state, {:ws_status, socket_id})
    clear_breaker({socket_id, :ws})
  end

  defp clear_breaker(breaker_id) do
    clear_row(Storage.snapshot_table(), breaker_id)
    clear_row(Storage.lease_table(), breaker_id)
    ControlRing.delete(breaker_id)
    :ok
  end

  defp clear_row(table, key) do
    :ets.delete(table, key)
  rescue
    ArgumentError -> :ok
  end

  defp clear_scoped_routing_state(instance_id) do
    :ets.match_delete(:lasso_instance_state, {{:health_routing, :_, :_, instance_id}, :_})

    :ets.match_delete(
      :lasso_instance_state,
      {{:routing_control, :_, :_, instance_id, :_, :_}, :_}
    )

    :ets.match_delete(
      :lasso_instance_state,
      {{:read_step_back, {instance_id, :_}, :_}, :_, :_, :_}
    )
  rescue
    ArgumentError -> :ok
  end

  defp safe_lookup(key) do
    :ets.lookup(:lasso_instance_state, key)
  rescue
    ArgumentError -> []
  end
end
