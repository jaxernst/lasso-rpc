defmodule Lasso.RPC.Selection.CandidateCursor do
  @moduledoc false

  require Lasso.RPC.Selection.ReplayProbe, as: ReplayProbe

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.MethodConstraints
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.{CandidateListing, Catalog, InstanceState}

  alias Lasso.RPC.{
    AttemptProjection,
    BoundedIdentifier,
    Channel,
    ExecutionEnvelope,
    HistoryFrom,
    RequestAnalysis,
    RequestFacts,
    RoutingPlan,
    SelectionFilters,
    TransportRegistry
  }

  alias Lasso.RPC.ProviderKnowledge.{Decision, Effects}
  alias Lasso.RPC.Providers.{AdapterFilter, Capabilities}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.{HeadSuitability, Ranking, SiblingLast}
  alias Lasso.RPC.Strategies.LoadBalanced

  # Each availability tier scans its ordinary routes before the routes deferred
  # by head suitability or a learned effect.
  @queue_keys for tier <- 1..4, bucket <- [:ordinary, :deferred], do: {tier, bucket}
  @empty_queues Map.new(@queue_keys, &{&1, :queue.new()})
  @replay_fields ReplayProbe.cursor_fields()

  @enforce_keys [
    :plan,
    :method,
    :filters,
    :head_snapshot,
    :learned_scope,
    :descriptors,
    :limit
  ]
  defstruct @enforce_keys ++
              [
                publication: nil,
                pinned: [],
                candidate_labels: [],
                channel_lookup: :open,
                deadline_us: nil,
                hedge: nil,
                effect_context: %{},
                learning_decision: nil,
                request_facts: nil,
                shadow_proposals: [],
                deferred_routes: MapSet.new(),
                excluded_provider_ids: MapSet.new(),
                returned: 0,
                excluded_fallback: nil,
                diversity_seen: nil,
                diversity_ordered_tiers: MapSet.new(),
                supported?: false,
                supported_deferred: @empty_queues,
                unsupported_deferred: @empty_queues
              ] ++ @replay_fields

  @type descriptor ::
          {RoutingPlan.provider(), :http | :ws}
          | {:ranked, map(), :http | :ws}
  @typedoc "`hedge` is the stale route the ranking offers for a `Lasso.RPC.StaleHedge`."
  @type t :: %__MODULE__{hedge: {:ranked, map(), :http | :ws} | nil}

  @doc "Drains decisions once, including policy applications during lazy materialization."
  @spec take_learning_decisions(t()) :: {map() | list() | nil, t()}
  def take_learning_decisions(%__MODULE__{} = cursor),
    do: {cursor.learning_decision, %{cursor | learning_decision: nil}}

  @doc "Drains bounded shadow candidates from each materialized batch once."
  @spec take_shadow_proposals(t()) :: {list(), t()}
  def take_shadow_proposals(%__MODULE__{} = cursor),
    do: {cursor.shadow_proposals, %{cursor | shadow_proposals: []}}

  @doc "The head-suitability capture this cursor's selection phase used."
  @spec head_suitability(t()) :: HeadSuitability.t() | nil
  def head_suitability(%__MODULE__{effect_context: context}),
    do: Map.get(context, :head_suitability)

  @doc "Block facts and the head reference this cursor's selection phase used."
  @spec request_facts(t()) :: RequestFacts.t() | nil
  def request_facts(%__MODULE__{request_facts: facts}), do: facts

  @spec new(%{publication: pos_integer()}, RoutingPlan.t(), String.t(), keyword()) :: t()
  def new(snapshot, %RoutingPlan{} = plan, method, opts) do
    transport = Keyword.get(opts, :transport, :both)
    head_snapshot = head_snapshot(plan)

    filters =
      SelectionFilters.for_phase(plan, method, head_snapshot, opts,
        protocol: transport,
        exclude: Keyword.get(opts, :exclude, []),
        include_half_open: Keyword.get(opts, :include_half_open, true),
        requires_subscribe_new_heads: Keyword.get(opts, :requires_subscribe_new_heads, false),
        workload_key: Workload.for_request(Keyword.get(opts, :request_origin, :client), method)
      )

    new(snapshot, plan, method, opts, transport, filters, head_snapshot)
  end

  @doc "Builds a cursor over ranked candidates."
  @spec new_ranked(
          %{publication: pos_integer()},
          RoutingPlan.t(),
          String.t(),
          keyword(),
          {[Channel.t()], Channel.t() | nil},
          map(),
          SelectionFilters.t(),
          HeadSnapshot.t() | :unavailable
        ) :: t()
  def new_ranked(
        snapshot,
        %RoutingPlan{} = plan,
        method,
        opts,
        ranked,
        aliases,
        %SelectionFilters{} = filters,
        head_snapshot
      )
      when is_struct(head_snapshot, HeadSnapshot) or head_snapshot == :unavailable do
    limit = Keyword.get(opts, :limit, 1000)

    {descriptors, {candidate_labels, effect_context, {ordered, deferred_routes, decisions}},
     hedge} =
      Ranking.prepare(plan, ranked, aliases, fn preferred, precedence ->
        labels =
          preferred
          |> Enum.take(max(limit, 0))
          |> Enum.map(&descriptor_label(plan.profile, &1))

        context = effect_context(opts, method, plan, filters)

        {labels, context,
         Effects.order_with_decision(preferred, plan, method, context, precedence)}
      end)

    cursor = %__MODULE__{
      publication: snapshot.publication,
      hedge: hedge,
      plan: plan,
      method: method,
      filters: filters,
      head_snapshot: head_snapshot,
      learned_scope: nil,
      effect_context: effect_context,
      learning_decision: decisions,
      request_facts: filters.request_facts,
      shadow_proposals:
        Effects.shadow_proposals(
          descriptors,
          plan,
          method,
          effect_context
        ),
      descriptors: ordered,
      deferred_routes: deferred_routes,
      limit: limit,
      deadline_us: Keyword.get(opts, :deadline_us),
      candidate_labels: candidate_labels,
      diversity_seen: diversity_seen(Keyword.get(opts, :strategy), method, opts)
    }

    ReplayProbe.initialize(cursor, Keyword.get(opts, :strategy, :load_balanced), descriptors)
  end

  @doc false
  @spec new(
          %{publication: pos_integer()},
          RoutingPlan.t(),
          String.t(),
          keyword(),
          atom(),
          SelectionFilters.t(),
          HeadSnapshot.t() | :unavailable
        ) :: t()
  def new(snapshot, %RoutingPlan{} = plan, method, opts, transport, filters, head_snapshot) do
    strategy = Keyword.get(opts, :strategy, :load_balanced)
    learned_scope = AttemptProjection.scope_state(plan.profile, plan.chain_id, plan.generation)

    ranked =
      if MethodConstraints.disallowed?(method),
        do: [],
        else: order_descriptors(plan, strategy, transport, filters, learned_scope)

    {descriptors, {effect_context, {ordered, deferred_routes, decisions}}, nil} =
      Ranking.prepare(plan, {ranked, nil}, nil, fn preferred, precedence ->
        context = effect_context(opts, method, plan, filters)
        {context, Effects.order_with_decision(preferred, plan, method, context, precedence)}
      end)

    request_facts = filters.request_facts
    limit = Keyword.get(opts, :limit, 1000)

    cursor = %__MODULE__{
      publication: snapshot.publication,
      plan: plan,
      method: method,
      filters: filters,
      head_snapshot: head_snapshot,
      learned_scope: learned_scope,
      request_facts: request_facts,
      effect_context: effect_context,
      learning_decision: decisions,
      shadow_proposals: Effects.shadow_proposals(descriptors, plan, method, effect_context),
      descriptors: ordered,
      deferred_routes: deferred_routes,
      limit: limit,
      deadline_us: Keyword.get(opts, :deadline_us),
      candidate_labels: [],
      diversity_seen: diversity_seen(strategy, method, opts)
    }

    ReplayProbe.initialize(cursor, Keyword.get(opts, :strategy, :load_balanced), descriptors)
  end

  @spec pending?(t()) :: boolean()
  def pending?(%__MODULE__{returned: returned, limit: limit}) when returned >= limit, do: false

  def pending?(%__MODULE__{pinned: [_ | _]}), do: true

  def pending?(%__MODULE__{effect_context: %{steer_preview: [_ | _]}}), do: true

  def pending?(%__MODULE__{} = cursor) do
    cursor.descriptors != [] or
      deferred_pending?(cursor.supported_deferred) or
      deferred_pending?(cursor.unsupported_deferred)
  end

  @doc """
  Whether an untried route could be sent to now: its circuit and rest allow a first-tier send,
  nothing recorded says it refuses the method, and `accepts?` takes its channel. Routes are
  judged in the order they would be tried, and only as many as the cursor's limit still allows.
  `pending?/1` also counts routes that would be passed over or kept for last. This only reads: a
  route with no open channel is judged from the plan, so `accepts?` must not send on the channel
  it is given.
  """
  @spec ready?(t(), (Channel.t() -> boolean())) :: boolean()
  def ready?(%__MODULE__{returned: returned, limit: limit}, _accepts?) when returned >= limit,
    do: false

  def ready?(%__MODULE__{} = cursor, accepts?) do
    Enum.any?(cursor.pinned, accepts?) or
      ready_in_turn?(%{cursor | pinned: [], channel_lookup: :describe}, accepts?)
  end

  # Takes routes in the order `scan/1` does, up to the end of the ordinary first tier.
  defp ready_in_turn?(%{returned: returned, limit: limit}, _accepts?) when returned >= limit,
    do: false

  defp ready_in_turn?(
         %{effect_context: %{steer_preview: [channel | rest]} = context} = cursor,
         accepts?
       ),
       do:
         ready_turn?(
           channel,
           %{cursor | effect_context: %{context | steer_preview: rest}},
           accepts?
         )

  defp ready_in_turn?(%{descriptors: [descriptor | rest]} = cursor, accepts?) do
    cursor = %{cursor | descriptors: rest}

    with {:ok, channel, 1, nil} <- materialize(cursor, descriptor),
         :ordinary <- bucket(cursor, descriptor) do
      if defer_alternate?(cursor, channel),
        do:
          cursor
          |> defer(:supported_deferred, {1, :ordinary}, channel)
          |> ready_in_turn?(accepts?),
        else: ready_turn?(channel, cursor, accepts?)
    else
      _passed_over -> ready_in_turn?(cursor, accepts?)
    end
  end

  defp ready_in_turn?(cursor, accepts?) do
    case pop_queue(cursor, :supported_deferred, {1, :ordinary}) do
      {channel, cursor} -> ready_turn?(channel, cursor, accepts?)
      nil -> false
    end
  end

  # A learned refusal passes a route over without using up one of the turns left.
  defp ready_turn?(channel, cursor, accepts?) do
    if learned_refusal?(channel, cursor),
      do: ready_in_turn?(cursor, accepts?),
      else: accepts?.(channel) or ready_in_turn?(take_turn(cursor, channel), accepts?)
  end

  @doc "Explains static exclusions from the captured selection plan without probing providers."
  @spec exhaustion_reason(t()) :: atom()
  def exhaustion_reason(%__MODULE__{} = cursor) do
    providers =
      Enum.reject(cursor.plan.providers, &(&1.id in cursor.filters.exclude))

    transport_providers =
      Enum.filter(providers, fn provider ->
        Enum.any?(provider.transports, &(&1 in transports_to_check(cursor.filters.protocol)))
      end)

    method_providers =
      Enum.filter(transport_providers, fn provider ->
        Capabilities.supports_method?(cursor.method, provider.capabilities) == :ok
      end)

    cond do
      cursor.plan.providers == [] ->
        :no_providers_configured

      providers == [] ->
        :providers_excluded

      transport_providers == [] ->
        :transport_unavailable

      method_providers != [] and
          Enum.all?(method_providers, fn provider ->
            not HistoryFrom.serves?(Map.get(provider, :history_from, %{}), cursor.filters.history)
          end) ->
        :archive_required

      true ->
        :no_eligible_providers
    end
  end

  defp deferred_pending?(tiers),
    do: Enum.any?(tiers, fn {_tier, queue} -> not :queue.is_empty(queue) end)

  @doc "Returns the next channel or a terminal status for the captured catalog."
  @spec next(t()) :: {:ok, Channel.t(), t()} | :done | :stale
  def next(cursor) do
    case next_with_evidence(cursor) do
      {terminal, _remaining} when terminal in [:done, :stale] -> terminal
      selected -> selected
    end
  end

  @doc "Retains bounded rejection and learning evidence on terminal cursors."
  @spec next_with_evidence(t()) :: {:ok, Channel.t(), t()} | {:done | :stale, t()}
  def next_with_evidence(%__MODULE__{returned: returned, limit: limit} = cursor)
      when returned >= limit do
    ReplayProbe.operation :next_with_evidence, cursor, [] do
      {:done, cursor}
    end
  end

  def next_with_evidence(%__MODULE__{} = cursor) do
    ReplayProbe.operation :next_with_evidence, cursor, [] do
      if current?(cursor), do: scan(cursor), else: {:stale, cursor}
    end
  end

  @doc "Assesses remaining cached channels without opening uncached routes."
  @spec next_cached(t()) :: {:ok, Channel.t(), t()} | {:done | :stale, t()}
  def next_cached(%__MODULE__{} = cursor),
    do: next_with_evidence(%{cursor | channel_lookup: :cached})

  @doc "Looks ahead without opening a channel or going around an uncached candidate."
  @spec next_for_steer(t()) :: {:ok, Channel.t(), t()} | :unavailable
  def next_for_steer(%__MODULE__{returned: returned, limit: limit} = cursor)
      when returned < limit do
    ReplayProbe.operation :next_for_steer, cursor, [] do
      with true <- current?(cursor),
           {:ok, channel, rest} <- scan(%{cursor | channel_lookup: :steer}) do
        {:ok, channel, %{rest | channel_lookup: cursor.channel_lookup}}
      else
        _unavailable -> :unavailable
      end
    end
  end

  def next_for_steer(%__MODULE__{}), do: :unavailable

  @doc "Puts the reordered lookahead back on the same catalog-checked cursor."
  @spec prepend_preview(t(), [Channel.t()]) :: t()
  def prepend_preview(%__MODULE__{} = cursor, channels) do
    ReplayProbe.operation :prepend_preview, cursor, [channels] do
      context = Map.update(cursor.effect_context, :steer_preview, channels, &(channels ++ &1))
      %{cursor | effect_context: context, returned: cursor.returned - length(channels)}
    end
  end

  @doc "Tries these explicitly selected channels before the cursor's ranked peers."
  @spec pin(t(), [Channel.t()]) :: t()
  def pin(%__MODULE__{} = cursor, channels) do
    ReplayProbe.operation :pin, cursor, [channels] do
      %{cursor | pinned: channels}
    end
  end

  defp current?(cursor) do
    ReplayProbe.read :catalog_current do
      Catalog.publication() == cursor.publication
    end
  end

  @spec exclude_provider(t(), String.t()) :: t()
  def exclude_provider(%__MODULE__{} = cursor, provider_id) when is_binary(provider_id) do
    ReplayProbe.operation :exclude_provider, cursor, [provider_id] do
      %{
        cursor
        | excluded_fallback:
            if(cursor.excluded_fallback && cursor.excluded_fallback.provider_id != provider_id,
              do: cursor.excluded_fallback
            ),
          pinned: Enum.reject(cursor.pinned, &(&1.provider_id == provider_id)),
          effect_context: exclude_preview(cursor.effect_context, provider_id),
          descriptors:
            Enum.reject(cursor.descriptors, &(descriptor_provider_id(&1) == provider_id)),
          supported_deferred: reject_queued_provider(cursor.supported_deferred, provider_id),
          unsupported_deferred: reject_queued_provider(cursor.unsupported_deferred, provider_id),
          excluded_provider_ids: MapSet.put(cursor.excluded_provider_ids, provider_id)
      }
    end
  end

  @doc "Removes dispatched provider and transport pairs from a freshly built cursor."
  @spec exclude_dispatched_routes(t(), MapSet.t({String.t(), :http | :ws})) :: t()
  def exclude_dispatched_routes(cursor, dispatched) do
    excluded? = fn provider, transport ->
      MapSet.member?(dispatched, {BoundedIdentifier.encode(provider), transport})
    end

    %{
      cursor
      | pinned: Enum.reject(cursor.pinned, &excluded?.(&1.provider_id, &1.transport)),
        descriptors:
          Enum.reject(cursor.descriptors, fn descriptor ->
            excluded?.(descriptor_provider_id(descriptor), descriptor_transport(descriptor))
          end)
    }
  end

  @doc "Rebinds previously admitted routes and removes them from the fresh cursor's first pass."
  @spec retain_passed_over(t(), [Channel.t()]) :: {t(), [Channel.t()]}
  def retain_passed_over(cursor, channels) do
    {cursor, kept} =
      Enum.reduce(channels, {cursor, []}, fn held, {cursor, kept} ->
        identity = channel_identity(held)

        {pinned, pinned_rest} =
          Enum.split_with(cursor.pinned, &(channel_identity(&1) == identity))

        {descriptors, descriptor_rest} =
          Enum.split_with(cursor.descriptors, &(descriptor_identity(&1) == identity))

        rebound =
          case {pinned, descriptors} do
            {[channel | _], _} ->
              [channel | kept]

            {[], [descriptor | _]} ->
              case materialize(cursor, descriptor) do
                {:ok, channel, _tier, refusal} when refusal in [nil, :observed] ->
                  [channel | kept]

                _ ->
                  kept
              end

            {[], []} ->
              kept
          end

        {%{cursor | pinned: pinned_rest, descriptors: descriptor_rest}, rebound}
      end)

    {cursor, Enum.reverse(kept)}
  end

  defp channel_identity(channel),
    do: {channel.provider_id, channel.instance_id, channel.transport}

  defp descriptor_identity({provider, transport}),
    do: {provider.id, provider.instance_id, transport}

  defp descriptor_identity({:ranked, provider, transport}),
    do: {provider.id, provider.instance_id, transport}

  defp exclude_preview(%{steer_preview: channels} = context, provider_id),
    do: %{context | steer_preview: Enum.reject(channels, &(&1.provider_id == provider_id))}

  defp exclude_preview(context, _provider_id), do: context

  defp scan(%__MODULE__{pinned: [channel | rest]} = cursor),
    do: {:ok, channel, %{cursor | pinned: rest}}

  defp scan(%__MODULE__{effect_context: %{steer_preview: [channel | rest]} = context} = cursor),
    do: return(channel, %{cursor | effect_context: %{context | steer_preview: rest}})

  defp scan(%__MODULE__{descriptors: [descriptor | rest]} = cursor) do
    cursor = %{cursor | descriptors: rest}

    case materialize(cursor, descriptor) do
      {:ok, channel, tier, nil} ->
        cursor = %{cursor | supported?: true, unsupported_deferred: @empty_queues}

        case {tier, bucket(cursor, descriptor)} do
          {1, :ordinary} = key ->
            if defer_alternate?(cursor, channel),
              do: cursor |> defer(:supported_deferred, key, channel) |> scan(),
              else: return(channel, cursor)

          key ->
            cursor |> defer(:supported_deferred, key, channel) |> scan()
        end

      # A declared refusal is final; a probe's is a last resort while nothing supports the method.
      {:ok, _channel, _tier, refusal} when refusal == :declared or cursor.supported? ->
        scan(cursor)

      {:ok, channel, tier, :observed} ->
        cursor
        |> defer(:unsupported_deferred, {tier, bucket(cursor, descriptor)}, channel)
        |> scan()

      {:skip, :channel_uncached} when cursor.channel_lookup == :steer ->
        {:uncached, cursor}

      {:skip, reason} ->
        case scan(cursor) do
          {:done, remaining} ->
            rejection = %{
              provider_id: descriptor_provider_id(descriptor),
              transport: descriptor_transport(descriptor),
              reason: reason
            }

            effect_context = remaining.effect_context

            rejections =
              Enum.take([rejection | Map.get(effect_context, :selection_rejections, [])], 32)

            effect_context =
              effect_context
              |> Map.put(:selection_rejections, rejections)
              |> Map.update(:selection_rejection_count, 1, &(&1 + 1))

            {:done, %{remaining | effect_context: effect_context}}

          selected ->
            selected
        end
    end
  end

  defp scan(%__MODULE__{supported?: true} = cursor),
    do: pop_deferred(cursor, :supported_deferred, @queue_keys)

  defp scan(%__MODULE__{} = cursor),
    do: pop_deferred(cursor, :unsupported_deferred, @queue_keys)

  defp diversity_seen(:load_balanced, method, opts) do
    if is_nil(Keyword.get(opts, :preferred_head_height)) and
         ExecutionEnvelope.classify(method) == :replay_safe,
       do: MapSet.new(Keyword.get(opts, :attempted_instances, []))
  end

  defp diversity_seen(_strategy, _method, _opts), do: nil

  # The historical age uses the same reference height that set the phase's
  # declared eligibility, so they agree when a head expires.
  defp effect_context(opts, method, plan, filters) do
    span =
      if method == "eth_getLogs" and Effects.mode(:span_limit, plan.profile) != :off,
        do: RequestAnalysis.analyze(method, Keyword.get(opts, :params, [])).block_range

    historical? = Effects.mode(:historical_depth, plan.profile) != :off
    facts = filters.request_facts && filters.request_facts.block_facts
    height = Lasso.RPC.RequestFacts.numeric_interval(facts)

    age =
      if historical? and is_integer(filters.reference_height) and
           not is_nil(height),
         do: filters.reference_height - elem(height, 0)

    %{
      partition: Workload.for_request(Keyword.get(opts, :request_origin, :client), method),
      span: span,
      historical_resource: if(historical?, do: facts && facts.resource),
      historical_height: height,
      historical_age: age,
      history: filters.history,
      head_suitability: Keyword.get(opts, :head_suitability, filters.head_suitability)
    }
  end

  defp bucket(cursor, descriptor) do
    if MapSet.member?(cursor.deferred_routes, Decision.route(descriptor)),
      do: :deferred,
      else: :ordinary
  end

  defp defer_alternate?(%{diversity_seen: nil}, _channel), do: false

  defp defer_alternate?(cursor, channel) do
    MapSet.member?(cursor.diversity_seen, channel.instance_id) and
      :queue.len(cursor.supported_deferred[{1, :ordinary}]) < cursor.limit - cursor.returned
  end

  defp order_deferred(%{diversity_seen: nil} = cursor, _field, _tier), do: cursor

  defp order_deferred(cursor, field, key) do
    ordered = {field, key}

    if MapSet.member?(cursor.diversity_ordered_tiers, ordered) do
      cursor
    else
      queues = Map.fetch!(cursor, field)

      channels =
        LoadBalanced.distinct_instances_first(:queue.to_list(queues[key]), cursor.diversity_seen)

      cursor
      |> Map.put(field, Map.put(queues, key, :queue.from_list(channels)))
      |> Map.put(:diversity_ordered_tiers, MapSet.put(cursor.diversity_ordered_tiers, ordered))
    end
  end

  # A route a learned refusal held back is the last resort: tried only once no
  # other candidate remains, while the request still has dispatch budget.
  defp pop_deferred(%{excluded_fallback: channel} = cursor, _field, [])
       when not is_nil(channel),
       do: {:ok, channel, %{cursor | returned: cursor.returned + 1, excluded_fallback: nil}}

  defp pop_deferred(cursor, _field, []), do: {:done, cursor}

  defp pop_deferred(cursor, field, [key | rest]) do
    case pop_queue(cursor, field, key) do
      {channel, cursor} -> return(channel, cursor)
      nil -> pop_deferred(cursor, field, rest)
    end
  end

  defp pop_queue(cursor, field, key) do
    cursor = cursor |> order_deferred(field, key) |> order_refusal_queue(field, key)
    queues = Map.fetch!(cursor, field)

    case :queue.out(Map.fetch!(queues, key)) do
      {{:value, channel}, queue} ->
        {channel, Map.put(cursor, field, Map.put(queues, key, queue))}

      {:empty, _queue} ->
        nil
    end
  end

  defp order_refusal_queue(%{effect_context: %{sibling_last: groups}} = cursor, field, key) do
    queues = Map.fetch!(cursor, field)

    queue =
      queues[key] |> :queue.to_list() |> order_siblings(groups, cursor) |> :queue.from_list()

    Map.put(cursor, field, Map.put(queues, key, queue))
  end

  defp order_refusal_queue(cursor, _field, _key), do: cursor

  defp return(channel, cursor) do
    if learned_refusal?(channel, cursor) do
      scan(%{
        cursor
        | excluded_fallback: cursor.excluded_fallback || channel
      })
    else
      return_allowed(channel, cursor)
    end
  end

  defp learned_refusal?(channel, cursor) do
    provider = Enum.find(cursor.plan.providers, &(&1.instance_id == channel.instance_id))

    ReplayProbe.read {:learned_refusal, ReplayProbe.route(channel)} do
      provider &&
        Effects.method_refused?(
          provider,
          channel,
          cursor.plan,
          cursor.method,
          cursor.effect_context
        )
    end
  end

  @doc "Defers known-company siblings within each existing availability and knowledge band."
  @spec sibling_last(t(), [atom()]) :: t()
  def sibling_last(cursor, groups) do
    ReplayProbe.operation :sibling_last, cursor, [groups] do
      cursor = %{cursor | effect_context: Map.put(cursor.effect_context, :sibling_last, groups)}
      # An unresolved route is a barrier: only selection may open its channel.
      {entries, _unresolved?} =
        Enum.map_reduce(cursor.descriptors, false, fn descriptor, unresolved? ->
          band = if not unresolved?, do: cached_band(cursor, descriptor)
          {{descriptor, band}, unresolved? or is_nil(band)}
        end)

      # Other bands finish materialising into queues before the same rule is applied.
      band = {1, :ordinary, nil}

      ordered =
        entries
        |> Enum.filter(&(elem(&1, 1) == band))
        |> Enum.map(&elem(&1, 0))
        |> order_descriptors(groups, cursor)

      {descriptors, []} =
        Enum.map_reduce(entries, ordered, fn
          {_descriptor, ^band}, [next | rest] -> {next, rest}
          {descriptor, _other}, remaining -> {descriptor, remaining}
        end)

      %{cursor | descriptors: descriptors}
    end
  end

  defp cached_band(cursor, descriptor) do
    case materialize(%{cursor | channel_lookup: :cached}, descriptor) do
      {:ok, _channel, tier, refusal} -> {tier, bucket(cursor, descriptor), refusal}
      {:skip, _reason} -> nil
    end
  end

  defp order_descriptors(descriptors, groups, cursor) do
    SiblingLast.order(
      descriptors,
      groups,
      fn descriptor ->
        {provider, transport} =
          case descriptor do
            {provider, transport} -> {provider, transport}
            {:ranked, candidate, transport} -> {candidate, transport}
          end

        %{template_provider_config: provider.config, transport: transport}
      end,
      &head_class(cursor, &1)
    )
  end

  defp order_siblings(channels, groups, cursor),
    do: SiblingLast.order(channels, groups, & &1, &head_class(cursor, &1))

  defp head_class(cursor, route) do
    ReplayProbe.read {:head_class, ReplayProbe.route(route)} do
      elem(
        HeadSuitability.classify(cursor.effect_context.head_suitability, Decision.route(route)),
        0
      )
    end
  end

  defp return_allowed(channel, cursor) do
    if current?(cursor),
      do: {:ok, channel, take_turn(cursor, channel)},
      else: {:stale, cursor}
  end

  defp take_turn(cursor, channel) do
    cursor = %{cursor | effect_context: Map.delete(cursor.effect_context, :sibling_last)}
    seen = cursor.diversity_seen && MapSet.put(cursor.diversity_seen, channel.instance_id)
    %{cursor | returned: cursor.returned + 1, diversity_seen: seen}
  end

  @doc "Materializes the hedge route when its gates admit a first-tier attempt and the catalog is unchanged since the cursor was built."
  @spec hedge_channel(t()) :: {:ok, Channel.t()} | :unavailable
  def hedge_channel(%__MODULE__{hedge: {:ranked, _candidate, _transport} = descriptor} = cursor) do
    case materialize(cursor, descriptor) do
      {:ok, channel, 1, _refusal} -> if current?(cursor), do: {:ok, channel}, else: :unavailable
      _other -> :unavailable
    end
  end

  def hedge_channel(%__MODULE__{}), do: :unavailable

  defp materialize(cursor, {provider, transport}) do
    filters = %{SelectionFilters.to_map(cursor.filters) | protocol: transport}

    candidate =
      ReplayProbe.read {:candidate, ReplayProbe.route({provider, transport})} do
        CandidateListing.routing_candidate_result_from_plan(
          cursor.plan,
          provider,
          filters,
          cursor.learned_scope
        )
      end

    case candidate do
      %{circuit_state: circuit_state, rate_limited: rate_limited} = candidate ->
        with {:ok, channel} <- channel(cursor, candidate, transport),
             tier when tier in 1..4 <-
               candidate_tier(
                 candidate.instance_id,
                 transport,
                 Map.fetch!(circuit_state, transport),
                 Map.fetch!(rate_limited, transport)
               ) do
          refusal =
            ReplayProbe.read {:adapter_refusal, ReplayProbe.route(channel)} do
              AdapterFilter.method_refusal(channel, cursor.method)
            end

          {:ok, channel, tier, refusal}
        else
          {:error, error} ->
            {:skip, channel_failure(error)}

          _unavailable ->
            {:skip,
             gate_failure(
               cursor.filters,
               Map.fetch!(circuit_state, transport),
               Map.fetch!(rate_limited, transport)
             )}
        end

      {:error, candidate} ->
        state = Map.get(candidate.circuit_state, transport)

        reason =
          cond do
            transport not in provider.transports ->
              :transport_not_configured

            transport == :ws and transport not in candidate.transports ->
              :ws_disconnected

            true ->
              gate_failure(cursor.filters, state, Map.get(candidate.rate_limited, transport))
          end

        {:skip, reason}
    end
  end

  defp materialize(cursor, {:ranked, candidate, transport}) do
    {circuit_state, rate_limited?} =
      ReplayProbe.read {:gate, ReplayProbe.route({candidate, transport})} do
        InstanceState.read_candidate_gate(candidate.instance_id, transport)
      end

    with true <- gate_allowed?(cursor.filters, circuit_state, rate_limited?),
         tier when tier in 1..4 <-
           candidate_tier(candidate.instance_id, transport, circuit_state, rate_limited?),
         {:ok, channel} <- channel(cursor, candidate, transport) do
      refusal =
        ReplayProbe.read {:adapter_refusal, ReplayProbe.route(channel)} do
          AdapterFilter.method_refusal(channel, cursor.method)
        end

      {:ok, channel, tier, refusal}
    else
      false -> {:skip, gate_failure(cursor.filters, circuit_state, rate_limited?)}
      {:error, error} -> {:skip, channel_failure(error)}
      _unavailable -> {:skip, :circuit_unavailable}
    end
  end

  defp descriptor_transport({:ranked, _candidate, transport}), do: transport
  defp descriptor_transport({_provider, transport}), do: transport

  defp gate_failure(_filters, :unavailable, _), do: :circuit_unavailable
  defp gate_failure(_filters, :open, _), do: :circuit_open
  defp gate_failure(%{include_half_open: false}, :half_open, _), do: :half_open_excluded
  defp gate_failure(_filters, _state, true), do: :rate_limited
  defp gate_failure(_filters, _state, _), do: :candidate_filtered

  defp channel_failure(reason)
       when reason in [
              :registry_unavailable,
              :registry_timeout,
              :provider_not_found,
              :channel_uncached
            ],
       do: reason

  defp channel_failure(_), do: :channel_lookup_failed

  defp channel(%{channel_lookup: lookup} = cursor, candidate, transport)
       when lookup in [:cached, :steer] do
    ReplayProbe.read {:channel, lookup, ReplayProbe.route({candidate, transport})} do
      TransportRegistry.get_cached_channel_from_plan(
        cursor.plan,
        candidate,
        transport,
        cursor.method
      )
    end
  end

  defp channel(%{channel_lookup: :describe} = cursor, candidate, transport) do
    with {:error, :channel_uncached} <-
           channel(%{cursor | channel_lookup: :cached}, candidate, transport),
         do:
           {:ok, TransportRegistry.describe_channel_from_plan(cursor.plan, candidate, transport)}
  end

  defp channel(cursor, candidate, transport) do
    ReplayProbe.read {:channel, :open, ReplayProbe.route({candidate, transport})} do
      TransportRegistry.get_channel_from_plan(
        cursor.plan,
        candidate,
        transport,
        cursor.method,
        deadline_us: cursor.deadline_us,
        await_connect: cursor.filters.protocol == :ws
      )
    end
  end

  defp candidate_tier(instance_id, :http, :half_open, false) do
    ReplayProbe.read {:half_open_tier, instance_id} do
      case Snapshot.lookup({instance_id, :http}) do
        {:ok,
         %{opened_by_category: :connect_failure, control_health: :healthy, half_open_inflight: 0}} ->
          1

        _ ->
          2
      end
    end
  end

  defp candidate_tier(_instance_id, _transport, state, limited?), do: tier(state, limited?)

  defp tier(:closed, false), do: 1
  defp tier(:half_open, false), do: 2
  defp tier(:closed, true), do: 3
  defp tier(:half_open, true), do: 4
  defp tier(_state, _limited?), do: nil

  defp gate_allowed?(filters, circuit_state, rate_limited?) do
    circuit_allowed? =
      circuit_state == :closed or
        (circuit_state == :half_open and filters.include_half_open)

    rate_limit_allowed? = not filters.exclude_rate_limited or not rate_limited?

    circuit_allowed? and rate_limit_allowed?
  end

  defp defer(cursor, field, key, channel) do
    queues = Map.fetch!(cursor, field)
    queue = :queue.in(channel, Map.fetch!(queues, key))
    Map.put(cursor, field, Map.put(queues, key, queue))
  end

  defp order_descriptors(plan, strategy, transport, filters, learned_scope) do
    exclude = MapSet.new(filters.exclude)
    transports = transports_to_check(transport)

    descriptors =
      for provider <- plan.providers,
          not MapSet.member?(exclude, provider.id),
          HistoryFrom.serves?(Map.get(provider, :history_from, %{}), filters.history),
          not filters.requires_subscribe_new_heads or
            if(Map.get(provider.config, :subscribe_new_heads, false),
              do: :ok,
              else: {:error, :subscription_unsupported}
            ) == :ok,
          protocol <- transports,
          protocol in provider.transports,
          do: {provider, protocol}

    case strategy do
      :priority ->
        entries =
          for {provider, protocol} = descriptor <- descriptors,
              do: {descriptor, provider.priority, protocol}

        ReplayProbe.rank(:by_priority, [entries])

      :load_balanced ->
        now_us = System.monotonic_time(:microsecond)
        deferral? = LoadBalanced.deferral?(plan.profile)

        LoadBalanced.order(
          descriptors,
          fn {provider, _transport} ->
            provider.instance_id || {plan.profile, plan.chain_id, provider.id}
          end,
          fn
            {provider, transport} when deferral? ->
              LoadBalanced.route_failure_rate(
                learned_scope,
                provider.instance_id,
                transport,
                filters.workload_key,
                now_us
              )

            _route ->
              nil
          end
        )
    end
  end

  defp head_snapshot(%RoutingPlan{} = plan) do
    case BlockSyncRegistry.get_head_snapshot(
           plan.head_scope,
           plan.generation,
           System.system_time(:millisecond)
         ) do
      {:ok, %HeadSnapshot{} = snapshot} -> snapshot
      {:error, _reason} -> :unavailable
    end
  end

  defp transports_to_check(:http), do: [:http]
  defp transports_to_check(:ws), do: [:ws]
  defp transports_to_check(_both), do: [:http, :ws]

  defp descriptor_provider_id({provider, _transport}), do: provider.id
  defp descriptor_provider_id({:ranked, candidate, _transport}), do: candidate.id

  defp descriptor_label(_profile, descriptor) do
    transport = elem(descriptor, tuple_size(descriptor) - 1)
    "#{descriptor_provider_id(descriptor)}:#{transport}"
  end

  defp reject_queued_provider(queues, provider_id) do
    Map.new(queues, fn {tier, queue} ->
      filtered = queue |> :queue.to_list() |> Enum.reject(&(&1.provider_id == provider_id))
      {tier, :queue.from_list(filtered)}
    end)
  end
end
