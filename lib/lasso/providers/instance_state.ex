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

  defguardp active_rate_limit?(expiry, now_ms)
            when is_integer(expiry) and expiry != 0 and expiry > now_ms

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

  @doc "Reads compact circuit and rate-limit state for one candidate transport."
  @spec read_candidate_gate(String.t(), :http | :ws, map() | nil, boolean()) ::
          {atom(), boolean()}
  def read_candidate_gate(instance_id, transport, routing_state, include_learned?)
      when is_binary(instance_id) and transport in [:http, :ws] and
             is_boolean(include_learned?) do
    circuit = live_circuit_snapshot(instance_id, transport)

    circuit_state =
      case circuit do
        {:ok, snapshot} -> effective_circuit_state(snapshot)
        :unavailable -> :unavailable
      end

    {circuit_state,
     candidate_rate_limited?(instance_id, transport, routing_state, include_learned?, circuit)}
  rescue
    ArgumentError -> {:unavailable, false}
  end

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

  defp candidate_rate_limited?(instance_id, transport, routing_state, include_learned?, circuit) do
    now_ms = System.monotonic_time(:millisecond)

    learned_limited? =
      case routing_state do
        %{rate_limit_expiry_ms: expiry, rate_limit_observed_at_us: observed_at_us}
        when include_learned? and is_integer(observed_at_us) and
               active_rate_limit?(expiry, now_ms) ->
          true

        _other ->
          false
      end

    local_limited? =
      case safe_lookup({:rate_limit, instance_id, transport}) do
        [{_, %{expiry_ms: expiry} = cooldown}] when active_rate_limit?(expiry, now_ms) ->
          current_cooldown?(cooldown, circuit)

        _other ->
          false
      end

    learned_limited? or local_limited?
  end

  defp recovery_deadline_ms(nil), do: nil
  defp recovery_deadline_ms(deadline_us), do: div(deadline_us, 1_000)

  @spec read_rate_limit(String.t(), :http | :ws, keyword()) :: map()
  def read_rate_limit(instance_id, transport, opts \\ [])
      when is_binary(instance_id) and transport in [:http, :ws] do
    now_ms = System.monotonic_time(:millisecond)
    include_learned? = Keyword.get(opts, :include_learned, true)

    direct_expiries =
      case Keyword.get(opts, :routing_state) do
        %{
          rate_limit_expiry_ms: expiry,
          rate_limit_observed_at_us: observed_at_us
        }
        when include_learned? and is_integer(observed_at_us) and
               active_rate_limit?(expiry, now_ms) ->
          [expiry]

        _other ->
          []
      end

    expiries =
      [{{:rate_limit, instance_id, transport}, false}]
      |> maybe_add_learned_rate_limit(
        instance_id,
        transport,
        include_learned? and not Keyword.has_key?(opts, :routing_state),
        opts
      )
      |> Enum.flat_map(fn {key, learned?} ->
        case safe_lookup(key) do
          [{_, %{expiry_ms: expiry} = data}] when active_rate_limit?(expiry, now_ms) ->
            if (not learned? and
                  current_local_cooldown?(data, instance_id, transport)) or
                 (learned? and fresh_learned?(data, Keyword.get(opts, :learned_floor_us))),
               do: [expiry],
               else: []

          _other ->
            []
        end
      end)
      |> Kernel.++(direct_expiries)

    case expiries do
      [] ->
        %{rate_limited: false, remaining_ms: nil, expiry_ms: nil}

      _active ->
        expiry = Enum.max(expiries)
        %{rate_limited: true, remaining_ms: expiry - now_ms, expiry_ms: expiry}
    end
  end

  @doc "Records a bounded local transport cooldown without shortening an active cooldown."
  @spec record_rate_limit(String.t(), :http | :ws, pos_integer()) :: :ok
  def record_rate_limit(instance_id, transport, ttl_ms)
      when is_binary(instance_id) and transport in [:http, :ws] and is_integer(ttl_ms) and
             ttl_ms > 0 do
    expiry_ms = System.monotonic_time(:millisecond) + ttl_ms
    key = {:rate_limit, instance_id, transport}
    cooldown = %{expiry_ms: expiry_ms, retry_after_ms: ttl_ms}

    cooldown =
      case local_circuit_epoch(instance_id, transport) do
        nil -> cooldown
        epoch -> Map.put(cooldown, :circuit_epoch, epoch)
      end

    put_longer_rate_limit(key, cooldown)
  end

  @doc "Records quota feedback only for the originating physical breaker lifetime."
  @spec record_rate_limit(String.t(), :http | :ws, pos_integer(), non_neg_integer(), map()) :: :ok
  def record_rate_limit(instance_id, transport, ttl_ms, epoch, fields \\ %{})
      when is_binary(instance_id) and transport in [:http, :ws] and is_integer(ttl_ms) and
             ttl_ms > 0 and is_integer(epoch) and epoch >= 0 do
    case Snapshot.lookup(CircuitBreaker.owner({instance_id, transport})) do
      {:ok, %{epoch: ^epoch, owner_pid: owner}} when is_pid(owner) ->
        if Process.alive?(owner) do
          put_longer_rate_limit(
            {:rate_limit, instance_id, transport},
            Map.merge(fields, %{
              expiry_ms: System.monotonic_time(:millisecond) + ttl_ms,
              retry_after_ms: ttl_ms,
              circuit_epoch: epoch
            })
          )
        else
          :ok
        end

      _retired ->
        :ok
    end
  end

  @doc """
  Rests a transport for at least the asked wait and at least 250 ms, doubling with each new
  rest up to 10 minutes. A refusal during a running rest may lengthen it to the asked wait
  but does not double it.
  """
  @spec record_refusal(String.t(), :http | :ws, non_neg_integer() | nil, non_neg_integer()) ::
          pos_integer()
  def record_refusal(instance_id, transport, asked_ms, epoch) do
    now_ms = System.monotonic_time(:millisecond)
    key = {:rate_limit, instance_id, transport}
    [{_, current} | _] = safe_lookup(key) ++ [{key, %{expiry_ms: 0}}]
    next_ms = Map.get(current, :next_rest_ms, 250)

    if active_rate_limit?(current.expiry_ms, now_ms) do
      remaining_ms = current.expiry_ms - now_ms
      lengthen? = is_integer(asked_ms) and asked_ms > remaining_ms

      if lengthen?,
        do: record_rate_limit(instance_id, transport, asked_ms, epoch, %{next_rest_ms: next_ms})

      max(asked_ms || 0, remaining_ms)
    else
      rest_ms = max(asked_ms || 0, next_ms)
      fields = %{next_rest_ms: min(next_ms * 2, 600_000)}
      record_rate_limit(instance_id, transport, rest_ms, epoch, fields)
      rest_ms
    end
  end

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

  @doc "Whether the rest ending at `expiry_ms` already earned a log read's retry answer."
  @spec range_retry_answered?(String.t(), :http | :ws, integer()) :: boolean()
  def range_retry_answered?(instance_id, transport, expiry_ms),
    do:
      safe_lookup({:range_retry_answered, instance_id, transport}) == [
        {{:range_retry_answered, instance_id, transport}, expiry_ms}
      ]

  @doc "Notes that the rest ending at `expiry_ms` earned a log read's retry answer."
  @spec answer_range_retry(String.t(), :http | :ws, integer()) :: true
  def answer_range_retry(instance_id, transport, expiry_ms),
    do:
      :ets.insert(
        :lasso_instance_state,
        {{:range_retry_answered, instance_id, transport}, expiry_ms}
      )

  @doc "Ends a rest when the transport answers a client read sent after the rest began."
  @spec end_rest(String.t(), :http | :ws, number()) :: boolean()
  def end_rest(instance_id, transport, sent_ms) do
    case safe_lookup({:rate_limit, instance_id, transport}) do
      [{_, %{expiry_ms: expiry, retry_after_ms: rest}} = row] when sent_ms >= expiry - rest ->
        :ets.delete_object(:lasso_instance_state, row)

      _other ->
        false
    end
  end

  defp local_circuit_epoch(instance_id, transport) do
    case Snapshot.lookup(CircuitBreaker.owner({instance_id, transport})) do
      {:ok, %{epoch: epoch}} -> epoch
      _missing -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp current_local_cooldown?(%{circuit_epoch: _} = cooldown, instance_id, transport),
    do:
      current_cooldown?(cooldown, Snapshot.lookup(CircuitBreaker.owner({instance_id, transport})))

  defp current_local_cooldown?(_unscoped, _instance_id, _transport), do: true

  defp current_cooldown?(%{circuit_epoch: epoch}, {:ok, %{epoch: epoch}}), do: true
  defp current_cooldown?(%{circuit_epoch: _epoch}, _circuit), do: false
  defp current_cooldown?(_unscoped, _circuit), do: true

  defp put_longer_rate_limit(key, %{expiry_ms: expiry_ms} = cooldown) do
    case safe_lookup(key) do
      [{^key, %{expiry_ms: existing_expiry} = existing}] ->
        existing_epoch = Map.get(existing, :circuit_epoch)
        epoch = Map.get(cooldown, :circuit_epoch)

        same_lifetime? = is_nil(existing_epoch) or is_nil(epoch) or existing_epoch == epoch

        newer_lifetime? =
          is_integer(existing_epoch) and is_integer(epoch) and existing_epoch > epoch

        if newer_lifetime? or (same_lifetime? and existing_expiry >= expiry_ms) do
          :ok
        else
          case :ets.select_replace(
                 :lasso_instance_state,
                 [{{key, existing}, [], [{:const, {key, cooldown}}]}]
               ) do
            1 -> :ok
            0 -> put_longer_rate_limit(key, cooldown)
          end
        end

      [] ->
        if :ets.insert_new(:lasso_instance_state, {key, cooldown}),
          do: :ok,
          else: put_longer_rate_limit(key, cooldown)
    end
  end

  defp maybe_add_learned_rate_limit(keys, instance_id, transport, true, opts) do
    learned_key =
      case Keyword.get(opts, :learned_scope) do
        {profile, chain_id} ->
          {:rate_limit_routing, profile, chain_id, instance_id, transport}

        nil ->
          {:rate_limit_routing, instance_id, transport}
      end

    [{learned_key, true} | keys]
  end

  defp maybe_add_learned_rate_limit(keys, _instance_id, _transport, false, _opts), do: keys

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
      {:health_probe, instance_id},
      {:chain_identity, instance_id, :http},
      {:health_block_sync, instance_id},
      {:health_routing, instance_id},
      {:rate_limit, instance_id, :http},
      {:rate_limit, instance_id, :ws},
      {:rate_limit_routing, instance_id, :http},
      {:rate_limit_routing, instance_id, :ws}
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
      {{:rate_limit_routing, :_, :_, instance_id, :_}, :_}
    )

    :ets.match_delete(
      :lasso_instance_state,
      {{:routing_control, :_, :_, instance_id, :_, :_}, :_}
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
