defmodule Lasso.RPC.Selection.HeadSuitabilityTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.BlockSync.Registry
  alias Lasso.Observations.{HeadComparison, HeadObservation, HeadScope}
  alias Lasso.Providers.{Catalog, HeadEvidence}
  alias Lasso.RPC.RoutingPlan
  alias Lasso.RPC.Selection.HeadSuitability

  test "a corroborator must have reported by the answer time", %{chain: chain} do
    [answerer, voucher] =
      setup_providers([
        %{id: "answerer", priority: 1, behavior: :healthy},
        %{id: "voucher", priority: 2, behavior: :healthy}
      ])
      |> Enum.map(&Catalog.lookup_instance_id("public", chain, &1))

    answer_at = 30_000
    policy = HeadEvidence.policy(250)

    references = [
      observation(chain, "reference-a", 10_000, answer_at - 1),
      observation(chain, "reference-b", 10_000, answer_at - 1)
    ]

    for observed_at <- [answer_at, answer_at + 1] do
      report = observation(chain, voucher, 11_000, observed_at)
      snapshot = HeadComparison.derive(chain, [report | references], policy, answer_at)

      refusal = HeadSuitability.reference_refusal(snapshot, policy, 11_000, answer_at, answerer)

      if observed_at == answer_at do
        assert is_nil(refusal)
      else
        assert %{answered_height: 11_000, reference_height: 10_000} = refusal
      end
    end
  end

  test "a reference bounds answers through the last millisecond of freshness", %{chain: chain} do
    observed_at = 1_000
    policy = HeadEvidence.policy(250)

    reports = [
      observation(chain, "reference-a", 10_000, observed_at),
      observation(chain, "reference-b", 10_000, observed_at)
    ]

    snapshot = HeadComparison.derive(chain, reports, policy, observed_at)
    expires_at = snapshot.valid_through_ms

    assert %{answered_height: 11_000, reference_height: 10_000} =
             HeadSuitability.reference_refusal(snapshot, policy, 11_000, expires_at, "answerer")

    assert is_nil(
             HeadSuitability.reference_refusal(
               snapshot,
               policy,
               11_000,
               expires_at + 1,
               "answerer"
             )
           )
  end

  # Observation histories, oldest first, as {ms before the capture, height}. On a 200 ms chain
  # an upstream advances 50 blocks in each 10 s window, and a lagging one 20; on a 12 s chain,
  # one block in each 12 s window. Fast histories end a second before the capture and slow ones
  # seven seconds before it. Upstream d, the reserve, is never observed.
  @fast for window <- 4..0//-1, do: {1_000 + 10_000 * window, 10_200 - 50 * window}
  @fast_alone for window <- 8..0//-1, do: {1_000 + 10_000 * window, 10_200 - 50 * window}
  @lagging for window <- 4..0//-1, do: {1_000 + 10_000 * window, 10_200 - 20 * window}
  @slow for window <- 4..0//-1, do: {7_000 + 12_000 * window, 1_004 - window}

  # A lone observer that jumps a million blocks in one poll and reports its true head in the
  # next, one that jumps a million blocks in every poll, and one that stops advancing for its
  # last two polls.
  @jumps_once Enum.concat(
                for(window <- 9..2//-1, do: {1_000 + 10_000 * window, 10_200 - 50 * window}),
                [{11_000, 1_010_150}, {1_000, 10_200}]
              )
  @jumps_always for window <- 8..0//-1,
                    do: {1_000 + 10_000 * window, 10_000_000 - 1_000_000 * window}
  @stalls Enum.concat(
            for(window <- 10..2//-1, do: {1_000 + 10_000 * window, 10_200 - 50 * window}),
            [{11_000, 10_100}, {1_000, 10_100}]
          )
  @gone for {ago, height} <- @lagging, do: {ago + 300_000, height}

  # An upstream ten times faster than a, a lone observer whose windows split between 50 and 40
  # blocks, one that gains nine blocks a window, and two windows over twenty seconds.
  @racing for window <- 3..0//-1, do: {1_000 + 10_000 * window, 20_000 - 500 * window}
  @split [
    {81_000, 9_840},
    {71_000, 9_880},
    {61_000, 9_920},
    {51_000, 9_960},
    {41_000, 10_000},
    {31_000, 10_050},
    {21_000, 10_100},
    {11_000, 10_150},
    {1_000, 10_200}
  ]
  @nines for window <- 8..0//-1, do: {1_000 + 10_000 * window, 10_200 - 9 * window}
  @brief Enum.take(@fast, -3)

  # Each vector is the profile's `block_time_ms`, a history per upstream, the cadence source
  # and credited block time the capture holds, and verdicts for upstream a at requested
  # heights. Credit runs at twice the rate measured across upstreams, so a 200 ms chain credits
  # a block per 100 ms and a second-old observation ten blocks. Unset, `block_time_ms` seeds a
  # block per 6 s. A seed bounds the measured credit: two upstreams on a 200 ms chain, one
  # lagging at 500 ms per block, still credit a block per 100 ms. On the 12 s chain, upstream c
  # alone shows a fast window: it catches up ten blocks in one poll, flaps to a lower backend
  # and back, or jumps a million blocks. None of them raises the two blocks credited to a's
  # seven-second-old observation.
  #
  # A lone observer measures the cadence by itself. One jump leaves its rate alone; jumping in
  # every poll collapses its credit to a block per millisecond, and a stall defers it, but the
  # reserve's verdict never moves: no other route has an observation to credit. A second
  # observer's first poll leaves the lone rate in place and its first window brings in the
  # slower of the two; once it has been down for five minutes the lone rate returns.
  # Neither step falls back to the seed.
  #
  # Upstream c, fast on both of its transports, is still one upstream: its windows give one
  # rate, and the upper median of a's and c's keeps a's. A lone observer whose windows take
  # 200 ms and 250 ms a block in equal number sets the slower, and one taking 1111.1 ms a block
  # rounds up to 1112. Twelve windows over twenty seconds do not qualify.
  for {name, block_time_ms, histories, source, credit_ms, verdicts} <- [
        {"a measured 200 ms chain", nil, %{"a" => @fast, "b" => @fast, "c" => @fast}, :measured,
         100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"an unmeasured chain", nil,
         %{"a" => Enum.take(@fast, -2), "b" => Enum.take(@fast, -2), "c" => Enum.take(@fast, -2)},
         :seed, 6_000,
         [
           {10_201, {0, :unknown, :within_credit}},
           {10_202, {2, :against, :below_height}}
         ]},
        {"a lone observer", nil, %{"a" => @fast_alone}, :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"a lone observer jumping in one poll", nil, %{"a" => @jumps_once}, :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"a lone observer jumping in every poll", nil, %{"a" => @jumps_always}, :measured, 1,
         [
           {10_000_000, {0, :supports, :at_or_above_height}},
           {10_001_000, {0, :unknown, :within_credit}},
           {10_001_001, {2, :against, :below_height}}
         ]},
        {"a lone observer that stalls", nil, %{"a" => @stalls}, :measured, 100,
         [
           {10_110, {0, :unknown, :within_credit}},
           {10_111, {2, :against, :below_height}},
           {10_200, {2, :against, :below_height}}
         ]},
        {"a second observer's first poll", nil, %{"a" => @fast_alone, "b" => [{1_000, 10_200}]},
         :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"a second observer's first window", nil,
         %{"a" => @fast_alone, "b" => Enum.take(@lagging, -2)}, :measured, 250,
         [
           {10_204, {0, :unknown, :within_credit}},
           {10_205, {2, :against, :below_height}}
         ]},
        {"a second observer down for five minutes", nil, %{"a" => @fast_alone, "b" => @gone},
         :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"an upstream fast on both of its transports", nil,
         %{"a" => @fast_alone, "c" => @racing, {"c", :ws} => @racing}, :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"a lone observer with windows split between two rates", nil, %{"a" => @split}, :measured,
         125,
         [
           {10_208, {0, :unknown, :within_credit}},
           {10_209, {2, :against, :below_height}}
         ]},
        {"a lone observer gaining nine blocks a window", nil, %{"a" => @nines}, :measured, 556,
         [
           {10_202, {0, :unknown, :within_credit}},
           {10_203, {2, :against, :below_height}}
         ]},
        {"twelve windows over twenty seconds", nil,
         Map.new(
           for(
             instance <- ~w(a b c),
             transport <- [:http, :ws],
             do: {{instance, transport}, @brief}
           )
         ), :seed, 6_000,
         [
           {10_201, {0, :unknown, :within_credit}},
           {10_202, {2, :against, :below_height}}
         ]},
        {"a lagging upstream on a configured 200 ms chain", 200, %{"a" => @fast, "b" => @lagging},
         :measured, 100,
         [
           {10_210, {0, :unknown, :within_credit}},
           {10_211, {2, :against, :below_height}}
         ]},
        {"a catch-up burst from one upstream", nil,
         %{"a" => @slow, "b" => @slow, "c" => [{13_000, 994}, {1_000, 1_004}]}, :measured, 6_000,
         [
           {1_006, {0, :unknown, :within_credit}},
           {1_007, {2, :against, :below_height}}
         ]},
        {"a load-balanced upstream flapping to a lower backend", nil,
         %{"a" => @slow, "b" => @slow, "c" => [{25_000, 1_002}, {14_000, 995}, {1_000, 1_004}]},
         :measured, 6_000,
         [
           {1_006, {0, :unknown, :within_credit}},
           {1_007, {2, :against, :below_height}}
         ]},
        {"a bogus height jump from one upstream", nil,
         %{"a" => @slow, "b" => @slow, "c" => [{13_000, 1_003}, {1_000, 1_001_003}]}, :measured,
         6_000,
         [
           {1_006, {0, :unknown, :within_credit}},
           {1_007, {2, :against, :below_height}}
         ]}
      ] do
    test "fixed-height credit after #{name}", %{chain: chain} do
      now = System.system_time(:millisecond)
      plan = head_plan(chain, unquote(block_time_ms))
      on_exit(fn -> Registry.clear_chain(chain) end)

      for {route, history} <- unquote(Macro.escape(histories)), {ago, height} <- history do
        {instance, transport} = if is_tuple(route), do: route, else: {route, :http}
        Registry.put_observation(observation(chain, instance, height, now - ago, transport))
      end

      {:ok, snapshot} = Registry.get_head_snapshot(plan.head_scope, plan.generation, now)

      for {height, verdict} <- unquote(Macro.escape(verdicts)) do
        head =
          HeadSuitability.capture(
            plan,
            "eth_getBlockByNumber",
            %{block: {:number, height}},
            nil,
            snapshot,
            now
          )

        assert {head.cadence.source, head.cadence.credit_block_time_ms} ==
                 {unquote(source), unquote(credit_ms)}

        assert HeadSuitability.classify(head, {"a", :http}) == verdict
        assert HeadSuitability.classify(head, {"d", :http}) == {0, :unknown, :no_observation}
      end
    end
  end

  # Upstream b's windows, four to five minutes old, age out first. Upstream a's alone still
  # qualify, so the measurement outlasts b's windows and ends when a's oldest window would
  # leave too few.
  @aging for window <- 8..0//-1, do: {219_000 + 10_000 * window, 10_200 - 50 * window}

  test "a measurement lasts while the windows that remain qualify", %{chain: chain} do
    now = System.system_time(:millisecond)
    plan = head_plan(chain, nil)
    on_exit(fn -> Registry.clear_chain(chain) end)

    for {instance, history} <- [{"a", @fast_alone}, {"b", @aging}], {ago, height} <- history do
      Registry.put_observation(observation(chain, instance, height, now - ago))
    end

    {:ok, snapshot} = Registry.get_head_snapshot(plan.head_scope, plan.generation, now)

    capture = fn height, later_ms ->
      facts = %{block: {:number, height}}
      HeadSuitability.capture(plan, "eth_getBlockByNumber", facts, nil, snapshot, now + later_ms)
    end

    for {height, verdict} <- [
          {10_330, {0, :unknown, :within_credit}},
          {10_331, {2, :against, :below_height}}
        ] do
      head = capture.(height, 12_000)
      assert {head.cadence.source, head.cadence.credit_block_time_ms} == {:measured, 100}
      assert HeadSuitability.classify(head, {"a", :http}) == verdict
    end

    head = capture.(10_200, 230_000)
    assert {head.cadence.source, head.cadence.credit_block_time_ms} == {:seed, 6_000}
  end

  # Only a route whose measured credit reaches a height the configured rate's credit does not
  # holds its place on measured credit. On the 200 ms chain, unset, the seed credits upstream
  # a's second-old observation one block and the measurement ten. A configured 200 ms chain, a
  # seed alone and a measured 12 s chain credit what the configured rate credits. A 12 s chain
  # measured at 11.9 s credits 5950 ms a block against the seed's 6000, so an observation
  # 5960 ms old gains two blocks rather than one.
  @near for window <- 8..0//-1, do: {5_960 + 23_800 * window, 1_004 - 2 * window}

  for {name, block_time_ms, histories, credits} <- [
        {"a measured 200 ms chain", nil, %{"a" => @fast, "b" => @fast, "c" => @fast},
         [{10_200, false}, {10_201, false}, {10_202, true}, {10_210, true}, {10_211, false}]},
        {"a configured 200 ms chain", 200, %{"a" => @fast, "b" => @fast, "c" => @fast},
         [{10_201, false}, {10_202, false}, {10_210, false}, {10_211, false}]},
        {"an unmeasured chain", nil, %{"a" => Enum.take(@fast, -2)},
         [{10_201, false}, {10_202, false}]},
        {"a measured 12 s chain", nil, %{"a" => @slow, "b" => @slow, "c" => @slow},
         [{1_005, false}, {1_006, false}, {1_007, false}]},
        {"a 12 s chain measured at 11.9 s", nil, %{"a" => @near},
         [{1_005, false}, {1_006, true}, {1_007, false}]}
      ] do
    test "measured credit alone after #{name}", %{chain: chain} do
      now = System.system_time(:millisecond)
      plan = head_plan(chain, unquote(block_time_ms))
      on_exit(fn -> Registry.clear_chain(chain) end)

      for {instance, history} <- unquote(Macro.escape(histories)), {ago, height} <- history do
        Registry.put_observation(observation(chain, instance, height, now - ago))
      end

      {:ok, snapshot} = Registry.get_head_snapshot(plan.head_scope, plan.generation, now)
      block_time_ms = plan.head_scope.policy.block_time_ms

      for {height, credited?} <- unquote(credits) do
        facts = %{block: {:number, height}}
        head = HeadSuitability.capture(plan, "eth_getBlockByNumber", facts, nil, snapshot, now)

        assert {height, HeadSuitability.measured_credit?(head, block_time_ms, {"a", :http})} ==
                 {height, credited?}

        refute HeadSuitability.measured_credit?(head, block_time_ms, {"d", :http})
      end
    end
  end

  defp head_plan(chain, block_time_ms) do
    instances = ~w(a b c d)

    %RoutingPlan{
      profile: "head-suitability",
      chain_id: chain,
      generation: 0,
      providers:
        for instance <- instances do
          %{
            instance_id: instance,
            transports: [:http],
            head_freshness_ms: %{http: 30_000, ws: 30_000}
          }
        end,
      provider_priorities: Map.new(Enum.with_index(instances)),
      head_scope:
        HeadScope.new(
          "head-suitability",
          chain,
          instances,
          ~w(a b c),
          HeadEvidence.policy(block_time_ms)
        )
    }
  end

  defp observation(chain, instance, height, observed_at_ms, transport \\ :http) do
    {:ok, observation} =
      HeadObservation.new(
        chain_id: chain,
        instance_id: instance,
        transport: transport,
        height: height,
        observed_at_ms: observed_at_ms
      )

    observation
  end
end
