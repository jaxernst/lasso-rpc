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
  block age and strategy.
  Optionally pass a .exs file defining the module before the module name.

  The recorder never opens extra channels. The comparison preserves the live runner's
  operation sequence. At the first missing input in a recorded operation, the
  alternative's remaining cursor operations are unknown. The report counts these
  requests separately from observed prefix changes.
  Recorded steering and exclusion actions are held fixed. A replay is a comparison of
  route order and cursor decisions, with no simulated RPC responses or latency claims.
  """

  alias Lasso.RPC.{RoutingPlan, SelectionFilters}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.{CandidateCursor, Ranking, ReplayProbe}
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
        stats =
          path
          |> File.stream!()
          |> Stream.map(fn line ->
            line |> String.trim_trailing() |> Base.decode64!() |> :erlang.binary_to_term([:safe])
          end)
          |> Enum.reduce(%{}, &analyze(&1, selector, &2))

        report(path, stats)
        get(stats, :baseline_mismatch)
      end)

    if Enum.any?(failures, &(&1 > 0)), do: System.halt(1)
  end

  defp analyze(%{version: 1, method: method, events: events}, selector, stats) do
    stats = bump(stats, :requests)

    cond do
      {:path, :eager} in events ->
        bump(stats, :eager)

      Enum.any?(events, &match?({:initial, _}, &1)) ->
        context = %{method: method, family: Workload.family(method)}

        result = %{
          states: %{},
          ranks: [],
          phases: %{},
          popped: false,
          unknown: false,
          baseline_mismatch: false
        }

        {result, stats} =
          Enum.reduce(
            events,
            {result, bump(stats, :replayed)},
            &step(&1, &2, selector, context)
          )

        stats =
          stats
          |> maybe_bump(:first, changed?(Map.values(result.phases), :first))
          |> maybe_bump(:order, changed?(Map.values(result.phases), :order))
          |> maybe_bump(:popped, result.popped)
          |> maybe_bump(:unknown, result.unknown)
          |> maybe_bump(:baseline_mismatch, result.baseline_mismatch)
          |> breakdown(:family, context.family, Map.values(result.phases))

        result.phases
        |> Map.values()
        |> Enum.group_by(& &1.block_age)
        |> Enum.reduce(stats, fn {age, phases}, acc ->
          breakdown(acc, :block_age, age, phases)
        end)

      true ->
        bump(stats, :no_cursor)
    end
  end

  defp step({:rank, rule, arguments}, {result, stats}, _selector, _context),
    do: {%{result | ranks: [{rule, arguments} | result.ranks]}, stats}

  defp step({:initial, phase}, {result, stats}, selector, context) do
    method = Map.get(phase, :method, context.method)

    context =
      context
      |> Map.merge(Map.take(phase, [:chain, :strategy, :block_age]))
      |> Map.merge(%{method: method, family: Workload.family(method)})

    old = phase.ranked
    {baseline, deferred} = rank(phase, result.ranks, Current, context)
    {new, new_deferred} = rank(phase, result.ranks, selector, context)

    changed = %{
      first: List.first(old) != List.first(new),
      order: old != new,
      block_age: phase.block_age,
      popped: false,
      unknown: false
    }

    mismatch = result.baseline_mismatch or baseline != old or deferred != phase.deferred

    states =
      Map.put(
        result.states,
        phase.phase,
        {cursor(phase, baseline, deferred, context.method),
         cursor(phase, new, new_deferred, context.method)}
      )

    {%{
       result
       | states: states,
         ranks: [],
         phases: Map.put(result.phases, phase.phase, changed),
         baseline_mismatch: mismatch
     }, stats}
  end

  defp step(
         {:operation, name, phase, from, to, args, inputs, expected},
         {result, stats},
         _selector,
         _context
       ) do
    {baseline, alternative} = Map.fetch!(result.states, from)
    {baseline, baseline_status} = operation(baseline, name, args, inputs, expected, :exact)

    {alternative, status} =
      if result.unknown do
        {alternative, :unknown}
      else
        operation(alternative, name, args, inputs, expected, :alternative)
      end

    reached? = match?({:ok, _}, expected) or expected in [:done, :stale, :unavailable]
    popped = reached? and status == :changed
    unknown = status == :unknown
    states = if to, do: Map.put(result.states, to, {baseline, alternative}), else: result.states

    phases =
      Map.update!(result.phases, phase, fn stats ->
        %{stats | popped: stats.popped or popped, unknown: stats.unknown or unknown}
      end)

    {%{
       result
       | states: states,
         phases: phases,
         baseline_mismatch: result.baseline_mismatch or baseline_status != :same,
         popped: result.popped or popped,
         unknown: result.unknown or unknown
     }, stats}
  end

  defp step(_event, acc, _selector, _context), do: acc

  defp rank(phase, ranks, selector, context) do
    {knowledge, strategy} = Enum.split_with(ranks, &match?({:precedence, _}, &1))

    ranked =
      case strategy do
        [{rule, arguments}] -> selector.rank(rule, arguments, context)
        [] -> phase.before_effects
      end

    aliases =
      if phase.ranked_cursor do
        Map.new(phase.before_effects, fn {_, transport, instance} = item ->
          {{instance, transport}, item}
        end)
      end

    plan = struct(RoutingPlan, route: phase.listed && %{providers: phase.listed})

    {_, order, nil} =
      Ranking.prepare(
        plan,
        {ranked, nil},
        aliases,
        &ReplayProbe.recorded_knowledge(knowledge, &1, &2)
      )

    order
  end

  defp cursor(phase, ordered, deferred, method) do
    providers = Map.new(phase.providers, &{&1.id, &1})

    descriptors =
      Enum.map(ordered, fn {id, transport, instance} ->
        provider =
          providers
          |> Map.fetch!(id)
          |> Map.merge(%{instance_id: instance, config: %{}})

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

  defp operation(cursor, name, args, inputs, expected, mode) do
    case ReplayProbe.offline(inputs, mode, fn ->
           apply(CandidateCursor, name, [cursor | args])
         end) do
      {:ok, result, remaining} ->
        same? = ReplayProbe.outcome(result) == expected and (mode != :exact or remaining == [])
        {remaining_cursor(result, cursor), if(same?, do: :same, else: :changed)}

      :unknown ->
        {cursor, :unknown}
    end
  end

  defp remaining_cursor({:ok, _channel, next}, _prior), do: next
  defp remaining_cursor({terminal, next}, _prior) when terminal in [:done, :stale], do: next
  defp remaining_cursor(%CandidateCursor{} = next, _prior), do: next
  defp remaining_cursor(_result, prior), do: prior

  defp breakdown(stats, dimension, value, phases) do
    Enum.reduce(
      [:first, :order, :popped, :unknown],
      bump(stats, {dimension, value, :replayed}),
      fn key, acc ->
        maybe_bump(acc, {dimension, value, key}, changed?(phases, key))
      end
    )
  end

  defp changed?(phases, key), do: Enum.any?(phases, &Map.fetch!(&1, key))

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
    Observed prefix changed: #{share(get(stats, :popped), replayed)}
    Reached prefix unknown: #{share(get(stats, :unknown), replayed)}
    Current-selector determinism mismatches: #{get(stats, :baseline_mismatch)}
    """)

    for dimension <- [:family, :block_age] do
      IO.puts(
        "#{dimension} | first choice changed | full order changed | reached prefix changed | unknown"
      )

      stats
      |> Enum.flat_map(fn
        {{^dimension, value, :replayed}, total} -> [{value, total}]
        _ -> []
      end)
      |> Enum.sort()
      |> Enum.each(fn {value, total} ->
        IO.puts(
          "#{value} | #{share(get(stats, {dimension, value, :first}), total)} | #{share(get(stats, {dimension, value, :order}), total)} | #{share(get(stats, {dimension, value, :popped}), total)} | #{share(get(stats, {dimension, value, :unknown}), total)}"
        )
      end)
    end
  end
end

SelectorReplay.main(System.argv())
