defmodule LassoCore.HedgeClaimVectorsTest do
  @moduledoc """
  Exact answers of the stale hedge's claim at the checks main fe712f3f1 makes before it takes
  the window (stale_hedge.ex:74-76 and 144-154): a route with a request budget takes no claim,
  and a logs read claims only a range that can be bounded.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Request

  test "a route that declares a request budget takes no claim" do
    refute Request.hedge_claim?(:client, :replay_safe, :logs, false, true, :any)
    refute Request.hedge_claim?(:client, :replay_safe, :logs, false, true, {1, 1})
  end

  test "a logs read claims only a range that can be bounded" do
    for {ends, claim?} <- [
          {{:latest, :latest}, true},
          {{1, :latest}, true},
          {{:latest, 1}, true},
          {{1, 1}, true},
          {{1, 2}, true},
          {{2, 1}, false},
          {{:unbounded, :latest}, false},
          {{1, :unbounded}, false}
        ] do
      assert Request.hedge_claim?(:client, :replay_safe, :logs, false, false, ends) == claim?,
             inspect(ends)
    end
  end

  test "a read of another method claims without a range" do
    assert Request.hedge_claim?(:client, :replay_safe, :logs, false, false, :any)
  end
end
