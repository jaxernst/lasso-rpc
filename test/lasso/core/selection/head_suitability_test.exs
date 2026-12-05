defmodule Lasso.RPC.Selection.HeadSuitabilityTest do
  use ExUnit.Case, async: true

  alias Lasso.Observations.{HeadComparison, HeadObservation}
  alias Lasso.Providers.HeadEvidence
  alias Lasso.RPC.Selection.HeadSuitability

  test "a corroborator must have reported by the answer time" do
    answer_at = 30_000
    policy = HeadEvidence.policy(250)

    references = [
      observation("reference-a", 10_000, answer_at - 1),
      observation("reference-b", 10_000, answer_at - 1)
    ]

    for observed_at <- [answer_at, answer_at + 1] do
      voucher = observation("independent-voucher", 11_000, observed_at)
      snapshot = HeadComparison.derive(1, [voucher | references], policy, answer_at)

      refusal = HeadSuitability.reference_refusal(snapshot, policy, 11_000, answer_at, "answerer")

      if observed_at == answer_at do
        assert is_nil(refusal)
      else
        assert %{answered_height: 11_000, reference_height: 10_000} = refusal
      end
    end
  end

  defp observation(instance, height, observed_at_ms) do
    {:ok, observation} =
      HeadObservation.http(
        chain_id: 1,
        instance_id: instance,
        height: height,
        observed_at_ms: observed_at_ms
      )

    observation
  end
end
