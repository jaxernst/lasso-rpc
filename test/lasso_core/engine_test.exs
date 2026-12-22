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

          assert commands == expected,
                 "#{name} at #{now}, event #{inspect(event)}: #{inspect(commands)} != #{inspect(expected)}"

          if name == :upstream_code_and_revert_data and match?({:result, _, _}, event) do
            response = %{1 => {-32_042, %{"data" => "0x08c379a0", "detail" => "reverted"}}}
            assert [{:finish, %{reply: {:held, id, :as_is}}}] = commands
            assert response[id] == {-32_042, %{"data" => "0x08c379a0", "detail" => "reverted"}}
          end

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

  test "execution laws hold for serial walks" do
    for seed <- 1..@law_seeds do
      :rand.seed(:exsss, {seed, seed * 3, seed * 5})
      policy = %{settle: :first_accepted, max_sends: pick([1, 2, 3]), hedge: :none}
      count = pick([0, 1, 2, 3, 4, 5])
      fleet = for route <- 0..(count - 1)//1, do: upstream(route)

      run =
        EngineSimulation.run(policy, @deadline, fleet, abort_at: pick([nil, nil, 3, 120, 700]))

      context = "seed #{seed}\n#{inspect(run.log, limit: :infinity)}"
      check_laws(run, policy, context)
    end
  end

  test "execution laws hold for hedged walks" do
    for seed <- 1..@law_seeds do
      :rand.seed(:exsss, {seed, seed * 7, seed * 11})

      policy = %{
        settle: :first_accepted,
        max_sends: pick([1, 2, 3]),
        hedge: :budgeted,
        hedge_send: pick([:within_cap, :spare])
      }

      count = pick([0, 1, 2, 3, 4, 5])
      fleet = for route <- 0..(count - 1)//1, do: upstream(route)

      run =
        EngineSimulation.run(policy, @deadline, fleet,
          abort_at: pick([nil, nil, 3, 120, 700]),
          hedge_after: pick([100, 200, 600])
        )

      context = "seed #{seed}\n#{inspect(run.log, limit: :infinity)}"
      check_laws(run, policy, context)
      check_race(run.log, context)
    end
  end

  test "a start outside the runner's policy fails its clause" do
    policy = %{settle: :first_accepted, max_sends: 3, hedge: :none}
    deadline = %{deadline_us: 100}

    unbounded = Map.put(policy, :hedge_send, :unbounded)

    for outside <- [%{policy | max_sends: 0}, %{policy | hedge: 10}, unbounded] do
      assert_raise FunctionClauseError, fn -> Engine.new(outside, deadline) end
    end

    signed = {:start, %{signed_send: {:send_raw, "0xabc", :public}}, [], %{}}

    assert_raise FunctionClauseError, fn ->
      Engine.step(Engine.new(policy, deadline), signed, 0, 0)
    end
  end

  test "a serial request fails a timeout delivered before its deadline" do
    policy = %{settle: :first_accepted, max_sends: 3, hedge: :none}

    {engine, [{:dispatch, 1, :primary, :next, :request, 100}]} =
      Engine.step(Engine.new(policy, %{deadline_us: 100}), {:start, %{}, [], %{}}, 0, 0)

    assert_raise FunctionClauseError, fn -> Engine.step(engine, :timeout, 50, 0) end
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
          {:failure, route, :execution_revert, :terminal, %{}},
          {:failure, route, :network_error, :fallback, %{}},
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
    assert outcome.sends <= send_cap(policy, launches), context
    refute Enum.any?(before, &match?({_, {:timer, _}}, &1)), context

    accepted = for {id, {:ok, _}} <- reports, do: id
    failures = for {id, {:failure, _, _, _, _}} <- reports, do: id
    rejected = for {id, {:rejected_stale, _, _}} <- reports, do: {:attempt, id}

    refute outcome.reply in rejected, context

    case accepted do
      [id | _] ->
        assert outcome.reply == {:attempt, id}, context

        assert Enum.all?(cancels, fn {loser, reason} -> loser != id and reason == :winner end),
               context

      [] ->
        case outcome.reply do
          {:held, id, _} -> assert id == List.last(failures), context
          _ -> :ok
        end
    end

    check_no_dispatch_after_abort(before, context)

    roles =
      if policy.hedge == :none, do: [:primary, :retry], else: [:primary, :retry, :hedge]

    assert Enum.all?(launches, fn {_, _, role, _, _} -> role in roles end), context
  end

  # A spare hedge send raises the cap by one once a hedge is dispatched.
  defp send_cap(%{hedge_send: :spare, max_sends: cap}, launches) do
    if Enum.any?(launches, &match?({_, _, :hedge, _, _}, &1)), do: cap + 1, else: cap
  end

  defp send_cap(%{max_sends: cap}, _launches), do: cap

  # At most two attempts race, and a hedge starts only at a hedge point beside one pending attempt.
  defp check_race(log, context) do
    Enum.reduce(log, {[], nil}, fn
      {_, {:event, event}}, {pending, _} ->
        pending =
          case event do
            {:result, id, _} -> List.delete(pending, id)
            _ -> pending
          end

        {pending, event}

      {_, {:dispatch, id, role, _, _, _}}, {pending, event} ->
        if role == :hedge, do: assert(length(pending) == 1 and event != nil, context)
        assert length(pending) < 2, context
        {pending ++ [id], event}

      {_, {:cancel, id, reason}}, {pending, event} ->
        assert reason in [:winner, :deadline, :caller, :revoked], context
        {List.delete(pending, id), event}

      _, acc ->
        acc
    end)
  end

  defp check_no_dispatch_after_abort(entries, context) do
    Enum.reduce(entries, false, fn
      {_, {:event, {:abort, _}}}, _aborted ->
        true

      {_, {:dispatch, _, _, _, _, _}}, aborted ->
        refute aborted, context
        aborted

      _, aborted ->
        aborted
    end)
  end
end
