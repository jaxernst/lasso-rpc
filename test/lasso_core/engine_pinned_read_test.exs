defmodule LassoCore.EnginePinnedReadTest do
  @moduledoc """
  A state read pinned to a block number, hedged, against the same read walked serially.

  Every fleet of one to four candidates is enumerated. Each candidate answers, reports the
  block missing, fails or returns a definitive error, landing before or after the hedge point,
  hangs, or returns a revert or a missing method before it. A revert counts as an answer. The
  runner knows its head as reached, below the block, or not at all. A missing block arrives as a
  `block_not_available` failure whose head window steers the next send. The hedged walk's
  first hedge adds one send, as the runner grants a pinned state read. Each fleet is walked
  again with each pair of its candidates as the two transports of one upstream instance, where
  a hedge waits rather than race the instance in flight. Fleets that never steer are also
  hedged within the cap, as every other hedged read is. Fleets of two are also walked with a
  candidate the block reaches during the request.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation

  @deadline 1_000
  @hedge_after 200
  @height 100
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @within_cap Map.merge(@serial, %{hedge: :budgeted})
  @spare Map.merge(@within_cap, %{hedge_send: :spare})

  # The model's maximum delay for an error the hedged walk returns later than the serial walk: a
  # regression pin, not a latency promise. It comes from walking past a held definitive error
  # the serial walk would return. In [fail_slow, terminal_fast, hang] the serial walk errors at
  # 420 ms, while the hedged walk holds the hedge's error, retries the hung candidate and
  # returns that error at the 1000 ms deadline.
  @later_error_pin 580

  @behaviours [
    answer_fast: {:answer, 20},
    answer_slow: {:answer, 400},
    missing_fast: {:missing, 20},
    missing_slow: {:missing, 400},
    fail_fast: {:fail, 20},
    fail_slow: {:fail, 400},
    hang: :hang,
    revert_fast: {:revert, 20},
    terminal_fast: {:terminal, 20},
    terminal_slow: {:terminal, 400},
    method_missing_fast: {:method_missing, 20}
  ]
  # A first attempt cut off at its share of the deadline, a slow revert, refusals before a send
  # that last or clear, and a refusal that raises the cap.
  @refusals [
    fail_cutoff: {:fail, 600},
    revert_slow: {:revert, 400},
    breaker_open: {:refused, {:blocked, {:route, :walk_on}}},
    quota_refused: {:refused, :quota},
    cooling_down: {:refused, {:blocked_until, 300, {:route, :walk_on}}},
    history_refused: {:excluded, 20}
  ]
  @every @behaviours ++ @refusals
  # Candidates the block reaches 300 ms into the request: a send before then finds it missing.
  @catching_up [catchup: {:catchup, 20}, catchup_slow: {:catchup, 400}]
  @known @every ++ @catching_up
  @block_arrives 300
  # A hedge that finds the block missing before it arrives is asked again once the rest of the
  # walk is spent, so its answer can come later than the serial walk's. In
  # [missing_slow, catchup_slow] the serial walk answers at 800 ms and the hedged walk at 1000.
  @returned_wait 200
  @heads [reached: @height, below: @height - 1, unknown: nil]
  @shown 12

  @tag timeout: 600_000
  test "hedging a pinned read loses no answer, serves none later and bounds a later error" do
    assert_hedging(@spare, candidates(@behaviours, @heads))
  end

  test "hedging a read within its cap loses no answer and serves none later" do
    unsteered = Keyword.drop(@behaviours, [:missing_fast, :missing_slow])
    assert_hedging(@within_cap, candidates(unsteered, Keyword.take(@heads, [:reached])))
  end

  @tag timeout: 600_000
  test "hedging through refusals, cut-offs and excluded sends loses no answer" do
    assert_hedging(@spare, candidates(@every, @heads), 3)

    unsteered = Keyword.drop(@every, [:missing_fast, :missing_slow])
    assert_hedging(@within_cap, candidates(unsteered, Keyword.take(@heads, [:reached])), 3)
  end

  test "hedging as the block reaches a candidate loses no answer with two candidates" do
    assert_hedging(@spare, candidates(@behaviours ++ @catching_up, @heads), 2, @returned_wait)
  end

  test "a hedged pinned read serves only a candidate that answered" do
    for fleet <- fleets(candidates(@behaviours, @heads), 3), {_policy, run} <- runs(fleet) do
      case finish(run) do
        {%{reply: {:attempt, id}}, _at} ->
          {^id, route} = List.keyfind(run.sends, id, 0)
          assert {:answer, _} = behaviour(fleet, route), inspect(fleet)

        _error ->
          :ok
      end
    end
  end

  test "a hedge waits on the instance in flight, whose other transport the retry then takes" do
    fleet = [
      {:fail_fast, :reached},
      {:fail_slow, :reached, :shared},
      {:answer_fast, :reached, :shared},
      {:fail_fast, :reached}
    ]

    for {_policy, run} <- runs(fleet, @within_cap) do
      assert {%{reply: {:attempt, _}}, 440} = finish(run)
      assert [{1, 0}, {2, 1}, {_, 2}] = run.sends
    end
  end

  test "a retry beside a hedge takes the other transport of the hedge's instance" do
    fleet = [
      {:missing_slow, :reached},
      {:hang, :below, :shared},
      {:answer_fast, :reached, :shared}
    ]

    for {_policy, run} <- runs(fleet) do
      assert {%{reply: {:attempt, _}}, 420} = finish(run)
    end
  end

  test "a revert from a hedge settles at once" do
    fleet = [{:hang, :reached}, {:revert_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}}, 220} = finish(run(policy, fleet))
    end
  end

  test "a hedge's definitive error answers at the deadline while the first attempt hangs" do
    fleet = [{:hang, :reached}, {:terminal_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}, ending: :deadline}, @deadline} =
               finish(run(policy, fleet))
    end
  end

  test "a hedge's missing method held beside a hung attempt is the error at the deadline" do
    fleet = [{:hang, :reached}, {:method_missing_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}, ending: :deadline}, @deadline} =
               finish(run(policy, fleet))
    end
  end

  test "the first attempt's definitive error settles at once beside a hung hedge" do
    fleet = [{:terminal_slow, :reached}, {:hang, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 1, :as_is}}, 400} = finish(run(policy, fleet))
    end
  end

  test "a hedge's definitive error waits beside a retry the missing block steered past it" do
    fleet = [{:missing_slow, :reached}, {:terminal_slow, :below}, {:answer_slow, :reached}]

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, 3}}, 800} = finish(run)
      assert [{1, 0}, {2, 1}, {3, 2}] = run.sends
    end
  end

  test "a held error stays the request's error past a later definitive error" do
    fleet = [
      {:fail_slow, :reached},
      {:terminal_fast, :reached},
      {:method_missing_fast, :reached}
    ]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}}, 420} = finish(run(policy, fleet))
    end
  end

  test "the first attempt's definitive error replaces a hedge's held one" do
    fleet = [{:terminal_slow, :reached}, {:method_missing_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 1, :as_is}}, 400} = finish(run(policy, fleet))
    end
  end

  test "an unsteered walk returns the definitive error of the earliest candidate sent" do
    fleet = [{:fail_slow, :reached}, {:terminal_slow, :reached}, {:terminal_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}}, 600} = finish(run(policy, fleet))
    end
  end

  test "a later hedge's definitive error leaves the held one in place" do
    fleet = [
      {:fail_slow, :reached},
      {:terminal_fast, :reached},
      {:hang, :reached},
      {:terminal_fast, :reached}
    ]

    for policy <- [@spare, @within_cap] do
      assert {%{reply: {:held, 2, :as_is}, ending: :deadline}, @deadline} =
               finish(run(policy, fleet))
    end
  end

  test "a hedge a cooling-down candidate refuses waits, and the retry is answered there" do
    fleet = [{:fail_slow, :reached}, {:cooling_down, :reached}]

    for {_policy, run} <- runs(fleet) ++ runs(fleet, @within_cap) do
      assert {%{reply: {:attempt, _}}, 420} = finish(run)
      assert [{1, 0}, {_, 1}] = run.sends
    end
  end

  test "a hedge passes a candidate whose circuit is open, which keeps its turn" do
    fleet = [{:hang, :reached}, {:breaker_open, :reached}, {:answer_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, 2}}, 220} = finish(run)
      assert [{1, 0}, {2, 2}] = run.sends
    end
  end

  test "a retry beside an attempt in flight waits on a cooling-down candidate" do
    fleet = [{:missing_slow, :reached}, {:missing_fast, :reached}, {:cooling_down, :reached}]

    assert {%{reply: {:attempt, 3}}, 440} = finish(run(@serial, fleet))

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, _}}, 420} = finish(run)
      assert [{1, 0}, {2, 1}, {_, 2}] = run.sends
    end
  end

  test "a released hold lets the walk hedge again" do
    fleet = [
      {:fail_slow, :reached},
      {:terminal_fast, :reached},
      {:hang, :reached},
      {:answer_fast, :reached}
    ]

    run = run(@spare, fleet)
    assert {%{reply: {:attempt, 4}}, 620} = finish(run)
    assert [{1, 0}, {2, 1}, {3, 2}, {4, 3}] = run.sends
  end

  test "a hedge's definitive error gives way to the walk when the first attempt fails" do
    fleet = [{:fail_slow, :reached}, {:terminal_fast, :reached}, {:answer_fast, :reached}]

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, 3}}, 420} = finish(run)
      assert [{1, 0}, {2, 1}, {3, 2}] = run.sends
    end
  end

  test "a hedge that found the block missing is asked again once the walk runs out" do
    fleet = [{:missing_slow, :reached}, {:catchup_slow, :reached}]

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, _}}, @deadline} = finish(run)
      assert [{1, 0}, {2, 1}, {_, 1}] = run.sends
    end
  end

  test "a first attempt cut off beside a hedge the block had not reached is answered there" do
    fleet = [{:fail_cutoff, :reached}, {:catchup, :reached}]

    for policy <- [@spare, @within_cap] do
      run = run(policy, fleet)
      assert {%{reply: {:attempt, _}}, 620} = finish(run)
      assert [{1, 0}, {2, 1}, {_, 1}] = run.sends
    end
  end

  # The serial walk answers at 820 ms from the third candidate, sent after the block reached it.
  # The hedge reached it at 220 ms, before the block, and the walk asks it again only at 620 ms:
  # with the spare send that answer would land at 1020 ms, past the deadline, and within the cap
  # no send is left for it. Three candidates and this timing are a known limit.
  test "a hedge asked again too late or past the cap is the limit of returning it" do
    fleet = [{:missing_fast, :reached}, {:missing_slow, :reached}, {:catchup_slow, :reached}]

    assert {%{reply: {:attempt, _}}, 820} = finish(run(@serial, fleet))

    spare = run(@spare, fleet)
    assert {%{reply: reply}, @deadline} = finish(spare)
    refute match?({:attempt, _}, reply)
    assert [{1, 0}, {2, 1}, {3, 2}, {_, 2}] = spare.sends

    within_cap = run(@within_cap, fleet)
    assert {%{reply: reply}, 620} = finish(within_cap)
    refute match?({:attempt, _}, reply)
    assert [{1, 0}, {2, 1}, {3, 2}] = within_cap.sends
  end

  test "a missing block steers the retry past a candidate known to lag" do
    fleet = [{:missing_fast, :below}, {:hang, :below}, {:answer_fast, :reached}]

    for {_policy, run} <- runs(fleet) do
      assert {%{reply: {:attempt, _}}, 40} = finish(run)
      assert [{1, 0}, {2, 2}] = run.sends
    end
  end

  defp candidates(behaviours, heads),
    do: for({behaviour, _} <- behaviours, {head, _} <- heads, do: {behaviour, head})

  defp fleets(candidates, size) do
    Enum.flat_map(1..size, fn count ->
      Enum.reduce(1..count, [[]], fn _, fleets ->
        for fleet <- fleets, candidate <- candidates, do: fleet ++ [candidate]
      end)
    end)
  end

  defp shared_instance(fleet) do
    last = length(fleet) - 1

    for first <- 0..(last - 1)//1, second <- (first + 1)..last//1 do
      fleet |> List.update_at(first, &shared/1) |> List.update_at(second, &shared/1)
    end
  end

  defp shared({behaviour, head}), do: {behaviour, head, :shared}

  # The serial walk never hedges, so one serial run serves a fleet and its shared-instance
  # variants. Only the first few violations of each kind are kept.
  defp assert_hedging(policy, candidates, size \\ 4, answer_slack \\ 0) do
    {total, found} =
      Enum.reduce(fleets(candidates, size), {0, %{}}, fn fleet, acc ->
        serial = served(fleet, run(@serial, fleet))

        Enum.reduce([fleet | shared_instance(fleet)], acc, fn variant, {total, found} ->
          hedged = run(policy, variant)
          comparison = {variant, serial, served(variant, hedged), ending(hedged)}
          violations = violations(comparison, policy, answer_slack)
          {total + 1, Enum.reduce(violations, found, &keep/2)}
        end)
      end)

    assert found == %{}, report(found, total)
  end

  defp violations({fleet, serial, hedged, ending}, policy, answer_slack) do
    spare = if Map.get(policy, :hedge_send) == :spare and ending.hedged?, do: 1, else: 0

    checks = [
      {"answers lost", match?({{:answer, _, _}, {:error, _, _}}, {serial, hedged})},
      {"answers later than serial", later?(serial, hedged, :answer, answer_slack)},
      {"errors later than serial past the pin", later?(serial, hedged, :error, @later_error_pin)},
      {"errors held idle or past the deadline", held?(hedged, ending)},
      {"definitive errors dropped", dropped?(hedged, ending)},
      {"definitive errors from another candidate than serial's",
       unsteered?(fleet) and another?(serial, hedged)},
      {"sends past the cap", ending.sends > @max_sends + spare + ending.excluded},
      {"hedges sent to an instance already in flight",
       Enum.any?(ending.hedges, fn {route, beside} ->
         Enum.any?(beside, &(instance(fleet, &1) == instance(fleet, route)))
       end)}
    ]

    for {label, true} <- checks, do: {label, {fleet, serial, hedged, ending}}
  end

  defp later?({kind, _, serial_at}, {kind, _, hedged_at}, kind, slack),
    do: hedged_at - serial_at > slack

  defp later?(_serial, _hedged, _kind, _slack), do: false

  defp held?({:error, _, at}, ending), do: at > @deadline or ending.idle?
  defp held?(_hedged, _ending), do: false

  defp dropped?({:error, {:local, _}, _}, ending), do: ending.definitive?
  defp dropped?(_hedged, _ending), do: false

  # Until a missing block steers the walk, its sends follow the serial walk's order, so the
  # definitive error it returns is the one the serial walk reaches first.
  defp unsteered?(fleet),
    do: not Enum.any?(fleet, &match?({kind, _} when kind in [:missing, :catchup], behaviour(&1)))

  defp another?({:error, {:definitive, _} = error, _}, {:error, hedged, _}), do: hedged != error
  defp another?(_serial, _hedged), do: false

  defp definitive?({_, {:event, {:result, _, {:failure, _, _, :terminal, _}}}}), do: true
  defp definitive?(_entry), do: false

  defp excluded?({_, {:event, {:result, _, {:failure, _, _, _, %{budget_effect: :exclude}}}}}),
    do: true

  defp excluded?(_entry), do: false

  defp keep({label, example}, found) do
    Map.update(found, label, {1, [example]}, fn {count, shown} ->
      {count + 1, Enum.take(shown ++ [example], @shown)}
    end)
  end

  # Whether the walk finished at the deadline with nothing left in flight, how many attempts it
  # sent, whether one of them was a hedge, whether one returned a definitive error, how many
  # refusals raised the cap, and the routes in flight as each hedge was sent.
  defp ending(run) do
    {before, _} = Enum.split_while(run.log, fn {_, entry} -> not match?({:finish, _}, entry) end)

    {step, [{_, {:event, event}} | _]} =
      before
      |> Enum.reverse()
      |> Enum.split_while(fn {_, entry} -> not match?({:event, _}, entry) end)

    %{
      idle?: event == :timeout and not Enum.any?(step, &match?({_, {:cancel, _, _}}, &1)),
      sends: length(run.sends),
      hedged?: Enum.any?(before, &match?({_, {:dispatch, _, :hedge, _, _, _}}, &1)),
      definitive?: Enum.any?(before, &definitive?/1),
      excluded: Enum.count(before, &excluded?/1),
      hedges: hedges(run.log)
    }
  end

  # An attempt is in flight from its send until its result or cancellation.
  defp hedges(log) do
    {_flying, _roles, hedges} =
      Enum.reduce(log, {[], %{}, []}, fn
        {_, {:dispatch, id, role, _, _, _}}, {flying, roles, hedges} ->
          {flying, Map.put(roles, id, role), hedges}

        {_, {:sent, id, route}}, {flying, roles, hedges} ->
          beside = Enum.map(flying, &elem(&1, 1))
          hedges = if roles[id] == :hedge, do: [{route, beside} | hedges], else: hedges
          {[{id, route} | flying], roles, hedges}

        {_, {:event, {:result, id, _}}}, {flying, roles, hedges} ->
          {List.keydelete(flying, id, 0), roles, hedges}

        {_, {:cancel, id, _}}, {flying, roles, hedges} ->
          {List.keydelete(flying, id, 0), roles, hedges}

        _entry, acc ->
          acc
      end)

    hedges
  end

  defp instance(fleet, route) do
    case Enum.at(fleet, route) do
      {_behaviour, _head, :shared} -> :shared
      _candidate -> route
    end
  end

  defp runs(fleet, hedged \\ @spare),
    do: [serial: run(@serial, fleet), hedged: run(hedged, fleet)]

  defp run(%{hedge: :none} = policy, fleet),
    do: EngineSimulation.run(policy, @deadline, upstreams(fleet))

  defp run(policy, fleet),
    do: EngineSimulation.run(policy, @deadline, upstreams(fleet), hedge_after: @hedge_after)

  defp upstreams(fleet), do: fleet |> Enum.with_index() |> Enum.map(&upstream/1)

  defp upstream({{behaviour, head, :shared}, route}),
    do: %{upstream({{behaviour, head}, route}) | instance: :shared}

  defp upstream({{behaviour, head}, route}) do
    {result, delay} =
      case Keyword.fetch!(@known, behaviour) do
        {:answer, delay} -> {{:ok, route}, delay}
        {kind, delay} when kind in [:missing, :catchup] -> {missing(route), delay}
        {:fail, delay} -> {{:failure, route, :network_error, :fallback, %{}}, delay}
        {:revert, delay} -> {{:failure, route, :execution_revert, :terminal, %{}}, delay}
        {:terminal, delay} -> {{:failure, route, :invalid_params, :terminal, %{}}, delay}
        {:method_missing, delay} -> {{:failure, route, :method_not_found, :terminal, %{}}, delay}
        {:excluded, delay} -> {{:failure, route, :pruned, :fallback, excluded()}, delay}
        {:refused, _} -> {{:ok, route}, 20}
        :hang -> {:hang, 0}
      end

    upstream = %{
      route: route,
      instance: route,
      gate: :open,
      result: result,
      delay: delay,
      head: Keyword.fetch!(@heads, head),
      steer: {"eth_call", @height}
    }

    case Keyword.fetch!(@known, behaviour) do
      {:refused, :quota} -> Map.put(upstream, :refusal, {:budget, 1_000})
      {:refused, gate} -> %{upstream | gate: gate}
      {:catchup, _} -> catching_up(upstream, route)
      _other -> upstream
    end
  end

  defp catching_up(upstream, route) do
    arrival = {@block_arrives, @height, {:ok, route}}
    Map.put(%{upstream | head: @height - 1}, :catchup, arrival)
  end

  defp missing(route), do: {:failure, route, :block_not_available, :fallback, %{}}

  defp excluded, do: %{budget_effect: :exclude}

  defp behaviour(fleet, route), do: behaviour(Enum.at(fleet, route))
  defp behaviour(candidate), do: Keyword.fetch!(@known, elem(candidate, 0))

  defp served(fleet, run) do
    case finish(run) do
      {%{reply: {:attempt, id}}, at} ->
        {:answer, route(run, id), at}

      {%{reply: {:held, id, _} = reply}, at} ->
        route = route(run, id)

        case behaviour(fleet, route) do
          {:revert, _} ->
            {:answer, route, at}

          {kind, _} when kind in [:terminal, :method_missing] ->
            {:error, {:definitive, route}, at}

          _other ->
            {:error, reply, at}
        end

      {%{reply: reply}, at} ->
        {:error, reply, at}
    end
  end

  defp route(run, id) do
    {^id, route} = List.keyfind(run.sends, id, 0)
    route
  end

  defp finish(run) do
    [finish] = for {at, {:finish, finish}} <- run.log, do: {finish, at}
    finish
  end

  defp report(found, total) do
    Enum.map_join(found, "\n", fn {label, {count, shown}} ->
      "#{count} of #{total} fleets: #{label}\n" <> Enum.map_join(shown, "\n", &inspect/1)
    end)
  end
end
