defmodule Lasso.RPC.ProviderKnowledge.HistoricalDepthRelearningTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Learners.HistoricalDepth
  alias Lasso.Test.LearningReviewScenarios, as: Scenario

  @now 1_700_000_000_000
  @minute 60_000
  @cycle [950, 3_800, 6_650, 9_500]

  # Streams draw from a 64-bit LCG written out here, so an offline model can
  # replay the same reads.
  @m64 18_446_744_073_709_551_616

  test "a window that shrinks under one read a minute is learned again within 30 minutes" do
    state = cycle_shrink(29)
    hint = hint(state, 29 * @minute)

    assert %{value: value} = hint
    assert value <= 950
    assert HistoricalDepth.unavailable?(hint, 950, nil)
  end

  for window <- [128, 5_000], seed <- 1..3 do
    test "a shrink to #{window} blocks at 1 read/min is relearned in 30 min, seed #{seed}" do
      window = unquote(window)
      warm = elem(draws(unquote(seed) + 5_000, 120, &between(&1, 950, 9_500)), 0)

      state =
        warm
        |> Enum.with_index()
        |> Enum.reduce(init(), fn {age, i}, state ->
          observe(state, (i - 120) * @minute, :success, age)
        end)

      {first, _} =
        Enum.reduce(0..59, {nil, {state, unquote(seed)}}, fn minute, {first, {state, rng}} ->
          {age, rng} = between(rng, 950, 9_500)
          at = minute * @minute
          hint = hint(state, at)
          first = first || if(hint, do: {minute, hint.value})
          outcome = if age < window, do: :success, else: :archival
          {first, {observe(state, at, outcome, age), rng}}
        end)

      assert {minute, value} = first
      assert minute <= 31
      assert value >= window
    end
  end

  # Seeds where main never learns the route; the override must not learn it either.
  for {refused, seeds} <- [{30, [1, 2, 3]}, {50, [2, 3, 4]}], seed <- seeds do
    test "a route refusing #{refused}% of reads at mixed ages stays unlearned, seed #{seed}" do
      warm = for i <- 0..29, do: {(i - 30) * @minute, :success, 950 + 285 * i}
      state = Enum.reduce(warm, init(), fn {at, kind, age}, s -> observe(s, at, kind, age) end)

      Enum.reduce(0..359, {state, unquote(seed)}, fn minute, {state, rng} ->
        {age, rng} = between(rng, 950, 9_500)
        {draw, rng} = draw(rng, 100)
        at = minute * @minute
        assert hint(state, at) == nil, "learned at minute #{minute}"
        outcome = if draw >= unquote(refused), do: :success, else: :archival
        {observe(state, at, outcome, age), rng}
      end)
    end
  end

  for window <- [10_000, 1_000], {per_minute, reads} <- [{1, 360}, {10, 600}], seed <- 1..3 do
    test "a wobbling #{window}-block edge is deferred at #{per_minute} reads/min, seed #{seed}" do
      %{refused: refused, deferred: deferred} =
        wobbling_edge(unquote(window), unquote(per_minute), unquote(reads), unquote(seed))

      assert deferred / refused >= 0.75
    end
  end

  test "no deferral while a recent success at that age or deeper exists" do
    for {success_age, failure_age} <- [{9_000, 9_000}, {9_500, 9_000}], failures <- [2, 12] do
      state = observe(init(), -5 * @minute, :success, success_age)

      state =
        Enum.reduce(0..(failures - 1), state, fn minute, state ->
          observe(state, minute * @minute, :archival, failure_age)
        end)

      for minute <- failures..24 do
        assert hint(state, minute * @minute) == nil
      end
    end
  end

  test "an older deeper success is overruled by nine fresh refusals, not eight" do
    state = observe(init(), -40 * @minute, :success, 9_000)
    eight = Enum.reduce(0..7, state, &observe(&2, &1 * @minute, :archival, 5_000))
    nine = observe(eight, 8 * @minute, :archival, 5_000)

    assert hint(eight, 8 * @minute) == nil
    assert %{value: 5_000, support: %{distinct_failure_requests: 9}} = hint(nine, 9 * @minute)
  end

  test "a wrong hint defers without excluding, and the next success retracts it" do
    sparse = init() |> observe(0, :archival, 5_000) |> observe(20 * @minute, :archival, 5_000)

    deep = observe(init(), -40 * @minute, :success, 9_000)
    overruled = Enum.reduce(0..8, deep, &observe(&2, &1 * @minute, :archival, 5_000))

    for {state, at} <- [{sparse, 21 * @minute}, {overruled, 9 * @minute}] do
      hint = hint(state, at)
      assert HistoricalDepth.unavailable?(hint, 5_000, nil)

      query = Scenario.probe(:success, [:server_error, :server_error], true)
      assert query.success?
      assert query.routes == ["peer-1", "peer-2", "primary"]

      recovered = observe(state, at, :success, 5_000)
      assert hint(recovered, at + 1) == nil
      assert HistoricalDepth.reconcile(recovered, nil, :retained, @now + at + 1) == nil
    end
  end

  test "a stored image is classified by the current rule when it is decoded" do
    state = cycle_shrink(29)
    stored = %{state | classification: :non_monotone, hint: nil, memory: nil}
    {:ok, payload} = HistoricalDepth.encode(stored)
    {:ok, decoded} = HistoricalDepth.decode(payload, @now + 29 * @minute)

    assert %{value: 950} = hint(decoded, 29 * @minute)
    assert hint(decoded, 29 * @minute) == hint(state, 29 * @minute)
  end

  # Ages cycle through 950..9,500: served for two hours, then refused every
  # minute from the shrink at minute 0 up to `minutes`.
  defp cycle_shrink(minutes) do
    served =
      Enum.reduce(120..1//-1, init(), fn k, state ->
        observe(state, -k * @minute, :success, Enum.at(@cycle, rem(k, 4)))
      end)

    Enum.reduce(0..(minutes - 1), served, fn minute, state ->
      observe(state, minute * @minute, :archival, Enum.at(@cycle, rem(minute, 4)))
    end)
  end

  # Each read meets a window drawn within 2% of `window`. A read younger than
  # the lowest window is always served, so a hint must never defer it.
  defp wobbling_edge(window, per_minute, reads, seed) do
    {lo, hi} = {div(window * 98, 100), div(window * 102, 100)}
    step = div(@minute, per_minute)
    initial = %{state: init(), rng: seed, refused: 0, deferred: 0}

    Enum.reduce(0..(reads - 1), initial, fn k, acc ->
      {edge, rng} = between(acc.rng, lo, hi)
      {age, rng} = between(rng, 950, 20_000)
      at = k * step
      hint = hint(acc.state, at)
      deferred? = hint != nil and HistoricalDepth.unavailable?(hint, age, nil)
      refused? = age >= edge
      refute deferred? and age < lo, "deferred servable age #{age} at read #{k}"
      outcome = if refused?, do: :archival, else: :success

      %{
        state: observe(acc.state, at, outcome, age),
        rng: rng,
        refused: acc.refused + count(refused?),
        deferred: acc.deferred + count(refused? and deferred?)
      }
    end)
  end

  defp init, do: HistoricalDepth.init({"primary", :client_state, :state})

  defp hint(state, offset), do: HistoricalDepth.reconcile(state, nil, :state, @now + offset)

  defp observe(state, offset, outcome, age) do
    at = @now + offset

    evidence =
      struct(Evidence, %{
        method: "eth_getBalance",
        partition: :client_state,
        shape: {:historical_age, :state, 10},
        epoch: 0,
        observed_at_ms: at,
        request_nonce: Integer.to_string(at),
        outcome: if(outcome == :success, do: :success, else: :application_error),
        qualification: :accepted,
        result_verification: :non_empty,
        historical_age: age,
        historical_resource: :state,
        constraint_kind: if(outcome == :success, do: nil, else: :archival)
      })

    HistoricalDepth.observe(state, evidence, at)
  end

  defp draw(rng, n) do
    rng = rem(rng * 6_364_136_223_846_793_005 + 1_442_695_040_888_963_407, @m64)
    {rem(div(rng, 8_589_934_592), n), rng}
  end

  defp between(rng, lo, hi) do
    {value, rng} = draw(rng, hi - lo + 1)
    {lo + value, rng}
  end

  defp draws(rng, n, fun) do
    Enum.map_reduce(1..n, rng, fn _, rng -> fun.(rng) end)
  end

  defp count(true), do: 1
  defp count(false), do: 0
end
