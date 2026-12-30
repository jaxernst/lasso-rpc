defmodule Lasso.Harness.ProviderRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-3"]
  @address "0x1111111111111111111111111111111111111111"
  @tx "0x" <> String.duplicate("ab", 32)
  @trace %{"gas" => 21_000, "failed" => false, "returnValue" => "", "structLogs" => []}
  @namespace "The method 'trace_block' is found but the namespace 'Trace' is disabled for http://0.0.0.0:8545. Consider adding the namespace 'Trace' to JsonRpc.AdditionalRpcUrls for an additional URL, or to JsonRpc.EnabledModules for the default URL."

  @limits [
    {"eth_getBalance", [@address, "0x10"], 27, "Unknown state. First available state is 100"},
    {"eth_getCode", [@address, "latest"], -32_611, "rejected due to request filter settings"},
    {"eth_simulateV1", [%{"blockStateCalls" => []}, "latest"], -38_026, "too many blocks"}
  ]
  @method_refusals [
    {"debug_traceTransaction", [@tx, %{}], -32_600, "Method debug_traceTransaction not allowed",
     @trace},
    {"trace_block", ["0x10"], -32_600, @namespace, []},
    {"debug_traceTransaction", [@tx, %{"tracer" => "{result: function() { return 1 }}"}], -32_602,
     "custom tracers are not allowed", 1}
  ]

  test "a provider limit fails over to a peer, and the last refusal reaches the client when every provider refuses" do
    world(fn fleets, tenant ->
      for {method, params, code, message} <- @limits do
        refusal_walk(fleets, tenant, method, params, {:error, code, message}, "0x20")
      end
    end)
  end

  test "a disabled method or tracer fails over to a peer, and the last refusal reaches the client when every provider refuses" do
    world(fn fleets, tenant ->
      for {method, params, code, message, answer} <- @method_refusals do
        refusal_walk(fleets, tenant, method, params, {:error, code, message}, answer)
      end
    end)
  end

  # The -32602 wording cannot tell a lagging node from a block no node has produced yet, so it
  # stays the client's invalid params.
  test "a block no provider has, refused as invalid params, stops at the first provider" do
    world(fn [first | _] = fleets, tenant ->
      for {method, params, message} <- [
            {"eth_getLogs", [%{"fromBlock" => "0x989680", "toBlock" => "0x989680"}],
             "requested block range is in the future"},
            {"eth_feeHistory", ["0x4", "0x989680", []],
             "request beyond head block: requested 10000000, head 1000"}
          ] do
        for fleet <- fleets, do: Fleet.script(fleet, method, [], {:error, -32_602, message})

        {response, sends} = call(tenant, fleets, method, params)
        assert %{"code" => -32_602, "message" => ^message} = response.body["error"]
        assert Enum.map(sends, & &1.fleet) == [first.name], method
      end
    end)
  end

  defp refusal_walk([refuser, peer, _last] = fleets, tenant, method, params, refusal, answer) do
    {:error, code, message} = refusal
    Fleet.script(refuser, method, [], refusal)
    Fleet.script(peer, method, [], {:answer, answer})

    {response, sends} = call(tenant, fleets, method, params)
    assert %{status: 200, body: %{"result" => ^answer}} = response
    assert Enum.map(sends, & &1.fleet) == [refuser.name, peer.name], method

    for fleet <- fleets, do: Fleet.script(fleet, method, [], refusal)

    {response, sends} = call(tenant, fleets, method, params)
    assert %{"code" => ^code, "message" => ^message} = response.body["error"]
    assert length(sends) == 3, method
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
