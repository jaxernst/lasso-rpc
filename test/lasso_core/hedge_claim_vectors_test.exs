defmodule LassoCore.HedgeClaimVectorsTest do
  @moduledoc """
  Exact answers of the stale hedge's claim at the checks main fe712f3f1 makes before it takes
  the window (stale_hedge.ex:74-76 and 144-154): a route with a request budget takes no claim,
  and a logs read claims only a range that can be bounded.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Hedge

  test "a route that declares a request budget takes no claim and is never claimed" do
    assert claim(:other, %{attempted: false, small_budget: true}) ==
             {:skip, [:attempted, :small_budget]}

    assert claim(:logs, %{attempted: false, small_budget: true}) ==
             {:skip, [:attempted, :small_budget]}
  end

  test "a logs read claims only a range that can be bounded" do
    for {ends, verdict} <- [
          {{:latest, :latest}, :start},
          {{1, :latest}, :start},
          {{:latest, 1}, :start},
          {{1, 1}, :start},
          {{1, 2}, :start},
          {{2, 1}, :skip},
          {{:unbounded, :latest}, :skip},
          {{1, :unbounded}, :skip}
        ] do
      facts = %{attempted: false, small_budget: false, range_ends: ends, claim: true}
      reads = if verdict == :start, do: [:claim], else: []

      assert claim(:logs, facts) ==
               {verdict, [:attempted, :small_budget, :range_ends | reads]},
             inspect(ends)
    end
  end

  test "a read of another method claims without reading a range" do
    facts = %{attempted: false, small_budget: false, claim: true}
    assert claim(:other, facts) == {:start, [:attempted, :small_budget, :claim]}
  end

  defp claim(method, facts), do: claim(method, facts, %{}, [])

  defp claim(method, facts, read, order) do
    case Hedge.claim(:client, :replay_safe, :logs, method, read) do
      {:read, key} ->
        claim(method, facts, Map.put(read, key, Map.fetch!(facts, key)), [key | order])

      verdict ->
        {verdict, Enum.reverse(order)}
    end
  end
end
