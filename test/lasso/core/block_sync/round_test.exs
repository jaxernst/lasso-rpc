defmodule Lasso.BlockSync.RoundTest do
  use ExUnit.Case, async: true

  alias Lasso.BlockSync.Round
  alias Lasso.Observations.HeadComparison
  alias Lasso.Providers.HeadEvidence

  @base 8_453

  # Two healthy upstreams on a chain that makes a block every 200 ms. One answers the round
  # 500 ms before the other, so the chain is two blocks further on when the second answers.
  @answers %{"early" => {1_000, 0}, "late" => {1_002, 500}}

  test "a healthy upstream that answers early is within the band at the chain's pace, not at a slower one" do
    for {configured, lag, band} <- [{200, 0, 10}, {2_000, 2, 1}] do
      policy = HeadEvidence.policy(@base, configured)
      lags = Round.lags(@answers, policy, %{sequence: 1, started_at_ms: 0})

      assert {configured, lags["early"].lag, HeadComparison.agreement_blocks(policy)} ==
               {configured, lag, band}

      assert lags["late"].lag == 0
    end
  end

  test "Base ships the pace the chain runs at" do
    assert HeadEvidence.block_time_ms(@base, nil) == {:shipped, 200}
    assert HeadEvidence.block_time_ms(84_532, nil) == {:shipped, 200}
  end
end
