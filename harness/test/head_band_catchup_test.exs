defmodule Lasso.Harness.HeadBandCatchupTest do
  use ExUnit.Case, async: false

  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-head-policy-1"]

  @tag timeout: 60_000
  test "a syncing upstream cannot widen the response bound by itself" do
    world(fn tenant, [primary | peers] = fleets, chain ->
      observe(tenant, primary, 10_000)
      for fleet <- peers, do: observe(tenant, fleet, 19_995)
      Process.sleep(10_100)

      for fleet <- fleets, do: observe(tenant, fleet, 20_000)
      Tenant.replace!(tenant, fleets, chain: Map.put(chain, "head_policy", "local"))

      assert latest(tenant, primary, 20_012)["error"]["data"]["reason"] ==
               "head_above_reference"

      Tenant.replace!(tenant, fleets, chain: chain)
      Process.sleep(10_100)

      for fleet <- peers ++ [primary], do: observe(tenant, fleet, 20_088)
      Tenant.replace!(tenant, fleets, chain: Map.put(chain, "head_policy", "local"))

      assert latest(tenant, primary, 20_100)["result"] == hex(20_100)

      Fleet.script(primary, "eth_getBalance", [], {:answer, "0x10"})
      Enum.each(peers, &Fleet.script(&1, "eth_getBalance", [], {:answer, "0x20"}))

      for fleet <- peers,
          do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(20_200)})

      providers = Map.new(fleets, &{&1.name, %{"background_observations" => true}})
      chain = Map.put(chain, "monitoring", %{"http_heads_interval_ms" => 1_000})
      Tenant.replace!(tenant, fleets, chain: chain, providers: providers)

      Settle.rounds("latest balance defers the stale primary", tenant, fn ->
        response =
          Rpc.call(tenant, "eth_getBalance", ["0x" <> String.duplicate("11", 20), "latest"])

        if response.body["result"] == "0x20", do: {:ok, :peer}, else: response.body
      end)
    end)
  end

  @tag timeout: 90_000
  test "the response band needs three agreeing measured upstreams" do
    world(fn tenant, [primary, peer | _] = fleets, chain ->
      local = Map.put(chain, "head_policy", "local")

      observe(tenant, primary, 10_000)
      Process.sleep(10_100)
      for fleet <- fleets, do: observe(tenant, fleet, 20_000)
      Tenant.replace!(tenant, fleets, chain: local)
      assert_unsupported(tenant, primary, 20_000)

      # Only the primary and first peer advance. The other peer still has just its first report.
      Tenant.replace!(tenant, fleets, chain: chain)
      Process.sleep(10_100)
      for fleet <- [primary, peer], do: observe(tenant, fleet, 20_088)
      Tenant.replace!(tenant, fleets, chain: local)
      assert_unsupported(tenant, primary, 20_088)

      # The last peer advances over both windows at the same average rate.
      Tenant.replace!(tenant, fleets, chain: chain)
      Process.sleep(10_100)
      for fleet <- fleets, do: observe(tenant, fleet, 20_176)
      Tenant.replace!(tenant, fleets, chain: local)
      assert latest(tenant, primary, 20_188)["result"] == hex(20_188)
    end)
  end

  defp assert_unsupported(tenant, primary, reference_height) do
    answered_height = reference_height + 12

    assert %{
             "error" => %{
               "code" => -32_001,
               "data" => %{
                 "reason" => "head_above_reference",
                 "reference_height" => ^reference_height,
                 "answered_height" => ^answered_height
               }
             }
           } = latest(tenant, primary, answered_height)
  end

  defp world(test) do
    fleets = Enum.map(1..3, &Fleet.start!(self(), "catchup-#{&1}"))
    chain = %{"block_time_ms" => 2_000}

    try do
      tenant = Tenant.open!(fleets, chain: chain)
      topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

      try do
        test.(tenant, fleets, chain)
      after
        Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp observe(tenant, fleet, height) do
    provider = fleet.name
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
    assert read(tenant, fleet)["result"] == hex(height)
    assert_receive %HeadObserved{provider_id: ^provider, observation: %{height: ^height}}, 2_000
  end

  defp latest(tenant, fleet, height) do
    header = %{
      "number" => hex(height),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
      "timestamp" => Fleet.block_timestamp()
    }

    Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, header})
    read(tenant, fleet)
  end

  defp read(tenant, fleet) do
    pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> fleet.name}
    Rpc.call(pinned, "eth_blockNumber").body
  end

  defp hex(height), do: "0x" <> Integer.to_string(height, 16)
end
