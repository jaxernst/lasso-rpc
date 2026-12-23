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
        prove_max: pick([1, 2, 8]),
        on_dispute: pick([:error, :serve_marked]),
        observe: pick([false, false, true])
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
      if settings.observe, do: check_observed_walk(run, policy, fleet, abort_at, context)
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

    settings = %{wait_us: 1, proof_us: 1, prove_max: 1, on_dispute: :error, observe: false}
    quorum = %{policy | settle: {:log_quorum, settings}}

    for outside <- [%{settings | prove_max: 0}, %{settings | on_dispute: :serve}] do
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
    {:log_quorum, settings} = policy.settle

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
    check_quorum_reply(settings, roles, reports, outcome, context)
    check_quorum_evidence(settings, roles, reports, outcome, context)
    check_no_dispatch_after_abort(before, context)
  end

  # Under observation the reply and its time are the lane's walk alone, but for the wait after an
  # accepted answer, or the caller leaving during that wait.
  defp check_observed_walk(run, policy, fleet, abort_at, context) do
    {:log_quorum, %{wait_us: wait, proof_us: proof}} = policy.settle
    plain_policy = %{settle: :first_accepted, max_sends: policy.max_sends, hedge_after_us: :none}
    lane_fleet = Enum.map(fleet, &Map.delete(&1, :facts))
    plain = EngineSimulation.run(plain_policy, @quorum_deadline, lane_fleet, abort_at: abort_at)
    {observed_at, observed, answered?} = lane_finish(run.log)
    {plain_at, plain_reply, plain_answered?} = lane_finish(plain.log)
    context = context <> "\nplain #{inspect(plain.log, limit: :infinity)}"

    case {observed, plain_reply} do
      {same, same} when answered? ->
        assert observed_at >= plain_at and observed_at <= plain_at + wait + proof, context

      {same, same} ->
        assert observed_at == plain_at, context

      {{:stopped, :caller_gone}, {:attempt, _}} ->
        assert plain_answered?, context
        assert observed_at == abort_at and abort_at >= plain_at, context

      _different ->
        flunk(context)
    end
  end

  # The finish time and reply, with attempt IDs counted among the lane's dispatches only, and
  # whether the reply is an attempt that answered.
  defp lane_finish(log) do
    lane =
      for {_, {:dispatch, id, role, _, :request, _}} <- log,
          role not in [:quorum, :evidence],
          do: id

    index = lane |> Enum.with_index() |> Map.new()
    [{at, %{reply: reply}}] = for {at, {:finish, outcome}} <- log, do: {at, outcome}

    answered? = match?({:attempt, _}, reply) and answered_in?(log, reply)

    reply =
      case reply do
        {:attempt, id} -> {:attempt, index[id]}
        {:held, id, kind} -> {:held, index[id], kind}
        other -> other
      end

    {at, reply, answered?}
  end

  defp answered_in?(log, {:attempt, id}) do
    Enum.any?(log, fn
      {_, {:event, {:result, ^id, result}}} when is_tuple(result) ->
        elem(result, 0) in [:ok, :missing_block]

      _entry ->
        false
    end)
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

  defp check_quorum_reply(settings, roles, reports, %{log_quorum: verdict} = outcome, context) do
    accepted = for {id, result} <- reports, is_tuple(result), elem(result, 0) == :ok, do: id
    cancelled = for {id, :cancelled} <- reports, do: id
    peer = Enum.find_value(roles, fn {id, role} -> if role == :quorum, do: id end)
    aborted = match?({:stopped, _}, outcome.reply)

    case outcome.reply do
      # A cancelled attempt keeps its own reply, as it would alone.
      {:attempt, id} -> assert id in accepted or id in cancelled, context
      _ -> :ok
    end

    # A held answer is served unless a known disagreement refuses it. Observation serves only
    # the lane's.
    servable = if settings.observe, do: accepted -- [peer], else: accepted

    # A terminal lane error is returned as it would be without a peer.
    terminal =
      Enum.any?(reports, fn {id, result} ->
        roles[id] != :quorum and match?({:failure, _, _, :terminal, _}, result)
      end)

    if servable != [] and not aborted and not terminal do
      disputed = match?({:disputed, _}, verdict)

      assert match?({:attempt, _}, outcome.reply) or
               (outcome.reply == {:local, :log_disputed} and disputed and not settings.observe and
                  (settings.on_dispute == :error or verdict == {:disputed, :both_disproven})),
             context
    end

    if verdict == {:unavailable, :peer_late} do
      refute Enum.any?(reports, fn {id, _} -> id == peer end), context
    end

    if settings.observe, do: refute(outcome.reply == {:attempt, peer}, context)
  end

  defp check_quorum_evidence(settings, roles, reports, %{log_quorum: verdict} = outcome, context) do
    answers =
      for {id, result} <- reports, is_tuple(result), elem(result, 0) == :ok do
        facts = if tuple_size(result) == 3, do: elem(result, 2), else: %{}
        {if(roles[id] == :quorum, do: :peer, else: :lane), facts}
      end
      |> Map.new()

    operators = Enum.map(Map.values(answers), &Map.get(&1, :operator))

    # Agreement needs two known, distinct operators.
    if verdict in [:agreed, :settled] do
      assert map_size(answers) == 2 and nil not in operators and
               length(Enum.uniq(operators)) == 2,
             context
    end

    # An answer proven wrong is served only under observation.
    proofs = for {_, {:log_proof, %{lane: lane, peer: peer}}} <- reports, do: {lane, peer}

    with {:attempt, id} <- outcome.reply, [{lane, peer}] <- proofs, false <- settings.observe do
      refute :contradicted in if(roles[id] == :quorum, do: peer, else: lane), context
    end

    # Unread blocks alone end in a dispute error only when a proof contradicts an answer.
    contradicted = Enum.any?(proofs, fn {lane, peer} -> :contradicted in (lane ++ peer) end)

    with %{lane: %{log_check: {:matched, lane}}, peer: %{log_check: {:matched, peer}}} <- answers,
         {:differ, differences, _} <- LassoCore.LogCompare.compare(lane, peer, {100, 199}),
         true <- Enum.all?(differences, &(elem(&1, 1) == :unread)),
         false <- contradicted do
      refute outcome.reply == {:local, :log_disputed}, context
    end
  end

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
