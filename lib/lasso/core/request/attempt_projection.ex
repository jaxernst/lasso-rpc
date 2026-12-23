defmodule Lasso.RPC.AttemptProjection do
  @moduledoc false

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.ProjectionDispatcher
  alias Lasso.Providers.InstanceState

  alias Lasso.RPC.{
    AttemptTerminal,
    BoundedIdentifier,
    Channel,
    ExecutionProjector,
    RequestProjection,
    RequestTerminal
  }

  alias Lasso.RPC.ExecutionFact.Codec
  alias Lasso.RPC.RoutingEvidence.{AttemptEvent, Summary, Workload}

  @dispatcher Lasso.ExecutionProjectionDispatcher
  @schema :lasso_attempt_projection
  @version 1
  @max_bytes 4_096
  @control_retries 4
  @probation_deliveries 32
  @routing_evidence_max_age_us 300_000_000
  @estimate_fields [
    :oldest_observed_at_us,
    :status,
    :consecutive_failures,
    :consecutive_successes,
    :last_error_category,
    :comparable_attempts,
    :usable_successes,
    :recent_success_probability,
    :recent_failure_rate,
    :mean_latency_ms,
    :successful_p95_latency_ms,
    :success_latency_ms,
    :success_observed_at_us
  ]
  @latency_ewma_weight 8
  @reliability_ewma_weight 8
  @failure_rate_ewma_weight 64
  @qualified_reliability 0.75
  @max_count 9_223_372_036_854_775_807
  @default_workload "client"
  @availability_dimensions for strategy <- [:fastest, :balanced_fast],
                               workload <- Workload.partitions(),
                               do: {strategy, workload}

  @enforce_keys [:version, :fact, :provider_id, :method, :emitted_at_us]
  defstruct @enforce_keys ++ [qualification: :accepted, attempt_window_us: nil]

  @type t :: %__MODULE__{
          version: 1,
          fact: AttemptTerminal.t(),
          provider_id: binary(),
          method: binary(),
          emitted_at_us: integer(),
          qualification: qualification(),
          attempt_window_us: pos_integer() | nil
        }

  @type qualification :: :accepted | :policy_rejected

  @type scope_state :: %{
          profile: binary(),
          chain_id: pos_integer(),
          generation: non_neg_integer(),
          degraded?: boolean(),
          degraded_at_us: integer() | nil,
          recovery_floor_us: integer() | nil,
          probation_remaining: non_neg_integer(),
          publication_loss_generation: non_neg_integer() | nil,
          publication_loss_at_us: integer() | nil,
          stale_drops: non_neg_integer(),
          missing_drops: non_neg_integer(),
          contention_drops: non_neg_integer(),
          availability_degradations: map()
        }

  @spec new(AttemptTerminal.t(), binary(), binary(), qualification(), pos_integer() | nil) :: t()
  def new(fact, provider_id, method, qualification \\ :accepted, attempt_window_us \\ nil) do
    %__MODULE__{
      version: @version,
      fact: fact,
      qualification: qualification,
      attempt_window_us: attempt_window_us,
      provider_id: bounded(provider_id),
      method: bounded(method),
      emitted_at_us: System.monotonic_time(:microsecond)
    }
    |> validate!()
  end

  @spec process(t(), atom(), binary() | nil) :: {atom(), term()}
  def process(%__MODULE__{} = event, dispatcher \\ @dispatcher, instance_id \\ nil)
      when is_atom(dispatcher) do
    control_result = apply_control(event, nil, instance_id)
    diagnostic_result = enqueue_diagnostic(event, dispatcher)
    {control_result, diagnostic_result}
  end

  @spec apply_control(t()) :: :ok | :not_dispatched | :stale | :degraded
  def apply_control(%__MODULE__{} = event) do
    apply_control(event, nil, nil)
  end

  @doc "Applies control evidence after a deterministic test barrier is released."
  @spec apply_control_after_barrier(t(), pid(), reference()) ::
          :ok | :not_dispatched | :stale | :degraded
  def apply_control_after_barrier(%__MODULE__{} = event, observer, release_ref)
      when is_pid(observer) and is_reference(release_ref) do
    apply_control(event, {observer, release_ref}, nil)
  end

  defp apply_control(event, barrier, instance_id) do
    identity = identity(event.fact)
    generation = ConfigStore.route_generation()
    workload = Workload.decode(identity.workload_key)
    delta = control_delta(event)

    # Quota is a physical-instance fact, not replacement-generation learning.
    # Record it before the generation fence, including a concurrent config flip.
    if delta.kind == :rate_limit and workload != :unknown and
         identity.route_generation <= generation do
      InstanceState.record_rate_limit(
        instance_id || identity.upstream_instance_id,
        identity.transport,
        max(delta.retry_after_ms, 1),
        identity.circuit_epoch
      )
    end

    cond do
      identity.route_generation != generation ->
        record_stale(identity, generation, event.emitted_at_us)
        :stale

      workload == :unknown ->
        :stale

      match?(%AttemptTerminal.PredispatchFailure{}, event.fact) ->
        :not_dispatched

      delta.kind == :neutral ->
        :ok

      true ->
        key = evidence_route_key(identity, workload)

        result =
          update_route(
            key,
            generation,
            event,
            delta,
            @control_retries,
            barrier
          )

        if result == :ok and workload not in [:client, :system] and delta.kind == :rate_limit do
          update_route(route_key(identity), generation, event, delta, @control_retries, nil)
        end

        if result == :ok and Workload.system?(workload) and delta.kind in [:success, :failure] do
          update_system_prior(
            evidence_system_prior_key(identity, workload),
            generation,
            event,
            delta,
            @control_retries
          )
        end

        result
    end
  rescue
    ArgumentError -> :degraded
  end

  @spec enqueue_diagnostic(t(), atom()) :: term()
  def enqueue_diagnostic(%__MODULE__{} = event, dispatcher \\ @dispatcher)
      when is_atom(dispatcher) do
    if diagnostic_attempt?(event) do
      ProjectionDispatcher.enqueue_lazy(
        dispatcher,
        :diagnostics,
        scope(event),
        fn -> encode(event) end
      )
    else
      :not_required
    end
  end

  @spec enqueue_request_terminal(RequestTerminal.t(), atom()) :: term()
  def enqueue_request_terminal(fact, dispatcher \\ @dispatcher) when is_atom(dispatcher) do
    identity = request_identity(fact)

    ProjectionDispatcher.enqueue_fact(
      dispatcher,
      :diagnostics,
      {identity.profile, identity.chain_id},
      fact
    )
  end

  @spec encode(t()) :: {:ok, binary()} | {:error, :invalid_event | :event_too_large}
  def encode(%__MODULE__{} = event) do
    payload = :erlang.term_to_binary({@schema, @version, event})

    if byte_size(payload) <= @max_bytes,
      do: {:ok, payload},
      else: {:error, :event_too_large}
  rescue
    ArgumentError -> {:error, :invalid_event}
  end

  @spec decode(binary()) :: {:ok, t()} | {:error, atom()}
  def decode(payload) when is_binary(payload) and byte_size(payload) <= @max_bytes do
    case :erlang.binary_to_term(payload, [:safe]) do
      {@schema, @version, %__MODULE__{} = event} -> {:ok, validate!(event)}
      {@schema, version, _event} when is_integer(version) -> {:error, :unsupported_version}
      _other -> {:error, :invalid_event}
    end
  rescue
    ArgumentError -> {:error, :invalid_event}
  end

  def decode(payload) when is_binary(payload), do: {:error, :event_too_large}

  @spec lane_configs() :: keyword()
  def lane_configs do
    configured = Application.get_env(:lasso, :execution_projection_lanes, [])

    [
      diagnostics:
        lane_options(
          &__MODULE__.deliver_diagnostics/2,
          [capacity: 128, scope_capacity: 32, max_age_ms: 2_000],
          Keyword.get(configured, :diagnostics, [])
        )
    ]
  end

  @doc "How long routing evidence stays current after its latest observation."
  @spec evidence_lifetime_ms() :: pos_integer()
  def evidence_lifetime_ms, do: div(@routing_evidence_max_age_us, 1_000)

  @spec scope_state(binary(), pos_integer()) :: scope_state()
  def scope_state(profile, chain_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    generation = ConfigStore.route_generation()
    scope_state(profile, chain_id, generation)
  end

  @doc "Returns the bounded control state for a routing scope."
  @spec scope_state(binary(), pos_integer(), non_neg_integer()) :: scope_state()
  def scope_state(profile, chain_id, generation)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and
             is_integer(generation) and generation >= 0 do
    key = scope_key(profile, chain_id)

    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = state}] -> normalize_scope_state(state)
      _other -> unavailable_scope(profile, chain_id, generation)
    end
  rescue
    ArgumentError -> unavailable_scope(profile, chain_id, generation)
  end

  @spec learned_feedback_degraded?(binary(), pos_integer()) :: boolean()
  def learned_feedback_degraded?(profile, chain_id),
    do: scope_state(profile, chain_id).degraded?

  @spec learned_feedback_floor_us(binary(), pos_integer()) :: integer() | nil
  def learned_feedback_floor_us(profile, chain_id),
    do: scope_state(profile, chain_id).recovery_floor_us

  @spec route_state(scope_state(), binary(), :http | :ws, binary()) :: map() | nil
  def route_state(scope, instance_id, transport, workload_key \\ @default_workload)
      when is_binary(instance_id) and transport in [:http, :ws] and is_binary(workload_key) do
    with row when not is_nil(row) <- route_record(scope, instance_id, transport),
         partition when not is_nil(partition) <-
           partition_state(row, Workload.decode(workload_key)),
         observed_at_us when is_integer(observed_at_us) <- partition.observed_at_us,
         true <- visible_after_floor?(scope, observed_at_us) do
      partition
    else
      _other -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Returns the bounded current-generation route-control record for a transport."
  @spec route_record(scope_state(), binary(), :http | :ws) :: map() | nil
  def route_record(scope, instance_id, transport)
      when is_binary(instance_id) and transport in [:http, :ws] do
    route_record_bounded(scope, BoundedIdentifier.encode(instance_id), transport)
  rescue
    ArgumentError -> nil
  end

  @doc "Returns a current-generation route-control record for a prebounded instance identifier."
  @spec route_record_bounded(scope_state(), binary(), :http | :ws) :: map() | nil
  def route_record_bounded(scope, routing_instance_id, transport)
      when is_binary(routing_instance_id) and transport in [:http, :ws] do
    key =
      {:routing_control, scope.profile, scope.chain_id, routing_instance_id, transport,
       @default_workload}

    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: generation} = row}] when generation == scope.generation ->
        visible_route_record(scope, row)
        |> Map.put(
          :family_identity,
          {scope.profile, scope.chain_id, routing_instance_id, transport}
        )
        |> Map.put(:family_floor_us, scope.recovery_floor_us)

      _other ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  A route's recent rate of dispatched failures in a client family, from current evidence only.
  Stale evidence, a degraded scope and a route with no failure history read as unknown.
  """
  @spec recent_failure_rate(scope_state(), binary(), :http | :ws, Workload.t(), integer()) ::
          float() | nil
  def recent_failure_rate(%{degraded?: true}, _instance_id, _transport, _workload, _now_us),
    do: nil

  def recent_failure_rate(scope, instance_id, transport, workload, now_us)
      when is_binary(instance_id) and transport in [:http, :ws] do
    with row when not is_nil(row) <- route_record(scope, instance_id, transport),
         %{recent_failure_rate: rate} = partition when is_number(rate) <-
           partition_state(row, workload),
         false <- routing_evidence_stale?(partition.observed_at_us, now_us) do
      rate
    else
      _other -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  The mean latency of a route's successful reads in a workload, or nil once its latest success
  is older than the evidence lifetime. Timeouts and cut reads never enter it.
  """
  @spec success_latency_ms(scope_state(), binary(), :http | :ws, Workload.t(), integer()) ::
          number() | nil
  def success_latency_ms(scope, instance_id, transport, workload, now_us) do
    with row when not is_nil(row) <- route_record(scope, instance_id, transport),
         %{success_latency_ms: mean, success_observed_at_us: at} when is_number(mean) <-
           partition_state(row, workload),
         false <- routing_evidence_stale?(at, now_us) do
      mean
    else
      _other -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec batch_summaries(binary(), [Channel.t() | map()], pos_integer(), atom()) :: map()
  def batch_summaries(profile, channels, chain_id, workload_key) do
    scope = scope_state(profile, chain_id)
    workload_key = normalize_workload(workload_key)
    now_us = System.monotonic_time(:microsecond)

    Map.new(channels, fn channel ->
      key = {channel.instance_id, channel.transport}
      row = route_record(scope, channel.instance_id, channel.transport)

      {key,
       summary_for_workload(
         row,
         {:lookup_unbounded, scope},
         channel.instance_id,
         channel.transport,
         chain_id,
         workload_key,
         now_us
       )}
    end)
  end

  @doc "Projects a route-control row into its bounded routing summary."
  @spec summarize_route(map() | nil, binary(), :http | :ws, pos_integer(), atom()) ::
          Summary.t() | nil
  def summarize_route(row, instance_id, transport, chain_id, workload_key)
      when is_binary(instance_id) and transport in [:http, :ws] and is_integer(chain_id) and
             chain_id > 0 and is_atom(workload_key) do
    summary_for_workload(
      row,
      nil,
      instance_id,
      transport,
      chain_id,
      workload_key,
      System.monotonic_time(:microsecond)
    )
  end

  @doc "Projects a route-control row with the scope's shared system prior."
  @spec summarize_route(
          scope_state(),
          map() | nil,
          binary(),
          :http | :ws,
          pos_integer(),
          atom()
        ) :: Summary.t() | nil
  def summarize_route(scope, row, instance_id, transport, chain_id, workload_key)
      when is_map(scope) and is_binary(instance_id) and transport in [:http, :ws] and
             is_integer(chain_id) and chain_id > 0 and is_atom(workload_key) do
    summarize_route_bounded(
      scope,
      row,
      instance_id,
      BoundedIdentifier.encode(instance_id),
      transport,
      chain_id,
      workload_key
    )
  end

  @doc "Projects a route-control row using a prebounded instance identifier."
  @spec summarize_route_bounded(
          scope_state(),
          map() | nil,
          binary(),
          binary(),
          :http | :ws,
          pos_integer(),
          atom()
        ) :: Summary.t() | nil
  def summarize_route_bounded(
        scope,
        row,
        instance_id,
        routing_instance_id,
        transport,
        chain_id,
        workload_key
      )
      when is_map(scope) and is_binary(instance_id) and is_binary(routing_instance_id) and
             transport in [:http, :ws] and is_integer(chain_id) and chain_id > 0 and
             is_atom(workload_key) do
    now_us = System.monotonic_time(:microsecond)

    summary_for_workload(
      row,
      {:lookup_bounded, scope, routing_instance_id},
      instance_id,
      transport,
      chain_id,
      workload_key,
      now_us
    )
  end

  @spec prepare_routes(non_neg_integer(), [map()]) :: :ok
  def prepare_routes(generation, routes)
      when is_integer(generation) and generation >= 0 and is_list(routes) do
    {scope_keys, route_keys, system_prior_keys} = route_keys(routes)

    Enum.each(scope_keys, &publish_scope(&1, generation))
    Enum.each(route_keys, &publish_route(&1, generation))
    Enum.each(system_prior_keys, &publish_system_prior(&1, generation))

    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec commit_routes(non_neg_integer(), [map()]) :: :ok
  def commit_routes(generation, routes)
      when is_integer(generation) and generation >= 0 and is_list(routes) do
    if ConfigStore.route_generation() == generation do
      {scope_keys, route_keys, system_prior_keys} = route_keys(routes)
      delete_unpublished_control_rows(scope_keys, route_keys, system_prior_keys)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec reconcile_routes(non_neg_integer(), [map()]) :: :ok
  def reconcile_routes(generation, routes)
      when is_integer(generation) and generation >= 0 and is_list(routes) do
    prepare_routes(generation, routes)
    commit_routes(generation, routes)
  end

  @doc "Reports whether every configured route has a current control row."
  @spec routes_ready?(non_neg_integer(), [map()]) :: boolean()
  def routes_ready?(generation, routes)
      when is_integer(generation) and generation >= 0 and is_list(routes) do
    {scope_keys, route_keys, system_prior_keys} = route_keys(routes)

    scope_keys
    |> MapSet.union(route_keys)
    |> MapSet.union(system_prior_keys)
    |> Enum.all?(fn key ->
      case :ets.lookup(:lasso_instance_state, key) do
        [{^key, %{generation: ^generation}}] -> true
        _other -> false
      end
    end)
  rescue
    ArgumentError -> false
  end

  @spec record_availability_degradation(binary(), pos_integer(), atom(), atom()) ::
          :ok | :stale | :not_tracked
  def record_availability_degradation(profile, chain_id, strategy, workload_key)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and is_atom(strategy) and
             is_atom(workload_key) do
    dimension = {strategy, normalize_workload(workload_key)}

    if dimension in @availability_dimensions do
      generation = ConfigStore.route_generation()

      update_availability_counter(
        scope_key(profile, chain_id),
        generation,
        dimension,
        @control_retries
      )
    else
      :not_tracked
    end
  rescue
    ArgumentError -> :stale
  end

  @spec availability_degradation_count(binary(), pos_integer(), atom(), atom()) ::
          non_neg_integer()
  def availability_degradation_count(profile, chain_id, strategy, workload_key) do
    scope = scope_state(profile, chain_id)
    Map.get(scope.availability_degradations, {strategy, normalize_workload(workload_key)}, 0)
  end

  @doc "Delivers one encoded attempt diagnostic outside the request owner."
  @spec deliver_diagnostics(term(), binary()) :: :ok
  def deliver_diagnostics(_scope, payload) do
    case decode(payload) do
      {:ok, event} -> deliver_attempt_diagnostic(event)
      {:error, _reason} -> deliver_request_payload(payload)
    end

    :ok
  end

  @doc "Converts a canonical attempt projection into compatibility evidence."
  @spec to_attempt_event(t()) :: {:ok, AttemptEvent.t()} | :not_dispatched
  def to_attempt_event(%__MODULE__{fact: %AttemptTerminal.PredispatchFailure{}}),
    do: :not_dispatched

  def to_attempt_event(%__MODULE__{} = event) do
    identity = identity(event.fact)
    fields = attempt_event_fields(event)

    {:ok,
     struct!(AttemptEvent,
       request_id: identity.request_id,
       upstream_instance_id: identity.upstream_instance_id,
       chain_id: identity.chain_id,
       provider_id: event.provider_id,
       transport: identity.transport,
       workload_key: Workload.decode(identity.workload_key),
       observed_at_ms: div(event.emitted_at_us, 1_000),
       outcome: fields.outcome,
       elapsed_io_ms: Map.get(fields, :elapsed_io_ms),
       censoring_boundary_ms: Map.get(fields, :censoring_boundary_ms),
       error_category: Map.get(fields, :error_category)
     )}
  end

  defp update_route(key, generation, event, delta, retries, barrier) when retries > 0 do
    if ConfigStore.route_generation() == generation do
      do_update_route(key, generation, event, delta, retries, barrier)
    else
      record_stale(identity(event.fact), ConfigStore.route_generation(), event.emitted_at_us)
      :stale
    end
  end

  defp update_route(_key, _generation, event, _delta, 0, _barrier) do
    degrade_scope(identity(event.fact), event.emitted_at_us, :contention_drops)

    :degraded
  end

  defp do_update_route(key, generation, event, delta, retries, barrier) do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = current}] ->
        if parent_current?(key, generation) do
          do_update_route_record(key, generation, event, delta, retries, barrier, current)
        else
          :ets.delete_object(:lasso_instance_state, {key, current})
          :stale
        end

      _other ->
        workload = Workload.decode(identity(event.fact).workload_key)
        default = Map.put(default_system_prior(generation), :family_workload, workload)

        if ensure_family(key, generation, default) do
          update_route(key, generation, event, delta, retries - 1, barrier)
        else
          record_missing(identity(event.fact), generation, event.emitted_at_us)
          :stale
        end
    end
  end

  defp do_update_route_record(key, generation, event, delta, retries, barrier, current) do
    identity = identity(event.fact)
    workload = identity |> Map.fetch!(:workload_key) |> Workload.decode()
    updated = apply_delta(current, event, delta, workload)
    await_control_barrier(barrier)

    case replace_exact(key, current, updated) do
      1 ->
        if ConfigStore.route_generation() == generation and parent_current?(key, generation) do
          if delta.kind == :success do
            advance_scope(identity, event.emitted_at_us, @control_retries)
          end

          :ok
        else
          if family_parent(key), do: :ets.delete_object(:lasso_instance_state, {key, updated})

          record_stale(
            identity(event.fact),
            ConfigStore.route_generation(),
            event.emitted_at_us
          )

          :stale
        end

      0 ->
        update_route(key, generation, event, delta, retries - 1, nil)
    end
  end

  defp update_system_prior(key, generation, event, delta, retries) when retries > 0 do
    if ConfigStore.route_generation() == generation do
      case :ets.lookup(:lasso_instance_state, key) do
        [{^key, %{generation: ^generation} = current}] ->
          updated = apply_system_prior_delta(current, event, delta)

          case replace_exact(key, current, updated) do
            1 -> finalize_family_write(key, updated, generation)
            0 -> update_system_prior(key, generation, event, delta, retries - 1)
          end

        _other ->
          if ensure_family(key, generation, default_system_prior(generation)) do
            update_system_prior(key, generation, event, delta, retries - 1)
          else
            :stale
          end
      end
    else
      :stale
    end
  rescue
    ArgumentError -> :stale
  end

  defp update_system_prior(_key, _generation, _event, _delta, 0), do: :contended

  defp apply_system_prior_delta(current, event, delta) do
    current
    |> Map.put(:revision, increment(current.revision))
    |> observe(event.emitted_at_us, delta)
  end

  defp await_control_barrier(nil), do: :ok

  defp await_control_barrier({observer, release_ref}) do
    send(observer, {:attempt_projection_before_cas, self(), release_ref})

    receive do
      ^release_ref -> :ok
    end
  end

  defp apply_delta(current, event, delta, :client) do
    current
    |> Map.put(:revision, increment(current.revision))
    |> observe(event.emitted_at_us, delta)
  end

  defp apply_delta(current, event, delta, :system) do
    current
    |> Map.put(:revision, increment(current.revision))
    |> Map.put(:system, observe(current.system, event.emitted_at_us, delta))
    |> apply_shared_admission(Map.put(delta, :observed_at_us, event.emitted_at_us))
  end

  defp apply_delta(%{family_workload: _} = current, event, delta, _workload),
    do: apply_system_prior_delta(current, event, delta)

  defp apply_delta(current, event, delta, _workload),
    do: apply_shared_admission(current, Map.put(delta, :observed_at_us, event.emitted_at_us))

  defp observe(partition, emitted_at_us, delta) do
    delta = Map.put(delta, :observed_at_us, emitted_at_us)
    partition = renew_stale_estimate(partition, emitted_at_us)

    partition
    |> Map.put(:observed_at_us, max_floor(partition.observed_at_us, emitted_at_us))
    |> Map.put(
      :oldest_observed_at_us,
      min_observation(partition.oldest_observed_at_us, emitted_at_us)
    )
    |> Map.put(:comparable_attempts, increment(partition.comparable_attempts))
    |> apply_aggregate(delta)
    |> apply_latest_state(emitted_at_us, delta)
  end

  # An observation that arrives after the evidence lifetime starts a new estimate instead of
  # blending into the expired one, so a route that answers again is measured on what it does now.
  defp renew_stale_estimate(%{observed_at_us: observed_at_us} = partition, emitted_at_us)
       when is_integer(observed_at_us) do
    if routing_evidence_stale?(observed_at_us, emitted_at_us),
      do: Map.merge(partition, Map.take(default_partition(), @estimate_fields)),
      else: partition
  end

  defp renew_stale_estimate(partition, _emitted_at_us), do: partition

  defp apply_shared_admission(row, %{kind: :rate_limit, retry_after_ms: retry_after_ms} = delta) do
    observed_at_us = Map.fetch!(delta, :observed_at_us)
    expiry_ms = div(observed_at_us, 1_000) + retry_after_ms
    replace_expiry? = row.rate_limit_expiry_ms == 0 or expiry_ms >= row.rate_limit_expiry_ms

    %{
      row
      | rate_limit_expiry_ms: if(replace_expiry?, do: expiry_ms, else: row.rate_limit_expiry_ms),
        rate_limit_retry_after_ms:
          if(replace_expiry?, do: retry_after_ms, else: row.rate_limit_retry_after_ms),
        rate_limit_observed_at_us: max_floor(row.rate_limit_observed_at_us, observed_at_us)
    }
  end

  defp apply_shared_admission(row, _delta), do: row

  defp apply_aggregate(
         row,
         %{kind: :success, latency_ms: latency_ms, observed_at_us: observed_at_us}
       ) do
    successes = increment(row.usable_successes)

    if observed_at_us >= row.observed_at_us do
      %{
        row
        | usable_successes: successes,
          mean_latency_ms: mean_latency(row.mean_latency_ms, latency_ms),
          success_latency_ms: mean_latency(current_success(row, observed_at_us), latency_ms),
          success_observed_at_us: observed_at_us,
          successful_p95_latency_ms: nil,
          recent_success_probability:
            recent_success_probability(row.recent_success_probability, 1.0),
          recent_failure_rate: decay_failure_rate(row.recent_failure_rate)
      }
    else
      %{row | usable_successes: successes}
    end
  end

  defp apply_aggregate(row, %{kind: :failure, observed_at_us: observed_at_us} = delta) do
    row = %{row | total_failures: increment(row.total_failures)}

    if observed_at_us >= row.observed_at_us do
      %{
        row
        | mean_latency_ms: mean_latency(row.mean_latency_ms, delta[:latency_ms]),
          recent_success_probability:
            recent_success_probability(row.recent_success_probability, 0.0),
          recent_failure_rate: raise_failure_rate(row.recent_failure_rate)
      }
    else
      row
    end
  end

  defp apply_aggregate(row, %{kind: :rate_limit, retry_after_ms: retry_after_ms} = delta) do
    observed_at_us = Map.fetch!(delta, :observed_at_us)
    expiry_ms = div(observed_at_us, 1_000) + retry_after_ms
    replace_expiry? = row.rate_limit_expiry_ms == 0 or expiry_ms >= row.rate_limit_expiry_ms

    updated = %{
      row
      | rate_limit_expiry_ms: if(replace_expiry?, do: expiry_ms, else: row.rate_limit_expiry_ms),
        rate_limit_retry_after_ms:
          if(replace_expiry?, do: retry_after_ms, else: row.rate_limit_retry_after_ms),
        rate_limit_observed_at_us: max_floor(row.rate_limit_observed_at_us, observed_at_us),
        total_rate_limits: increment(row.total_rate_limits)
    }

    if observed_at_us >= row.observed_at_us do
      %{
        updated
        | recent_success_probability:
            recent_success_probability(row.recent_success_probability, 0.0)
      }
    else
      updated
    end
  end

  defp apply_aggregate(row, %{kind: :neutral}), do: row

  # A success mean whose latest success has expired starts over instead of blending in.
  defp current_success(%{success_observed_at_us: at} = row, now_us) when is_integer(at),
    do: if(routing_evidence_stale?(at, now_us), do: nil, else: row.success_latency_ms)

  defp current_success(_row, _now_us), do: nil

  # Successes and timeouts count at the time they took, so a route that sometimes hangs pays for
  # the waits; a fast error or rate limit leaves the mean alone, since failing over from it is
  # cheap and its few milliseconds would make a slow route look quick.
  defp mean_latency(mean, nil), do: mean
  defp mean_latency(nil, latency_ms), do: latency_ms
  defp mean_latency(mean, latency_ms), do: mean + (latency_ms - mean) / @latency_ewma_weight

  defp recent_success_probability(nil, outcome), do: outcome

  defp recent_success_probability(previous, outcome),
    do: previous + (outcome - previous) / @reliability_ewma_weight

  # Only a dispatched failure raises the rate; a rate limit is quota pressure, not a failing route.
  defp raise_failure_rate(nil), do: 1.0 / @failure_rate_ewma_weight
  defp raise_failure_rate(rate), do: rate + (1.0 - rate) / @failure_rate_ewma_weight

  defp decay_failure_rate(nil), do: 0.0
  defp decay_failure_rate(rate), do: rate - rate / @failure_rate_ewma_weight

  defp apply_latest_state(row, emitted_at_us, delta) do
    if is_nil(row.state_observed_at_us) or emitted_at_us >= row.state_observed_at_us do
      row
      |> Map.put(:state_observed_at_us, emitted_at_us)
      |> apply_latest_outcome(delta)
    else
      row
    end
  end

  defp apply_latest_outcome(row, %{kind: :success}) do
    %{
      row
      | status: :healthy,
        consecutive_failures: 0,
        consecutive_successes: increment(row.consecutive_successes),
        last_error_category: nil
    }
  end

  defp apply_latest_outcome(row, %{kind: :failure, category: category}) do
    failures = increment(row.consecutive_failures)

    %{
      row
      | status: if(failures >= 3, do: :unhealthy, else: :degraded),
        consecutive_failures: failures,
        consecutive_successes: 0,
        last_error_category: category
    }
  end

  defp apply_latest_outcome(row, %{kind: :rate_limit}),
    do: %{row | last_error_category: :rate_limit}

  defp apply_latest_outcome(row, %{kind: :neutral}), do: row

  defp control_delta(%__MODULE__{qualification: :policy_rejected}), do: %{kind: :neutral}

  # A read another upstream answered first counts as a timeout over its attempt's whole window,
  # as if it had run to its cut.
  defp control_delta(%__MODULE__{
         fact: %AttemptTerminal.Cancelled{reason: :superseded, dispatch_certainty: :dispatched},
         attempt_window_us: window_us
       })
       when is_integer(window_us),
       do: timeout(window_us)

  defp control_delta(%__MODULE__{fact: fact}), do: control_delta(fact)

  defp control_delta(%AttemptTerminal.Response{kind: :success, io_duration_us: us}),
    do: %{kind: :success, latency_ms: us / 1_000}

  defp control_delta(%AttemptTerminal.Response{error_category: :quota} = fact),
    do: %{kind: :rate_limit, retry_after_ms: fact.retry_after_ms || 30_000}

  defp control_delta(%AttemptTerminal.Response{error_category: :provider_failure}),
    do: %{kind: :failure, category: :server_error}

  defp control_delta(%AttemptTerminal.InvalidResponse{}),
    do: %{kind: :failure, category: :protocol_error}

  defp control_delta(%AttemptTerminal.TransportFailure{dispatch_certainty: :dispatched} = fact) do
    case transport_category(fact.reason) do
      :timeout -> timeout(fact.io_duration_us)
      category -> %{kind: :failure, category: category}
    end
  end

  defp control_delta(%AttemptTerminal.Deadline{dispatch_certainty: :dispatched} = fact),
    do: timeout(fact.censoring_boundary_us)

  defp control_delta(_fact), do: %{kind: :neutral}

  defp timeout(nil), do: %{kind: :failure, category: :timeout}
  defp timeout(us), do: %{kind: :failure, category: :timeout, latency_ms: us / 1_000}

  defp advance_scope(identity, emitted_at_us, retries) when retries > 0 do
    key = scope_key(identity.profile, identity.chain_id)

    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: generation, degraded_at_us: degraded_at_us} = current}]
      when generation == identity.route_generation and is_integer(degraded_at_us) and
             emitted_at_us > degraded_at_us ->
        updated = advance_probation(current)

        case replace_exact(key, current, updated) do
          1 -> :ok
          0 -> advance_scope(identity, emitted_at_us, retries - 1)
        end

      _other ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp advance_scope(identity, emitted_at_us, 0) do
    degrade_scope(identity, emitted_at_us, :contention_drops)
  end

  defp advance_probation(%{probation_remaining: 1} = state) do
    %{
      state
      | degraded?: false,
        recovery_floor_us: max_floor(state.recovery_floor_us, state.degraded_at_us),
        degraded_at_us: nil,
        probation_remaining: 0,
        publication_loss_generation: nil,
        publication_loss_at_us: nil
    }
  end

  defp advance_probation(%{probation_remaining: remaining} = state) when remaining > 1,
    do: %{state | probation_remaining: remaining - 1}

  defp advance_probation(state), do: state

  defp degrade_scope(identity, emitted_at_us, counter) do
    key = scope_key(identity.profile, identity.chain_id)
    degrade_scope_key(key, identity.route_generation, emitted_at_us, counter, @control_retries)
  rescue
    ArgumentError -> :ok
  end

  defp record_stale(identity, current_generation, emitted_at_us) do
    # Older dispatched facts are valid instance observations. They must not
    # degrade the replacement generation while its Catalog is being built.
    if identity.route_generation >= current_generation do
      degrade_scope_key(
        scope_key(identity.profile, identity.chain_id),
        current_generation,
        emitted_at_us,
        :stale_drops,
        @control_retries
      )

      update_counter(route_key(identity), current_generation, :stale_drops, @control_retries)
    end

    :ok
  end

  defp record_missing(identity, generation, emitted_at_us) do
    if generation == identity.route_generation,
      do:
        degrade_scope_key(
          scope_key(identity.profile, identity.chain_id),
          generation,
          emitted_at_us,
          :missing_drops,
          @control_retries
        )

    :ok
  end

  defp degrade_scope_key(key, generation, emitted_at_us, counter, retries) when retries > 0 do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = current}] ->
        updated =
          current
          |> Map.merge(%{
            degraded?: true,
            degraded_at_us: max_floor(current.degraded_at_us, emitted_at_us),
            probation_remaining: @probation_deliveries,
            publication_loss_generation:
              max_floor(Map.get(current, :publication_loss_generation), generation),
            publication_loss_at_us:
              max_floor(Map.get(current, :publication_loss_at_us), emitted_at_us)
          })
          |> Map.update(counter, 1, &increment/1)

        case replace_exact(key, current, updated) do
          1 -> :ok
          0 -> degrade_scope_key(key, generation, emitted_at_us, counter, retries - 1)
        end

      [{^key, current}] ->
        updated =
          current
          |> Map.put(
            :publication_loss_generation,
            max_floor(Map.get(current, :publication_loss_generation), generation)
          )
          |> Map.put(
            :publication_loss_at_us,
            max_floor(Map.get(current, :publication_loss_at_us), emitted_at_us)
          )
          |> Map.update(counter, 1, &increment/1)

        case replace_exact(key, current, updated) do
          1 -> :ok
          0 -> degrade_scope_key(key, generation, emitted_at_us, counter, retries - 1)
        end

      [] ->
        :ok
    end
  end

  defp degrade_scope_key(_key, _generation, _emitted_at_us, _counter, 0), do: :ok

  defp update_counter(key, generation, counter, retries) when retries > 0 do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = current}] ->
        updated = Map.update!(current, counter, &increment/1)

        case replace_exact(key, current, updated) do
          1 -> :ok
          0 -> update_counter(key, generation, counter, retries - 1)
        end

      _other ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp update_counter(_key, _generation, _counter, 0), do: :ok

  defp update_availability_counter(key, generation, dimension, retries) when retries > 0 do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = current}] ->
        counts = Map.fetch!(current, :availability_degradations)
        updated_counts = Map.update(counts, dimension, 1, &increment/1)
        updated = %{current | availability_degradations: updated_counts}

        case replace_exact(key, current, updated) do
          1 ->
            if ConfigStore.route_generation() == generation, do: :ok, else: :stale

          0 ->
            update_availability_counter(key, generation, dimension, retries - 1)
        end

      _other ->
        :stale
    end
  end

  defp update_availability_counter(_key, _generation, _dimension, 0), do: :stale

  defp publish_scope({:routing_control_scope, profile, chain_id} = key, generation) do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation}}] ->
        :ok

      [{^key, current}] ->
        replacement = published_scope(profile, chain_id, generation, current)

        if replace_exact(key, current, replacement) == 0,
          do: publish_scope(key, generation)

      [] ->
        if not :ets.insert_new(
             :lasso_instance_state,
             {key, default_scope(profile, chain_id, generation)}
           ),
           do: publish_scope(key, generation)
    end
  end

  defp publish_route(key, generation) do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation} = current}] ->
        if Map.has_key?(current, :system) do
          :ok
        else
          replacement = Map.put(current, :system, default_partition())

          if replace_exact(key, current, replacement) == 0,
            do: publish_route(key, generation)
        end

      [{^key, current}] ->
        if replace_exact(key, current, default_route(generation)) == 0,
          do: publish_route(key, generation)

      [] ->
        if not :ets.insert_new(:lasso_instance_state, {key, default_route(generation)}),
          do: publish_route(key, generation)
    end
  end

  defp publish_system_prior(key, generation) do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation}}] ->
        :ok

      [{^key, current}] ->
        if replace_exact(key, current, default_system_prior(generation)) == 0,
          do: publish_system_prior(key, generation)

      [] ->
        if not :ets.insert_new(
             :lasso_instance_state,
             {key, default_system_prior(generation)}
           ),
           do: publish_system_prior(key, generation)
    end
  end

  defp published_scope(profile, chain_id, generation, current) do
    scope = default_scope(profile, chain_id, generation)

    if is_integer(Map.get(current, :publication_loss_generation)) and
         current.publication_loss_generation <= generation do
      %{
        scope
        | degraded?: true,
          degraded_at_us:
            Map.get(current, :publication_loss_at_us) || System.monotonic_time(:microsecond),
          probation_remaining: @probation_deliveries,
          publication_loss_generation: current.publication_loss_generation,
          publication_loss_at_us: Map.get(current, :publication_loss_at_us),
          stale_drops: Map.get(current, :stale_drops, 0),
          missing_drops: Map.get(current, :missing_drops, 0),
          contention_drops: Map.get(current, :contention_drops, 0)
      }
    else
      scope
    end
  end

  defp delete_unpublished_control_rows(scope_keys, route_keys, system_prior_keys) do
    scope_rows =
      :ets.match_object(:lasso_instance_state, {{:routing_control_scope, :_, :_}, :_})

    Enum.each(scope_rows, fn {key, _state} ->
      unless MapSet.member?(scope_keys, key), do: :ets.delete(:lasso_instance_state, key)
    end)

    route_rows =
      :ets.match_object(
        :lasso_instance_state,
        {{:routing_control, :_, :_, :_, :_, :_}, :_}
      )

    Enum.each(route_rows, fn {key, _state} ->
      unless MapSet.member?(route_keys, key), do: :ets.delete(:lasso_instance_state, key)
    end)

    system_prior_rows =
      :ets.match_object(
        :lasso_instance_state,
        {{:routing_system_prior, :_, :_, :_}, :_}
      )

    Enum.each(system_prior_rows, fn {key, _state} ->
      unless MapSet.member?(system_prior_keys, key), do: :ets.delete(:lasso_instance_state, key)
    end)

    family_rows =
      :ets.match_object(:lasso_instance_state, {{:routing_family, :_, :_, :_, :_, :_}, :_}) ++
        :ets.match_object(:lasso_instance_state, {{:routing_system_family, :_, :_, :_, :_}, :_})

    parents = MapSet.union(route_keys, system_prior_keys)
    generation = ConfigStore.route_generation()

    Enum.each(family_rows, fn {key, row} = entry ->
      if row.generation != generation or not MapSet.member?(parents, family_parent(key)),
        do: :ets.delete_object(:lasso_instance_state, entry)
    end)
  end

  defp default_scope(profile, chain_id, generation) do
    %{
      profile: BoundedIdentifier.encode(profile),
      chain_id: chain_id,
      generation: generation,
      degraded?: false,
      degraded_at_us: nil,
      recovery_floor_us: nil,
      probation_remaining: 0,
      publication_loss_generation: nil,
      publication_loss_at_us: nil,
      stale_drops: 0,
      missing_drops: 0,
      contention_drops: 0,
      availability_degradations: Map.new(@availability_dimensions, &{&1, 0})
    }
  end

  defp unavailable_scope(profile, chain_id, generation) do
    %{
      default_scope(profile, chain_id, generation)
      | degraded?: true,
        degraded_at_us: System.monotonic_time(:microsecond),
        probation_remaining: @probation_deliveries,
        missing_drops: 1
    }
  end

  defp normalize_scope_state(state) do
    %{
      profile: state.profile,
      chain_id: state.chain_id,
      generation: state.generation,
      degraded?: state.degraded?,
      degraded_at_us: state.degraded_at_us,
      recovery_floor_us: state.recovery_floor_us,
      probation_remaining: state.probation_remaining,
      publication_loss_generation: Map.get(state, :publication_loss_generation),
      publication_loss_at_us: Map.get(state, :publication_loss_at_us),
      stale_drops: Map.get(state, :stale_drops, 0),
      missing_drops: Map.get(state, :missing_drops, 0),
      contention_drops: Map.get(state, :contention_drops, 0),
      availability_degradations:
        Map.get(
          state,
          :availability_degradations,
          Map.new(@availability_dimensions, &{&1, 0})
        )
    }
  end

  defp default_route(generation) do
    Map.merge(default_partition(), %{
      generation: generation,
      revision: 0,
      stale_drops: 0,
      missing_drops: 0,
      contention_drops: 0,
      system: default_partition()
    })
  end

  defp default_system_prior(generation) do
    Map.merge(default_partition(), %{generation: generation, revision: 0})
  end

  defp default_partition do
    %{
      observed_at_us: nil,
      oldest_observed_at_us: nil,
      state_observed_at_us: nil,
      status: nil,
      consecutive_failures: 0,
      consecutive_successes: 0,
      last_error_category: nil,
      rate_limit_expiry_ms: 0,
      rate_limit_retry_after_ms: nil,
      rate_limit_observed_at_us: nil,
      comparable_attempts: 0,
      usable_successes: 0,
      total_failures: 0,
      total_rate_limits: 0,
      recent_success_probability: nil,
      recent_failure_rate: nil,
      mean_latency_ms: nil,
      successful_p95_latency_ms: nil,
      success_latency_ms: nil,
      success_observed_at_us: nil
    }
  end

  defp route_keys(routes) do
    scope_keys =
      routes
      |> Enum.map(&scope_key(&1.profile, &1.chain_id))
      |> MapSet.new()

    route_keys =
      routes
      |> Enum.map(fn route ->
        {:routing_control, BoundedIdentifier.encode(route.profile), route.chain_id,
         BoundedIdentifier.encode(route.instance_id), route.transport, @default_workload}
      end)
      |> MapSet.new()

    system_prior_keys =
      routes
      |> Enum.map(fn route ->
        {:routing_system_prior, route.chain_id, BoundedIdentifier.encode(route.instance_id),
         route.transport}
      end)
      |> MapSet.new()

    {scope_keys, route_keys, system_prior_keys}
  end

  defp scope_key(profile, chain_id),
    do: {:routing_control_scope, BoundedIdentifier.encode(profile), chain_id}

  defp route_key(identity) do
    {:routing_control, identity.profile, identity.chain_id, identity.upstream_instance_id,
     identity.transport, @default_workload}
  end

  defp system_prior_key(identity) do
    {:routing_system_prior, identity.chain_id, identity.upstream_instance_id, identity.transport}
  end

  defp evidence_route_key(identity, workload) when workload in [:client, :system],
    do: route_key(identity)

  defp evidence_route_key(identity, workload),
    do:
      {:routing_family, identity.profile, identity.chain_id, identity.upstream_instance_id,
       identity.transport, workload}

  defp evidence_system_prior_key(identity, :system), do: system_prior_key(identity)

  defp evidence_system_prior_key(identity, workload),
    do:
      {:routing_system_family, identity.chain_id, identity.upstream_instance_id,
       identity.transport, workload}

  defp family_parent({:routing_family, profile, chain, instance, transport, _workload}),
    do: {:routing_control, profile, chain, instance, transport, @default_workload}

  defp family_parent({:routing_system_family, chain, instance, transport, _workload}),
    do: {:routing_system_prior, chain, instance, transport}

  defp family_parent(_key), do: nil

  defp parent_current?(key, generation) do
    case family_parent(key) do
      nil ->
        true

      parent ->
        case :ets.lookup(:lasso_instance_state, parent) do
          [{^parent, %{generation: ^generation}}] -> true
          _ -> false
        end
    end
  end

  defp finalize_family_write(key, row, generation) do
    if parent_current?(key, generation) and ConfigStore.route_generation() == generation do
      :ok
    else
      if family_parent(key), do: :ets.delete_object(:lasso_instance_state, {key, row})
      :stale
    end
  end

  defp ensure_family(key, generation, default) do
    if family_parent(key) && parent_current?(key, generation) do
      case :ets.lookup(:lasso_instance_state, key) do
        [] ->
          :ets.insert_new(:lasso_instance_state, {key, default})

        [{^key, %{generation: existing} = current}] when existing != generation ->
          replace_exact(key, current, default)

        _ ->
          :ok
      end

      if parent_current?(key, generation) and ConfigStore.route_generation() == generation do
        true
      else
        :ets.delete_object(:lasso_instance_state, {key, default})
        false
      end
    else
      false
    end
  end

  defp normalize_workload(workload), do: Workload.normalize(workload)

  defp replace_exact(key, current, updated) do
    :ets.select_replace(
      :lasso_instance_state,
      [{{key, current}, [], [{:const, {key, updated}}]}]
    )
  end

  defp visible_after_floor?(%{degraded?: true}, _observed_at_us), do: false
  defp visible_after_floor?(%{recovery_floor_us: nil}, _observed_at_us), do: true

  defp visible_after_floor?(%{recovery_floor_us: floor_us}, observed_at_us),
    do: observed_at_us > floor_us

  defp visible_route_record(%{recovery_floor_us: nil}, row), do: row

  defp visible_route_record(%{recovery_floor_us: floor_us}, row) do
    visible =
      row
      |> maybe_clear_partition(:client, floor_us)
      |> maybe_clear_partition(:system, floor_us)

    preserve_shared_rate_limit(visible, row, floor_us)
  end

  defp maybe_clear_partition(row, workload, floor_us) do
    observed_at_us = partition_observed_at(row, workload)

    if is_integer(observed_at_us) and observed_at_us > floor_us do
      row
    else
      case workload do
        :client -> Map.merge(row, default_partition())
        :system -> Map.put(row, :system, default_partition())
      end
    end
  end

  defp preserve_shared_rate_limit(visible, original, floor_us) do
    if is_integer(original.rate_limit_observed_at_us) and
         original.rate_limit_observed_at_us > floor_us do
      %{
        visible
        | rate_limit_expiry_ms: original.rate_limit_expiry_ms,
          rate_limit_retry_after_ms: original.rate_limit_retry_after_ms,
          rate_limit_observed_at_us: original.rate_limit_observed_at_us
      }
    else
      %{
        visible
        | rate_limit_expiry_ms: 0,
          rate_limit_retry_after_ms: nil,
          rate_limit_observed_at_us: nil
      }
    end
  end

  defp partition_observed_at(nil, _workload), do: nil
  defp partition_observed_at(row, :system), do: row.system.observed_at_us
  defp partition_observed_at(row, :client), do: row.observed_at_us

  defp partition_observed_at(row, workload) do
    case partition_state(row, workload) do
      nil -> nil
      partition -> partition.observed_at_us
    end
  end

  defp partition_state(nil, _workload), do: nil
  defp partition_state(row, :system), do: Map.put(row.system, :generation, row.generation)
  defp partition_state(row, :client), do: row
  defp partition_state(%{family_workload: workload} = row, workload), do: row

  defp partition_state(%{family_identity: {profile, chain, instance, transport}} = row, workload) do
    key = {:routing_family, profile, chain, instance, transport, workload}
    read_family_partition(key, row.generation, Map.get(row, :family_floor_us))
  end

  defp partition_state(_row, _workload), do: nil

  defp read_family_partition(key, generation, floor_us) do
    case :ets.lookup(:lasso_instance_state, key) do
      [{^key, %{generation: ^generation, observed_at_us: observed} = partition}]
      when is_integer(observed) and (is_nil(floor_us) or observed > floor_us) ->
        partition

      _ ->
        nil
    end
  end

  defp summary_for_workload(
         row,
         shared_prior_source,
         instance_id,
         transport,
         chain_id,
         workload,
         now_us
       ) do
    primary =
      summary(partition_state(row, workload), instance_id, transport, chain_id, workload, now_us)

    if Workload.system?(workload) do
      shared =
        resolve_family_prior(shared_prior_source, row, instance_id, transport, workload, now_us)

      prefer_fresh_local(
        primary,
        summary(shared, instance_id, transport, chain_id, workload, now_us)
      )
    else
      case primary do
        %Summary{state: :qualified} ->
          primary

        _ ->
          system = Workload.system_partition(workload)

          local =
            summary(
              partition_state(row, system),
              instance_id,
              transport,
              chain_id,
              system,
              now_us
            )

          shared =
            resolve_family_prior(shared_prior_source, row, instance_id, transport, system, now_us)

          prior =
            prefer_fresh_local(
              local,
              summary(shared, instance_id, transport, chain_id, system, now_us)
            )

          case attach_system_prior(primary, prior) do
            nil -> nil
            summary -> %{summary | workload_key: workload}
          end
      end
    end
  end

  defp resolve_family_prior(source, row, instance_id, transport, :system, now_us),
    do: resolve_shared_prior(source, row, instance_id, transport, now_us)

  defp resolve_family_prior(
         {:lookup_unbounded, scope},
         _row,
         instance_id,
         transport,
         workload,
         _now_us
       ) do
    read_shared_family(scope, BoundedIdentifier.encode(instance_id), transport, workload)
  end

  defp resolve_family_prior(
         {:lookup_bounded, scope, instance_id},
         _row,
         _instance,
         transport,
         workload,
         _now_us
       ) do
    read_shared_family(scope, instance_id, transport, workload)
  end

  defp resolve_family_prior(_source, _row, _instance, _transport, _workload, _now_us), do: nil

  defp read_shared_family(%{degraded?: true}, _instance, _transport, _workload), do: nil

  defp read_shared_family(scope, instance, transport, workload) do
    read_family_partition(
      {:routing_system_family, scope.chain_id, instance, transport, workload},
      scope.generation,
      scope.recovery_floor_us
    )
  end

  defp prefer_fresh_local(nil, shared), do: shared
  defp prefer_fresh_local(%Summary{state: :stale}, shared), do: shared
  defp prefer_fresh_local(local, _shared), do: local

  defp shared_system_prior(%{degraded?: true}, _row, _instance_id, _transport, _now_us),
    do: nil

  defp shared_system_prior(scope, row, instance_id, transport, now_us) do
    shared_system_prior_bounded(
      scope,
      row,
      BoundedIdentifier.encode(instance_id),
      transport,
      now_us
    )
  end

  defp resolve_shared_prior(
         {:lookup_unbounded, scope},
         row,
         instance_id,
         transport,
         now_us
       ) do
    shared_system_prior(scope, row, instance_id, transport, now_us)
  end

  defp resolve_shared_prior(
         {:lookup_bounded, scope, routing_instance_id},
         row,
         _instance_id,
         transport,
         now_us
       ) do
    shared_system_prior_bounded(scope, row, routing_instance_id, transport, now_us)
  end

  defp resolve_shared_prior(shared_prior, _row, _instance_id, _transport, _now_us),
    do: shared_prior

  defp shared_system_prior_bounded(scope, row, routing_instance_id, transport, now_us) do
    local_observed_at_us = partition_observed_at(row, :system)

    if is_integer(local_observed_at_us) and
         not routing_evidence_stale?(local_observed_at_us, now_us) do
      nil
    else
      key =
        {:routing_system_prior, scope.chain_id, routing_instance_id, transport}

      case :ets.lookup(:lasso_instance_state, key) do
        [{^key, %{generation: generation} = prior}] when generation == scope.generation ->
          if is_integer(prior.observed_at_us) and
               visible_after_floor?(scope, prior.observed_at_us),
             do: prior

        _other ->
          nil
      end
    end
  rescue
    ArgumentError -> nil
  end

  defp summary(nil, _instance_id, _transport, _chain_id, _workload_key, _now_us), do: nil

  defp summary(
         %{observed_at_us: nil},
         _instance_id,
         _transport,
         _chain_id,
         _workload_key,
         _now_us
       ),
       do: nil

  defp summary(row, instance_id, transport, chain_id, workload_key, now_us) do
    stale? = routing_evidence_stale?(row.observed_at_us, now_us)

    state =
      cond do
        not stale? and qualified_row?(row) ->
          :qualified

        stale? ->
          :stale

        not reliable_row?(row) ->
          :unreliable

        row.comparable_attempts > 0 ->
          :provisional

        true ->
          :unqualified
      end

    %Summary{
      upstream_instance_id: instance_id,
      chain_id: chain_id,
      transport: transport,
      workload_key: workload_key,
      state: state,
      comparable_attempts: row.comparable_attempts,
      usable_successes: row.usable_successes,
      mean_latency_ms: row.mean_latency_ms,
      successful_p95_latency_ms: row.successful_p95_latency_ms,
      last_observed_at_ms: div(row.observed_at_us, 1_000),
      oldest_observed_at_ms: div(row.oldest_observed_at_us, 1_000),
      support_source: workload_support_source(workload_key),
      generation: row.generation
    }
  end

  defp qualified_row?(row) do
    row.usable_successes >= 3 and is_number(row.recent_success_probability) and
      reliable_row?(row)
  end

  defp reliable_row?(%{consecutive_failures: failures, recent_success_probability: probability}),
    do: failures < 3 and (is_nil(probability) or probability >= @qualified_reliability)

  defp attach_system_prior(nil, nil), do: nil
  defp attach_system_prior(nil, %Summary{state: :stale}), do: nil

  defp attach_system_prior(nil, %Summary{} = prior) do
    %{
      prior
      | workload_key: :client,
        state: prior_backed_state(:unqualified, prior),
        comparable_attempts: 0,
        usable_successes: 0,
        support_source: :system_prior
    }
  end

  defp attach_system_prior(%Summary{state: :stale} = primary, prior) do
    attach_fresh_prior(
      %{primary | mean_latency_ms: nil, successful_p95_latency_ms: nil},
      prior
    )
  end

  defp attach_system_prior(%Summary{} = primary, nil), do: primary
  defp attach_system_prior(%Summary{} = primary, %Summary{state: :stale}), do: primary

  defp attach_system_prior(%Summary{} = primary, %Summary{} = prior),
    do: attach_fresh_prior(primary, prior)

  defp attach_fresh_prior(%Summary{} = primary, nil), do: primary
  defp attach_fresh_prior(%Summary{} = primary, %Summary{state: :stale}), do: primary

  defp attach_fresh_prior(%Summary{} = primary, %Summary{} = prior) do
    if is_number(primary.mean_latency_ms) do
      primary
    else
      %{
        primary
        | state: prior_backed_state(primary.state, prior),
          mean_latency_ms: prior.mean_latency_ms,
          successful_p95_latency_ms: prior.successful_p95_latency_ms,
          last_observed_at_ms: prior.last_observed_at_ms,
          oldest_observed_at_ms: prior.oldest_observed_at_ms,
          support_source: :system_prior
      }
    end
  end

  defp prior_backed_state(_state, %Summary{state: :unreliable}), do: :unreliable
  defp prior_backed_state(:stale, _prior), do: :unqualified
  defp prior_backed_state(state, _prior), do: state

  defp workload_support_source(:client), do: :client_attempt
  defp workload_support_source(:system), do: :system_attempt

  defp workload_support_source(workload),
    do: if(Workload.system?(workload), do: :system_attempt, else: :client_attempt)

  defp routing_evidence_stale?(observed_at_us, now_us),
    do: now_us - observed_at_us >= @routing_evidence_max_age_us

  defp diagnostic_attempt?(%__MODULE__{qualification: :policy_rejected}), do: true
  defp diagnostic_attempt?(%__MODULE__{fact: fact}), do: diagnostic_attempt?(fact)
  defp diagnostic_attempt?(%AttemptTerminal.Response{kind: :success}), do: false
  defp diagnostic_attempt?(_fact), do: true

  defp deliver_attempt_diagnostic(event) do
    with {:ok, attempt_event} <- to_attempt_event(event) do
      duration_ms = attempt_event.elapsed_io_ms || attempt_event.censoring_boundary_ms

      :telemetry.execute(
        [:lasso, :rpc, :attempt, :terminal],
        %{count: 1, duration_ms: duration_ms},
        %{
          request_id: attempt_event.request_id,
          profile: identity(event.fact).profile,
          request_origin:
            if(Workload.system?(attempt_event.workload_key), do: :system, else: :client),
          upstream_instance_id: attempt_event.upstream_instance_id,
          chain_id: attempt_event.chain_id,
          provider_id: attempt_event.provider_id,
          transport: attempt_event.transport,
          outcome: attempt_event.outcome,
          error_category: attempt_event.error_category
        }
      )
    end
  end

  defp deliver_request_payload(payload) do
    case RequestProjection.decode(payload) do
      {:ok, event} ->
        RequestProjection.deliver(event)

      {:error, _reason} ->
        deliver_legacy_request_payload(payload)
    end
  end

  defp deliver_legacy_request_payload(payload) do
    with {:ok, request_terminal} <- Codec.decode(payload) do
      projection = ExecutionProjector.project(request_terminal)
      identity = request_identity(request_terminal)

      :telemetry.execute(
        [:lasso, :rpc, :request, :terminal],
        %{count: 1, elapsed_us: Map.get(request_terminal, :elapsed_us, 0)},
        %{
          request_id: request_id(request_terminal),
          profile: identity.profile,
          chain_id: identity.chain_id,
          diagnostic: projection.diagnostic,
          candidate_admission_count: Map.get(request_terminal, :candidate_admission_count, 0),
          dispatch_count: Map.get(request_terminal, :dispatch_count, 0)
        }
      )
    end
  end

  defp attempt_event_fields(%__MODULE__{
         qualification: :policy_rejected,
         fact: %AttemptTerminal.Response{io_duration_us: us}
       }),
       do: %{
         outcome: :neutral_error,
         elapsed_io_ms: us / 1_000,
         error_category: :block_not_available
       }

  defp attempt_event_fields(%__MODULE__{fact: fact}), do: attempt_event_fields(fact)

  defp attempt_event_fields(%AttemptTerminal.Response{kind: :success, io_duration_us: us}),
    do: %{outcome: :usable_success, elapsed_io_ms: us / 1_000, error_category: nil}

  defp attempt_event_fields(%AttemptTerminal.Response{error_category: :quota, io_duration_us: us}),
    do: %{outcome: :capacity_rejection, elapsed_io_ms: us / 1_000, error_category: :rate_limit}

  defp attempt_event_fields(%AttemptTerminal.Response{
         error_category: category,
         io_duration_us: us
       }),
       do: %{outcome: :neutral_error, elapsed_io_ms: us / 1_000, error_category: category}

  defp attempt_event_fields(%AttemptTerminal.InvalidResponse{io_duration_us: us}),
    do: %{outcome: :service_failure, elapsed_io_ms: us / 1_000, error_category: :protocol_error}

  defp attempt_event_fields(%AttemptTerminal.TransportFailure{reason: reason, io_duration_us: us}),
    do: %{
      outcome: :service_failure,
      elapsed_io_ms: duration_ms(us),
      error_category: transport_category(reason)
    }

  defp attempt_event_fields(%AttemptTerminal.Deadline{censoring_boundary_us: us}),
    do: %{outcome: :timeout, censoring_boundary_ms: us / 1_000, error_category: :timeout}

  defp attempt_event_fields(%AttemptTerminal.Cancelled{censoring_boundary_us: us}),
    do: %{outcome: :cancelled, censoring_boundary_ms: us / 1_000, error_category: :cancelled}

  defp duration_ms(nil), do: nil
  defp duration_ms(us), do: us / 1_000

  defp transport_category(:timeout), do: :timeout

  defp transport_category(reason) when reason in [:connection, :closed, :tls, :dns],
    do: :network_error

  defp transport_category(:local_capacity), do: :local_capacity_rejection
  defp transport_category(_reason), do: :server_error

  defp lane_options(sink, defaults, configured) do
    capacity = Keyword.fetch!(defaults, :capacity)
    scope_capacity = Keyword.fetch!(defaults, :scope_capacity)

    [
      capacity: capacity,
      byte_capacity: capacity * @max_bytes,
      scope_capacity: scope_capacity,
      scope_byte_capacity: scope_capacity * @max_bytes,
      shards: 4,
      max_age_ms: Keyword.fetch!(defaults, :max_age_ms),
      audit_interval_ms: 1_000,
      sink: sink
    ]
    |> Keyword.merge(configured)
    |> Keyword.put(:sink, sink)
  end

  defp validate!(%__MODULE__{} = event) do
    valid? =
      event.version == @version and
        event.provider_id == bounded(event.provider_id) and
        event.method == bounded(event.method) and
        is_integer(event.emitted_at_us) and is_struct(event.fact) and
        (is_nil(event.attempt_window_us) or
           (is_integer(event.attempt_window_us) and event.attempt_window_us > 0)) and
        (event.qualification == :accepted or
           (event.qualification == :policy_rejected and
              match?(%AttemptTerminal.Response{kind: :success}, event.fact)))

    if valid?, do: event, else: raise(ArgumentError, "invalid attempt projection")
  end

  defp bounded(value) when is_binary(value), do: BoundedIdentifier.encode(value)
  defp bounded(_value), do: raise(ArgumentError, "projection dimensions must be strings")

  defp identity(%{identity: identity}), do: identity

  defp request_identity(%RequestTerminal.UpstreamResponse{attempt: attempt}),
    do: attempt.identity

  defp request_identity(fact), do: %{profile: fact.profile, chain_id: fact.chain_id}

  defp scope(event) do
    identity = identity(event.fact)
    {identity.profile, identity.chain_id}
  end

  defp request_id(%RequestTerminal.UpstreamResponse{attempt: attempt}),
    do: attempt.identity.request_id

  defp request_id(fact), do: fact.request_id

  defp increment(value) when value < @max_count, do: value + 1
  defp increment(value), do: value

  defp max_floor(nil, value), do: value
  defp max_floor(value, nil), do: value
  defp max_floor(left, right), do: max(left, right)

  defp min_observation(nil, value), do: value
  defp min_observation(value, nil), do: value
  defp min_observation(left, right), do: min(left, right)
end
