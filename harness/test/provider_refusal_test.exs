defmodule Lasso.Harness.ProviderRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-3"]
  @address "0x1111111111111111111111111111111111111111"

  @limits [
    {"eth_getBalance", [@address, "0x10"], 27, "Unknown state. First available state is 100"},
    {"eth_getCode", [@address, "latest"], -32_611, "rejected due to request filter settings"},
    {"eth_simulateV1", [%{"blockStateCalls" => []}, "latest"], -38_026, "too many blocks"}
  ]

  test "a provider limit fails over to a peer, and the last refusal reaches the client when every provider refuses" do
    world(fn [refuser, peer, _last] = fleets, tenant ->
      for {method, params, code, message} <- @limits do
        Fleet.script(refuser, method, [], {:error, code, message})
        Fleet.script(peer, method, [], {:answer, "0x20"})

        {response, sends} = call(tenant, fleets, method, params)
        assert %{status: 200, body: %{"result" => "0x20"}} = response
        assert Enum.map(sends, & &1.fleet) == [refuser.name, peer.name], method

        for fleet <- fleets, do: Fleet.script(fleet, method, [], {:error, code, message})

        {response, sends} = call(tenant, fleets, method, params)
        assert %{"code" => ^code, "message" => ^message} = response.body["error"]
        assert length(sends) == 3, method
      end
    end)
  end

  defp world(scenario) do
    fleets = for name <- ~w(refuser peer last), do: Fleet.start!(self(), name)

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

  defp call(tenant, fleets, method, params) do
    Settle.closed(fn -> Rpc.call(tenant, method, params) end, fleets, %{
      method: method,
      params: params
    })
  end
end
