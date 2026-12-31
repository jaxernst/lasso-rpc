defmodule Lasso.Harness.HedgeSurfaceTest do
  use ExUnit.Case, async: false
  import Lasso.Test.Harness.Hedged
  alias Lasso.Test.Harness.Fleet

  @moduletag :harness
  @moduletag feature: ["core-failover-14"]
  @moduletag timeout: 120_000

  @balance "eth_getBalance"
  @address "0x" <> String.duplicate("11", 20)
  @polled_once %{"http_heads_interval_ms" => 600_000}
  @latest %{"block_time_ms" => 2_000, "monitoring" => @polled_once}
  @wide %{"limits" => %{"logs_span" => 20_000}}

  describe "a provider one block behind answers no hedged read" do
    # Some clients read an explicit null as the latest block.
    test "whose block parameter is null" do
      assert_fresh([
        {@balance, [@address, nil]},
        {"eth_getTransactionCount", [@address, nil]},
        {"eth_call", [%{"to" => @address}, nil]}
      ])
    end
  end

  # The first provider answers after the wait and before any cut, so a second call is a hedge.
  defp assert_fresh(reads) do
    results =
      for {method, params} <- reads do
        behind(fn world ->
          [first, second] = world.fleets
          behave(world, first, method, {:slow, 450, {:answer, "0x2711"}})
          behave(world, second, method, {:answer, "0x2710"})
          %{reply: reply, calls: calls} = read(world, {method, params})
          {method, reply, calls}
        end)
      end

    assert results == for({method, _params} <- reads, do: {method, {:ok, "0x2711"}, [1, 0]})
  end

  # The first provider has block 10,001 and the second 10,000.
  defp behind(fun) do
    opts = [
      after: 300,
      chain: @latest,
      providers: [@wide, @wide],
      prepare: fn fleets ->
        for {fleet, head} <- Enum.zip(fleets, ["0x2711", "0x2710"]),
            do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, head})
      end
    ]

    world(2, opts, fun)
  end
end
