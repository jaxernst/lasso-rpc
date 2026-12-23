defmodule Lasso.Harness.HeadPolicyFloorLifetimeTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-head-policy-1"]

  @fast 200
  @slow 12_000
  @floor 10_000
  @arbitrum 42_161
  @shipped_block_time 250

  test "an unexpired 200 ms floor retries a 30 s stale head" do
    check_stale_retry(@fast, 0, :immediate, 150, 30)
  end

  test "a sparse read retries a stale lower head after expiry" do
    check_stale_retry(@fast, 0, :expired, 150, 30)
  end

  test "a sparse 200 ms read retries a head five blocks behind" do
    check_stale_retry(@fast, 0, :expired, 5, 1)
  end

  test "a 200 ms chain with lagging timestamps retries a lower head" do
    check_stale_retry(@fast, 3, :immediate, 5, 4)
  end

  test "a sparse 12 s read retries a head one block behind" do
    check_stale_retry(@slow, 0, :expired, 1, 12)
  end

  test "a future-dated floor expires from its installation time" do
    world(@fast, fn tenant, primary, fallback ->
      timestamp = establish(tenant, primary, @floor, now_seconds() + 14)
      wait_past(now_ms() + window(@fast))

      for fleet <- [primary, fallback], do: serve(fleet, @floor - 1, timestamp)
      assert_refused(tenant, @floor)

      for fleet <- [primary, fallback], do: serve(fleet, @floor - 1, timestamp + 1)
      assert_height(tenant, @floor - 1)
    end)
  end

  test "an agreed rollback on a 200 ms chain heals when the block-age window ends" do
    check_rollback(@fast)
  end

  test "an agreed rollback on a 12000 ms chain heals when the block-age window ends" do
    check_rollback(@slow)
  end

  test "an agreed rollback on Arbitrum with no block_time_ms heals at the shipped 250 ms window" do
    check_rollback(@shipped_block_time, %{"chain_id" => @arbitrum})
  end

  test "an agreed rollback on Arbitrum with block_time_ms 250 heals at the same window" do
    check_rollback(@shipped_block_time, %{
      "chain_id" => @arbitrum,
      "block_time_ms" => @shipped_block_time
    })
  end

  test "a wrong 200 ms floor refuses corrected reads until its block-age window ends" do
    world(@fast, fn tenant, primary, fallback ->
      timestamp = establish(tenant, primary, 11_000, now_seconds())
      for fleet <- [primary, fallback], do: serve(fleet, @floor, timestamp)
      assert_refused(tenant, 11_000)

      wait_past(timestamp * 1_000 + window(@fast))
      for fleet <- [primary, fallback], do: serve(fleet, @floor + 1, now_seconds())
      assert_height(tenant, @floor + 1)
    end)
  end

  test "a wrong high floor resets to an advancing chain with timestamps three seconds behind" do
    world(@fast, fn tenant, primary, fallback ->
      timestamp = establish(tenant, primary, 11_000, now_seconds())
      for fleet <- [primary, fallback], do: serve(fleet, @floor, timestamp - 3)
      assert_refused(tenant, 11_000)

      wait_past((timestamp + 4) * 1_000)
      corrected_timestamp = now_seconds() - 3
      assert corrected_timestamp > timestamp
      assert now_ms() - corrected_timestamp * 1_000 > window(@fast)

      for fleet <- [primary, fallback], do: serve(fleet, @floor + 20, corrected_timestamp)
      assert_height(tenant, @floor + 20)
    end)
  end

  defp check_stale_retry(block_time, floor_lag, sample, blocks_behind, seconds_behind) do
    world(block_time, fn tenant, primary, fallback ->
      timestamp = establish(tenant, primary, @floor, now_seconds() - floor_lag)

      if sample == :expired, do: wait_past(timestamp * 1_000 + window(block_time))

      serve(primary, @floor - blocks_behind, timestamp - seconds_behind)
      serve(fallback, @floor, timestamp)

      assert_retry(tenant, primary, fallback)
    end)
  end

  defp check_rollback(block_time, chain \\ nil) do
    world(chain || %{"block_time_ms" => block_time}, fn tenant, primary, fallback ->
      timestamp = establish(tenant, primary, @floor, now_seconds())
      fleets = [primary, fallback]

      for fleet <- fleets, do: serve(fleet, @floor - 20, timestamp)
      assert_refused(tenant, @floor)

      wait_past(timestamp * 1_000 + window(block_time))
      for fleet <- fleets, do: serve(fleet, @floor - 19, now_seconds())
      assert_height(tenant, @floor - 19)
    end)
  end

  defp world(block_time, run) when is_integer(block_time),
    do: world(%{"block_time_ms" => block_time}, run)

  defp world(chain, run) do
    fleets = [primary, fallback] = Enum.map(~w(primary fallback), &Fleet.start!(self(), &1))

    try do
      if chain_id = chain["chain_id"] do
        chain_hex = "0x" <> String.downcase(Integer.to_string(chain_id, 16))
        for fleet <- fleets, do: Fleet.script(fleet, "eth_chainId", [], {:answer, chain_hex})
      end

      tenant = Tenant.open!(fleets, chain: Map.put(chain, "head_policy", "local"))

      try do
        run.(tenant, primary, fallback)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp establish(tenant, fleet, height, timestamp) do
    serve(fleet, height, timestamp)
    pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> fleet.name}
    assert_height(pinned, height)
    timestamp
  end

  defp assert_retry(tenant, primary, fallback) do
    fleets = [primary, fallback]
    cursors = Enum.map(fleets, &length(Fleet.drain(&1)))

    assert_height(tenant, @floor)

    for {fleet, cursor} <- Enum.zip(fleets, cursors) do
      assert [%{request: %{"method" => "eth_getBlockByNumber"}}] =
               fleet
               |> Fleet.drain()
               |> Enum.drop(cursor)
               |> Enum.filter(&(&1.request["method"] == "eth_getBlockByNumber"))
    end
  end

  defp assert_refused(tenant, floor) do
    assert %{"error" => %{"data" => %{"minimum_height" => ^floor}}} =
             Rpc.call(tenant, "eth_blockNumber").body
  end

  defp assert_height(tenant, height) do
    expected = hex(height)
    assert %{"result" => ^expected} = Rpc.call(tenant, "eth_blockNumber").body
  end

  defp serve(fleet, height, timestamp) do
    Fleet.script(fleet, "eth_getBlockByNumber", [], {
      :respond,
      fn %{"params" => [selector, _]} ->
        if selector in ["latest", hex(height)] do
          {:answer,
           %{
             "number" => hex(height),
             "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
             "timestamp" => hex(timestamp),
             "transactions" => []
           }}
        else
          {:answer, nil}
        end
      end
    })
  end

  defp window(block_time), do: 2_000 + block_time
  defp now_ms, do: System.system_time(:millisecond)
  defp now_seconds, do: System.system_time(:second)
  defp wait_past(time), do: Process.sleep(max(0, time - now_ms() + 50))
  defp hex(number), do: "0x" <> Integer.to_string(number, 16)
end
