defmodule LassoCore.EngineTest do
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation
  alias LassoCore.Engine

  @transcripts Path.join(__DIR__, "vectors/engine.transcripts")
  @external_resource @transcripts
  @deadline 1_000
  @law_seeds 4_000

  test "transcripts emit exact commands" do
    {:ok, vectors} = :file.consult(@transcripts)

    for {name, policy, deadline, steps} <- vectors do
      Enum.reduce(steps, Engine.new(policy, %{deadline_us: deadline}), fn
        {now, event, expected}, state ->
          {state, commands} = Engine.step(state, event, now, div(now, 1_000))
          assert commands == expected, "#{name} at #{now}, event #{inspect(event)}"
          state
      end)
    end
  end

  test "result classes declare the runner evidence reads" do
    assert Engine.result_evidence() == %{
             missing_block: [:recovery],
             block_not_available: [:head_window, :exhaustion],
             log_failure: [:range_translation, :exhaustion],
             failure: [:exhaustion]
           }
  end

  test "execution laws hold for serial and hedged walks" do
    for seed <- 1..@law_seeds, hedge <- [:none, 100] do
      :rand.seed(:exsss, {seed, seed * 3, seed * 5})
      policy = %{settle: :first_accepted, max_sends: pick([1, 2, 3]), hedge_after_us: hedge}
      count = pick([0, 1, 2, 3, 4, 5])
      fleet = for route <- 0..(count - 1)//1, do: upstream(route)

      run =
        EngineSimulation.run(policy, @deadline, fleet, abort_at: pick([nil, nil, 3, 120, 700]))

      context = "seed #{seed}, hedge #{hedge}\n#{inspect(run.log, limit: :infinity)}"
      check_laws(run, policy, context)
    end
  end

  defp upstream(route) do
    %{
      route: route,
      gate:
        pick([
          :open,
          :open,
          :open,
          {:blocked, {:route, :circuit}},
          {:blocked, {:quota, :busy}},
          {:blocked, {:request, :limited}}
        ]),
      result:
        pick([
          {:ok, route},
          {:app_error, route},
          {:failure, route, :network_error},
          {:rejected_stale, route, :retry},
          {:rejected_stale, route, :stop},
          :hang
        ]),
      delay: pick([5, 50, 150, 400, 900, 1_200])
    }
  end

  defp pick(options), do: Enum.at(options, :rand.uniform(length(options)) - 1)

  defp check_laws(run, policy, context) do
    {before, rest} =
      Enum.split_while(run.log, fn {_, entry} -> not match?({:finish, _}, entry) end)

    assert [{at, {:finish, %{v: 1} = outcome}} | after_finish] = rest, context
    assert at <= @deadline, context
    assert Enum.all?(after_finish, fn {_, entry} -> match?({:event, _}, entry) end), context

    launches =
      for {at, {:dispatch, id, role, binding, :request, deadline}} <- before,
          do: {at, id, role, binding, deadline}

    reports = for {_, {:event, {:result, id, result}}} <- before, do: {id, result}
    cancels = for {_, {:cancel, id, reason}} <- before, do: {id, reason}
    dispatched = for {_, id, _, _, _} <- launches, do: id

    assert Enum.sort(dispatched) == Enum.sort(Enum.map(reports ++ cancels, &elem(&1, 0))), context

    assert Enum.all?(launches, fn {at, _, _, _, deadline} ->
             at < deadline and deadline == @deadline
           end),
           context

    assert outcome.sends == length(run.sends), context
    assert outcome.sends <= policy.max_sends, context
    assert Enum.all?(for({at, {:timer, wake}} <- before, do: wake > at)), context

    accepted = for {id, {kind, _}} <- reports, kind in [:ok, :app_error], do: id
    failures = for {id, {:failure, _, _}} <- reports, do: id
    rejected = for {id, {:rejected_stale, _, _}} <- reports, do: {:attempt, id}

    refute outcome.reply in rejected, context

    case accepted do
      [id | _] ->
        assert outcome.reply == {:attempt, id}, context

        assert Enum.all?(cancels, fn {loser, reason} -> loser != id and reason == :winner end),
               context

      [] ->
        case outcome.reply do
          {:attempt, id} -> assert id == List.last(failures), context
          _ -> :ok
        end
    end

    check_authority(before, context)
    sent_ids = Enum.map(run.sends, &elem(&1, 0))
    hedges = for {_, id, :hedge, _, _} <- launches, id in sent_ids, do: id
    assert length(hedges) <= if(policy.hedge_after_us == :none, do: 0, else: 1), context
  end

  defp check_authority(entries, context) do
    Enum.reduce(entries, {MapSet.new(), false}, fn
      {_, {:event, {:result, _, {kind, route}}}}, {learned, aborted}
      when kind in [:ok, :app_error] ->
        {MapSet.put(learned, route), aborted}

      {_, {:event, {:result, _, {:failure, route, _}}}}, {learned, aborted} ->
        {MapSet.put(learned, route), aborted}

      {_, {:event, {:abort, _}}}, {learned, _} ->
        {learned, true}

      {_, {:dispatch, _, _, binding, _, _}}, {learned, aborted} = acc ->
        refute aborted, context

        case binding do
          :next -> :ok
          {:next, :discard_passed_over} -> :ok
          {:route, route} -> assert MapSet.member?(learned, route), context
        end

        acc

      _, acc ->
        acc
    end)
  end
end
