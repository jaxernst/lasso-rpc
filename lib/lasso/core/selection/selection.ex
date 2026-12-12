defmodule Lasso.RPC.Selection do
  @moduledoc """
  Unified provider selection module that handles all provider picking logic.

  This module provides a single interface for selecting providers across
  different protocols (HTTP vs WS) and fallback strategies. It uses
  CandidateListing for ETS-backed health-aware selection, then falls back to
  ConfigStore-based selection if the catalog is unavailable.

  Selection strategies:
  - Catalog-based (preferred): Uses CandidateListing health and performance data
  - Config-based (fallback): Uses static configuration priority ordering

  This eliminates the need for channels/controllers to load configuration
  or directly manage provider selection logic.
  """

  require Logger
  require Lasso.RPC.Selection.ReplayProbe, as: ReplayProbe

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.{CandidateListing, Catalog}

  alias Lasso.RPC.{
    AttemptProjection,
    Channel,
    HistoryFrom,
    RoutingEvidence,
    RoutingPlan,
    Selection.CandidateCursor,
    SelectionFilters,
    TransportRegistry
  }

  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.HeadSuitability
  alias Lasso.RPC.Strategies.LoadBalanced
  alias Lasso.RPC.Strategies.Registry, as: StrategyRegistry
  alias LassoCore.Rank
  # Selection should be transport-policy agnostic. Transport constraints
  # should be provided by the caller via opts.

  @doc """
  Picks the best provider using simple parameters.

  Options:
  - :params => [term()] (RPC params for request analysis, default [])
  - :strategy => :fastest | :priority | :load_balanced | :balanced_fast (default :load_balanced)
  - :protocol => :http | :ws | :both (default :both)
  - :exclude => [provider_id] (default [])
  - :include_half_open => boolean (default false)
  - :timeout => ms (default 30_000)

  Returns {:ok, provider_id} or {:error, reason}
  """
  @spec select_provider(String.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def select_provider(profile, chain_id, method, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and is_binary(method) do
    params = Keyword.get(opts, :params, [])

    selection_opts = %{
      profile_admission:
        Keyword.get_lazy(opts, :profile_admission, fn ->
          ConfigStore.profile_admission(profile)
        end),
      strategy: Keyword.get(opts, :strategy, :load_balanced),
      protocol: Keyword.get(opts, :protocol, :both),
      exclude: Keyword.get(opts, :exclude, []),
      include_half_open: Keyword.get(opts, :include_half_open, false),
      timeout: Keyword.get(opts, :timeout, 30_000),
      requires_subscribe_new_heads: Keyword.get(opts, :requires_subscribe_new_heads, false),
      request_origin: Keyword.get(opts, :request_origin, :client)
    }

    select_provider_from_plan(profile, chain_id, method, params, selection_opts)
  end

  # Private implementation

  defp select_provider_from_plan(profile, chain_id, method, params, selection_opts) do
    case capture_selection_snapshot(profile, chain_id, method, Map.to_list(selection_opts)) do
      {:ok, snapshot, plan} ->
        do_select_provider(snapshot, plan, method, params, selection_opts)

      {:unavailable, _} ->
        {:error, :no_providers_available}
    end
  end

  defp do_select_provider(snapshot, plan, method, params, selection_opts) do
    filters =
      build_selection_filters(
        plan,
        method,
        params,
        selection_opts.exclude,
        selection_opts.protocol,
        include_half_open: selection_opts.include_half_open,
        requires_subscribe_new_heads: selection_opts.requires_subscribe_new_heads,
        workload_key: Workload.for_request(selection_opts.request_origin, method)
      )

    candidates = CandidateListing.list_routing_candidates_from_plan(plan, filters)

    case candidates do
      [] ->
        {:error, :no_providers_available}

      _ ->
        strategy_mod = StrategyRegistry.resolve(selection_opts.strategy)

        prepared_ctx =
          strategy_mod.prepare_context(
            plan.profile,
            plan.chain_id,
            method,
            selection_opts.timeout
          )
          |> Map.put(:workload_key, Workload.for_request(selection_opts.request_origin, method))
          |> enrich_strategy_context(candidates, plan, strategy_mod)

        channels =
          candidates
          |> Enum.flat_map(fn %{transports: available_transports} = candidate ->
            transports =
              Enum.filter(
                available_transports,
                &(&1 in transports_to_check(selection_opts.protocol))
              )

            Enum.flat_map(transports, fn t ->
              case TransportRegistry.get_channel_from_plan(plan, candidate, t, method) do
                {:ok, ch} -> [ch]
                _ -> []
              end
            end)
          end)

        ordered =
          channels
          |> strategy_mod.rank_channels(method, prepared_ctx, plan.profile, plan.chain_id)
          |> then(&RoutingPlan.route_first(plan, &1, fn channel -> channel.provider_id end))

        case {selection_snapshot_current?(snapshot, candidates), List.first(ordered)} do
          {true, %Channel{provider_id: pid}} ->
            {:ok, pid}

          _ ->
            {:error, :no_providers_available}
        end
    end
  end

  # Strategy resolution moved to StrategyRegistry for DRY pluggability.

  @doc """
  Selects the best channels for a method across all available transports.

  Considers provider capabilities,
  health, and performance metrics to return ordered candidate channels.

  Options:
  - :strategy => :fastest | :priority | :load_balanced | :balanced_fast
  - :transport => :http | :ws | :both (default :both)
  - :exclude => [provider_id]
  - :limit => integer (maximum channels to return)
  - :include_half_open => boolean (default true) - include providers with half-open circuits (deprioritized after closed)

  Returns a list of Channel structs ordered by strategy preference.
  """
  @spec select_channels(String.t(), pos_integer(), String.t(), keyword()) :: [Channel.t()]
  def select_channels(profile, chain_id, method, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and is_binary(method) do
    case capture_selection_snapshot(profile, chain_id, method, opts) do
      {:ok, snapshot, plan} ->
        select_channels_from_plan(snapshot, plan, method, opts)

      {:unavailable, _} ->
        []
    end
  end

  @doc "Returns an incremental cursor for static strategies and an eager list otherwise."
  @spec select_channel_candidates(String.t(), pos_integer(), String.t(), keyword()) ::
          [Channel.t()] | CandidateCursor.t() | {:unavailable, map()}
  def select_channel_candidates(profile, chain_id, method, opts)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and is_binary(method) do
    case capture_selection_snapshot(profile, chain_id, method, opts) do
      {:ok, _, _} = capture ->
        case Keyword.get(opts, :strategy, :load_balanced) do
          strategy when strategy in [:priority, :load_balanced] ->
            {:ok, snapshot, plan} = capture
            CandidateCursor.new(snapshot, plan, method, opts)

          _strategy ->
            select_channel_candidates_from_phase(
              capture,
              method,
              opts,
              capture_phase(capture, method, opts)
            )
        end

      {:unavailable, _} = failure ->
        failure
    end
  end

  @doc false
  @spec select_channel_candidates_from_phase(tuple(), String.t(), keyword(), tuple()) ::
          [Channel.t()] | CandidateCursor.t()
  def select_channel_candidates_from_phase(
        {:ok, snapshot, plan} = capture,
        method,
        opts,
        {transport, workload_key, filters, head_snapshot} = phase
      ) do
    strategy = Keyword.get(opts, :strategy, :load_balanced)
    strategy_mod = StrategyRegistry.resolve(strategy)

    case {strategy, strategy_mod} do
      {strategy, _module} when strategy in [:priority, :load_balanced] ->
        CandidateCursor.new(snapshot, plan, method, opts, transport, filters, head_snapshot)

      {strategy, module}
      when {strategy, module} in [
             {:fastest, Lasso.RPC.Strategies.Fastest},
             {:balanced_fast, Lasso.RPC.Strategies.BalancedFast}
           ] ->
        ranked_cursor(
          snapshot,
          plan,
          method,
          Keyword.put(opts, :head_suitability, filters.head_suitability),
          strategy_mod,
          workload_key,
          filters,
          head_snapshot
        )

      _custom_or_unknown ->
        ReplayProbe.note({:path, :eager})
        select_channels_from_phase(capture, method, opts, phase)
    end
  end

  @doc "Selects eligible channels from one captured publication plan."
  @spec select_channels_from_plan(RoutingPlan.t(), String.t(), keyword()) :: [Channel.t()]
  def select_channels_from_plan(%RoutingPlan{} = plan, method, opts) do
    case Catalog.snapshot() do
      %{generation: generation, publication: publication} ->
        select_channels_from_plan(
          %{generation: generation, publication: publication},
          plan,
          method,
          opts
        )

      nil ->
        []
    end
  end

  defp select_channels_from_plan(snapshot, %RoutingPlan{} = plan, method, opts) do
    capture = {:ok, snapshot, plan}
    select_channels_from_phase(capture, method, opts, capture_phase(capture, method, opts))
  end

  @doc false
  @spec capture_phase(tuple(), String.t(), keyword()) :: tuple()
  def capture_phase({:ok, _, plan}, method, opts), do: routing_inputs(plan, method, opts)

  @doc false
  @spec select_channels_from_phase(tuple(), String.t(), keyword(), tuple()) :: [Channel.t()]
  def select_channels_from_phase(
        {:ok, snapshot, %RoutingPlan{} = plan},
        method,
        opts,
        {transport, workload_key, filters, _head_snapshot}
      ) do
    strategy = Keyword.get(opts, :strategy, :load_balanced)
    limit = Keyword.get(opts, :limit, 1000)
    provider_candidates = candidates_from_inputs(plan, filters, :captured_gates)

    head = filters.head_suitability

    # Build channel candidates via TransportRegistry (enforces channel-level health/capabilities)
    # Map provider list into channels, lazily opening as needed
    channels =
      provider_candidates
      |> Enum.flat_map(
        &build_provider_channels(&1, transport, plan, method, Keyword.get(opts, :deadline_us))
      )
      |> Enum.reject(&is_nil/1)

    # Filter channels by method capability (adapter-based filtering)
    capable_channels =
      case Lasso.RPC.Providers.AdapterFilter.filter_channels(channels, method) do
        {:ok, capable, filtered} ->
          if filtered != [] do
            Logger.debug(
              "Filtered #{length(filtered)} channels for #{method}: #{inspect(Enum.map(filtered, & &1.provider_id))}"
            )
          end

          capable
      end

    final_channels =
      order_capable_channels(
        capable_channels,
        provider_candidates,
        strategy,
        method,
        plan,
        Keyword.get(opts, :timeout, 30_000),
        workload_key,
        Keyword.merge(opts, head_suitability: head, history: filters.history)
      )

    if selection_snapshot_current?(snapshot, provider_candidates),
      do: Enum.take(final_channels, limit),
      else: []
  end

  defp routing_inputs(plan, method, opts) do
    transport = Keyword.get(opts, :transport, :both)
    workload_key = Workload.for_request(Keyword.get(opts, :request_origin, :client), method)

    pool_protocol =
      case transport do
        :http -> :http
        :ws -> :ws
        _ -> nil
      end

    head_snapshot = get_head_snapshot(plan)

    pool_filters =
      SelectionFilters.for_phase(plan, method, head_snapshot, opts,
        protocol: pool_protocol,
        exclude: Keyword.get(opts, :exclude, []),
        include_half_open: Keyword.get(opts, :include_half_open, true),
        requires_subscribe_new_heads: Keyword.get(opts, :requires_subscribe_new_heads, false),
        workload_key: workload_key
      )

    {transport, workload_key, pool_filters, head_snapshot}
  end

  defp candidates_from_inputs(plan, filters, gate_mode) do
    case gate_mode do
      :deferred_gates ->
        CandidateListing.list_rankable_candidates_from_plan(plan, filters)

      :captured_gates ->
        CandidateListing.list_routing_candidates_from_plan(plan, filters)
    end
  end

  defp ranked_cursor(
         snapshot,
         plan,
         method,
         opts,
         strategy_mod,
         workload_key,
         filters,
         head_snapshot
       ) do
    candidates = candidates_from_inputs(plan, filters, :deferred_gates)

    entries =
      for candidate <- candidates, transport <- candidate.transports do
        {ranking_channel(plan, candidate, transport), candidate, transport}
      end

    entries_by_key =
      Map.new(entries, fn {channel, candidate, transport} ->
        {{channel.instance_id, transport}, {:ranked, candidate, transport}}
      end)

    ranked =
      entries
      |> Enum.map(&elem(&1, 0))
      |> filter_capable_channels(method)
      |> rank_capable_channels(
        candidates,
        Keyword.fetch!(opts, :strategy),
        method,
        plan,
        Keyword.get(opts, :timeout, 30_000),
        workload_key,
        strategy_mod
      )

    CandidateCursor.new_ranked(
      snapshot,
      plan,
      method,
      opts,
      ranked,
      entries_by_key,
      filters,
      head_snapshot
    )
  end

  defp ranking_channel(plan, candidate, transport) do
    %Channel{
      profile: plan.profile,
      chain_id: plan.chain_id,
      provider_id: candidate.id,
      instance_id: candidate.instance_id,
      route_generation: plan.generation,
      transport: transport,
      raw_channel: nil,
      transport_module: nil,
      capabilities: nil,
      learning_subject: nil,
      provider_capabilities: Map.get(candidate.config, :capabilities)
    }
  end

  defp filter_capable_channels(channels, method) do
    case Lasso.RPC.Providers.AdapterFilter.filter_channels(channels, method) do
      {:ok, capable, filtered} ->
        if filtered != [] do
          Logger.debug(
            "Filtered #{length(filtered)} channels for #{method}: #{inspect(Enum.map(filtered, & &1.provider_id))}"
          )
        end

        capable
    end
  end

  defp order_capable_channels(
         [channel],
         candidates,
         strategy,
         _method,
         plan,
         _timeout,
         workload_key,
         _opts
       )
       when strategy in [:fastest, :priority, :load_balanced, :balanced_fast] do
    maybe_record_single_channel_degradation(channel, candidates, strategy, plan, workload_key)
    [channel]
  end

  defp order_capable_channels(
         channels,
         candidates,
         strategy,
         method,
         plan,
         timeout,
         workload_key,
         opts
       ) do
    circuit_state_map =
      candidates
      |> Enum.flat_map(fn %{id: provider_id} = candidate ->
        circuit_state = Map.get(candidate, :circuit_state, %{})

        [
          {{provider_id, :http}, Map.get(circuit_state, :http, :closed)},
          {{provider_id, :ws}, Map.get(circuit_state, :ws, :closed)}
        ]
      end)
      |> Map.new()

    rate_limit_map =
      Map.new(candidates, fn %{id: id, rate_limited: rate_limited} ->
        {id, rate_limited}
      end)

    strategy_mod = StrategyRegistry.resolve(strategy)

    {ordered_channels, _hedge} =
      rank_capable_channels(
        channels,
        candidates,
        strategy,
        method,
        plan,
        timeout,
        workload_key,
        strategy_mod
      )

    # A route's written order applies within each availability tier, as the cursor orders it,
    # so a listed provider that is rate limited or half open never leads a healthy one.
    ordered_channels = RoutingPlan.route_first(plan, ordered_channels, & &1.provider_id)
    head = Keyword.get(opts, :head_suitability)
    attempted = MapSet.new(Keyword.get(opts, :attempted_instances, []))
    # A registry override that resolves to load-balanced gets its fallback diversity too.
    load_balanced? = strategy_mod == LoadBalanced

    # Load-balanced diversity orders within each suitability class, as the
    # cursor does within each tier bucket, so it never lifts a deferred route.
    history = Keyword.get(opts, :history)

    finite =
      if match?({_resource, :hash}, history) do
        for provider <- candidates,
            HistoryFrom.defer_hash?(provider.history_from, history),
            into: MapSet.new(),
            do: provider.id
      end

    tier_channels(ordered_channels, circuit_state_map, rate_limit_map, fn tier, seen ->
      seen = if load_balanced?, do: MapSet.union(seen, attempted), else: seen

      tier
      |> Enum.map(fn channel ->
        class = HeadSuitability.class(head, {channel.instance_id, channel.transport})
        deferred? = not is_nil(finite) and MapSet.member?(finite, channel.provider_id)
        {channel, class, deferred?}
      end)
      |> Rank.precedence_groups()
      |> Enum.flat_map_reduce(seen, &order_class_group(&1, load_balanced?, method, &2))
    end)
  end

  defp order_class_group(group, true, method, seen) do
    ordered = LoadBalanced.order_fallbacks(group, method, seen)
    {ordered, Enum.reduce(ordered, seen, &MapSet.put(&2, &1.instance_id))}
  end

  defp order_class_group(group, false, _method, seen), do: {group, seen}

  defp rank_capable_channels(
         [channel],
         candidates,
         strategy,
         _method,
         plan,
         _timeout,
         workload_key,
         _strategy_mod
       )
       when strategy in [:fastest, :priority, :load_balanced, :balanced_fast] do
    maybe_record_single_channel_degradation(channel, candidates, strategy, plan, workload_key)
    {[channel], nil}
  end

  defp rank_capable_channels(
         channels,
         candidates,
         strategy,
         method,
         plan,
         timeout,
         workload_key,
         strategy_mod
       ) do
    prepared_ctx =
      strategy_mod.prepare_context(plan.profile, plan.chain_id, method, timeout)
      |> Map.put(:workload_key, workload_key)
      |> enrich_strategy_context(candidates, plan, strategy_mod)

    if Enum.any?(candidates, & &1.learned_feedback_degraded?) and
         strategy in [:fastest, :balanced_fast] do
      entries = Enum.map(channels, &{&1, &1.provider_id, &1.transport})
      {ReplayProbe.rank(:by_name, [entries]), nil}
    else
      ranked =
        strategy_mod.rank_channels(
          channels,
          method,
          prepared_ctx,
          plan.profile,
          plan.chain_id
        )

      {ranked, hedge_target(strategy_mod, ranked, prepared_ctx)}
    end
  end

  defp hedge_target(strategy_mod, ranked, ctx) do
    if function_exported?(strategy_mod, :hedge_target, 2),
      do: strategy_mod.hedge_target(ranked, ctx)
  end

  defp maybe_record_single_channel_degradation(
         _channel,
         _candidates,
         strategy,
         _plan,
         _workload_key
       )
       when strategy in [:priority, :load_balanced],
       do: :ok

  defp maybe_record_single_channel_degradation(
         channel,
         candidates,
         strategy,
         plan,
         workload_key
       ) do
    if Enum.any?(candidates, & &1.learned_feedback_degraded?) do
      :ok
    else
      summary =
        candidates
        |> Enum.find(&(&1.instance_id == channel.instance_id))
        |> single_channel_summary(channel, plan, workload_key)

      if RoutingEvidence.qualified?(summary) do
        :ok
      else
        RoutingEvidence.emit_availability_degradation(
          plan.profile,
          strategy,
          plan.chain_id,
          workload_key,
          1
        )
      end
    end
  end

  defp single_channel_summary(nil, _channel, _plan, _workload_key), do: nil

  defp single_channel_summary(candidate, channel, plan, workload_key) do
    scope = AttemptProjection.scope_state(plan.profile, plan.chain_id, plan.generation)

    AttemptProjection.summarize_route_bounded(
      scope,
      Map.get(candidate.routing_states, channel.transport),
      candidate.instance_id,
      candidate.routing_instance_id,
      channel.transport,
      plan.chain_id,
      workload_key
    )
  end

  @doc """
  Selects the best channel for a specific provider and transport combination.

  Returns {:ok, channel} or {:error, reason}.
  """
  @spec select_provider_channel(String.t(), pos_integer(), String.t(), :http | :ws, keyword()) ::
          {:ok, Channel.t()} | {:error, term()}
  def select_provider_channel(profile, chain_id, provider_id, transport, opts \\ [])
      when is_integer(chain_id) and chain_id > 0 do
    TransportRegistry.get_channel(profile, chain_id, provider_id, transport, opts)
  end

  ## Private Functions

  @doc "Orders channels into circuit and rate-limit availability tiers."
  @spec tier_channels([Channel.t()], map(), map()) :: [Channel.t()]
  def tier_channels(channels, circuit_state_map, rate_limit_map) do
    tier_channels(channels, circuit_state_map, rate_limit_map, fn tier, seen -> {tier, seen} end)
  end

  defp tier_channels(channels, circuit_state_map, rate_limit_map, order_tier) do
    {tiers, _seen} =
      channels
      |> Enum.map(fn channel ->
        circuit_state =
          Map.get(circuit_state_map, {channel.provider_id, channel.transport}, :closed)

        rate_limited =
          rate_limit_map
          |> Map.get(channel.provider_id, %{http: false, ws: false})
          |> Map.get(channel.transport, false)

        {channel, circuit_state, rate_limited}
      end)
      |> Rank.tiers()
      |> Enum.map_reduce(MapSet.new(), order_tier)

    List.flatten(tiers)
  end

  # Channel building helpers

  defp build_provider_channels(
         %{transports: available_transports} = candidate,
         transport,
         plan,
         method,
         deadline_us
       ) do
    transport
    |> transports_to_check()
    |> Enum.filter(&(&1 in available_transports))
    |> Enum.flat_map(fn t ->
      fetch_channel(plan, candidate, t, method, deadline_us)
    end)
  end

  defp transports_to_check(:http), do: [:http]
  defp transports_to_check(:ws), do: [:ws]
  defp transports_to_check(_), do: [:http, :ws]

  defp fetch_channel(plan, candidate, transport, method, deadline_us) do
    case TransportRegistry.get_channel_from_plan(plan, candidate, transport, method, deadline_us) do
      {:ok, channel} -> [channel]
      _ -> []
    end
  end

  @spec capture(String.t(), pos_integer(), ConfigStore.profile_admission() | :unknown) :: tuple()
  def capture(profile, chain_id, admission) do
    capture_plan(Catalog.snapshot(), profile, chain_id, admission)
  end

  defp capture_plan(
         %{generation: generation, publication: publication} = snapshot,
         profile,
         chain_id,
         admission
       ) do
    case Catalog.get_routing_plan(snapshot, profile, chain_id) do
      {:ok, %RoutingPlan{generation: ^generation, scope: scope} = plan}
      when admission == {profile, scope} ->
        {:ok, captured(snapshot, generation, publication), plan}

      {:ok, %RoutingPlan{generation: ^generation}} ->
        selection_unavailable(snapshot, :profile_not_found)

      {:ok, _} ->
        selection_unavailable(snapshot, :plan_generation_mismatch)

      {:error, :not_found} ->
        case admission do
          {^profile, scope} ->
            case ConfigStore.get_profile(snapshot, profile, scope) do
              {:ok, _} -> selection_unavailable(snapshot, :plan_unavailable)
              {:error, :not_found} -> selection_unavailable(snapshot, :profile_not_found)
            end

          :unknown ->
            selection_unavailable(snapshot, :plan_unavailable)
        end
    end
  end

  defp capture_plan(nil, _profile, _chain_id, {_, _}),
    do: selection_unavailable(nil, :profile_not_found)

  defp capture_plan(nil, _profile, _chain_id, :unknown),
    do: selection_unavailable(nil, :unavailable)

  defp captured(snapshot, generation, publication),
    do: %{generation: generation, publication: publication, projection: snapshot[:projection]}

  @doc "The host projection of the publication a capture holds."
  @spec projection(tuple() | nil) :: term()
  def projection({:ok, %{projection: projection}, _plan}),
    do: Lasso.Fleet.Projection.value(projection)

  def projection(_capture), do: nil

  @doc "Whether a capture holds a host projection."
  @spec projected?(tuple() | nil) :: boolean()
  def projected?({:ok, %{projection: projection}, _plan}), do: projection != nil
  def projected?(_capture), do: false

  @doc """
  Whether work admitted under `capture` may reach `instance_id` with that capture's
  projection: always without a host projection, otherwise only when the capture holds it.
  """
  @spec admits?(tuple() | nil, String.t()) :: boolean()
  def admits?({:ok, %{projection: projection}, plan}, instance_id) when projection != nil,
    do: Enum.any?(plan.providers, &(&1.instance_id == instance_id))

  def admits?(_capture, _instance_id), do: true

  @doc "Narrows a capture to the providers one request for `method` of `class` may reach."
  @spec route(tuple(), String.t(), atom() | nil) :: tuple()
  def route(capture, method, class \\ nil)

  def route({:ok, snapshot, plan}, method, class),
    do: {:ok, snapshot, RoutingPlan.for_request(plan, method, class)}

  def route({:unavailable, _} = unavailable, _method, _class), do: unavailable

  @doc "Narrows a capture to the providers one source may use for every method in `methods`."
  @spec route_all(tuple(), [String.t(), ...]) :: tuple()
  def route_all({:ok, snapshot, plan}, methods),
    do: {:ok, snapshot, RoutingPlan.for_requests(plan, methods)}

  def route_all({:unavailable, _} = unavailable, _methods), do: unavailable

  @doc "Narrows a capture to the chain's general pool, which serves requests no route covers."
  @spec general_pool(tuple()) :: tuple()
  def general_pool({:ok, snapshot, plan}), do: {:ok, snapshot, RoutingPlan.general_pool(plan)}
  def general_pool({:unavailable, _} = unavailable), do: unavailable

  @doc "The captured request's route, as response and error metadata; nil when unrouted."
  @spec route_metadata(tuple() | nil) :: map() | nil
  def route_metadata({:ok, _, plan}), do: RoutingPlan.route_metadata(plan)
  def route_metadata(_), do: nil

  @spec providers(tuple()) :: [map()]
  def providers({:ok, _, plan}), do: plan.providers
  def providers(_capture), do: []

  @spec provider(tuple(), String.t()) :: tuple()
  def provider(capture, provider_id) do
    with {:ok, snapshot, plan} <- capture,
         provider when not is_nil(provider) <- Enum.find(plan.providers, &(&1.id == provider_id)) do
      {:ok, snapshot, provider, provider.config}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  The channel a captured provider serves over `transport`, bound to the capture's provider
  config, instance and generation. `opts` may carry a `:deadline_us`.
  """
  @spec channel(tuple(), String.t(), :http | :ws, keyword()) ::
          {:ok, Channel.t()} | {:error, term()}
  def channel(capture, provider_id, transport, opts \\ []) do
    with {:ok, _snapshot, plan} <- capture,
         %{transports: transports} = provider <-
           Enum.find(plan.providers, &(&1.id == provider_id)) || {:error, :not_found},
         true <- transport in transports || {:error, :transport_unavailable} do
      TransportRegistry.get_channel(
        plan.profile,
        plan.chain_id,
        provider_id,
        transport,
        Keyword.take(opts, [:deadline_us]) ++
          [
            provider_config: provider.config,
            instance_id: provider.instance_id,
            route_generation: plan.generation
          ]
      )
    else
      {:unavailable, _} -> {:error, :not_found}
      error -> error
    end
  end

  defp capture_selection_snapshot(profile, chain_id, method, opts) do
    Keyword.get(opts, :captured_selection) ||
      capture_selection(profile, chain_id, method, opts)
  end

  defp capture_selection(profile, chain_id, method, opts) do
    admission =
      Keyword.get_lazy(opts, :profile_admission, fn -> ConfigStore.profile_admission(profile) end)

    route(capture(profile, chain_id, admission), method)
  end

  defp selection_unavailable(snapshot, reason) do
    {:unavailable,
     %{
       catalog_generation: snapshot && snapshot.generation,
       config_generation: Lasso.Config.ConfigStore.route_generation(),
       catalog_status: reason
     }}
  end

  defp selection_snapshot_current?(snapshot, candidates) do
    Catalog.publication() == snapshot.publication and
      Enum.all?(candidates, &(&1.route_generation == snapshot.generation))
  end

  @doc false
  @spec history_requirement(RoutingPlan.t(), LassoCore.Analysis.block_facts(), String.t()) ::
          tuple() | nil
  def history_requirement(%RoutingPlan{} = plan, facts, method) do
    case HistoryFrom.request(facts, method, nil) do
      {resource, height, nil} ->
        snapshot = get_head_snapshot(plan)
        head = HeadSnapshot.declared_history_height(snapshot, System.system_time(:millisecond))
        {resource, height, head}

      other ->
        other
    end
  end

  defp get_head_snapshot(%RoutingPlan{} = plan) do
    case BlockSyncRegistry.get_head_snapshot(
           plan.head_scope,
           plan.generation,
           System.system_time(:millisecond)
         ) do
      {:ok, %HeadSnapshot{} = snapshot} -> snapshot
      {:error, _reason} -> :unavailable
    end
  end

  defp build_selection_filters(plan, method, params, exclude, protocol, opts) do
    SelectionFilters.for_phase(
      plan,
      method,
      get_head_snapshot(plan),
      Keyword.put(opts, :params, params),
      exclude: exclude,
      protocol: protocol,
      include_half_open: Keyword.get(opts, :include_half_open, false),
      requires_subscribe_new_heads: Keyword.get(opts, :requires_subscribe_new_heads, false),
      workload_key: Keyword.get(opts, :workload_key, :client)
    )
  end

  defp enrich_strategy_context(
         ctx,
         _candidates,
         %RoutingPlan{} = plan,
         Lasso.RPC.Strategies.Priority
       ) do
    %{ctx | provider_priorities: plan.provider_priorities}
  end

  defp enrich_strategy_context(
         ctx,
         _candidates,
         %RoutingPlan{},
         Lasso.RPC.Strategies.LoadBalanced
       ),
       do: ctx

  defp enrich_strategy_context(ctx, candidates, %RoutingPlan{} = plan, _strategy_mod) do
    scope = AttemptProjection.scope_state(plan.profile, plan.chain_id, plan.generation)

    summaries =
      Enum.reduce(candidates, %{}, fn candidate, acc ->
        Enum.reduce(candidate.transports, acc, fn transport, route_acc ->
          row = Map.get(candidate.routing_states, transport)

          summary =
            AttemptProjection.summarize_route_bounded(
              scope,
              row,
              candidate.instance_id,
              candidate.routing_instance_id,
              transport,
              plan.chain_id,
              ctx.workload_key
            )

          Map.put(route_acc, {candidate.instance_id, transport}, summary)
        end)
      end)

    %{ctx | routing_summaries: summaries, provider_priorities: plan.provider_priorities}
  end
end
