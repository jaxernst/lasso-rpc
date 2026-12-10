defmodule Lasso.Harness.RoutingSnapshotSwapTest do
  use ExUnit.Case, async: false

  alias Lasso.RPC.{RequestContext, RequestOptions, RequestPipeline, Response, Selection}
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @method "eth_gasPrice"
  @chain 31_337

  test "a request captured before a swap still reads from a live provider" do
    with_tenant(["unchanged"], fn tenant, [provider] ->
      Fleet.script(provider, @method, [], {:answer, "0x1"})
      opts = %RequestOptions{profile: tenant.profile, strategy: :priority, timeout_ms: 5_000}
      ctx = RequestContext.new(@chain, @method, [], opts)

      assert {:ok, old, _} =
               capture = tenant.profile |> Selection.capture(@chain) |> Selection.route(@method)

      ctx = %{ctx | routing_capture: capture}

      Tenant.replace!(tenant, [provider], [])

      assert {:ok, response, completed} =
               RequestPipeline.execute_via_channels(@chain, @method, [], %{
                 opts
                 | request_context: ctx
               })

      assert {:ok, "0x1"} = Response.Success.decode_result(response)
      assert RequestContext.dispatch_count(completed) == 1
      assert completed.executed_channel.provider_id == provider.name
      assert completed.executed_channel.route_generation > old.generation
      assert [%{channel: %{provider_id: name}}] = RequestContext.attempted_channels(completed)
      assert name == provider.name
    end)
  end

  test "failover across a swap does not send to the first instance again" do
    with_tenant(["first", "second"], fn tenant, [first, second] ->
      token = make_ref()
      Fleet.script(first, @method, [{:hold, token}], {:answer, "0xbad"})
      Fleet.script(second, @method, [], {:answer, "0x2"})
      credentials = %{rpc_url: tenant.rpc_url <> "?include_meta=body"}

      request = Task.async(fn -> Rpc.call(credentials, @method, [], receive_timeout: 10_000) end)

      try do
        assert_receive {:fleet, pid, %{request: %{"method" => @method}, action: {:hold, ^token}}},
                       5_000

        assert pid == first.pid
        Tenant.replace!(tenant, [first, second], [])
        :ok = Fleet.release(first, token, {:status, 503, [], "unavailable"})

        assert %{status: 200, body: %{"result" => "0x2", "lasso_meta" => meta}} =
                 Task.await(request, 5_000)

        assert Enum.map(meta["attempted_channels"], & &1["channel"]["provider_id"]) ==
                 [first.name, second.name]

        assert Enum.count(Fleet.drain(first), &(&1.request["method"] == @method)) == 1
        assert Enum.count(Fleet.drain(second), &(&1.request["method"] == @method)) == 1
      after
        Task.shutdown(request, :brutal_kill)
      end
    end)
  end

  defp with_tenant(names, test) do
    providers = Enum.map(names, &Fleet.start!(self(), "#{&1}-swap-#{Unique.integer()}"))
    tenant = Tenant.open!(providers)

    try do
      test.(tenant, providers)
    after
      Tenant.close!(tenant)
      Enum.each(providers, &Fleet.stop/1)
    end
  end
end
