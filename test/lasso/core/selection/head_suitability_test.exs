defmodule Lasso.RPC.Selection.HeadSuitabilityTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Observations.{HeadComparison, HeadObservation}
  alias Lasso.Providers.{Catalog, HeadEvidence}
  alias Lasso.RPC.Selection.HeadSuitability

  test "a corroborator must have reported by the answer time", %{chain: chain} do
    [answerer, voucher] =
      setup_providers([
        %{id: "answerer", priority: 1, behavior: :healthy},
        %{id: "voucher", priority: 2, behavior: :healthy}
      ])
      |> Enum.map(&Catalog.lookup_instance_id("public", chain, &1))

    answer_at = 30_000
    policy = HeadEvidence.policy(chain, 250)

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
    policy = HeadEvidence.policy(chain, 250)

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
