defmodule SelectorReplay do
  @moduledoc ~S"""
  Replays previously observed cursor rankings and the runner's reached prefix offline.

  Use fresh trace build paths. Ordinary builds compile the probes out. Set the trace
  file at build and run time. Pass absolute paths to the release and trace files.

      export PATH=/opt/homebrew/opt/erlang@28/bin:$PATH
      mkdir -p _build/replay/profiles
      cp test/support/profiles/*.yml _build/replay/profiles/
      export MIX_BUILD_PATH="$PWD/_build/replay-test"
      export LASSO_SELECTOR_TRACE="$PWD/_build/replay/differential.records"
      PORT=48731 LASSO_TEST_HARNESS=1 LASSO_DIFF_SEEDS=1-150 \
        LASSO_PROFILES_DIR="$PWD/_build/replay/profiles" \
        LASSO_DIFF_TRACE="$PWD/_build/replay/differential.jsonl" \
        MIX_ENV=test mix test --include differential harness/test/support/differential_scenarios_test.exs

      MIX_ENV=test mix run --no-start scripts/replay/selector.exs \
        SelectorReplay.Current _build/replay/differential.records

      export MIX_BUILD_PATH="$PWD/_build/replay-prod"
      export LASSO_SELECTOR_TRACE="$PWD/_build/replay/trial.records"
      MIX_ENV=prod mix release
      PORT_BASE=44000 REPEATS=1 DURATION=60 OUT="$PWD/_build/replay/trials" \
        LASSO_REL="$MIX_BUILD_PATH/rel/lasso" scripts/trial/run.sh S1,S3,S5,L1,B1
      MIX_ENV=prod mix run --no-start scripts/replay/selector.exs \
        SelectorReplay.Current _build/replay/trial.records

  A candidate module implements `rank(rule, arguments, context)`, returning route IDs
  in rank order. Route IDs are `{provider_id, transport, instance_id}`. Rules and
  arguments match the pure LassoCore.Rank calls. Context contains method, family, chain,
  block_age, strategy, and the earlier successful current-block means by route.
  Optionally pass a .exs file defining the module before the module name.

  The recorder never opens extra channels. The comparison preserves the live runner's
  operation sequence. A different order uses same-operation observations first,
  then the earliest applicable observation from the phase, then an available-route
  assumption. The report counts records that needed an assumed channel lookup.
  Recorded steering and exclusion actions are held fixed. A replay is a comparison of
  route order and cursor decisions, with no simulated RPC responses or latency claims.
  """

  alias Lasso.RPC.{RoutingPlan, SelectionFilters}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.{CandidateCursor, ReplayProbe}
  alias LassoCore.Rank

  defmodule Current do
    def rank(rule, arguments, _context), do: apply(Rank, rule, arguments)
  end

  def main(args) do
    {module, paths} =
      case Enum.drop_while(args, &(&1 == "--")) do
        [file, name | paths] when paths != [] ->
          if String.ends_with?(file, ".exs") do
            Code.require_file(file)
            {name, paths}
          else
            {file, [name | paths]}
          end

        [name, path] ->
          {name, [path]}

        _ ->
          raise "usage: selector.exs [candidate.exs] SelectorModule recording [recording ...]"
      end

    unless Map.has_key?(
             %CandidateCursor{
               plan: nil,
               method: nil,
               filters: nil,
               head_snapshot: nil,
               learned_scope: nil,
               descriptors: [],
               limit: 0
             },
             :replay_phase
           ) do
      raise "use the trace build that created the recording"
    end

    selector = Module.concat([module])
    Code.ensure_loaded!(selector)

    # Safe ETF decoding requires the recorded strategy and vendor atoms to exist.
    Code.ensure_loaded!(ReplayProbe)
    Code.ensure_loaded!(Lasso.RPC.Selection.SiblingLast)
    Code.ensure_loaded!(Lasso.RPC.Strategies.Registry)

    failures =
      Enum.map(paths, fn path ->
        {stats, _means} =
          path
          |> File.stream!()
          |> Stream.map(fn line ->
            line |> String.trim_trailing() |> Base.decode64!() |> :erlang.binary_to_term([:safe])
          end)
          |> Enum.reduce({%{}, %{}}, fn record, {stats, means} ->
            analyze(record, selector, stats, means)
          end)

        report(path, stats)
        get(stats, :baseline_mismatch)
      end)

    if Enum.any?(failures, &(&1 > 0)), do: System.halt(1)
  end

  defp analyze(
         %{version: 1, strategy: strategy, method: method, events: events},
         selector,
         stats,
         means
       ) do
    stats = bump(stats, :requests)

    cond do
      {:path, :eager} in events ->
        {bump(stats, :eager), means}

      Enum.any?(events, &match?({:initial, _}, &1)) ->
        context = %{method: method, family: Workload.family(method)}

        result = %{
          states: %{},
          ranks: [],
          phases: [],
          popped: false,
          assumed: false,
          baseline_mismatch: false,
          observations: observations(events)
        }

        {result, stats} =
          Enum.reduce(
            events,
            {result, bump(stats, :replayed)},
            &step(&1, &2, selector, context, means)
          )

        stats =
          stats
          |> maybe_bump(:first, Enum.any?(result.phases, & &1.first))
          |> maybe_bump(:order, Enum.any?(result.phases, & &1.order))
          |> maybe_bump(:popped, result.popped)
          |> maybe_bump(:assumed, result.assumed)
          |> maybe_bump(:baseline_mismatch, result.baseline_mismatch)
          |> breakdown(:strategy, strategy, result.phases)
          |> breakdown(:family, context.family, result.phases)

        stats =
          result.phases
          |> Enum.group_by(& &1.block_age)
          |> Enum.reduce(stats, fn {age, phases}, acc ->
            breakdown(acc, :block_age, age, phases)
          end)

        {stats, add_samples(means, events, context.family)}

      true ->
        {bump(stats, :no_cursor), means}
    end
  end

  defp step({:rank, rule, arguments}, {result, stats}, _selector, _context, _means),
    do: {%{result | ranks: [{rule, arguments} | result.ranks]}, stats}

  defp step({:initial, phase}, {result, stats}, selector, context, means) do
    method = Map.get(phase, :method, context.method)

    context =
      context
      |> Map.merge(Map.take(phase, [:chain, :strategy, :block_age]))
      |> Map.merge(%{method: method, family: Workload.family(method)})

    prior = Map.get(means, {phase.chain, context.family}, %{})

    context =
      Map.put(
        context,
        :current_block_means,
        Map.new(prior, fn {route, {sum, n}} -> {route, sum / n} end)
      )

    old = phase.ranked
    {baseline, deferred} = rank(phase, result.ranks, Current, context)
    {new, new_deferred} = rank(phase, result.ranks, selector, context)

    changed = %{
      first: List.first(old) != List.first(new),
      order: old != new,
      block_age: phase.block_age
    }

    mismatch = result.baseline_mismatch or baseline != old or deferred != phase.deferred

    states =
      Map.put(
        result.states,
        phase.phase,
        {cursor(phase, baseline, deferred, context.method),
         cursor(phase, new, new_deferred, context.method)}
      )

    stats =
      stats
      |> maybe_bump({:pair, label(List.first(old)), label(List.first(new))}, changed.first)

    {%{
       result
       | states: states,
         ranks: [],
         phases: [changed | result.phases],
         baseline_mismatch: mismatch
     }, stats}
  end

  defp step(
         {:operation, name, phase, from, to, args, inputs, expected},
         {result, stats},
         _selector,
         _context,
         _means
       ) do
    {baseline, alternative} = Map.fetch!(result.states, from)
    {baseline, baseline_mismatch, _} = operation(baseline, name, args, inputs, expected, nil)
    available = Map.fetch!(result.observations, phase)

    {alternative, mismatch, assumed} =
      operation(alternative, name, args, inputs, expected, available)

    popped = match?({:ok, _}, expected) or expected in [:done, :stale, :unavailable]
    states = if to, do: Map.put(result.states, to, {baseline, alternative}), else: result.states

    {%{
       result
       | states: states,
         baseline_mismatch: result.baseline_mismatch or baseline_mismatch,
         popped: result.popped or (popped and mismatch),
         assumed: result.assumed or assumed
     }, stats}
  end

  defp step(_event, acc, _selector, _context, _means), do: acc

  defp observations(events) do
    Enum.reduce(events, %{}, fn
      {:operation, _, phase, _, _, _, inputs, _}, phases ->
        current = Map.new(Enum.reverse(inputs))
        Map.update(phases, phase, current, &Map.merge(current, &1))

      _event, phases ->
        phases
    end)
  end

  defp rank(phase, ranks, selector, context) do
    {precedence, strategy} = Enum.split_with(ranks, fn {rule, _} -> rule == :precedence end)

    ordered =
      case strategy do
        [{rule, arguments}] ->
          ranked = selector.rank(rule, arguments, context) |> resolve_ranked_aliases(phase)
          plan = struct(RoutingPlan, route: route(phase.listed))
          RoutingPlan.route_first(plan, ranked, &elem(&1, 0))

        [] ->
          # Selection bypasses the ranker for zero or one eligible candidate.
          phase.before_effects
      end

    case precedence do
      [{:precedence, [entries]}] ->
        inputs = Map.new(entries, fn {item, class, learned?} -> {item, {class, learned?}} end)

        {ordered, deferred, _} =
          Rank.precedence(
            Enum.map(ordered, fn item ->
              {class, learned?} = Map.fetch!(inputs, item)
              {item, class, learned?}
            end)
          )

        {ordered, MapSet.new(deferred, fn {_, transport, instance} -> {instance, transport} end)}

      [] ->
        {ordered, MapSet.new()}
    end
  end

  # The ranked constructor resolves aliases by physical instance and transport before
  # applying the route's provider preference.
  defp resolve_ranked_aliases(ordered, %{ranked_cursor: true, before_effects: descriptors}) do
    aliases =
      Map.new(descriptors, fn {_, transport, instance} = item -> {{instance, transport}, item} end)

    Enum.map(ordered, fn {_, transport, instance} ->
      Map.fetch!(aliases, {instance, transport})
    end)
  end

  defp resolve_ranked_aliases(ordered, _phase), do: ordered

  defp route(nil), do: nil
  defp route(providers), do: %{providers: providers}

  defp cursor(phase, ordered, deferred, method) do
    descriptors =
      Enum.map(ordered, fn {id, transport, instance} ->
        provider = %{id: id, instance_id: instance, config: %{}}
        if phase.ranked_cursor, do: {:ranked, provider, transport}, else: {provider, transport}
      end)

    struct!(CandidateCursor,
      plan: struct(RoutingPlan, providers: phase.providers),
      method: method,
      filters: struct(SelectionFilters, phase.filters),
      head_snapshot: :unavailable,
      learned_scope: nil,
      descriptors: descriptors,
      deferred_routes: deferred,
      diversity_seen: phase.diversity,
      limit: phase.limit
    )
  end

  defp operation(cursor, name, args, inputs, expected, available) do
    # The tape contains only cursor inputs. It has no channels that can dispatch.
    case ReplayProbe.offline(inputs, available, fn ->
           apply(CandidateCursor, name, [cursor | args])
         end) do
      {:ok, result, remaining, assumptions} ->
        outcome = ReplayProbe.outcome(result)
        mismatch = outcome != expected or (is_nil(available) and remaining != [])

        {remaining_cursor(result, cursor), mismatch,
         Enum.any?(assumptions, &match?({:channel, _, _}, &1))}

      {:unreached, _key} ->
        {cursor, true, false}
    end
  end

  defp remaining_cursor({:ok, _channel, next}, _prior), do: next
  defp remaining_cursor({terminal, next}, _prior) when terminal in [:done, :stale], do: next
  defp remaining_cursor(%CandidateCursor{} = next, _prior), do: next
  defp remaining_cursor(_result, prior), do: prior

  defp add_samples(means, events, family) do
    phase =
      Enum.find_value(Enum.reverse(events), fn
        {:initial, phase} -> phase
        _ -> nil
      end)

    if phase.block_age in [:latest, :current] do
      Enum.reduce(events, means, fn
        {:success, route, ms}, acc when is_number(ms) and ms > 0 ->
          Map.update(acc, {phase.chain, family}, %{route => {ms, 1}}, fn routes ->
            Map.update(routes, route, {ms, 1}, fn {sum, count} -> {sum + ms, count + 1} end)
          end)

        _, acc ->
          acc
      end)
    else
      means
    end
  end

  defp breakdown(stats, dimension, value, phases) do
    stats
    |> bump({dimension, value, :replayed})
    |> maybe_bump({dimension, value, :first}, Enum.any?(phases, & &1.first))
    |> maybe_bump({dimension, value, :order}, Enum.any?(phases, & &1.order))
  end

  defp label(nil), do: nil
  defp label({id, transport, _instance}), do: {id, transport}
  defp bump(stats, key), do: Map.update(stats, key, 1, &(&1 + 1))
  defp maybe_bump(stats, key, true), do: bump(stats, key)
  defp maybe_bump(stats, _key, false), do: stats
  defp get(stats, key), do: Map.get(stats, key, 0)
  defp share(_count, 0), do: "0/0"
  defp share(count, total), do: "#{count}/#{total} (#{Float.round(count * 100 / total, 2)}%)"

  defp report(path, stats) do
    requests = get(stats, :requests)
    replayed = get(stats, :replayed)

    IO.puts("""
    #{path}
    Requests recorded: #{requests}
    Eager selection: #{share(get(stats, :eager), requests)}
    Other requests without a cursor: #{share(get(stats, :no_cursor), requests)}
    Records replayed: #{replayed}
    First choice changed: #{share(get(stats, :first), replayed)}
    Full order changed: #{share(get(stats, :order), replayed)}
    Reached prefix changed: #{share(get(stats, :popped), replayed)}
    Unobserved channel assumed available: #{share(get(stats, :assumed), replayed)}
    Current-selector determinism mismatches: #{get(stats, :baseline_mismatch)}
    """)

    for dimension <- [:strategy, :family, :block_age] do
      IO.puts("#{dimension} | first choice changed | full order changed")

      stats
      |> Enum.flat_map(fn
        {{^dimension, value, :replayed}, total} -> [{value, total}]
        _ -> []
      end)
      |> Enum.sort()
      |> Enum.each(fn {value, total} ->
        IO.puts(
          "#{value} | #{share(get(stats, {dimension, value, :first}), total)} | #{share(get(stats, {dimension, value, :order}), total)}"
        )
      end)
    end

    IO.puts("Top changed first choices (per phase):")

    stats
    |> Enum.flat_map(fn
      {{:pair, old, new}, count} -> [{-count, old, new}]
      _ -> []
    end)
    |> Enum.sort()
    |> Enum.take(20)
    |> Enum.each(fn {count, old, new} ->
      IO.puts("#{inspect(old)} -> #{inspect(new)}: #{-count}")
    end)
  end
end

SelectorReplay.main(System.argv())
