defmodule Lasso.Providers.CandidateListing do
  @moduledoc """
  Pure ETS reads for provider candidate selection.

  Implements a filter pipeline using shared ETS state:
  1. Transport availability (provider config has url/ws_url)
  2. WS liveness (shared upstream connection state)
  3. Circuit breaker state
  4. Rate limit state
  5. Declared history filtering
  6. `subscribe_new_heads` capability filtering (newHeads-only)
  7. Exclude list
  8. Method capability filtering across eligible routes

  Return shape: `%{id, config, availability, circuit_state, rate_limited}`.
  """

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.{Catalog, InstanceState}

  alias Lasso.RPC.{
    AttemptProjection,
    Channel,
    HistoryFrom,
    RoutingPlan,
    Selection,
    SelectionFilters
  }

  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RoutingEvidence.Workload
  alias LassoCore.Eligibility

  @doc """
  Lists provider candidates for a (profile, chain_id) pair, filtered by selection criteria.
  """
  @spec list_candidates(String.t(), pos_integer(), SelectionFilters.t() | map()) :: [map()]
  def list_candidates(profile, chain_id, %SelectionFilters{} = filters) do
    list_candidates(profile, chain_id, SelectionFilters.to_map(filters))
  end

  def list_candidates(profile, chain_id, filters)
      when is_map(filters) and is_integer(chain_id) and chain_id > 0 do
    case Catalog.snapshot() do
      %{generation: generation} = snapshot ->
        if generation == ConfigStore.route_generation(),
          do: list_candidates(profile, chain_id, filters, snapshot),
          else: []

      _unavailable ->
        []
    end
  end

  @doc false
  @spec list_candidates(String.t(), pos_integer(), map(), non_neg_integer() | Catalog.snapshot()) ::
          [map()]
  def list_candidates(profile, chain_id, filters, expected_generation)
      when is_map(filters) and is_integer(chain_id) and chain_id > 0 and
             is_integer(expected_generation) and expected_generation >= 0 do
    case Catalog.snapshot() do
      %{generation: generation} = snapshot ->
        if generation == expected_generation and
             expected_generation == ConfigStore.route_generation(),
           do: list_candidates(profile, chain_id, filters, snapshot),
           else: []

      _unavailable ->
        []
    end
  end

  def list_candidates(
        profile,
        chain_id,
        filters,
        %{generation: generation} = snapshot
      )
      when is_map(filters) and is_integer(chain_id) and chain_id > 0 and
             is_integer(generation) and generation >= 0 do
    with true <- Catalog.snapshot() == snapshot,
         true <- ConfigStore.route_generation() == generation,
         admission =
           Map.get_lazy(filters, :profile_admission, fn ->
             ConfigStore.profile_admission(profile)
           end),
         {:ok, %{generation: ^generation}, plan} <-
           Selection.capture(profile, chain_id, admission) do
      candidates = do_list_candidates(plan, filters, :full)

      if Catalog.snapshot() == snapshot and ConfigStore.route_generation() == generation,
        do: candidates,
        else: []
    else
      _unavailable -> []
    end
  end

  @doc false
  @spec list_routing_candidates_from_plan(RoutingPlan.t(), SelectionFilters.t() | map()) :: [
          map()
        ]
  def list_routing_candidates_from_plan(%RoutingPlan{} = plan, %SelectionFilters{} = filters) do
    list_routing_candidates_from_plan(plan, SelectionFilters.to_map(filters))
  end

  def list_routing_candidates_from_plan(%RoutingPlan{} = plan, filters) when is_map(filters) do
    do_list_candidates(plan, filters, :routing)
  end

  @doc false
  @spec list_rankable_candidates_from_plan(RoutingPlan.t(), SelectionFilters.t() | map()) :: [
          map()
        ]
  def list_rankable_candidates_from_plan(%RoutingPlan{} = plan, %SelectionFilters{} = filters) do
    list_rankable_candidates_from_plan(plan, SelectionFilters.to_map(filters))
  end

  def list_rankable_candidates_from_plan(%RoutingPlan{} = plan, filters) when is_map(filters) do
    do_list_candidates(plan, filters, :ranked)
  end

  @doc """
  Selects one provider and retains its unfiltered gate observation on rejection.

  A successful result is the candidate; an error contains the observed
  candidate, not an upstream error or config dump.
  """
  @spec routing_candidate_result_from_plan(
          RoutingPlan.t(),
          RoutingPlan.provider(),
          map(),
          map() | nil
        ) :: map() | {:error, map()}
  def routing_candidate_result_from_plan(plan, provider, filters, scope) do
    case do_list_candidates(%{plan | providers: [provider]}, filters, :routing, scope, true) do
      {:error, [candidate]} -> {:error, candidate}
      candidates -> List.first(candidates)
    end
  end

  defp do_list_candidates(
         %RoutingPlan{} = plan,
         filters,
         mode,
         learned_scope \\ nil,
         capture_rejection \\ false
       ) do
    protocol = Map.get(filters, :protocol)
    workload_key = filters |> Map.get(:workload_key, :client) |> Workload.normalize()

    learned_scope =
      learned_scope || AttemptProjection.scope_state(plan.profile, plan.chain_id, plan.generation)

    observed_candidates =
      plan.providers
      |> with_history(Map.get(filters, :history))
      |> Enum.map(&build_candidate(&1, learned_scope, plan, protocol, workload_key, mode))

    gate_candidates = Eligibility.gate(observed_candidates, eligibility(filters), mode)
    candidates = filter_by_method(gate_candidates, plan, Map.get(filters, :method))

    result =
      if Eligibility.resolve_gates?(mode, candidates, gate_candidates) do
        do_list_candidates(plan, filters, :routing, learned_scope)
      else
        candidates
      end

    if capture_rejection and result == [], do: {:error, observed_candidates}, else: result
  end

  defp with_history(providers, {_resource, _height, _head} = history),
    do: Enum.filter(providers, &HistoryFrom.serves?(Map.get(&1, :history_from, %{}), history))

  defp with_history(providers, _history), do: providers

  defp filter_by_method(candidates, _plan, method) when not is_binary(method),
    do: candidates

  # A route only a probe observation refuses is kept when no route supports the method, so head
  # fallback otherwise compares capable routes. A declared refusal is never kept.
  defp filter_by_method(candidates, plan, method) do
    candidates
    |> Enum.map(fn candidate ->
      refusals =
        Enum.map(candidate.transports, &{&1, method_refusal(plan, candidate, &1, method)})

      {candidate, for({t, nil} <- refusals, do: t), for({t, :observed} <- refusals, do: t)}
    end)
    |> Eligibility.capable()
  end

  defp method_refusal(plan, candidate, transport, method) do
    channel = %Channel{
      profile: plan.profile,
      chain_id: plan.chain_id,
      provider_id: candidate.id,
      instance_id: candidate.instance_id,
      route_generation: plan.generation,
      transport: transport,
      provider_capabilities: Map.get(candidate.config, :capabilities)
    }

    AdapterFilter.method_refusal(channel, method)
  end

  defp eligibility(filters) do
    %{
      transport: transport_filter(Map.get(filters, :protocol)),
      include_half_open: Map.get(filters, :include_half_open, false) not in [nil, false],
      exclude_rate_limited: Map.get(filters, :exclude_rate_limited, false) not in [nil, false],
      requires_subscribe_new_heads: Map.get(filters, :requires_subscribe_new_heads) == true,
      exclude: exclusions(Map.get(filters, :exclude))
    }
  end

  defp transport_filter(nil), do: :any
  defp transport_filter(transport), do: transport

  defp exclusions(ids) when is_list(ids), do: {:some, ids}
  defp exclusions(_ids), do: :none

  @doc "Returns the soonest open-circuit recovery among the supplied routing view."
  @spec get_min_recovery_time([map()], keyword()) :: {:ok, non_neg_integer() | nil}
  def get_min_recovery_time(providers, opts \\ [])

  def get_min_recovery_time(profile, chain_id) when is_binary(profile) and is_integer(chain_id),
    do: get_min_recovery_time(profile, chain_id, [])

  def get_min_recovery_time(providers, opts) when is_list(providers) do
    transport_filter = Keyword.get(opts, :transport, :both)
    now_ms = System.monotonic_time(:millisecond)

    times =
      Enum.flat_map(providers, fn pp ->
        transports =
          case transport_filter do
            :http -> [:http]
            :ws -> [:ws]
            _ -> [:http, :ws]
          end

        Enum.flat_map(transports, fn t ->
          cb = InstanceState.read_circuit(pp.instance_id, t)

          if cb.state == :open and is_integer(cb.recovery_deadline_ms) do
            remaining = max(0, cb.recovery_deadline_ms - now_ms)
            if remaining > 0, do: [remaining], else: []
          else
            []
          end
        end)
      end)

    case times do
      [] -> {:ok, nil}
      ts -> {:ok, Enum.min(ts)}
    end
  end

  @spec get_min_recovery_time(String.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer() | nil}
  def get_min_recovery_time(profile, chain_id, opts) do
    profile
    |> Selection.capture(
      chain_id,
      Keyword.get_lazy(opts, :profile_admission, fn -> ConfigStore.profile_admission(profile) end)
    )
    |> Selection.general_pool()
    |> Selection.providers()
    |> get_min_recovery_time(opts)
  end

  defp build_candidate(provider, learned_scope, plan, protocol, workload_key, mode) do
    instance_id = provider.instance_id
    routing_instance_id = provider.routing_instance_id
    transports = live_transports(provider, protocol)

    include_learned? = not learned_scope.degraded?

    http_routing = route_record(learned_scope, routing_instance_id, :http, transports)
    ws_routing = route_record(learned_scope, routing_instance_id, :ws, transports)

    {circuit_state, rate_limited} =
      candidate_gates(
        mode,
        instance_id,
        transports,
        include_learned?,
        http_routing,
        ws_routing
      )

    candidate = %{
      id: provider.id,
      instance_id: instance_id,
      route_generation: plan.generation,
      config: provider.config,
      history_from: Map.get(provider, :history_from, %{}),
      head_freshness_ms: Map.get(provider, :head_freshness_ms),
      transports: transports,
      routing_states: %{http: http_routing, ws: ws_routing},
      workload_key: workload_key,
      circuit_state: circuit_state,
      rate_limited: rate_limited,
      learned_feedback_degraded?: learned_scope.degraded?
    }

    candidate
    |> maybe_add_routing_identity(mode, routing_instance_id)
    |> maybe_add_availability(
      mode,
      instance_id,
      http_routing,
      ws_routing,
      include_learned?
    )
  end

  defp maybe_add_routing_identity(candidate, mode, routing_instance_id)
       when mode in [:routing, :ranked],
       do: Map.put(candidate, :routing_instance_id, routing_instance_id)

  defp maybe_add_routing_identity(candidate, :full, _routing_instance_id), do: candidate

  defp maybe_add_availability(candidate, mode, _instance_id, _http, _ws, _include_learned?)
       when mode in [:routing, :ranked],
       do: candidate

  defp maybe_add_availability(candidate, :full, instance_id, http, ws, include_learned?) do
    health = InstanceState.read_candidate_health(instance_id, http, ws, include_learned?)

    Map.merge(candidate, %{
      availability: InstanceState.status_to_availability(health.base.status),
      transport_availability: %{
        http: InstanceState.status_to_availability(health.http.status),
        ws: InstanceState.status_to_availability(health.ws.status)
      }
    })
  end

  defp live_transports(provider, protocol) do
    provider.transports
    |> Enum.filter(fn
      :http -> protocol in [:http, :both, nil]
      :ws -> protocol in [:ws, :both, nil] and ws_instance_connected?(provider.instance_id)
    end)
  end

  defp route_record(scope, routing_instance_id, transport, transports) do
    if transport in transports,
      do: AttemptProjection.route_record_bounded(scope, routing_instance_id, transport),
      else: nil
  end

  defp candidate_gate(instance_id, transport, transports, include_learned?, routing) do
    if transport in transports do
      InstanceState.read_candidate_gate(instance_id, transport, routing, include_learned?)
    else
      {:unavailable, false}
    end
  end

  defp candidate_gates(
         mode,
         _instance_id,
         _transports,
         _include_learned?,
         _http_routing,
         _ws_routing
       )
       when mode == :ranked do
    {%{http: :deferred, ws: :deferred}, %{http: false, ws: false}}
  end

  defp candidate_gates(
         _mode,
         instance_id,
         transports,
         include_learned?,
         http_routing,
         ws_routing
       ) do
    {http_cb, http_rl} =
      candidate_gate(instance_id, :http, transports, include_learned?, http_routing)

    {ws_cb, ws_rl} =
      candidate_gate(instance_id, :ws, transports, include_learned?, ws_routing)

    {%{http: http_cb, ws: ws_cb}, %{http: http_rl, ws: ws_rl}}
  end

  defp ws_instance_connected?(instance_id) do
    InstanceState.read_ws_status(instance_id).status == :connected
  end
end
