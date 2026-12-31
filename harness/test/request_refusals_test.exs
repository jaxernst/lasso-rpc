defmodule Lasso.Test.Harness.RequestRefusalsTest do
  use ExUnit.Case, async: false
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness

  @tag feature: ["core-failover-2"]
  test "a method Lasso never forwards is refused on a WebSocket before any send" do
    world(~w(own), fn tenant, fleets ->
      cursors = cursors(fleets)
      wire = wire!(tenant)

      try do
        Rpc.send!(wire, "eth_newFilter", [%{"fromBlock" => "latest"}], 1)
        ref = wire.reference
        assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
        assert %{"id" => 1, "error" => %{"code" => -32_601}} = Jason.decode!(bytes)
      after
        Rpc.close!(wire)
      end

      assert reached(fleets, cursors, "eth_newFilter") == []
    end)
  end

  @tag feature: ["core-routing-5"]
  test "a pin to a provider its route leaves out for declaring the method unsupported is never sent" do
    world(~w(own paid), fn tenant, fleets ->
      Tenant.replace!(tenant, fleets.ordered,
        providers: %{"own" => %{"capabilities" => %{"unsupported_methods" => ["eth_getLogs"]}}},
        chain: %{"routes" => %{"eth_getLogs" => %{"prefer" => ["paid"]}}}
      )

      cursors = cursors(fleets)
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=own"}
      params = [%{"fromBlock" => "0x1", "toBlock" => "0x1"}]
      response = Rpc.call(pinned, "eth_getLogs", params)

      assert %{"code" => -32_601, "data" => %{"reason" => "unsupported_method"}} =
               response.body["error"]

      # A URL pin is always strict, so a pin that allows failover goes through the pipeline.
      options = %RequestOptions{
        profile: tenant.profile,
        strategy: :priority,
        transport: :http,
        timeout_ms: 2_000,
        provider_override: "own",
        failover_on_override: true
      }

      assert {:error, %JError{code: -32_602, message: "Provider 'own' not found"}, _ctx} =
               RequestPipeline.execute_via_channels(31_337, "eth_getLogs", params, options)

      assert reached(fleets, cursors, "eth_getLogs") == []
    end)
  end

  @tag feature: ["core-head-policy-1"]
  test "a block choice under a global head policy is refused while no publication is open" do
    prior = Application.get_env(:lasso, :block_publication)

    Application.put_env(:lasso, :block_publication,
      members: [Lasso.Cluster.Topology.self_node_id()]
    )

    try do
      world(~w(own), fn tenant, fleets ->
        Tenant.replace!(tenant, fleets.ordered, chain: %{"head_policy" => "global"})

        cursors = cursors(fleets)
        response = Rpc.call(tenant, "eth_blockNumber")

        assert %{"code" => -32_001, "message" => "Published block is unavailable"} =
                 response.body["error"]

        assert reached(fleets, cursors, "eth_blockNumber") == []
      end)
    after
      if prior,
        do: Application.put_env(:lasso, :block_publication, prior),
        else: Application.delete_env(:lasso, :block_publication)
    end
  end

  defp world(names, scenario) do
    ordered = Enum.map(names, &Fleet.start!(self(), &1))

    try do
      tenant = Tenant.open!(ordered)

      try do
        scenario.(tenant, %{ordered: ordered})
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(ordered, &Fleet.stop/1)
    end
  end

  defp wire!(tenant) do
    uri = %{
      URI.parse(tenant.rpc_url)
      | scheme: "ws",
        path: "/ws/rpc/profile/#{tenant.profile}/priority/31337",
        query: nil
    }

    Rpc.wire!(URI.to_string(uri))
  end

  defp cursors(fleets), do: Enum.map(fleets.ordered, &length(Fleet.drain(&1)))

  defp reached(fleets, cursors, method) do
    for {fleet, cursor} <- Enum.zip(fleets.ordered, cursors),
        report <- fleet |> Fleet.drain() |> Enum.drop(cursor),
        report.request["method"] == method,
        do: fleet.name
  end
end
