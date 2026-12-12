defmodule Lasso.SharedWebSocketTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 60_000

  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Fleet.Source
  alias Lasso.Providers.{Catalog, InstanceSupervisor}
  alias Lasso.RPC.{RequestOptions, RequestPipeline, Response}
  alias Lasso.RPC.Transport.WebSocket.Connection
  alias Lasso.Test.Eventually
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle}

  @chain 31_337

  defmodule Capacity do
    @behaviour Lasso.RPC.ProviderCapacity

    @impl true
    def acquire(kind, facts) do
      lease = make_ref()
      observer = Application.fetch_env!(:lasso, :shared_websocket_observer)
      send(observer, {:capacity, :acquire, kind, lease, Map.delete(facts, :owner_pid)})
      if kind in [:connection, :subscription], do: {:ok, {kind, lease}}, else: {:ok, nil}
    end

    @impl true
    def release({kind, lease}) do
      send(
        Application.fetch_env!(:lasso, :shared_websocket_observer),
        {:capacity, :release, kind, lease}
      )

      :ok
    end
  end

  setup do
    restore =
      for {key, value} <- [
            http_client: Lasso.RPC.Transport.HTTP.Client.Finch,
            ws_client_module: Lasso.RPC.Transport.WebSocket.Client,
            provider_capacity: Capacity,
            shared_websocket_observer: self()
          ] do
        original = Application.get_env(:lasso, key)
        Application.put_env(:lasso, key, value)
        {key, original}
      end

    on_exit(fn ->
      assert :ok = ConfigStore.reload()

      for {key, original} <- restore do
        if is_nil(original),
          do: Application.delete_env(:lasso, key),
          else: Application.put_env(:lasso, key, original)
      end
    end)

    %{source: make_ref()}
  end

  test "instances that share a WS identity attach to one socket until the last one leaves",
       %{source: source} do
    [a, b, c] = fixtures(["shared-a", "shared-b", "shared-c"])

    one = profile("shared-one", :system, [provider("node", a.url, a)])
    two = profile("shared-two", :system, [provider("node", b.url, a)])

    other =
      profile("shared-other", :system, [
        provider("other-url", a.url, c),
        provider("other-key", b.url, a, headers: %{"authorization" => "Bearer other"}),
        provider("node", a.url, a)
      ])

    assert :ok = Source.push({source, 1, [one, two, other]})

    one_id = Catalog.lookup_instance_id(one.profile_id, @chain, "node")
    two_id = Catalog.lookup_instance_id(two.profile_id, @chain, "node")
    other_url_id = Catalog.lookup_instance_id(other.profile_id, @chain, "other-url")
    other_key_id = Catalog.lookup_instance_id(other.profile_id, @chain, "other-key")
    assert one_id != two_id
    assert Catalog.lookup_instance_id(other.profile_id, @chain, "node") == one_id

    shared = InstanceSupervisor.ws_socket(one_id)
    assert InstanceSupervisor.ws_socket(two_id) == shared
    sockets = Catalog.physical_sockets()
    assert sockets[shared] == Enum.sort([one_id, two_id])
    assert sockets[InstanceSupervisor.ws_socket(other_url_id)] == [other_url_id]
    assert sockets[InstanceSupervisor.ws_socket(other_key_id)] == [other_key_id]
    assert map_size(sockets) == 3

    for id <- [one_id, two_id, other_url_id, other_key_id], do: await_connected(id)

    leases = connection_leases(3)
    assert Enum.sort(Map.keys(leases)) == Enum.sort(Map.keys(sockets))
    assert %{target: {:instance, lead, :ws}} = leases[shared].facts
    assert lead in [one_id, two_id]
    refute_receive {:capacity, :acquire, :connection, _, _}, 200

    assert connected_sockets(a) == 2
    assert connected_sockets(c) == 1

    for slug <- [one.slug, two.slug] do
      assert %{status: 200, body: %{"result" => "0x3e8"}} = http(slug, "eth_blockNumber")
    end

    assert Enum.any?(Fleet.drain(b), &(&1.transport == :http))

    wire_one = subscribe!(one.slug)
    upstream = await_subscribe(a)
    wire_two = subscribe!(two.slug)
    refute_receive {:fleet, _, %{request: %{"method" => "eth_subscribe"}}}, 300

    Fleet.notify(upstream, header(10))
    assert_head!(wire_one, 10)
    assert_head!(wire_two, 10)

    Rpc.close!(wire_two)
    assert :ok = Source.push({source, 2, [one, other]})
    assert Catalog.physical_sockets()[shared] == [one_id]
    assert Connection.status(one_id).connected

    Fleet.notify(upstream, header(11))
    assert_head!(wire_one, 11)
    assert connected_sockets(a) == 0
    refute_receive {:capacity, :release, :connection, _}, 200

    Rpc.close!(wire_one)
    assert :ok = Source.push({source, 3, []})
    assert Catalog.physical_sockets() == %{}

    released =
      for _ <- 1..3 do
        assert_receive {:capacity, :release, :connection, lease}, 5_000
        lease
      end

    assert Enum.sort(released) == Enum.sort(Enum.map(Map.values(leases), & &1.lease))
    refute_receive {:capacity, :release, :connection, _}, 300
    assert GenServer.whereis(Connection.via_instance_name(one_id)) == nil
  end

  test "a host-scope route reuses the system socket and its connection lease",
       %{source: source} do
    [a, b] = fixtures(["host-a", "host-b"])
    Fleet.script(b, "eth_blockNumber", [], {:answer, "0x42"})

    system = profile("socket-system", :system, [provider("node", a.url, a)])
    host = profile("socket-host", "host", [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [system, host]})

    system_id = Catalog.lookup_instance_id(system.profile_id, @chain, "node")
    host_id = Catalog.lookup_instance_id(host.profile_id, @chain, "node")
    assert system_id != host_id
    socket = InstanceSupervisor.ws_socket(host_id)
    assert InstanceSupervisor.ws_socket(system_id) == socket
    assert Catalog.physical_sockets() == %{socket => Enum.sort([system_id, host_id])}

    await_connected(system_id)
    assert Connection.status(host_id).connected
    assert %{^socket => %{facts: %{socket: ^socket}}} = connection_leases(1)
    refute_receive {:capacity, :acquire, :connection, _, _}, 300
    assert connected_sockets(a) == 1

    options = %RequestOptions{
      profile: host.profile_id,
      profile_admission: ConfigStore.profile_admission(host.profile_id),
      timeout_ms: 4_000,
      transport: :http,
      strategy: :priority,
      ingress_transport: :http
    }

    for _ <- 1..3 do
      assert {:ok, response, _} =
               RequestPipeline.execute_via_channels(@chain, "eth_blockNumber", [], options)

      assert {:ok, "0x42"} = Response.Success.decode_result(response)
      assert :ok = Response.Success.release_capacity(response, :delivered)
      assert_receive {:capacity, :acquire, :dispatch, _, %{target: {:instance, ^host_id, :http}}}
    end

    sends = Enum.filter(Fleet.drain(b), &(&1.request["method"] == "eth_blockNumber"))
    assert [%{transport: :http}, %{transport: :http}, %{transport: :http}] = sends

    wire = subscribe!(system.slug)
    upstream = await_subscribe(a)

    assert_receive {:capacity, :acquire, :subscription, _,
                    %{target: {:instance, ^system_id, :ws}, socket: ^socket}},
                   5_000

    Fleet.notify(upstream, header(20))
    assert_head!(wire, 20)

    assert :ok = Source.push({source, 2, [system]})
    assert Catalog.physical_sockets() == %{socket => [system_id]}
    Fleet.notify(upstream, header(21))
    assert_head!(wire, 21)
    refute_receive {:capacity, :release, :connection, _}, 200

    Rpc.close!(wire)
    assert :ok = Source.push({source, 3, []})
    assert_receive {:capacity, :release, :connection, _}, 5_000
    refute_receive {:capacity, :release, :connection, _}, 300
  end

  test "failover of a shared socket moves every attached profile's subscriptions",
       %{source: source} do
    [a, b, backup] = fixtures(["failover-a", "failover-b", "failover-backup"])

    for fleet <- [a, b, backup] do
      Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(102)})

      Fleet.script(
        fleet,
        "eth_getBlockByNumber",
        [],
        {:respond,
         fn %{"params" => [number | _]} ->
           height = if number == "latest", do: 102, else: decode_hex(number)
           {:answer, header(height)}
         end}
      )
    end

    profiles =
      for {slug, url} <- [{"failover-one", a.url}, {"failover-two", b.url}] do
        profile(slug, :system, [
          provider("node", url, a, priority: 1),
          provider("backup", backup.url, backup, priority: 2)
        ])
      end

    assert :ok = Source.push({source, 1, profiles})

    for profile <- profiles,
        do: await_connected(Catalog.lookup_instance_id(profile.profile_id, @chain, "node"))

    wires = Enum.map(profiles, &subscribe!(&1.slug))
    upstream = await_subscribe(a)
    Fleet.notify(upstream, header(100))
    for wire <- wires, do: assert_head!(wire, 100)

    completed = Settle.listen([:lasso, :subs, :failover, :completed])
    Fleet.script(a, "fixture_upgrade", [], {:hold, :reconnect})
    send(upstream.connection, :fixture_disconnect)

    backup_pid = backup.pid

    assert_receive {:fleet, ^backup_pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = replacement},
                   10_000

    for wire <- wires do
      assert_head!(wire, 101)
      assert_head!(wire, 102)
    end

    Settle.event(completed, &(&1.chain_id == @chain))
    Settle.event(completed, &(&1.chain_id == @chain))

    Fleet.notify(replacement, header(103))
    for wire <- wires, do: assert_head!(wire, 103)

    Fleet.script(a, "fixture_upgrade", [], {:answer, true})
    Fleet.release(a, :reconnect, {:answer, true})
    Enum.each(wires, &Rpc.close!/1)
    assert :ok = Source.push({source, 2, []})
  end

  defp fixtures(names) do
    fleets =
      for name <- names do
        fleet = Fleet.start!(self(), name)
        Fleet.script(fleet, "fixture_connected", [], {:answer, true})
        fleet
      end

    on_exit(fn ->
      for fleet <- fleets do
        monitor = Process.monitor(fleet.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      end
    end)

    fleets
  end

  defp profile(slug, scope, providers) do
    %{
      profile_id: slug,
      slug: slug,
      scope: scope,
      name: slug,
      chains: %{
        "anvil" => %ChainConfig{
          chain_id: @chain,
          name: "anvil",
          providers: providers,
          monitoring: %ChainConfig.Monitoring{},
          websocket: %ChainConfig.Websocket{}
        }
      }
    }
  end

  defp provider(id, url, ws_fleet, opts \\ []) do
    struct!(
      ChainConfig.Provider,
      Keyword.merge(
        [
          id: id,
          name: id,
          url: url,
          ws_url: ws_fleet.ws_url,
          priority: 1,
          background_observations: false,
          subscribe_new_heads: true
        ],
        opts
      )
    )
  end

  defp await_connected(instance_id) do
    Eventually.assert_eventually(fn ->
      match?(%{connected: true}, Connection.status(instance_id))
    end)
  end

  defp connection_leases(count) do
    Map.new(1..count, fn _ ->
      assert_receive {:capacity, :acquire, :connection, lease, %{socket: socket} = facts}, 5_000
      {socket, %{lease: lease, facts: facts}}
    end)
  end

  defp connected_sockets(fleet) do
    pid = fleet.pid
    count_connected(pid, 0)
  end

  defp count_connected(pid, count) do
    receive do
      {:fleet, ^pid, %{request: %{"method" => "fixture_connected"}}} ->
        count_connected(pid, count + 1)
    after
      300 -> count
    end
  end

  defp http(slug, method) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    Rpc.call(
      %{rpc_url: "http://127.0.0.1:#{port}/rpc/profile/#{slug}/priority/#{@chain}"},
      method
    )
  end

  defp subscribe!(slug) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/#{slug}/priority/#{@chain}")
    Rpc.send!(wire, "eth_subscribe", ["newHeads"])
    assert %{"result" => subscription} = frame!(wire)
    Map.put(wire, :subscription, subscription)
  end

  defp await_subscribe(fleet) do
    pid = fleet.pid

    assert_receive {:fleet, ^pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = upstream},
                   5_000

    upstream
  end

  defp assert_head!(wire, height) do
    subscription = wire.subscription
    expected = hex(height)

    assert %{
             "method" => "eth_subscription",
             "params" => %{"subscription" => ^subscription, "result" => %{"number" => ^expected}}
           } = frame!(wire)
  end

  defp frame!(wire) do
    ref = wire.reference

    receive do
      {:rpc_frame, ^ref, {:text, raw}} -> Jason.decode!(raw)
      {:rpc_frame, ^ref, frame} -> flunk("unexpected frame: #{inspect(frame)}")
      {:rpc_disconnect, ^ref, reason} -> flunk("subscription disconnected: #{inspect(reason)}")
    after
      5_000 -> flunk("no subscription frame")
    end
  end

  defp header(height) do
    %{
      "number" => hex(height),
      "hash" => block_hash(height),
      "parentHash" => block_hash(height - 1),
      "timestamp" => hex(1_700_000_000 + height)
    }
  end

  defp block_hash(height),
    do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0")

  defp hex(value), do: "0x" <> Integer.to_string(value, 16)
  defp decode_hex("0x" <> digits), do: String.to_integer(digits, 16)
end
