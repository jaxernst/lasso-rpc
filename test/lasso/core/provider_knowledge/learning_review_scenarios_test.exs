defmodule Lasso.RPC.ProviderKnowledge.LearningReviewScenariosTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.ProviderKnowledge.Learners.HistoricalDepth
  alias Lasso.Test.LearningReviewScenarios, as: Scenario

  test "the three-state merge and its shallow tail use the newest span window" do
    a = Scenario.span([{1, :failure, 100}, {2, :failure, 101}])
    b = Scenario.span([{3, :success, 101}])
    c = Scenario.span(shallow(4))
    left = Scenario.merge_span(Scenario.merge_span(a, b), c)
    right = Scenario.merge_span(a, Scenario.merge_span(b, c))

    assert left == right
    assert Scenario.span_hint(left) == []
    assert Scenario.span_hint(Scenario.merge_span(a, c)) == []

    a = Scenario.history([{1, :archival, 100, nil}, {2, :archival, 101, nil}])
    b = Scenario.history([{3, :success, 101, nil}])
    c = Scenario.history(for at <- 4..131, do: {at, :success, 1, nil})
    left = Scenario.merge_history(Scenario.merge_history(a, b), c)
    right = Scenario.merge_history(a, Scenario.merge_history(b, c))

    assert left == right
    assert Scenario.history_hint(left, :state) == nil
    assert Scenario.history_hint(Scenario.merge_history(a, c), :state) == nil
    assert_served(["primary"], Scenario.probe(:success, [:terminal], false))
  end

  test "only refusals that claim the block range teach a span" do
    rows = [{1, :success, 100}, {2, :failure, 500}, {3, :failure, 500}]

    assert Scenario.span_hint(Scenario.span(rows, :block_range)) != []

    for unclear <- [:result_volume, nil] do
      assert Scenario.span_hint(Scenario.span(rows, unclear)) == []
    end
  end

  test "a single old span failure leaves the window during sustained shallow traffic" do
    state = Scenario.span([{1, :failure, 100} | shallow(2)])
    assert Enum.all?(state.bracket.observations, &match?({_, :success, 1, _, nil}, &1))
    assert Scenario.span_hint(state) == []
  end

  test "a quiet span recovery remains reachable after a shallow tail, even with refusing peers" do
    shallow_reads = for at <- 3..130, do: {at, :success, 9}
    state = Scenario.span([{1, :failure, 499}, {2, :failure, 499}] ++ shallow_reads)
    assert Scenario.span_hint(state) == []

    assert_served(
      ["primary"],
      Scenario.probe(:success, List.duplicate(:log_range_limit, 4), deferred_span?(state))
    )
  end

  test "a refutation replaced by a peer image does not revive the evicted window" do
    local = Scenario.span([{1, :failure, 499}, {2, :failure, 499}])
    recovered = [{3, :success, 500}]
    first_image = recovered |> Scenario.span() |> Scenario.checkpoint_span()
    next_image = (recovered ++ shallow(4)) |> Scenario.span() |> Scenario.checkpoint_span()

    for image <- [first_image, next_image] do
      state = Scenario.merge_span(local, image)
      assert Scenario.span_hint(state) == []

      assert_served(
        ["primary"],
        Scenario.probe(:success, List.duplicate(:log_range_limit, 4), deferred_span?(state))
      )
    end
  end

  test "peer overflow on either merge branch and a checkpoint restore route the same" do
    descending = for at <- 3..130, do: {at, :success, 350 - at}
    {first, rest} = Enum.split(descending, 64)
    a = Scenario.span([{1, :failure, 499}, {2, :failure, 499}] ++ first)
    b = rest |> Scenario.span() |> Scenario.checkpoint_span()

    c =
      ([{131, :success, 400}] ++ Enum.take(shallow(132), 127))
      |> Scenario.span()
      |> Scenario.checkpoint_span()

    left = Scenario.merge_span(Scenario.merge_span(a, b), c)
    right = Scenario.merge_span(a, Scenario.merge_span(b, c))

    assert left == right
    assert Scenario.span_hint(left) == []

    assert_served(
      ["primary"],
      Scenario.probe(:success, List.duplicate(:log_range_limit, 4), deferred_span?(left))
    )
  end

  test "R4 overflow gives the same next decision before and after checkpoint restore" do
    initial = [{1, :success, 550}, {2, :failure, 499}, {3, :failure, 499}]
    descending = for at <- 4..129, do: {at, :success, 130 - at}
    state = Scenario.span(initial ++ descending)
    later = Scenario.span([{130, :success, 126}])

    for current <- [state, Scenario.checkpoint_span(state)] do
      assert [%{value: 499}] = Scenario.span_hint(current)
      first = Scenario.merge_span(current, later)
      second = Scenario.merge_span(later, current)
      assert first == second
      assert Scenario.span_hint(first) == []

      assert_served(
        ["primary"],
        Scenario.probe(:success, List.duplicate(:log_range_limit, 4), deferred_span?(first))
      )
    end
  end

  test "the original R4 historical merge replaces the discarded deep success" do
    prefix = [
      {1, :success, 200, {200, 200}},
      {2, :archival, 150, {150, 150}},
      {3, :archival, 150, {150, 150}}
    ]

    shallow_rows = for age <- 1..126, do: {age + 3, :success, age, {age, age}}
    before = Scenario.history(prefix ++ shallow_rows)
    incoming = Scenario.history([{130, :success, 126, {1, 126}}])
    assert %{value: 150} = Scenario.history_hint(before, :state)

    for state <- [
          Scenario.merge_history(before, incoming),
          Scenario.merge_history(incoming, before)
        ] do
      assert Scenario.history_hint(state, :state) == nil
      assert_served(["primary"], Scenario.probe(:success, [:terminal], false))
    end
  end

  test "a non-monotone historical success and the shallower refusals both age out of the window" do
    prefix = [
      {1, :success, 1_000, {9_000, 9_000}},
      {2, :archival, 100, {9_900, 9_900}},
      {3, :archival, 101, {9_899, 9_899}}
    ]

    shallow_rows = for at <- 4..131, do: {at, :success, 1, {9_999, 9_999}}

    for rows <- [prefix, prefix ++ shallow_rows] do
      assert Scenario.history_hint(Scenario.history(rows), :state) == nil
      assert_served(["primary"], Scenario.probe(:success, [:terminal], false))
    end
  end

  test "R5's fresh cutoff disappears behind main's next shallow window" do
    ttl = :timer.hours(24)
    old = for at <- 1..127, do: {at - ttl - 500, :success, 300 - at}
    initial = old ++ for n <- 1..130, do: {-ttl - 200 + div(n * (ttl + 200), 130), :success, 1}
    fresh = initial ++ [{1, :failure, 100}, {2, :failure, 100}]

    assert [%{value: 100}] = fresh |> Scenario.span() |> Scenario.span_hint()
    assert [] == (fresh ++ shallow(3)) |> Scenario.span() |> Scenario.span_hint()
  end

  test "R1 and R3 record main's span decisions after a shallow flood" do
    r1 = [
      {1, :failure, 10},
      {2, :failure, 10},
      {3, :success, 10},
      {4, :failure, 100},
      {5, :failure, 100},
      {6, :failure, 20},
      {7, :failure, 20},
      {8, :success, 20}
    ]

    r3 = [
      {1, :success, 20},
      {2, :success, 20},
      {3, :failure, 10},
      {4, :failure, 10},
      {5, :success, 10}
    ]

    assert [%{value: 100}] = r1 |> Scenario.span() |> Scenario.span_hint()
    assert [] == (r1 ++ shallow(9)) |> Scenario.span() |> Scenario.span_hint()
    assert [] == (r3 ++ shallow(6)) |> Scenario.span() |> Scenario.span_hint()
  end

  test "main can lose a callable span route while a fresh hint puts it beyond the budget" do
    state = Scenario.span([{1, :failure, 499}, {2, :failure, 499}])
    peers = List.duplicate(:log_range_limit, 4)
    unavailable = Scenario.probe(:success, peers, deferred_span?(state))
    assert unavailable.routes == ["peer-1", "peer-2", "peer-3"]
    assert unavailable.lost_to_deferral?

    [{:span_limit, expires}] =
      Enum.map(Scenario.span_hint(state), &{&1.kind, &1.expires_at_ms})

    recovered = Scenario.span_hint(state, :timer.minutes(30) + 1)
    assert recovered == []
    assert is_integer(expires)
    assert_served(["primary"], Scenario.probe(:success, peers, recovered != []))
  end

  test "current and aged historical contradictions retain main's veto" do
    shallow_rows = for at <- 3..130, do: {at, :success, 1, {9_999, 9_999}}

    for {older, tail} <- [{-1_000, []}, {-1_000, shallow_rows}, {-:timer.minutes(31), []}] do
      prefix = [
        {older, :success, 1_000, {9_000, 9_000}},
        {1, :archival, 100, {9_900, 9_900}},
        {2, :archival, 101, {9_899, 9_899}}
      ]

      assert Scenario.history_hint(Scenario.history(prefix ++ tail), :state) == nil

      for peers <- [[:terminal], List.duplicate(:server_error, 5)] do
        assert_served(["primary"], Scenario.probe(:success, peers, false))
      end
    end
  end

  test "an aged point success still vetoes a range refusal on main" do
    older = -:timer.minutes(31)

    cases = [
      [
        {older, :success, nil, {100, 100}},
        {1, :archival, nil, {100, 120}},
        {2, :archival, nil, {100, 120}}
      ],
      [
        {older, :success, nil, {100, 100}},
        {1, :archival, 9_900, nil},
        {2, :archival, 9_900, nil}
      ],
      [
        {1, :archival, 9_900, {100, 120}},
        {2, :archival, 9_900, {100, 120}},
        {3, :success, 9_900, {100, 100}}
      ]
    ]

    for rows <- cases do
      state = Scenario.history(rows, :logs)
      hint = Scenario.history_hint(state, :logs)
      deferred? = hint != nil and HistoricalDepth.unavailable?(hint, 9_900, {100, 100})
      assert_served(["primary"], Scenario.probe(:success, [:terminal], deferred?))
    end
  end

  test "bursty mixed historical reads record refusals without a learned availability loss" do
    for minutes <- [10, 31, 60, 120], width <- [1, 3] do
      healthy = Scenario.bursty(0.5, :timer.minutes(minutes), width)
      assert healthy.successes == healthy.requests
      assert healthy.refused_sends > 0
      assert healthy.sends == healthy.requests + healthy.refused_sends

      for peers <- [[:terminal], List.duplicate(:server_error, 5)] do
        failing = Scenario.bursty(0.5, :timer.minutes(minutes), width, peers)
        assert failing.skipped == 0
        assert failing.lost_to_deferral == 0
        assert failing.successes == failing.requests - failing.refused_sends
      end
    end
  end

  defp shallow(first), do: for(at <- first..(first + 127), do: {at, :success, 1})
  defp deferred_span?(state), do: Scenario.span_hint(state) != []

  defp assert_served(routes, outcome) do
    assert outcome.success?
    assert outcome.routes == routes
  end
end
