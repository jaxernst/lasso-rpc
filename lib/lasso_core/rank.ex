defmodule LassoCore.Rank do
  @moduledoc """
  Candidate ordering rules. Each takes items with the facts the shell read for them and
  returns them reordered; ties keep their original order. The random orders take their
  uniform draws as a list, in the order the rule consumes them.
  """

  @type head_class :: 0 | 1 | 2
  @type sibling_entry :: {term(), :unknown} | {term(), atom(), term()}

  @doc """
  Orders one batch by head suitability and learned deferral, and names the deferred items:
  those the head evidence is against or a learned rule holds back. The third list orders by
  head class alone.

  Routes deferred by neither rule lead, head class 0 before 1; learned deferrals follow by
  class; routes the head evidence is against come last, the learned ones after the rest.
  """
  @spec precedence([{term(), head_class(), boolean()}]) :: {[term()], [term()], [term()]}
  def precedence(entries) do
    {buckets, {zero, one, two}, deferred} = sort_in(entries)
    {first, second, third, fourth, fifth, sixth} = buckets
    {first ++ second ++ third ++ fourth ++ fifth ++ sixth, deferred, zero ++ one ++ two}
  end

  # Sorts the rest of the batch first, so each item lands ahead of those after it.
  defp sort_in([]), do: {{[], [], [], [], [], []}, {[], [], []}, []}

  defp sort_in([{item, class, learned} | rest]) do
    {buckets, classes, deferred} = sort_in(rest)

    {bucket(class, learned, item, buckets), by_class(class, item, classes),
     deferred(item, class, learned, deferred)}
  end

  defp bucket(0, false, item, {a, b, c, d, e, f}), do: {[item | a], b, c, d, e, f}
  defp bucket(1, false, item, {a, b, c, d, e, f}), do: {a, [item | b], c, d, e, f}
  defp bucket(0, true, item, {a, b, c, d, e, f}), do: {a, b, [item | c], d, e, f}
  defp bucket(1, true, item, {a, b, c, d, e, f}), do: {a, b, c, [item | d], e, f}
  defp bucket(2, false, item, {a, b, c, d, e, f}), do: {a, b, c, d, [item | e], f}
  defp bucket(2, true, item, {a, b, c, d, e, f}), do: {a, b, c, d, e, [item | f]}

  defp by_class(0, item, {zero, one, two}), do: {[item | zero], one, two}
  defp by_class(1, item, {zero, one, two}), do: {zero, [item | one], two}
  defp by_class(2, item, {zero, one, two}), do: {zero, one, [item | two]}

  defp deferred(item, 2, _learned, deferred), do: [item | deferred]
  defp deferred(item, _class, true, deferred), do: [item | deferred]
  defp deferred(_item, _class, _learned, deferred), do: deferred

  @doc """
  Promotes one independent route over a leading sibling. When the first item belongs to one of
  `groups`, the first item of its band from another known group moves to the front and the
  band's other known items shift back one slot, unknown items and other bands keeping their
  positions. The order stands only when the first item lands in the second slot.
  """
  @spec sibling_last([sibling_entry()], [atom()]) :: [term()]
  def sibling_last([{head, group, band} | _] = entries, groups) do
    items = :lists.map(&item/1, entries)

    if :lists.member(group, groups),
      do: promote(entries, items, head, band, groups),
      else: items
  end

  def sibling_last(entries, _groups), do: :lists.map(&item/1, entries)

  defp promote(entries, items, head, band, groups) do
    recognised = :lists.filter(&in_band?(&1, band), entries)

    case pop_independent(recognised, groups, []) do
      {:some, promoted, rest} ->
        [_first, second | _] = result = refill(entries, band, [promoted | rest])
        if equal?(second, head), do: result, else: items

      :none ->
        items
    end
  end

  defp pop_independent([], _groups, _before), do: :none

  defp pop_independent([{item, group, _band} | rest], groups, before) do
    if :lists.member(group, groups),
      do: pop_independent(rest, groups, [item | before]),
      else: {:some, item, restore(before, :lists.map(&item/1, rest))}
  end

  defp restore([], rest), do: rest
  defp restore([item | before], rest), do: restore(before, [item | rest])

  defp refill([], _band, []), do: []

  defp refill([entry | entries], band, ordered) do
    if in_band?(entry, band) do
      [next | rest] = ordered
      [next | refill(entries, band, rest)]
    else
      [item(entry) | refill(entries, band, ordered)]
    end
  end

  defp in_band?({_item, :unknown}, _band), do: false
  defp in_band?({_item, _group, item_band}, band), do: equal?(item_band, band)

  defp item({item, _}), do: item
  defp item({item, _, _}), do: item

  # Bands and items compare structurally, numbers equal by value.
  defp equal?(left, right), do: left == right

  @type transport :: :http | :ws
  @type latency :: {:measured, number()} | :stale
  @type latency_entry :: {term(), :reliable | :unreliable, latency()}
  @type failure_rate :: {:some, number()} | :none

  # The least uniform draw the exponential race takes, 2^-53: a zero draw has no finite key.
  @least_uniform 1.1102230246251565e-16

  # A route's failure rate defers it only above twice its peers' lower median and above this
  # floor, about two failures in 64 attempts; a deferred route keeps at least this weight.
  @failure_rate_floor 0.03125
  @least_weight 0.125

  @doc """
  Orders routes by configured priority, lower first, and HTTP before WebSocket at equal
  priority.
  """
  @spec by_priority([{term(), number(), transport()}]) :: [term()]
  def by_priority(entries), do: :lists.map(&unkey/1, sort(:lists.map(&priority_key/1, entries)))

  defp priority_key({item, priority, transport}),
    do: {[priority, transport_rank(transport)], item}

  defp transport_rank(:http), do: 0
  defp transport_rank(_transport), do: 1

  @doc """
  Orders routes by provider name, byte by byte, then HTTP before WebSocket.
  """
  @spec by_name([{term(), binary(), transport()}]) :: [term()]
  def by_name(entries), do: :lists.map(&unkey/1, sort(:lists.map(&name_key/1, entries)))

  defp name_key({item, name, transport}), do: {[name, transport_rank(transport)], item}

  @doc """
  Places the routes a route list names first, in its order, then the rest in theirs. Entries
  carry the named route's position in the list.
  """
  @spec listed_first([{term(), {:listed, non_neg_integer()} | :unlisted}]) :: [term()]
  def listed_first(entries) do
    listed = :lists.flatmap(&listed_key/1, entries)
    :lists.map(&unkey/1, sort(listed)) ++ :lists.flatmap(&unlisted/1, entries)
  end

  defp listed_key({item, {:listed, position}}), do: [{[position], item}]
  defp listed_key(_entry), do: []

  defp unlisted({item, :unlisted}), do: [item]
  defp unlisted(_entry), do: []

  @doc """
  Splits routes into availability tiers: a closed circuit without a rate limit, then a half
  open circuit without one, closed and rate limited, and half open and rate limited. Routes in
  any other state are left out, empty tiers are dropped and each tier keeps its routes' order.
  """
  @spec tiers([{term(), atom(), term()}]) :: [[term()]]
  def tiers(entries) do
    :lists.flatmap(
      fn tier -> nonempty(:lists.flatmap(fn entry -> in_tier(entry, tier) end, entries)) end,
      [1, 2, 3, 4]
    )
  end

  defp in_tier({item, circuit, limited}, tier) do
    if tier_of(circuit, limited) == tier, do: [item], else: []
  end

  defp tier_of(:closed, false), do: 1
  defp tier_of(:half_open, false), do: 2
  defp tier_of(:closed, true), do: 3
  defp tier_of(:half_open, true), do: 4
  defp tier_of(_circuit, _limited), do: 0

  @doc "Groups routes by head class, 0 to 2, each group keeping its routes' order."
  @spec class_groups([{term(), head_class()}]) :: [[term()]]
  def class_groups(entries) do
    :lists.flatmap(
      fn class -> nonempty(:lists.flatmap(fn entry -> of_class(entry, class) end, entries)) end,
      [0, 1, 2]
    )
  end

  defp of_class({item, class}, class), do: [item]
  defp of_class(_entry, _class), do: []

  defp nonempty([]), do: []
  defp nonempty(items), do: [items]

  @doc """
  Orders routes by latency: reliable routes before unreliable ones, and within each, the
  measured routes by a weighted random permutation before the stale ones in random order. A
  measured route weighs its best peer's mean latency over its own, raised to `beta`.

  Each route takes one draw from `uniforms`, in this order: the reliable measured routes, the
  reliable stale ones, then the same for the unreliable routes.
  """
  @spec by_latency([latency_entry()], number(), [float()]) :: [term()]
  def by_latency(entries, beta, uniforms) do
    {reliable, uniforms} = latency_order(:lists.filter(&reliable?/1, entries), beta, uniforms)

    {unreliable, _uniforms} =
      latency_order(:lists.filter(&unreliable?/1, entries), beta, uniforms)

    reliable ++ unreliable
  end

  @doc """
  The stale reliable routes after the first that a hedge may measure, when the first route is
  measured; otherwise none.
  """
  @spec hedge_pool([latency_entry()]) :: [term()]
  def hedge_pool([{_item, _reliability, {:measured, _mean}} | rest]),
    do: :lists.flatmap(&stale_reliable/1, rest)

  def hedge_pool(_entries), do: []

  defp reliable?({_item, :reliable, _latency}), do: true
  defp reliable?(_entry), do: false

  defp unreliable?({_item, :unreliable, _latency}), do: true
  defp unreliable?(_entry), do: false

  defp latency_order(entries, beta, uniforms) do
    measured = :lists.flatmap(&measured/1, entries)
    items = :lists.map(fn {item, _mean} -> item end, measured)
    weights = relative_weights(:lists.map(fn {_item, mean} -> mean end, measured), beta)
    {permuted, uniforms} = permute(pair(items, weights), uniforms)
    {shuffled, uniforms} = shuffle(:lists.flatmap(&stale/1, entries), uniforms)
    {permuted ++ shuffled, uniforms}
  end

  defp measured({item, _reliability, {:measured, mean}}), do: [{item, mean}]
  defp measured(_entry), do: []

  defp stale({item, _reliability, :stale}), do: [item]
  defp stale(_entry), do: []

  defp stale_reliable({item, :reliable, :stale}), do: [item]
  defp stale_reliable(_entry), do: []

  @doc "Each latency's weight: the least latency over it, raised to `beta`."
  @spec relative_weights([number()], number()) :: [float()]
  def relative_weights([], _beta), do: []

  def relative_weights([first | rest] = latencies, beta) do
    best = minimum(rest, first)
    :lists.map(fn latency -> :math.pow(best / latency, beta) end, latencies)
  end

  @doc """
  Orders load-balanced routes grouped by physical instance: the instances by a weighted random
  permutation, then each instance's routes the same way. A route whose recent failure rate
  exceeds the reference, twice the lower median of each instance's best rate and never under
  1/32, weighs the square of the reference over its rate, down to 1/8; other routes weigh 1.
  An instance weighs the mean of its measured routes' weights, or 1 with none.

  Draws come from `uniforms`: one per instance, then one per route of each instance in the
  instances' permuted order.
  """
  @spec by_instance([[{term(), failure_rate()}]], [float()]) :: [term()]
  def by_instance(groups, uniforms) do
    reference = reference(:lists.flatmap(&best_rate/1, groups))
    weighed = :lists.map(fn group -> weigh_instance(group, reference) end, groups)
    {instances, uniforms} = permute(weighed, uniforms)
    instance_routes(instances, uniforms)
  end

  defp instance_routes([], _uniforms), do: []

  defp instance_routes([routes | instances], uniforms) do
    {ordered, uniforms} = permute(routes, uniforms)
    ordered ++ instance_routes(instances, uniforms)
  end

  defp best_rate(group) do
    case :lists.flatmap(&known_rate/1, group) do
      [] -> []
      [first | rest] -> [minimum(rest, first)]
    end
  end

  defp known_rate({_route, {:some, rate}}), do: [rate]
  defp known_rate(_route), do: []

  defp reference([]), do: :none

  defp reference(rates) do
    known = :lists.map(&unkey/1, sort(:lists.map(&rate_key/1, rates)))
    {:some, max(2 * nth(known, div(count(known, 0) - 1, 2)), @failure_rate_floor)}
  end

  defp rate_key(rate), do: {[rate], rate}

  defp weigh_instance(group, reference) do
    routes = :lists.map(fn {route, rate} -> {route, rate, weight(rate, reference)} end, group)

    {:lists.map(&route_weight/1, routes),
     instance_weight(:lists.flatmap(&measured_weight/1, routes))}
  end

  defp weight({:some, rate}, {:some, reference}) when rate > reference,
    do: max(:math.pow(reference / rate, 2), @least_weight)

  defp weight(_rate, _reference), do: 1.0

  defp route_weight({route, _rate, weight}), do: {route, weight}

  defp measured_weight({_route, {:some, _rate}, weight}), do: [weight]
  defp measured_weight(_route), do: []

  defp instance_weight([]), do: 1.0
  defp instance_weight(weights), do: sum(weights, 0) / count(weights, 0)

  @doc """
  Places the first route of each physical instance not yet seen before the other routes, each
  part keeping its order. Entries name the route's instance and whether an earlier pass saw it.
  """
  @spec distinct_first([{term(), term(), :seen | :unseen}]) :: [term()]
  def distinct_first(entries), do: distinct(entries, %{}, [], [])

  defp distinct([], _placed, first, alternates),
    do: reverse(first, reverse(alternates, []))

  defp distinct([{item, _instance, :seen} | entries], placed, first, alternates),
    do: distinct(entries, placed, first, [item | alternates])

  defp distinct([{item, instance, :unseen} | entries], placed, first, alternates) do
    if Map.has_key?(placed, instance),
      do: distinct(entries, placed, first, [item | alternates]),
      else: distinct(entries, Map.put(placed, instance, true), [item | first], alternates)
  end

  @doc """
  A weighted random permutation by exponential race: each item's key is an exponential draw
  over its weight, from the next of `uniforms`, and the smallest key leads, so an item leads
  with probability proportional to its weight. Weights are positive.
  """
  @spec weighted_permutation([{term(), number()}], [float()]) :: [term()]
  def weighted_permutation(weighted, uniforms) do
    {items, _uniforms} = permute(weighted, uniforms)
    items
  end

  defp permute(weighted, uniforms) do
    {keyed, uniforms} = race_keys(weighted, uniforms)
    {:lists.map(&unkey/1, sort(keyed)), uniforms}
  end

  defp race_keys([], uniforms), do: {[], uniforms}

  defp race_keys([{item, weight} | weighted], [uniform | uniforms]) do
    key = [(0 - :math.log(min(max(uniform, @least_uniform), 1.0))) / weight]
    {keyed, uniforms} = race_keys(weighted, uniforms)
    {[{key, item} | keyed], uniforms}
  end

  # Each item takes the next draw in order, and the items sort by draw from the last drawn to
  # the first, so equal draws put the later item first.
  defp shuffle(items, uniforms), do: shuffle(items, uniforms, [])

  defp shuffle([], uniforms, keyed), do: {:lists.map(&unkey/1, sort(keyed)), uniforms}

  defp shuffle([item | items], [uniform | uniforms], keyed),
    do: shuffle(items, uniforms, [{[uniform], item} | keyed])

  # A stable merge sort of `{key, item}` pairs by `precedes?/2`.
  defp sort(keyed), do: merge_runs(:lists.map(&run/1, keyed))

  defp run(pair), do: [pair]

  defp merge_runs([]), do: []
  defp merge_runs([run]), do: run
  defp merge_runs(runs), do: merge_runs(merge_pairs(runs))

  defp merge_pairs([left, right | runs]), do: [merge(left, right) | merge_pairs(runs)]
  defp merge_pairs(runs), do: runs

  defp merge([], right), do: right
  defp merge(left, []), do: left

  defp merge([{left_key, _} = first | lefts] = left, [{right_key, _} = second | rights] = right) do
    if precedes?(right_key, left_key),
      do: [second | merge(left, rights)],
      else: [first | merge(lefts, right)]
  end

  # Keys are lists compared element by element, numbers by value and names byte by byte; each
  # position holds one kind.
  defp precedes?([left | lefts], [right | rights]) do
    cond do
      left < right -> true
      right < left -> false
      true -> precedes?(lefts, rights)
    end
  end

  defp precedes?([], []), do: false

  defp minimum([], least), do: least
  defp minimum([value | values], least) when value < least, do: minimum(values, value)
  defp minimum([_value | values], least), do: minimum(values, least)

  defp sum([], total), do: total
  defp sum([value | values], total), do: sum(values, total + value)

  defp count([], total), do: total
  defp count([_value | values], total), do: count(values, total + 1)

  defp nth([value | _values], 0), do: value
  defp nth([_value | values], index), do: nth(values, index - 1)

  defp reverse([], tail), do: tail
  defp reverse([value | values], tail), do: reverse(values, [value | tail])

  defp pair([], []), do: []
  defp pair([item | items], [weight | weights]), do: [{item, weight} | pair(items, weights)]

  defp unkey({_key, item}), do: item
end
