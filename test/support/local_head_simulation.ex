defmodule Lasso.Testing.LocalHeadSimulation do
  @moduledoc """
  Replays client block-number reads against mock providers that make blocks on a schedule,
  in virtual time. Decisions run through the real `LassoCore.Head` functions and
  `HeadComparison.derive/6`; the shell's floor install, reference check, voter count and
  registry are modelled here.
  """

  alias Lasso.JSONRPC.Quantity
  alias Lasso.Observations.{HeadComparison, HeadObservation}
  alias LassoCore.Head

  @chain 4242
  @t0 1_900_000_000_000
  @base 1_000
  @agreement_ms 2_000
  @attempts 3
  @sample_ms 250

  @doc """
  Runs one scenario and returns counts for each policy: `:off` (one plain block-number call
  per read), `:floor` (head_policy local today) and `:hold` (local with the hold).

  Options: `slot_ms`, `duration_ms`, `rate` (reads a second), `providers` (maps with `id`,
  `lag` `{min, max}`, `ws`, `kind`), `configured_ms`, `skew_ms` (host clock minus real),
  `missed` (slot indexes with no block), `coarse` (whole-second timestamps for sub-second
  slots), `early_ms`, `replicas`, `seed`.
  """
  def run(opts) do
    opts = Map.new(opts)
    :rand.seed(:exsss, {opts[:seed] || 7, 11, 13})
    chain = chain(opts)
    providers = Enum.map(opts.providers, &provider(&1, chain, opts))
    reads = reads(opts)
    events = events(providers, chain, opts)

    for policy <- [:off, :floor, :hold], into: %{} do
      {policy, simulate(policy, reads, events, providers, chain, opts)}
    end
  end

  defp chain(opts) do
    slots = div(opts.duration_ms + 30_000, opts.slot_ms)
    missed = Map.get(opts, :missed, MapSet.new())

    blocks =
      for k <- 0..slots, not MapSet.member?(missed, k) do
        produced = @t0 + k * opts.slot_ms
        ts = if opts[:coarse], do: div(produced, 1_000) * 1_000, else: produced
        {produced - Map.get(opts, :early_ms, 0), ts}
      end

    %{blocks: List.to_tuple(blocks), count: length(blocks)}
  end

  defp provider(spec, chain, _opts) do
    {low, high} = spec.lag

    vis =
      chain.blocks
      |> Tuple.to_list()
      |> Enum.map_reduce(0, fn {produced, _ts}, last ->
        at = max(last, produced + low + :rand.uniform(high - low + 1) - 1)
        {at, at}
      end)
      |> elem(0)
      |> List.to_tuple()

    Map.merge(%{ws: false, kind: :honest}, spec) |> Map.put(:vis, vis)
  end

  defp reads(opts) do
    mean = 1_000 / opts.rate

    Stream.unfold(@t0 + 20_000, fn t ->
      next = t + max(1, round(-mean * :math.log(:rand.uniform())))
      {next, next}
    end)
    |> Enum.take_while(&(&1 < @t0 + 20_000 + opts.duration_ms))
  end

  defp events(providers, chain, opts) do
    poll = max(opts.configured_ms * 2, 5_000)

    ws =
      for p <- providers, p.ws, n <- 0..(chain.count - 1), do: {elem(p.vis, n), :ws, p.id, n}

    polls =
      for {p, i} <- Enum.with_index(providers),
          t <-
            Stream.iterate(@t0 + 1_000 + i * 397, &(&1 + poll))
            |> Enum.take_while(&(&1 < @t0 + 20_000 + opts.duration_ms)),
          do: {t, :poll, p.id, nil}

    Enum.sort(ws ++ polls)
  end

  defp head_index(p, t) do
    search(p.vis, t, 0, tuple_size(p.vis) - 1, -1)
  end

  defp search(_vis, _t, low, high, best) when low > high, do: best

  defp search(vis, t, low, high, best) do
    mid = div(low + high, 2)

    if elem(vis, mid) <= t,
      do: search(vis, t, mid + 1, high, mid),
      else: search(vis, t, low, mid - 1, best)
  end

  defp header(chain, tag, n, shift_ms \\ 0) do
    {_produced, ts} = elem(chain.blocks, n)

    %{
      "number" => Quantity.encode(@base + n),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(tag * 100_000_000 + n, 16), 64, "0"),
      "timestamp" => Quantity.encode(div(ts + shift_ms, 1_000))
    }
  end

  defp zero_header do
    %{"number" => "0x0", "hash" => "0x" <> String.duplicate("0", 64), "timestamp" => "0x0"}
  end

  # What a provider answers for `latest` at real time `t`, or for an exact height.
  defp report(p, chain, t, target) do
    n = head_index(p, t)

    cond do
      n < 0 ->
        nil

      match?({:back, _, _, _}, p.kind) and in_window?(p.kind, t) ->
        {:back, _from, _to, depth} = p.kind
        if depth == :zero, do: zero_header(), else: exact(chain, 1, max(n - depth, 0), target)

      match?({:replay, _}, p.kind) and t >= elem(p.kind, 1) ->
        exact(chain, 1, head_index(p, elem(p.kind, 1)), target)

      p.kind == :liar and n + 1 < chain.count and is_nil(target) ->
        header(chain, 9, n + 1)

      match?({:shifted, _}, p.kind) ->
        exact(chain, 1, n, target, elem(p.kind, 1))

      p.kind == :wrong_chain ->
        exact(chain, 5, n, target, 1_000)

      true ->
        exact(chain, 1, n, target)
    end
  end

  defp exact(chain, tag, n, target, shift \\ 0)
  defp exact(chain, tag, n, nil, shift), do: header(chain, tag, n, shift)

  defp exact(chain, tag, n, target, shift) when target - @base <= n,
    do: header(chain, tag, target - @base, shift)

  defp exact(_chain, _tag, _n, _target, _shift), do: nil

  defp in_window?({:back, from, to, _}, t), do: t >= from and t < to

  defp truth?(%{kind: kind}), do: kind in [:honest, :late] or match?({:replay, _}, kind)

  defp best(providers, t) do
    providers
    |> Enum.filter(&(truth?(&1) and not stuck?(&1, t)))
    |> Enum.map(&head_index(&1, t))
    |> Enum.max()
  end

  defp stuck?(%{kind: {:replay, from}}, t), do: t >= from
  defp stuck?(_p, _t), do: false

  defp observation(p, transport, header, observed_at, previous) do
    {:ok, height} = Quantity.decode(header["number"])

    base = %{
      chain_id: @chain,
      instance_id: p.id,
      transport: transport,
      height: height,
      observed_at_ms: observed_at
    }

    attrs =
      if Map.has_key?(header, "hash") do
        {:ok, ts} = Quantity.decode(header["timestamp"])
        Map.merge(base, %{block_hash: header["hash"], block_timestamp: ts})
      else
        base
      end

    {:ok, observation} = HeadObservation.new(attrs)

    case previous do
      %HeadObservation{height: ^height, block_hash: hash} = prev
      when is_binary(hash) and is_nil(observation.block_hash) ->
        %{observation | block_hash: hash, block_timestamp: prev.block_timestamp}

      _ ->
        observation
    end
  end

  defp new_node(opts) do
    %{registry: %{}, floor: %{height: nil, hash: nil, epoch: %{}}, policy: policy(opts)}
  end

  defp policy(opts) do
    bt = opts.configured_ms

    %HeadComparison.Policy{
      block_time_ms: bt,
      reference_freshness_ms: max(30_000, min(bt * 4, 60_000)),
      agreement_window_ms: @agreement_ms
    }
  end

  defp apply_event(node, {t, kind, id, n}, providers, chain, skew) do
    p = Enum.find(providers, &(&1.id == id))
    host = t + skew

    case kind do
      :ws ->
        header =
          case report(p, chain, t, nil) do
            nil -> header(chain, 1, n)
            reported -> reported
          end

        put(node, {id, :ws}, observation(p, :ws, header, host, nil))

      :poll ->
        case report(p, chain, t, nil) do
          nil ->
            node

          reported ->
            height_only = Map.take(reported, ["number"])

            put(
              node,
              {id, :http},
              observation(p, :http, height_only, host, node.registry[{id, :http}])
            )
        end
    end
  end

  defp put(node, key, observation),
    do: %{node | registry: Map.put(node.registry, key, observation)}

  defp simulate(policy, reads, events, providers, chain, opts) do
    skew = Map.get(opts, :skew_ms, 0)
    replicas = Map.get(opts, :replicas, 1)
    nodes = List.duplicate(new_node(opts), replicas) |> List.to_tuple()

    initial = %{
      nodes: nodes,
      events: events,
      rr: 0,
      last: nil,
      stats: %{
        reads: 0,
        held: 0,
        calls: 0,
        old_a: 0,
        old_b: 0,
        backwards: 0,
        errors: 0,
        max_back: 0,
        held_old: 0
      }
    }

    final =
      reads
      |> Enum.with_index()
      |> Enum.reduce(initial, fn {t, i}, state ->
        {due, rest} = Enum.split_while(state.events, fn {at, _, _, _} -> at <= t end)

        nodes =
          state.nodes
          |> Tuple.to_list()
          |> Enum.map(fn node ->
            Enum.reduce(due, node, &apply_event(&2, &1, providers, chain, skew))
          end)
          |> List.to_tuple()

        replica = rem(i, replicas)

        {answer, held?, calls, node, rr} =
          read(policy, elem(nodes, replica), t, t + skew, providers, chain, opts, state.rr)

        nodes = put_elem(nodes, replica, node)

        score(
          %{state | nodes: nodes, events: rest, rr: rr},
          answer,
          held?,
          calls,
          best(providers, t) + @base
        )
      end)

    final.stats
  end

  defp score(state, answer, held?, calls, best) do
    s = %{state.stats | reads: state.stats.reads + 1, calls: state.stats.calls + calls}

    case answer do
      nil ->
        %{state | stats: %{s | errors: s.errors + 1}}

      a ->
        back = if state.last, do: max(0, state.last - a), else: 0

        s = %{
          s
          | held: s.held + if(held?, do: 1, else: 0),
            old_a: s.old_a + if(a <= best - 2, do: 1, else: 0),
            old_b: s.old_b + if(a == best - 1, do: 1, else: 0),
            held_old: s.held_old + if(held? and a < best, do: 1, else: 0),
            backwards: s.backwards + if(back > 0, do: 1, else: 0),
            max_back: max(s.max_back, back)
        }

        %{state | last: a, stats: s}
    end
  end

  defp read(:off, node, t, _now, providers, chain, opts, rr) do
    index = if opts[:strategy] == :priority, do: 0, else: rr
    p = Enum.at(providers, rem(index, length(providers)))

    answer =
      case report(p, chain, t, nil) do
        nil -> nil
        h -> h["number"] |> Quantity.decode() |> elem(1)
      end

    {answer, false, 1, node, rr + 1}
  end

  defp read(policy, node, t, now, providers, chain, opts, rr) do
    snapshot = HeadComparison.derive(@chain, Map.values(node.registry), node.policy, now, 0, nil)

    case policy == :hold and hold(node, snapshot, now) do
      {:some, _age} -> {node.floor.height, true, 0, node, rr}
      _ -> ask(node, snapshot, t, now, providers, chain, opts, rr)
    end
  end

  defp hold(
         %{floor: %{height: height, hash: hash, epoch: %{slot_run: run} = epoch}} = node,
         snapshot,
         now
       )
       when is_integer(height) do
    reference =
      if snapshot.qualification == :qualified and now <= snapshot.valid_through_ms,
        do: {:some, snapshot.reference_height},
        else: :none

    voters =
      if reference == :none,
        do: 0,
        else:
          for(
            id <- snapshot.supporting_instances,
            transport <- [:http, :ws],
            %HeadObservation{height: ^height, block_hash: seen, block_timestamp: s} <- [
              node.registry[{id, transport}]
            ],
            is_binary(seen) and is_integer(s) and s * 1_000 == epoch.block_timestamp_ms and
              String.downcase(seen) == hash,
            uniq: true,
            do: id
          )
          |> length()

    Head.hold(now, {height, epoch.block_timestamp_ms, run}, voters, reference)
  end

  defp hold(_node, _snapshot, _now), do: :none

  defp ask(node, snapshot, t, now, providers, chain, opts, rr) do
    floor = node.floor
    bounds = {floor, node.policy.block_time_ms, @agreement_ms}
    max_age = Head.max_age_ms(Head.block_time(opts.configured_ms))

    Enum.reduce_while(1..@attempts, {nil, false, 0, node, rr}, fn attempt,
                                                                  {_, _, calls, node, rr} ->
      index = if opts[:strategy] == :priority, do: attempt - 1, else: rr
      p = Enum.at(providers, rem(index, length(providers)))
      target = if attempt == 1, do: :none, else: Head.target(:retry, now, bounds)
      selector = if target == :none, do: nil, else: elem(target, 1)
      reported = report(p, chain, t, selector)

      node =
        if attempt == 1 and reported, do: client_observation(node, p, reported, now), else: node

      result =
        with %{} <- reported,
             {:ok, height} <- Quantity.decode(reported["number"]),
             {:ok, ts} <- Quantity.decode(reported["timestamp"]),
             decoded = {:ok, height, ts, reported},
             action when action in [:advance, :reseat] <-
               Head.header(now, decoded, {target, bounds, max_age}),
             :ok <- reference_check(snapshot, node, p.id, height, now),
             {:ok, node} <-
               install(
                 node,
                 action,
                 height,
                 String.downcase(reported["hash"]),
                 p.id,
                 ts * 1_000,
                 now
               ) do
          {:ok, height, node}
        else
          _ -> :rejected
        end

      case result do
        {:ok, height, node} -> {:halt, {height, false, calls + 1, node, rr + 1}}
        :rejected -> {:cont, {nil, false, calls + 1, node, rr + 1}}
      end
    end)
  end

  defp client_observation(node, p, reported, now) do
    case node.registry[{p.id, :http}] do
      %{observed_at_ms: at} when now - at < @sample_ms -> node
      previous -> put(node, {p.id, :http}, observation(p, :http, reported, now, previous))
    end
  end

  defp reference_check(snapshot, node, source, height, now) do
    if snapshot.qualification == :qualified and now <= snapshot.valid_through_ms do
      bt = node.policy.block_time_ms
      band = HeadComparison.agreement_blocks(node.policy)
      credit = fn at -> div(max(now - at, 0) + bt - 1, bt) end

      corroborated? =
        Enum.any?(node.registry, fn {{id, _}, o} ->
          id != source and height <= o.height + band + credit.(o.observed_at_ms)
        end)

      if height > snapshot.reference_height + credit.(snapshot.reference_observed_at_ms) + band and
           not corroborated?,
         do: :refused,
         else: :ok
    else
      :ok
    end
  end

  defp install(node, action, height, hash, source, ts, now) do
    floor = node.floor

    previous =
      {floor.height, floor.epoch[:block_timestamp_ms], floor.epoch[:slot_run] || {0, 0, 0}}

    epoch = %{
      source: source,
      block_timestamp_ms: ts,
      installed_at_ms: now,
      slot_run: Head.slot_run(previous, height, ts, now)
    }

    replace = %{node | floor: %{height: height, hash: hash, epoch: epoch}}

    cond do
      action == :reseat -> {:ok, replace}
      is_nil(floor.height) or height > floor.height -> {:ok, replace}
      height < floor.height -> {:ok, node}
      hash == floor.hash -> {:ok, node}
      floor.epoch[:source] == source -> {:ok, replace}
      true -> :block_hash_changed
    end
  end
end
