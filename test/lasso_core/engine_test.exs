defmodule LassoCore.EngineTest do
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation
  alias LassoCore.Engine

  @transcripts Path.join(__DIR__, "vectors/engine.transcripts")
  @quorum_transcripts Path.join(__DIR__, "vectors/engine_quorum.transcripts")
  @external_resource @transcripts
  @external_resource @quorum_transcripts
  @deadline 1_000
  @law_seeds 4_000
  @quorum_deadline 1_000_000
  @quorum_seeds 10_000
  @margin 50_000
  @operators ["op-0", "op-1", "op-2", "op-3", "op-4"]
  @answers [
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, "d2"}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, "d2"}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, "d2"}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, "d2"}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, "d9"}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 1, "d3"}],
    [
      {100, "0xaa", 1_700_000_100, 1, "d1"},
      {150, "0xbb", 1_700_000_150, 2, "d2"},
      {190, "0xcc", 1_700_000_190, 1, "d4"}
    ],
    [{100, "0xaa", 1_700_000_100, 1, :unreadable}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", 1_700_000_150, 2, :unreadable}],
    [{100, "0xaa", 1_700_000_100, 1, "d1"}, {150, "0xbb", :unreadable, 2, "d2"}],
    [
      {100, "0xaa", 1_700_000_100, 1, "d1"},
      {150, "0xbb", 1_700_000_150, 2, "d2"},
      {190, :unreadable, 1_700_000_190, 1, "d4"}
    ],
    [],
    :unreadable
  ]

  test "transcripts emit exact commands" do
    {:ok, serial} = :file.consult(@transcripts)
    {:ok, quorum} = :file.consult(@quorum_transcripts)

    for {name, policy, deadline, steps} <- serial ++ quorum do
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
      policy = %{settle: :first_accepted, max_sends: pick([1, 2, 3]), hedge_after_us: :none}
      count = pick([0, 1, 2, 3, 4, 5])
      fleet = for route <- 0..(count - 1)//1, do: upstream(route)

      run =
        EngineSimulation.run(policy, @deadline, fleet, abort_at: pick([nil, nil, 3, 120, 700]))

      context = "seed #{seed}\n#{inspect(run.log, limit: :infinity)}"
      check_laws(run, policy, context)
    end
  end

  test "execution laws hold for quorum walks" do
    for seed <- 1..@quorum_seeds do
      :rand.seed(:exsss, {seed, seed * 7, seed * 11})

      settings = %{
        wait_us: pick([50_000, 200_000, 2_000_000, 2_000_000]),
        proof_us: pick([100_000, 300_000]),
        prove_max: pick([1, 2, 8])
      }

      policy = %{
        settle: {:log_quorum, settings},
        max_sends: pick([1, 2, 3]),
        hedge_after_us: :none
      }

      # Every other walk is dense: both sides answer, checked, from distinct operators, so the
      # comparison and the proof decide.
      dense = rem(seed, 2) == 0
      count = if dense, do: pick([1, 2]), else: pick([0, 1, 2, 3, 3])
      fleet = for route <- 0..(count - 1)//1, do: quorum_upstream(route, dense)

      abort_at = pick([nil, nil, nil, nil, nil, nil, 3, 120_000, 700_000])

      run =
        EngineSimulation.run(policy, @quorum_deadline, fleet,
          start: {:start, %{log_range: {100, 199}}, %{}, %{}},
          peer: quorum_peer(dense),
          proof:
            if(dense,
              do: pick([:hang, proof(), proof(), proof()]),
              else: pick([:hang, proof(), proof()])
            ),
          abort_at: abort_at
        )

      context = "seed #{seed} #{inspect(policy)}\n#{inspect(run.log, limit: :infinity)}"
      check_quorum_laws(run, policy, context)
    end
  end

  test "a start outside the runner's policy fails its clause" do
    policy = %{settle: :first_accepted, max_sends: 3, hedge_after_us: :none}
    deadline = %{deadline_us: 100}

    for outside <- [%{policy | max_sends: 0}, %{policy | hedge_after_us: 10}] do
      assert_raise FunctionClauseError, fn -> Engine.new(outside, deadline) end
    end

    signed = {:start, %{signed_send: {:send_raw, "0xabc", :public}}, [], %{}}

    assert_raise FunctionClauseError, fn ->
      Engine.step(Engine.new(policy, deadline), signed, 0, 0)
    end

    settings = %{wait_us: 1, proof_us: 1, prove_max: 1}
    quorum = %{policy | settle: {:log_quorum, settings}}

    for outside <- [%{settings | prove_max: 0}, %{settings | proof_us: 0}] do
      assert_raise FunctionClauseError, fn ->
        Engine.new(%{quorum | settle: {:log_quorum, outside}}, deadline)
      end
    end

    for request <- [%{}, %{log_range: {100, 101}}, %{log_range: {:latest, 200}}] do
      assert_raise FunctionClauseError, fn ->
        Engine.step(Engine.new(quorum, deadline), {:start, request, [], %{}}, 0, 0)
      end
    end

    assert_raise FunctionClauseError, fn ->
      Engine.step(Engine.new(policy, deadline), {:start, %{log_range: {100, 199}}, [], %{}}, 0, 0)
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
          {:failure, route, :execution_revert, :terminal, %{}},
          {:failure, route, :network_error, :fallback, %{}},
          {:rejected_stale, route, :retry},
          {:rejected_stale, route, :stop},
          :hang
        ]),
      delay: pick([5, 50, 150, 400, 900, 1_200])
    }
  end

  defp quorum_upstream(route, true) do
    %{
      route: route,
      gate: :open,
      result: {:ok, route},
      facts: %{log_check: {:matched, pick(@answers)}, operator: pick(["op-0", "op-1"])},
      delay: pick([5_000, 20_000, 50_000, 150_000])
    }
  end

  defp quorum_upstream(route, false) do
    %{
      route: route,
      gate:
        pick([
          :open,
          :open,
          :open,
          :open,
          :open,
          {:blocked, {:route, :circuit}},
          {:blocked, {:quota, :busy}}
        ]),
      result:
        pick([
          {:ok, route},
          {:ok, route},
          {:ok, route},
          {:failure, route, :execution_revert, :terminal, %{}},
          {:failure, route, :network_error, :fallback, %{}},
          :cancelled,
          :hang
        ]),
      facts: facts(),
      delay: pick([5_000, 20_000, 50_000, 150_000, 400_000, 900_000, 1_200_000])
    }
  end

  defp quorum_peer(true) do
    %{
      route: :peer,
      gate: :open,
      result: {:ok, :peer},
      facts: %{log_check: {:matched, pick(@answers)}, operator: pick(["op-2", "op-3"])},
      delay: pick([5_000, 20_000, 50_000, 150_000])
    }
  end

  defp quorum_peer(false) do
    %{
      route: :peer,
      gate: pick([:open, :open, :open, {:blocked, {:route, :no_distinct_operator}}]),
      result:
        pick([
          {:ok, :peer},
          {:ok, :peer},
          {:ok, :peer},
          {:failure, :peer, :log_range_limit, :fallback, %{range_cap: 50}},
          {:failure, :peer, :server_error, :fallback, %{}},
          {:failure, :peer, :server_error, :fallback, %{budget_effect: :release}},
          :hang
        ]),
      facts: facts(),
      delay: pick([5_000, 20_000, 50_000, 150_000, 400_000, 1_200_000])
    }
  end

  defp facts do
    pick([
      %{log_check: {:matched, pick(@answers)}, operator: pick(@operators)},
      %{log_check: {:matched, pick(@answers)}, operator: pick(@operators)},
      %{log_check: {:matched, pick(@answers)}, operator: pick(@operators)},
      %{log_check: {:partial, pick(@answers)}, operator: pick(@operators)},
      %{log_check: {:matched, pick(@answers)}},
      %{log_check: {:matched, pick(@answers)}, operator: nil},
      %{}
    ])
  end

  defp proof do
    verdicts = [:matched, :matched, :contradicted, :unproven]

    %{
      delay: pick([5_000, 100_000, 400_000]),
      lane: Enum.map(1..pick([1, 2, 3]), fn _ -> pick(verdicts) end),
      peer: Enum.map(1..pick([1, 2, 3]), fn _ -> pick(verdicts) end)
    }
  end

  defp pick(options), do: Enum.at(options, :rand.uniform(length(options)) - 1)

  defp check_quorum_laws(run, policy, context) do
    {before, rest} =
      Enum.split_while(run.log, fn {_, entry} -> not match?({:finish, _}, entry) end)

    assert [{at, {:finish, %{v: 1, log_quorum: _} = outcome}} | after_finish] = rest, context

    assert at <= @quorum_deadline, context
    assert Enum.all?(after_finish, fn {_, entry} -> match?({:event, _}, entry) end), context

    launches =
      for {at, {:dispatch, id, role, _, wire, until}} <- before, do: {at, id, role, wire, until}

    roles = Map.new(launches, fn {_, id, role, _, _} -> {id, role} end)
    reports = for {_, {:event, {:result, id, result}}} <- before, do: {id, result}
    cancels = for {_, {:cancel, id, reason}} <- before, do: {id, reason}

    # Every dispatch is reported or cancelled, and only once.
    assert Enum.sort(Map.keys(roles)) == Enum.sort(Enum.map(reports ++ cancels, &elem(&1, 0))),
           context

    assert Enum.all?(Map.values(roles), &(&1 in [:primary, :retry, :quorum, :evidence])), context
    assert Enum.count(Map.values(roles), &(&1 == :quorum)) <= 1, context
    assert Enum.count(Map.values(roles), &(&1 == :evidence)) <= 1, context

    assert Enum.all?(launches, fn
             {at, _, :evidence, {:log_proof, [_ | _]}, until} ->
               at < until and until <= @quorum_deadline - @margin

             {at, _, _, :request, until} ->
               at < until and until == @quorum_deadline
           end),
           context

    assert Enum.all?(before, fn
             {now, {:timer, at}} -> now < at and at <= @quorum_deadline - @margin
             _ -> true
           end),
           context

    check_quorum_sends(run, policy, roles, cancels, outcome, context)
    check_quorum_reply(roles, reports, outcome, context)
    check_quorum_evidence(roles, reports, outcome, context)
    check_no_dispatch_after_abort(before, context)
  end

  defp check_quorum_sends(run, policy, roles, cancels, outcome, context) do
    # The proof spends no send; the peer's reservation is the one send beyond the lane's cap.
    # A reservation still counts when cancellation wins the race with its report.
    sent = Enum.map(run.sends, &elem(&1, 0))
    refute Enum.any?(sent, &(roles[&1] == :evidence)), context
    reserved = for {id, _} <- cancels, roles[id] != :evidence, id not in sent, do: id
    assert outcome.sends == length(run.sends) + length(reserved), context
    assert outcome.sends <= policy.max_sends + 1, context
  end

  defp check_quorum_reply(roles, reports, %{log_quorum: verdict} = outcome, context) do
    accepted = for {id, result} <- reports, is_tuple(result), elem(result, 0) == :ok, do: id
    cancelled = for {id, :cancelled} <- reports, do: id
    peer = Enum.find_value(roles, fn {id, role} -> if role == :quorum, do: id end)
    aborted = match?({:stopped, _}, outcome.reply)

    case outcome.reply do
      # A cancelled attempt keeps its own reply, as it would alone.
      {:attempt, id} -> assert id in accepted or id in cancelled, context
      _ -> :ok
    end

    # A terminal lane error is returned as it would be without a peer.
    terminal =
      Enum.any?(reports, fn {id, result} ->
        roles[id] != :quorum and match?({:failure, _, _, :terminal, _}, result)
      end)

    # A held answer is served unless a known disagreement refuses it, and a dispute is never served.
    if accepted != [] and not aborted and not terminal do
      disputed = match?({:disputed, _}, verdict)
      assert disputed == (outcome.reply == {:local, :log_disputed}), context
      assert disputed or match?({:attempt, _}, outcome.reply), context
    end

    if verdict == {:unavailable, :peer_late} do
      refute Enum.any?(reports, fn {id, _} -> id == peer end), context
    end
  end

  defp check_quorum_evidence(roles, reports, %{log_quorum: verdict} = outcome, context) do
    answers = answers(roles, reports)
    operators = Enum.map(Map.values(answers), &Map.get(&1, :operator))

    # Agreement needs two known, distinct operators.
    if verdict in [:agreed, :settled] do
      assert map_size(answers) == 2 and nil not in operators and
               length(Enum.uniq(operators)) == 2,
             context
    end

    # An answer proven wrong is never served.
    proofs = for {_, {:log_proof, %{lane: lane, peer: peer}}} <- reports, do: {lane, peer}

    with {:attempt, id} <- outcome.reply, [{lane, peer}] <- proofs do
      peer? = roles[id] == :quorum
      refute :contradicted in if(peer?, do: peer, else: lane), context
      # The peer is served only over a lane receipts disprove: leaving rows out is no proof.
      if peer?, do: assert(:contradicted in lane, context)
    end

    # One whole answer wins: receipts match it at every block the answers differ on, and disprove
    # the other wherever the difference is known. A proof lists the known differences first.
    with :other_disproven <- verdict, {:attempt, id} <- outcome.reply, [{lane, peer}] <- proofs do
      {winner, loser} = if roles[id] == :quorum, do: {peer, lane}, else: {lane, peer}
      {unread, known} = Enum.split_with(differences(answers), &(elem(&1, 1) == :unread))
      assert Enum.all?(known, &(elem(&1, 1) == :content)), context
      assert :contradicted in loser, context
      assert length(winner) == length(known ++ unread), context
      assert Enum.all?(winner, &(&1 == :matched)), context
      assert Enum.all?(Enum.take(loser, length(known)), &(&1 == :contradicted)), context
    end

    # Evidence is read only where it can decide: differences every answer has rows of one block at,
    # or a tail one answer lacks.
    if :evidence in Map.values(roles) do
      kinds = Enum.map(differences(answers), &elem(&1, 1))

      assert Enum.all?(kinds, &(&1 in [:content, :unread])) or
               match?([{:only, _}], Enum.uniq(kinds)),
             context
    end

    # Unread blocks alone end in a dispute error only when a proof contradicts an answer.
    contradicted = Enum.any?(proofs, fn {lane, peer} -> :contradicted in (lane ++ peer) end)

    with [_ | _] = differences <- differences(answers),
         true <- Enum.all?(differences, &(elem(&1, 1) == :unread)),
         false <- contradicted do
      refute outcome.reply == {:local, :log_disputed}, context
    end
  end

  defp answers(roles, reports) do
    for {id, result} <- reports, is_tuple(result), elem(result, 0) == :ok, into: %{} do
      facts = if tuple_size(result) == 3, do: elem(result, 2), else: %{}
      {if(roles[id] == :quorum, do: :peer, else: :lane), facts}
    end
  end

  defp differences(%{lane: %{log_check: {_, lane}}, peer: %{log_check: {_, peer}}}) do
    case LassoCore.LogCompare.compare(lane, peer, {100, 199}) do
      {:differ, differences, _cut} -> differences
      _other -> []
    end
  end

  defp differences(_answers), do: []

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
    assert Enum.all?(launches, fn {_, _, role, _, _} -> role in [:primary, :retry] end), context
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
