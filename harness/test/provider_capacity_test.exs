defmodule Lasso.Harness.ProviderCapacityTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Discovery.{Probes.WebSocket, Response}
  alias Lasso.Fleet.Source
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-outcome-1"]
  @method "eth_getBalance"

  defmodule Adapter do
    @behaviour Lasso.RPC.ProviderCapacity

    def acquire(:dispatch, facts), do: Application.fetch_env!(:lasso, :capacity_fixture).(facts)

    def acquire(kind, facts) do
      case Application.get_env(:lasso, :probe_capacity_fixture) do
        nil -> {:ok, nil}
        hook -> hook.(kind, facts)
      end
    end

    def release({owner, ref}) do
      send(owner, {:released, ref})
      :ok
    end
  end

  test "a denied route spends no send, and a broken hook leaves routing open" do
    owner = self()
    ref = make_ref()
    first = Fleet.start!(self(), "capacity-first")
    second = Fleet.start!(self(), "capacity-second")
    tenant = Tenant.open!([first, second])
    Fleet.script(first, @method, [], {:answer, "0x1"})
    Fleet.script(second, @method, [], {:answer, "0x2"})

    Application.put_env(:lasso, :provider_capacity, Adapter)

    Application.put_env(:lasso, :outcome_callback, fn outcome ->
      send(owner, {:outcome, outcome})
    end)

    Application.put_env(:lasso, :capacity_fixture, fn
      %{provider_id: "capacity-first"} -> {:deny, 100, :inflight}
      %{owner_pid: pid} when is_pid(pid) -> {:ok, {owner, ref}}
    end)

    on_exit(fn ->
      for key <- [:provider_capacity, :capacity_fixture, :outcome_callback],
          do: Application.delete_env(:lasso, key)
    end)

    try do
      assert %{body: %{"result" => "0x2"}} =
               Rpc.call(Tenant.credentials(tenant), @method, ["0x1", "latest"])

      assert_receive {:released, ^ref}
      assert_receive {:outcome, %{attempts: 1, served_provider: "capacity-second"}}
      refute_receive {:fleet, _, %{fleet: "capacity-first", request: %{"method" => @method}}}

      failure = make_ref()
      Fleet.script(first, @method, [], {:error, -32_000, "upstream failed"})

      Application.put_env(:lasso, :capacity_fixture, fn
        %{provider_id: "capacity-first", owner_pid: pid} when is_pid(pid) ->
          {:ok, {owner, failure}}

        _ ->
          {:ok, nil}
      end)

      Rpc.call(Tenant.credentials(tenant), @method, ["0x1", "latest"])
      assert_receive {:released, ^failure}

      Fleet.script(first, @method, [], {:answer, "0x1"})

      Application.put_env(:lasso, :capacity_fixture, fn _ ->
        raise "fixture capacity exception"
      end)

      assert %{body: %{"result" => result}} =
               Rpc.call(Tenant.credentials(tenant), @method, ["0x1", "latest"])

      assert result in ["0x1", "0x2"]
    after
      Tenant.close!(tenant)
      Fleet.stop(first)
      Fleet.stop(second)
    end
  end

  test "HTTP discovery holds its lease through the response and denied WS discovery never opens" do
    fleet = Fleet.start!(self(), "capacity-discovery")
    owner = self()
    ref = make_ref()
    url = fleet.url
    Fleet.script(fleet, "eth_chainId", [], {:answer, "0x7a69"})
    Application.put_env(:lasso, :provider_capacity, Adapter)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :discovery, %{endpoint: ^url, count: 1, owner_pid: pid} ->
        send(owner, {:admitted_probe, pid})
        {:ok, {owner, ref}}

      :connection, %{transport: :ws, origin: :discovery} ->
        {:deny, 80, :connections}
    end)

    on_exit(fn ->
      Application.delete_env(:lasso, :provider_capacity)
      Application.delete_env(:lasso, :probe_capacity_fixture)
    end)

    try do
      assert {:ok, %{"result" => "0x7a69"}} =
               Response.request_decoded(%{url: url}, "eth_chainId", [])

      assert_receive {:admitted_probe, ^owner}
      assert_receive {:released, ^ref}

      Fleet.pace(fleet, 100)
      assert {:error, _} = Response.request_decoded(%{url: url}, "eth_chainId", [], timeout: 20)
      assert_receive {:admitted_probe, ^owner}
      assert_receive {:released, ^ref}

      assert %{connected: false, error: {:provider_capacity, 80, :connections}} =
               WebSocket.probe("ws://127.0.0.1:1", timeout: 100)
    after
      Fleet.stop(fleet)
    end
  end

  test "connection denial leaves HTTP live and the owner retains its lease after a grant" do
    fleet = Fleet.start!(self(), "capacity-connection")
    owner = self()
    ref = make_ref()
    allowed = :atomics.new(1, [])

    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :capacity_fixture, fn _ -> {:ok, nil} end)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :connection, %{instance_id: _, owner_pid: pid} ->
        if :atomics.get(allowed, 1) == 1 do
          send(owner, {:connection_granted, pid})
          {:ok, {owner, ref}}
        else
          send(owner, {:connection_denied, pid})
          {:deny, 100, :connections}
        end

      _, _ ->
        {:ok, nil}
    end)

    on_exit(fn ->
      for key <- [:provider_capacity, :capacity_fixture, :probe_capacity_fixture],
          do: Application.delete_env(:lasso, key)
    end)

    try do
      tenant = Tenant.open!([fleet], providers: %{fleet.name => %{"ws_url" => fleet.ws_url}})

      try do
        assert_receive {:connection_denied, pid}, 5_000

        assert %{status: 200, body: %{"result" => "0x7a69"}} =
                 Rpc.call(Tenant.credentials(tenant), "eth_chainId")

        :atomics.put(allowed, 1, 1)
        assert_receive {:connection_granted, ^pid}, 5_000
        assert Process.alive?(pid)
        refute_received {:released, ^ref}
      after
        Tenant.close!(tenant)
      end

      assert_receive {:released, ^ref}, 5_000
    after
      Fleet.stop(fleet)
    end
  end

  test "a failed unsubscribe keeps its lease until confirmation" do
    verify_subscription_release({:answer, true})
  end

  test "a failed unsubscribe keeps its lease until disconnection" do
    verify_subscription_release({:disconnect, 1011})
  end

  defp verify_subscription_release(upstream_reply) do
    provider = Fleet.start!(self(), "capacity-subscription")
    options = [providers: %{provider.name => %{"ws_url" => provider.ws_url}}]
    tenant = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    owner = self()
    token = make_ref()

    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :capacity_fixture, fn _ -> {:ok, nil} end)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :subscription, %{subscription_kind: :logs} = facts ->
        ref = make_ref()
        send(owner, {:acquired_subscription, ref, facts})
        {:ok, {owner, ref}}

      _, _ ->
        {:ok, nil}
    end)

    on_exit(fn ->
      for key <- [:provider_capacity, :capacity_fixture, :probe_capacity_fixture],
          do: Application.delete_env(:lasso, key)
    end)

    url = URI.parse(tenant.rpc_url)
    ws_url = URI.to_string(%{url | scheme: "ws", path: "/ws" <> url.path})
    first = Rpc.wire!(ws_url)
    second = Rpc.wire!(ws_url)

    try do
      Rpc.await_upstream_websocket(tenant, provider)

      for wire <- [first, second] do
        Rpc.send!(wire, "eth_subscribe", ["logs", %{}], 1)
        ref = wire.reference
        assert_receive {:rpc_frame, ^ref, {:text, reply}}, 3_000
        assert %{"result" => id} = Jason.decode!(reply)
        assert is_binary(id)
      end

      profile = tenant.profile
      assert_receive {:acquired_subscription, lease, %{profile: ^profile, owner_pid: manager}}
      assert Process.alive?(manager)
      refute_receive {:acquired_subscription, _, _}
      refute_received {:released, ^lease}

      Fleet.script(
        provider,
        "eth_unsubscribe",
        [{:answer, false}, {:hold, token}],
        {:answer, true}
      )

      documents =
        Enum.reject(ConfigStore.published_fleet().documents, &(&1.profile_id == profile))

      withdrawal = Task.async(fn -> Source.push({make_ref(), 1, documents}) end)
      assert_receive {:fleet, _, %{action: {:hold, ^token}, connection: socket}}, 8_000
      assert Process.alive?(socket)
      refute_received {:released, ^lease}

      assert :ok = Fleet.release(provider, token, upstream_reply)

      assert_receive {:released, ^lease}, 3_000
      assert :ok = Task.await(withdrawal)
      refute_receive {:released, ^lease}
    after
      for wire <- [first, second], do: close_wire(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(provider)
    end
  end

  defp close_wire(wire) do
    Rpc.close!(wire)
  catch
    :exit, {:noproc, _} -> :ok
  end
end
