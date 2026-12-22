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

  # A 200 ms chain whose profile leaves `block_time_ms` unset, so the seed credits a block per
  # 6 s. Upstreams a, b and c each advanced 50 blocks in every 10 s window and were last
  # observed at 10,200 a second ago; the reserve was never observed. Each vector is the windows
  # observed per upstream, then the cadence source, then a requested height and the verdict for
  # upstream a. Four windows each measure a 200 ms cadence, which credits five blocks to a
  # second-old observation; one window each measures nothing, and the seed credits one.
  for {windows, source, vectors} <- [
        {4, :measured,
         [
           {10_205, {0, :unknown, :within_credit}},
           {10_206, {2, :against, :below_height}}
         ]},
        {1, :seed,
         [
           {10_201, {0, :unknown, :within_credit}},
           {10_202, {2, :against, :below_height}}
         ]}
      ] do
    test "#{windows} windows per upstream credit observations at the #{source} cadence", %{
      chain: chain
    } do
      now = System.system_time(:millisecond)
      plan = head_plan(chain)
      on_exit(fn -> Registry.clear_chain(chain) end)

      for instance <- ~w(a b c), window <- unquote(windows)..0//-1 do
        report = observation(chain, instance, 10_200 - 50 * window, now - 1_000 - 10_000 * window)
        assert :ok = Registry.put_observation(report)
      end

      {:ok, snapshot} = Registry.get_head_snapshot(plan.head_scope, plan.generation, now)

      for {height, verdict} <- unquote(Macro.escape(vectors)) do
        head =
          HeadSuitability.capture(
            plan,
            "eth_getBlockByNumber",
            %{block: {:number, height}},
            nil,
            snapshot,
            now
          )

        assert head.cadence.source == unquote(source)
        assert HeadSuitability.classify(head, {"a", :http}) == verdict
        unobserved = HeadSuitability.classify(head, {"reserve", :http})
        assert unobserved == {0, :unknown, :no_observation}
      end
    end
  end

  defp head_plan(chain) do
    instances = ~w(a b c reserve)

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
          HeadEvidence.policy(nil)
        )
    }
  end

  defp observation(chain, instance, height, observed_at_ms) do
    {:ok, observation} =
      HeadObservation.http(
        chain_id: chain,
        instance_id: instance,
        height: height,
        observed_at_ms: observed_at_ms
      )

    observation
  end
end
