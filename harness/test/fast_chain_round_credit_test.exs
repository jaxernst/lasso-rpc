defmodule Lasso.Harness.FastChainRoundCreditTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @address "0x" <> String.duplicate("11", 20)
  @late_ms 500
  @reads 10

  # The fixture chain makes a block every 200 ms. In priority order: an upstream whose head froze
  # 50 blocks back, a healthy upstream that answers its head poll at once, and three healthy
  # upstreams whose answers land 500 ms later, two or three blocks on. The round when the
  # profile opens is the only one. With five heights the lower median is a late one, so a late
  # height stays the round's mark even when the band is one block.
  @tag timeout: 60_000
  test "a 200 ms block time keeps an early head answer's reads and defers a frozen head" do
    assert served(200) == List.duplicate("early", @reads)
  end

  # 2,000 ms credits the early answer no blocks for its 500 ms, and its band is one block.
  @tag timeout: 60_000
  test "2000 ms on the same chain defers the early head answer too" do
    assert served(2_000) == List.duplicate("late-1", @reads)
  end

  # Waits until the round defers the frozen upstream, then returns the role of the upstream each
  # of the next reads of the moving head reached.
  defp served(block_time_ms) do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    frozen_at = head.() - 50
    roles = ~w(frozen early late-1 late-2 late-3)
    prefix = "round-credit-#{block_time_ms}-"
    fleets = Enum.map(roles, &Fleet.start!(self(), prefix <> &1))
    [frozen, early | late] = fleets

    Fleet.script(frozen, "eth_blockNumber", [], {:answer, Chain.hex(frozen_at)})

    Fleet.script(
      early,
      "eth_blockNumber",
      [],
      {:respond, fn _ -> {:answer, Chain.hex(head.())} end}
    )

    for fleet <- late,
        do: Fleet.script(fleet, "eth_blockNumber", [], {:respond, fn _ -> late(fleet, head) end})

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{
            "block_time_ms" => block_time_ms,
            "monitoring" => %{"http_heads_interval_ms" => 600_000}
          },
          providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
        )

      try do
        Settle.identified(fleets)

        Settle.rounds(
          "a round defers the frozen upstream",
          tenant,
          fn ->
            case sends(tenant, fleets) do
              [name] when name != frozen.name -> {:ok, name}
              other -> other
            end
          end,
          10_000
        )

        sent =
          for _read <- 1..@reads do
            assert [name] = sends(tenant, fleets)
            name
          end

        assert Enum.all?(fleets, &(head_polls(&1) == 1))
        Enum.map(sent, &String.replace_prefix(&1, prefix, ""))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp late(fleet, head) do
    token = make_ref()

    spawn(fn ->
      Process.sleep(@late_ms)
      Fleet.release(fleet, token, {:answer, Chain.hex(head.())})
    end)

    {:hold, token}
  end

  defp sends(tenant, fleets) do
    params = [@address, "latest"]

    {response, reports} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    assert response.status == 200
    Enum.map(reports, & &1.fleet)
  end

  defp head_polls(fleet),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == "eth_blockNumber"))
end
