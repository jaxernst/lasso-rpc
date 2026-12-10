defmodule Lasso.Harness.FleetSourceTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.Source
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @method "eth_gasPrice"

  test "rejected pushes preserve traffic and a crashing source leaves the fleet serving" do
    provider = Fleet.start!(self(), "source")
    tenant = Tenant.open!([provider])

    try do
      Fleet.script(provider, @method, [], {:answer, "0x11"})
      documents = ConfigStore.published_fleet().documents
      source = make_ref()
      assert :ok = Source.push({source, {:revision, 1}, documents})

      assert {:error, {:stale_revision, {:revision, 1}}} =
               Source.push({source, {:revision, 1}, []})

      assert {:error, {:stale_revision, {:revision, 1}}} =
               Source.push({source, {:revision, 0}, []})

      assert {:error, _violation} = Source.push({source, {:revision, 2}, documents ++ documents})
      assert %{body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)

      owner = self()

      {source_pid, monitor} =
        spawn_monitor(fn ->
          result = Source.push({source, {:revision, 2}, documents})
          send(owner, {:source_loading, self(), result})

          receive do
            :finish -> exit(:source_failed)
          end
        end)

      assert_receive {:source_loading, ^source_pid, :ok}
      assert %{body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)
      send(source_pid, :finish)
      assert_receive {:DOWN, ^monitor, :process, ^source_pid, :source_failed}
      assert %{body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "withdrawal acknowledges after a held HTTP send and an upstream socket are retired" do
    provider = Fleet.start!(self(), "withdrawal")

    tenant =
      Tenant.open!([provider], providers: %{provider.name => %{"ws_url" => provider.ws_url}})

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      calls = Fleet.drain(provider)
      ws = Enum.find(calls, &(&1.transport == :ws and &1.request["method"] == @method))
      socket = Process.monitor(ws.connection)

      token = make_ref()
      Fleet.script(provider, @method, [{:hold, token}], {:answer, "0x11"})
      request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 10_000) end)

      assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 3_000

      docs =
        Enum.reject(ConfigStore.published_fleet().documents, &(&1.profile_id == tenant.profile))

      source = make_ref()
      withdrawal = Task.async(fn -> Source.push({source, 1, docs}, 8_000) end)

      assert_receive {:DOWN, ^socket, :process, _, _}, 3_000
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(provider, token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(request)
      assert :ok = Task.await(withdrawal)
      refute match?(%{body: %{"result" => _}}, Rpc.call(tenant, @method))

      assert [%{action: {:hold, ^token}}] =
               Fleet.drain(provider)
               |> Enum.drop(length(calls))
               |> Enum.filter(&(&1.request["method"] == @method))
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "a shared socket stays usable while the withdrawn attachment unsubscribes" do
    provider = Fleet.start!(self(), "shared")

    options = [
      providers: %{provider.name => %{"ws_url" => provider.ws_url, "subscribe_new_heads" => true}}
    ]

    retiring = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    target = URI.parse(retiring.rpc_url)
    wire = Rpc.wire!(URI.to_string(%{target | scheme: "ws", path: "/ws" <> target.path}))

    try do
      Rpc.await_upstream_websocket(retiring, provider)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      reference = wire.reference

      assert_receive {:fleet, _, %{request: %{"method" => "eth_subscribe"}}}, 3_000
      assert_receive {:rpc_frame, ^reference, {:text, reply}}, 3_000
      assert %{"result" => _} = Jason.decode!(reply)

      token = make_ref()
      Fleet.script(provider, "eth_unsubscribe", [{:hold, token}])

      docs =
        Enum.reject(ConfigStore.published_fleet().documents, &(&1.profile_id == retiring.profile))

      withdrawal = Task.async(fn -> Source.push({:shared_withdrawal, 1, docs}) end)

      assert_receive {:fleet, _,
                      %{request: %{"method" => "eth_unsubscribe"}, action: {:hold, ^token}}},
                     3_000

      assert Task.yield(withdrawal, 0) == nil
      assert {:error, :timeout} = Source.push({:shared_withdrawal, 1, docs}, 20)
      assert %{body: %{"result" => _}} = Rpc.call(survivor, @method)
      assert :ok = Fleet.release(provider, token, {:answer, true})
      assert :ok = Task.await(withdrawal)
      Rpc.await_upstream_websocket(survivor, provider)
      refute match?(%{body: %{"result" => _}}, Rpc.call(retiring, @method))
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(retiring)
      Tenant.close!(survivor)
      Fleet.stop(provider)
    end
  end
end
