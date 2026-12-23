defmodule Lasso.Harness.LogFilterRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-3"]
  @missing "invalid argument 0: missing required field 'address' for log filter"
  @specify "Please specify an address in your request"
  @range [%{"fromBlock" => "0x0", "toBlock" => "0x63"}]

  test "an address-less filter one provider refuses is served by a peer, without the refusal's body" do
    world(fn [refuser, peer, _last] = fleets, tenant ->
      padded = %{"padding" => String.duplicate("x", 512_000)}

      for refusal <- [{:error, -32_602, @missing, padded}, {:error, -32_701, @specify}] do
        Fleet.script(refuser, "eth_getLogs", [], refusal)
        Fleet.script(peer, "eth_getLogs", [], {:answer, []})

        {response, sends} = call(tenant, fleets, @range)
        assert response.body["result"] == []
        assert Enum.map(sends, & &1.fleet) == [refuser.name, peer.name]
        refute Jason.encode!(response.body) =~ "padding"
      end
    end)
  end

  test "an address-less filter every provider refuses returns the last refusal after three sends, beside a healthy batch item" do
    world(fn [_, _, last] = fleets, tenant ->
      for {earlier, {code, message}} <- [
            {{:error, -32_701, @specify}, {-32_602, @missing}},
            {{:error, -32_602, @missing}, {-32_701, @specify}}
          ] do
        for fleet <- fleets -- [last], do: Fleet.script(fleet, "eth_getLogs", [], earlier)

        Fleet.script(last, "eth_getLogs", [], {:error, code, message})

        {response, sends} = call(tenant, fleets, @range)
        assert response.status == 200
        assert %{"code" => ^code, "message" => ^message} = response.body["error"]
        assert message =~ "address"
        assert Enum.map(sends, & &1.fleet) == Enum.map(fleets, & &1.name)
      end

      replies =
        batch(tenant, [
          %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: @range},
          %{jsonrpc: "2.0", id: 2, method: "eth_blockNumber", params: []}
        ])

      assert %{"code" => -32_701, "message" => @specify} =
               Enum.find(replies, &(&1["id"] == 1))["error"]

      assert Enum.find(replies, &(&1["id"] == 2))["result"]
    end)
  end

  test "a filter whose address every provider rejects as malformed stops at the first provider" do
    world(fn [first | _] = fleets, tenant ->
      params = [%{"address" => "0x123", "fromBlock" => "0x0", "toBlock" => "0x63"}]
      message = "invalid argument 0: hex string has odd length"

      for fleet <- fleets,
          do: Fleet.script(fleet, "eth_getLogs", [], {:error, -32_602, message})

      {response, sends} = call(tenant, fleets, params)
      assert %{"code" => -32_602, "message" => ^message} = response.body["error"]
      assert Enum.map(sends, & &1.fleet) == [first.name]
    end)
  end

  defp world(scenario) do
    fleets = for name <- ~w(filter-a filter-b filter-c), do: Fleet.start!(self(), name)

    try do
      tenant = Tenant.open!(fleets)

      try do
        scenario.(fleets, tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp call(tenant, fleets, params) do
    Settle.closed(fn -> Rpc.call(tenant, "eth_getLogs", params) end, fleets, %{
      method: "eth_getLogs",
      params: params
    })
  end

  defp batch(tenant, items) do
    response =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!(items)
      )
      |> Finch.request!(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
