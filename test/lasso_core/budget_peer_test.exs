defmodule LassoCore.BudgetPeerTest do
  @moduledoc """
  A comparison peer's send is counted in the request's budget but not as one of the lane's, so
  the lane's first attempt keeps the share of time that leaves room to fail over.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Budget

  defp budget, do: Budget.new(2_000, {:replay_safe, :registry}, :none, "nonce")

  defp lane(budget, instance),
    do: Budget.reserve_dispatch(budget, instance, :http, 0, :fallback_available)

  defp peer(budget, instance),
    do: Budget.reserve_peer_dispatch(budget, instance, :http, 0, :fallback_available)

  test "the lane's attempts get the same time with or without a peer reserved first" do
    {:ok, alone, first} = lane(budget(), "a")
    {:ok, _alone, second} = lane(alone, "c")

    {:ok, with_peer, _peer_ms} = peer(budget(), "b")
    {:ok, with_peer, first_beside} = lane(with_peer, "a")
    {:ok, _with_peer, second_beside} = lane(with_peer, "c")

    assert {first, second} == {1_200, 2_000}
    assert {first_beside, second_beside} == {first, second}
  end

  test "a peer's send sits past the lane's limit and its channel is not sent twice" do
    {:ok, budget, _peer_ms} = peer(budget(), "b")
    assert {:error, :duplicate_dispatch} = lane(budget, "b")

    {budget, sent} =
      Enum.reduce(["a", "c", "d"], {budget, 0}, fn instance, {budget, sent} ->
        {:ok, budget, _ms} = lane(budget, instance)
        {budget, sent + 1}
      end)

    assert sent == 3
    assert {:error, :dispatch_budget_exhausted} = lane(budget, "e")
  end

  test "a released peer send leaves the lane's first attempt its share" do
    {:ok, budget, _peer_ms} = peer(budget(), "b")
    budget = Budget.release_peer_dispatch(budget, "b", :http)
    assert budget.dispatch_count == 0
    assert {:ok, _budget, 1_200} = lane(budget, "a")
  end
end
