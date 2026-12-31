defmodule Lasso.RPC.ProviderKnowledge.Effects do
  @moduledoc "Bounded candidate deferral at the descriptor ordering seam."

  alias Lasso.Config.ProfileId
  alias Lasso.RPC.BoundedIdentifier
  alias Lasso.RPC.LogEvidence.Proofs
  alias Lasso.RPC.ProviderKnowledge
  alias Lasso.RPC.ProviderKnowledge.Decision
  alias Lasso.RPC.ProviderKnowledge.Learners.HistoricalDepth
  alias Lasso.RPC.Selection.HeadSuitability
  alias Lasso.RPC.TransportRegistry
  require Lasso.RPC.Selection.ReplayProbe, as: ReplayProbe

  @kinds [:method_refusal, :span_limit, :historical_depth]
  @max_head_evidence 2
  @custom_class "u_*"

  @type mode :: :off | :shadow | :on

  @doc "Resolves a serving effect's mode for a profile, falling back to the global mode."
  @spec mode(atom(), String.t()) :: mode()
  def mode(:quota_exhaustion, profile),
    do: resolve(:quota_exhaustion, profile, [:off, :shadow], &global_mode/1)

  def mode(kind, profile) when kind in [:failure_rate_deferral | @kinds],
    do: resolve(kind, profile, [:off, :on], &global_mode/1)

  defp resolve(kind, profile, allowed, global_fun) do
    override = profile_override(kind, profile)

    if override in allowed, do: override, else: valid(global_fun.(kind), allowed)
  end

  defp global_mode(kind) do
    default =
      if kind in [:method_refusal, :span_limit, :historical_depth, :failure_rate_deferral],
        do: :on,
        else: :off

    Application.get_env(:lasso, :provider_knowledge_effect_modes, %{}) |> Map.get(kind, default)
  end

  defp valid(value, allowed), do: if(value in allowed, do: value, else: :off)

  @doc """
  The configured mode for one kind and profile: the profile's own entry, then
  the `u_*` entry for any Custom profile, otherwise nil.
  """
  @spec profile_override(atom(), String.t() | nil) :: atom() | nil
  def profile_override(kind, profile) do
    overrides = Application.get_env(:lasso, :provider_knowledge_profile_modes, %{})

    case overrides |> Map.get(profile, %{}) |> Map.get(kind) do
      nil -> if custom_profile?(profile), do: get_in(overrides, [@custom_class, kind])
      mode -> mode
    end
  end

  defp custom_profile?(profile),
    do: is_binary(profile) and profile != @custom_class and ProfileId.user?(profile)

  @doc "Bounded routing cohort, independent of a provider's sharing scope."
  @spec cohort(binary()) :: :public | :premium | :custom | :other
  def cohort(profile) do
    case profile do
      "public" -> :public
      "public-safe" -> :public
      "premium" -> :premium
      profile -> if(ProfileId.user?(profile), do: :custom, else: :other)
    end
  end

  @doc """
  Orders one batch of descriptors by head suitability and learned deferral in
  one precedence step, and captures the decisions that changed it.

  Routes deferred by neither come first, head class 0 before class 1. Routes
  with head evidence against suitability or an `on`-mode learned deferral
  follow; the returned set names them so they can wait behind the rest of their
  availability tier. Shadow-mode effects never change the order.
  """
  @spec order_with_decision(list(), term(), binary(), map(), (list() -> tuple())) ::
          {list(), MapSet.t(HeadSuitability.route()), [map()]}
  def order_with_decision([], _plan, _method, _context, _precedence), do: {[], MapSet.new(), []}

  def order_with_decision(descriptors, plan, method, context, precedence) do
    historical_mode = mode(:historical_depth, plan.profile)
    head = Map.get(context, :head_suitability)

    method_refusal? = mode(:method_refusal, plan.profile) == :on
    span_limit? = method == "eth_getLogs" and mode(:span_limit, plan.profile) == :on

    historical? =
      historical_mode == :on and not is_nil(Map.get(context, :historical_resource)) and
        (is_integer(Map.get(context, :historical_age)) or
           match?({_, _}, Map.get(context, :historical_height)))

    {predictions, learned} =
      Enum.map(descriptors, fn descriptor ->
        scope =
          if method_refusal? or span_limit? or historical?,
            do: effect_scope(descriptor, plan, method, context)

        hint = if historical?, do: historical_prediction(descriptor, scope, context)

        {hint,
         proof_deferral(descriptor, plan, method) ||
           descriptor_deferral(
             descriptor,
             scope,
             hint,
             method,
             context,
             method_refusal?,
             span_limit?
           )}
      end)
      |> Enum.unzip()

    rows =
      Enum.zip_with(descriptors, learned, fn descriptor, deferral ->
        {class, verdict, reason} = HeadSuitability.classify(head, Decision.route(descriptor))
        {descriptor, class, deferral, {verdict, reason}}
      end)

    history = Map.get(context, :history)
    hash? = match?({_resource, :hash}, history)

    entries =
      Enum.map(rows, fn {descriptor, class, deferral, _verdict} ->
        {descriptor, class,
         is_map(deferral) or (hash? and defer_history_hash?(descriptor, history))}
      end)

    ReplayProbe.note({:rank, :precedence, ReplayProbe.rank_inputs(:precedence, [entries])})
    {applied, deferred, head_only} = precedence.(entries)

    deferred = for descriptor <- deferred, into: MapSet.new(), do: Decision.route(descriptor)
    order = %{baseline: descriptors, applied: applied}

    if Enum.any?(learned, &is_map/1) do
      Lasso.RPC.ProviderKnowledge.AppliedEffects.record(plan.profile, head_only, applied, learned)
    end

    decisions =
      (capability_decisions(learned, plan, method, context, order) ++
         [
           historical_decision(predictions, historical_mode, plan, method, context, order),
           quota_decision(plan, method, context, order),
           head_decision(head, rows, plan, order)
         ])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Decision.capture/1)

    {applied, deferred, decisions}
  end

  defp defer_history_hash?(descriptor, history) do
    {provider, _transport} = route(descriptor)
    Lasso.RPC.HistoryFrom.defer_hash?(Map.get(provider, :history_from, %{}), history)
  end

  # A provider that served logs its block's receipts contradict goes last for logs, never away.
  defp proof_deferral(descriptor, plan, "eth_getLogs") do
    {provider, _transport} = route(descriptor)

    if Proofs.defers?(plan, provider.instance_id),
      do: deferral(descriptor, :contradicted_logs, :logs)
  end

  defp proof_deferral(_descriptor, _plan, _method), do: nil

  defp descriptor_deferral(descriptor, _scope, hint, _method, context, _refusal?, _span?)
       when is_map(hint),
       do: deferral(descriptor, :historical_depth, context.historical_resource)

  defp descriptor_deferral(_descriptor, nil, _hint, _method, _context, _refusal?, _span?), do: nil

  defp descriptor_deferral(descriptor, scope, _hint, method, context, refusal?, span?) do
    cond do
      refusal? and learned_method_refusal?(scope, method) ->
        deferral(descriptor, :method_refusal, BoundedIdentifier.encode(method))

      span? and span_limited?(scope, method, context) ->
        deferral(descriptor, :span_limit, :logs)

      true ->
        nil
    end
  end

  defp deferral(descriptor, kind, dimension),
    do: %{route: Decision.route(descriptor), kind: kind, dimension: dimension}

  defp capability_decisions(deferrals, plan, method, context, order) do
    for kind <- [:method_refusal, :span_limit],
        hints = Enum.filter(deferrals, &(is_map(&1) and &1.kind == kind)),
        hints != [] do
      deferred_routes = MapSet.new(hints, & &1.route)

      proposed =
        Enum.sort_by(order.baseline, &MapSet.member?(deferred_routes, Decision.route(&1)))

      %{
        kind: kind,
        mode: :on,
        origin_profile: plan.profile,
        budget_result: :no_extra_dispatch,
        method: BoundedIdentifier.encode(method),
        partition: context.partition,
        hints: Enum.take(hints, 2),
        omitted_hints: max(length(hints) - 2, 0),
        order_scope: :materialized_candidates,
        orders: Decision.orders(order.baseline, proposed, order.applied)
      }
    end
  end

  defp historical_decision(predictions, historical_mode, plan, method, context, order) do
    hints = Enum.reject(predictions, &is_nil/1)

    if hints != [] do
      {ordinary, deferred} =
        order.baseline
        |> Enum.zip(predictions)
        |> Enum.split_with(&is_nil(elem(&1, 1)))

      %{
        kind: :historical_depth,
        mode: historical_mode,
        origin_profile: plan.profile,
        budget_result: :no_extra_dispatch,
        method: method,
        partition: context.partition,
        resource: context.historical_resource,
        request_age: context.historical_age,
        hints: Enum.take(hints, 2),
        omitted_hints: max(length(hints) - 2, 0),
        order_scope: :materialized_candidates,
        orders:
          Decision.orders(
            order.baseline,
            Enum.map(ordinary ++ deferred, &elem(&1, 0)),
            order.applied
          )
      }
    end
  end

  defp quota_decision(plan, method, context, order) do
    if mode(:quota_exhaustion, plan.profile) == :shadow do
      hints =
        for descriptor <- order.baseline,
            quota_prediction?(descriptor, plan, method, context),
            do: deferral(descriptor, :quota_exhaustion, :quota)

      if hints != [] do
        routes = MapSet.new(hints, & &1.route)
        proposed = Enum.sort_by(order.baseline, &MapSet.member?(routes, Decision.route(&1)))

        %{
          kind: :quota_exhaustion,
          mode: :shadow,
          origin_profile: plan.profile,
          budget_result: :no_extra_dispatch,
          method: BoundedIdentifier.encode(method),
          partition: context.partition,
          hints: Enum.take(hints, 2),
          omitted_hints: max(length(hints) - 2, 0),
          order_scope: :materialized_candidates,
          orders: Decision.orders(order.baseline, proposed, order.applied)
        }
      end
    end
  end

  defp quota_prediction?(descriptor, plan, _method, context) do
    {provider, transport} = route(descriptor)

    case TransportRegistry.learning_subject_for(
           plan.profile,
           plan.chain_id,
           transport,
           provider.config
         ) do
      %{id: subject} ->
        match?(
          {:ok, _},
          ProviderKnowledge.quota_exhaustion(%{
            subject: subject,
            profile: plan.profile,
            chain_id: plan.chain_id,
            partition: context.partition
          })
        )

      _ ->
        false
    end
  end

  # Recorded when head suitability moved a route relative to the order learned
  # deferral alone would apply. Routes are named by baseline position to stay
  # within the frame budget.
  defp head_decision(nil, _entries, _plan, _order), do: nil

  defp head_decision(head, entries, plan, order) do
    learned_only =
      entries
      |> Enum.sort_by(fn {_descriptor, _class, learned?, _verdict} -> is_map(learned?) end)
      |> Enum.map(&elem(&1, 0))

    if learned_only != order.applied do
      positions = Decision.route_positions(order.baseline)

      proposed =
        entries
        |> Enum.sort_by(fn {_descriptor, class, _learned?, _verdict} -> class end)
        |> Enum.map(&elem(&1, 0))

      evidence =
        for {descriptor, _class, _learned?, {verdict, reason}} <- entries,
            verdict != :supports do
          route = Decision.route(descriptor)

          {transport, observation} =
            HeadSuitability.judged_observation(head, route) || own_observation(head, route)

          round_lag = observation && observation.round_lag

          %{
            baseline_position: Map.get(positions, route),
            verdict: verdict,
            reason: reason,
            reached: HeadSuitability.reached?(head, route),
            observation_transport: transport,
            height: observation && observation.height,
            age_ms: observation && age_ms(head, observation.observed_at_ms),
            lag: round_lag && round_lag.lag,
            lag_age_ms: round_lag && age_ms(head, round_lag.measured_at_ms)
          }
        end
        |> Enum.sort_by(&(&1.verdict != :against))

      %{
        kind: :head_suitability,
        mode: :on,
        origin_profile: plan.profile,
        budget_result: :no_extra_dispatch,
        requirement: requirement_source(head.requirement),
        target_height: HeadSuitability.target_height(head),
        band: head.band,
        cadence: %{source: head.cadence.source, block_time_ms: head.cadence.block_time_ms},
        evidence: Enum.take(evidence, @max_head_evidence),
        omitted_evidence: max(length(evidence) - @max_head_evidence, 0),
        order_scope: :materialized_candidates,
        orders: Decision.orders(order.baseline, proposed, order.applied)
      }
    end
  end

  defp age_ms(head, at_ms), do: max(head.captured_at_ms - at_ms, 0)

  defp own_observation(head, {_instance, transport} = route) do
    case Map.get(head.evidence, route) do
      nil -> {nil, nil}
      own -> {transport, own}
    end
  end

  defp requirement_source({source, _height}), do: source
  defp requirement_source(:at_head), do: :at_head

  defp historical_prediction(
         descriptor,
         scope,
         %{historical_resource: resource, historical_age: age} = context
       )
       when is_map(scope) and not is_nil(resource) do
    case ProviderKnowledge.historical_depth(scope, resource) do
      {:ok, %{source: source} = hint} when source in [:local, :imported] ->
        if HistoricalDepth.unavailable?(hint, age, Map.get(context, :historical_height)) do
          hint
          |> Map.take([
            :source,
            :coordinate,
            :value,
            :epoch,
            :observed_at_ms,
            :expires_at_ms,
            :support
          ])
          |> Map.put(:route, Decision.route(descriptor))
        end

      _ ->
        nil
    end
  end

  defp historical_prediction(_descriptor, _scope, _context), do: nil

  @doc "Returns bounded quota predictions without changing route order."
  @spec shadow_proposals(list(), term(), binary(), map()) :: [map()]
  def shadow_proposals(descriptors, plan, method, context) when is_list(descriptors) do
    if mode(:quota_exhaustion, plan.profile) == :shadow do
      proposals =
        descriptors
        |> Enum.take(10)
        |> Enum.flat_map(fn descriptor ->
          {provider, transport} = route(descriptor)

          case TransportRegistry.learning_subject_for(
                 plan.profile,
                 plan.chain_id,
                 transport,
                 provider.config
               ) do
            %{id: subject, sharing_scope: sharing_scope} ->
              scope = %{
                subject: subject,
                profile: plan.profile,
                chain_id: plan.chain_id,
                method: method,
                partition: context.partition
              }

              if is_binary(Map.get(provider, :instance_id)) do
                [
                  %{
                    instance_id: provider.instance_id,
                    transport: transport,
                    kind: :quota_exhaustion,
                    predicted?: match?({:ok, _}, ProviderKnowledge.quota_exhaustion(scope)),
                    cohort: cohort(plan.profile),
                    profile_class: if(sharing_scope == :curated, do: :managed, else: :custom),
                    chain_id: plan.chain_id,
                    origin_profile: plan.profile,
                    partition: context.partition,
                    method: BoundedIdentifier.encode(method)
                  }
                ]
              else
                []
              end

            _ ->
              []
          end
        end)

      :ok = Lasso.RPC.ProviderKnowledge.ShadowAgreement.consider(proposals)
      Enum.filter(proposals, & &1.predicted?)
    else
      []
    end
  end

  def shadow_proposals(_descriptors, _plan, _method, _context), do: []

  defp effect_scope(descriptor, plan, method, context) do
    {provider, transport} = route(descriptor)

    subject =
      TransportRegistry.learning_subject_for(
        plan.profile,
        plan.chain_id,
        transport,
        provider.config
      )

    effect_scope(provider, subject, plan, method, context)
  end

  defp effect_scope(provider, %{id: _id} = subject, plan, method, context) do
    ProviderKnowledge.capability_scope(
      %{
        learning_subject: subject,
        profile: plan.profile,
        chain_id: plan.chain_id,
        history_from: Map.get(provider, :history_from, %{})
      },
      Map.get(provider.config, :capabilities),
      method
    )
    |> Map.merge(%{method: method, partition: context.partition, allow_learned?: true})
  end

  defp effect_scope(_provider, nil, _plan, _method, _context), do: nil

  @doc "Method refusal evidence shared by cursor and materialized-list admission."
  @spec method_refusal(map(), String.t(), term()) :: map() | nil
  def method_refusal(channel, method, partition) do
    scope =
      ProviderKnowledge.capability_scope(channel, channel.capabilities, method)
      |> Map.merge(%{partition: partition, allow_learned?: true})

    if mode(:method_refusal, channel.profile) == :on and learned_method_refusal?(scope, method),
      do: %{
        route: {channel.instance_id, channel.transport},
        kind: :method_refusal,
        dimension: BoundedIdentifier.encode(method)
      }
  end

  @doc "Whether live method evidence excludes this route."
  @spec method_refused?(map(), map(), map(), String.t(), map()) :: boolean()
  def method_refused?(provider, channel, plan, method, context) do
    mode(:method_refusal, plan.profile) == :on and
      case dispatch_scope(provider, channel, plan, method, context) do
        nil -> false
        scope -> learned_method_refusal?(scope, method)
      end
  end

  defp dispatch_scope(%{id: id} = provider, %{provider_id: id} = channel, plan, method, context),
    do: effect_scope(provider, channel.learning_subject, plan, method, context)

  defp dispatch_scope(provider, channel, plan, method, context),
    do: effect_scope({provider, channel.transport}, plan, method, context)

  defp learned_method_refusal?(scope, method) do
    case ProviderKnowledge.method_refusal(scope, method) do
      {:ok, %{source: source, value: true}} when source in [:local, :imported] -> true
      _ -> false
    end
  end

  defp span_limited?(scope, "eth_getLogs", %{span: span}) when is_integer(span) do
    case ProviderKnowledge.span_limit(scope, :logs) do
      {:ok, %{source: source, value: smallest_failure}}
      when source in [:local, :imported] and is_integer(smallest_failure) ->
        span >= smallest_failure

      _ ->
        false
    end
  end

  defp span_limited?(_scope, _method, _context), do: false

  defp route({:ranked, provider, transport}), do: {provider, transport}
  defp route({provider, transport}), do: {provider, transport}
end
