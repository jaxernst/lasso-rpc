defmodule Lasso.Test.Harness.RoutesTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-15"]
  @unavailable {:status, 503, [], "Service Unavailable"}
  @refusal {:error, -32_601, "method not found"}

  test "an only route sends logs to its provider alone while other reads stay in the pool" do
    world(~w(own paid), fn tenant, %{"paid" => paid} = fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"only" => ["paid"]}})

      Fleet.script(paid, "eth_getLogs", [{:answer, []}], @unavailable)
      assert {%{"result" => []}, ["paid"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"error" => _}, ["paid"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"result" => "0x10"}, ["own"]} = call(tenant, fleets, "eth_getBalance", balance())

      pinned =
        Rpc.call(%{rpc_url: tenant.rpc_url <> "?provider=own"}, "eth_getLogs", logs())

      assert pinned.body["error"]["data"]["reason"] == "pin_outside_route"
    end)
  end

  test "a prefer route tries its provider first and falls back to the pool" do
    world(~w(own paid), fn tenant, %{"own" => own, "paid" => paid} = fleets ->
      route!(tenant, fleets, %{"eth_call" => %{"prefer" => ["paid"]}})
      params = [%{"to" => address()}, "latest"]

      Fleet.script(paid, "eth_call", [{:answer, "0x01"}, @unavailable])
      Fleet.script(own, "eth_call", [], {:answer, "0x02"})
      assert {%{"result" => "0x01"}, ["paid"]} = call(tenant, fleets, "eth_call", params)
      assert {%{"result" => "0x02"}, ["own", "paid"]} = call(tenant, fleets, "eth_call", params)
    end)
  end

  test "a reserved provider serves its route and never an ordinary read" do
    world(~w(node indexer), fn tenant, %{"node" => node, "indexer" => indexer} = fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"prefer" => ["indexer"]}}, ["indexer"])

      Fleet.script(indexer, "eth_getLogs", [{:answer, []}, @unavailable])
      Fleet.script(node, "eth_getLogs", [], {:answer, []})
      assert {%{"result" => []}, ["indexer"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"result" => []}, ["indexer", "node"]} =
               call(tenant, fleets, "eth_getLogs", logs())

      # A failing pool still never reaches the reserved provider.
      Fleet.script(node, "eth_getBalance", [], @unavailable)
      assert {%{"error" => _}, ["node"]} = call(tenant, fleets, "eth_getBalance", balance())

      pinned =
        Rpc.call(%{rpc_url: tenant.rpc_url <> "?provider=indexer"}, "eth_getBalance", balance())

      assert pinned.body["error"]["data"]["reason"] == "provider_reserved"
    end)
  end

  test "a learned refuser's last-resort reach never crosses an only route or reaches a reserved provider" do
    world(~w(listed outside spare), fn tenant,
                                       %{
                                         "listed" => listed,
                                         "outside" => outside,
                                         "spare" => spare
                                       } = fleets ->
      learn(tenant, outside, "eth_getCode")
      learn(tenant, spare, "eth_getCode")
      Fleet.script(outside, "eth_getCode", [], {:answer, "0x11"})
      Fleet.script(spare, "eth_getCode", [], {:answer, "0x11"})
      Fleet.script(listed, "eth_getCode", [], @unavailable)

      # With no route, the learned refusers are the read's last resort.
      {response, sends} = call(tenant, fleets, "eth_getCode", balance())
      assert %{"result" => "0x11"} = response
      assert "listed" in sends

      route!(
        tenant,
        fleets,
        %{"eth_getCode" => %{"only" => ["listed"]}, "sends" => %{"only" => ["spare"]}},
        ["spare"]
      )

      assert {%{"error" => _}, ["listed"]} = call(tenant, fleets, "eth_getCode", balance())

      # Without the method route, the reserved refuser stays out and the pool's refuser is
      # the last resort.
      route!(tenant, fleets, %{"sends" => %{"only" => ["spare"]}}, ["spare"])

      assert {%{"result" => "0x11"}, ["listed", "outside"]} =
               call(tenant, fleets, "eth_getCode", balance())
    end)
  end

  test "routes and roles the chain's providers contradict are refused at load" do
    world(~w(own paid), fn tenant, fleets ->
      blocked = %{"limits" => %{"methods_blocked" => ["eth_getLogs"]}}

      for {providers, routes, path, message} <- [
            {%{"own" => %{"role" => "reserved"}}, %{}, "providers.own.role", "no route names it"},
            {%{}, %{"eth_getLogs" => %{"only" => ["missing"]}}, "routes.eth_getLogs.only",
             "which this chain does not have"},
            {%{"paid" => blocked}, %{"eth_getLogs" => %{"only" => ["paid"]}},
             "routes.eth_getLogs.only", "declares that it refuses eth_getLogs"},
            {%{}, %{"reads" => %{"only" => ["paid"]}}, "routes.reads", "is not a route key"},
            {%{"own" => %{"role" => "backup"}}, %{}, "role", ""}
          ] do
        reason =
          Tenant.reject_replace!(tenant, fleets.ordered,
            providers: providers,
            chain: %{"routes" => routes}
          )

        assert inspect(reason) =~ path
        assert inspect(reason) =~ message

        assert {%{"result" => "0x10"}, ["own"]} =
                 call(tenant, fleets, "eth_getBalance", balance())
      end
    end)
  end

  test "a chain transactions block is refused with the route that replaces it" do
    world(~w(own relay), fn tenant, fleets ->
      reason =
        Tenant.reject_replace!(tenant, fleets.ordered,
          chain: %{"transactions" => %{"providers" => ["relay"], "fallback" => "none"}}
        )

      assert inspect(reason) =~ "chains.anvil.transactions"
      assert inspect(reason) =~ "routes: {sends: {only: [relay]}}"
      assert inspect(reason) =~ "role: reserved"
      assert {%{"result" => "0x10"}, ["own"]} = call(tenant, fleets, "eth_getBalance", balance())
    end)
  end

  defp world(names, scenario) do
    fleets = Map.new(names, &{&1, Fleet.start!(self(), &1)})
    ordered = Enum.map(names, &fleets[&1])

    try do
      tenant = Tenant.open!(ordered)

      try do
        scenario.(tenant, Map.put(fleets, :ordered, ordered))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(ordered, &Fleet.stop/1)
    end
  end

  defp route!(tenant, fleets, routes, reserved \\ []),
    do:
      Tenant.replace!(tenant, fleets.ordered,
        providers: Map.new(reserved, &{&1, %{"role" => "reserved"}}),
        chain: %{"routes" => routes}
      )

  defp learn(tenant, fleet, method) do
    Fleet.script(fleet, method, [], @refusal)
    pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}

    for _ <- 1..4 do
      assert Rpc.call(pinned, method, balance()).body["error"]["code"] == -32_601

      Settle.await("refusal feedback applied", fn ->
        case Lasso.Core.ProjectionDispatcher.stats(
               Lasso.ExecutionProjectionDispatcher,
               :learned_feedback
             ) do
          %{retained_items: 0} -> {:ok, :drained}
          stats -> stats
        end
      end)
    end

    Settle.await("method refusal learned for #{fleet.name}", fn ->
      if Enum.any?(Tenant.knowledge!(tenant, fleet), &(&1["kind"] == "method_refusal")),
        do: {:ok, :learned},
        else: :pending
    end)
  end

  # The response and the sorted names of the fleets the request reached: fleet ledgers are
  # ordered within each fleet, not across them, so a first choice shows as a single send.
  defp call(tenant, fleets, method, params) do
    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(tenant, method, params) end,
        fleets.ordered,
        %{method: method, params: params}
      )

    {response.body, sends |> Enum.map(& &1.fleet) |> Enum.sort()}
  end

  defp balance, do: [address(), "latest"]
  defp logs, do: [%{"fromBlock" => "0x1", "toBlock" => "0x2", "address" => address()}]

  defp address do
    "0x" <>
      (System.unique_integer([:positive]) |> Integer.to_string(16) |> String.pad_leading(40, "0"))
  end
end
