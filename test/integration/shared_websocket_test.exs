defmodule Lasso.SharedWebSocketTest do
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 60_000

  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Core.Streaming.{Ingress, InstanceSubscriptionManager, InstanceSubscriptionRegistry}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Fleet.{Source, Tables}
  alias Lasso.Observability.Prometheus
  alias Lasso.Providers.{Catalog, ChainIdentity, InstanceState}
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

  defmodule HostAdmission do
    @behaviour LassoWeb.RPC.Admission

    @impl true
    def admit({:connect, %{params: %{"profile" => slug}}}),
      do: {:ok, %{profile: slug, strategy: :priority}, :host}

    def admit({:message, _methods, _count, scope}),
      do: {:ok, %{profile: "socket-host", strategy: :priority}, scope}

    def admit({:delivery, _profile, _scope}), do: :ok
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

    shared = Catalog.ws_socket_id(one_id)
    assert Catalog.ws_socket_id(two_id) == shared
    sockets = Catalog.physical_sockets()
    assert sockets[shared] == Enum.sort([one_id, two_id])
    assert sockets[Catalog.ws_socket_id(other_url_id)] == [other_url_id]
    assert sockets[Catalog.ws_socket_id(other_key_id)] == [other_key_id]
    assert map_size(sockets) == 3

    for id <- [one_id, two_id, other_url_id, other_key_id], do: await_connected(id)

    leases = connection_leases(3)
    assert Enum.sort(Map.keys(leases)) == Enum.sort(Map.keys(sockets))
    assert %{target: {:instance, lead, :ws}} = leases[shared].facts
    assert lead in [one_id, two_id]
    refute_receive {:capacity, :acquire, :connection, _, _}, 200

    assert connected_sockets(a) == 2
    assert connected_sockets(c) == 1

    status = InstanceState.read_ws_status(one_id)
    assert %{status: :connected} = status
    assert InstanceState.read_ws_status(two_id) == status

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
    assert InstanceState.read_ws_status(one_id) == status
    assert InstanceState.read_ws_status(two_id).status == :disconnected

    Fleet.notify(upstream, header(11))
    assert_head!(wire_one, 11)
    assert connected_sockets(a) == 0
    refute_receive {:capacity, :release, :connection, _}, 200

    Rpc.close!(wire_one)
    assert :ok = Source.push({source, 3, []})
    assert Catalog.physical_sockets() == %{}
    assert %{status: :disconnected, last_event_ms: nil} = InstanceState.read_socket_status(shared)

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
    socket = Catalog.ws_socket_id(host_id)
    assert Catalog.ws_socket_id(system_id) == socket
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

    Application.put_env(:lasso, :admission, HostAdmission)
    on_exit(fn -> Application.delete_env(:lasso, :admission) end)
    host_wire = subscribe!(host.slug)
    refute_receive {:fleet, _, %{request: %{"method" => "eth_subscribe"}}}, 300

    Fleet.notify(upstream, header(20))
    assert_head!(wire, 20)
    assert_head!(host_wire, 20)

    assert :ok = Source.push({source, 2, [system]})
    assert Catalog.physical_sockets() == %{socket => [system_id]}
    Fleet.notify(upstream, header(21))
    assert_head!(wire, 21)
    refute_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 200
    refute_receive {:capacity, :release, :connection, _}, 200

    Rpc.close!(host_wire)
    Rpc.close!(wire)
    assert :ok = Source.push({source, 3, []})
    assert_receive {:capacity, :release, :connection, _}, 5_000
    refute_receive {:capacity, :release, :connection, _}, 300
  end

  test "withdrawal is acknowledged only after its upstream unsubscribe, then re-adds",
       %{source: source} do
    [a, b] = fixtures(["withdraw-a", "withdraw-b"])
    stays = profile("withdraw-stays", :system, [provider("node", a.url, a)])
    leaves = profile("withdraw-leaves", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [stays, leaves]})

    leaves_id = Catalog.lookup_instance_id(leaves.profile_id, @chain, "node")
    await_connected(leaves_id)
    wire = subscribe!(leaves.slug)
    upstream = await_subscribe(a)
    Fleet.notify(upstream, header(30))
    assert_head!(wire, 30)

    Fleet.script(a, "eth_unsubscribe", [], {:hold, :unsubscribe})
    withdrawal = Task.async(fn -> Source.push({source, 2, [stays]}) end)

    assert_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 5_000
    assert Task.yield(withdrawal, 500) == nil

    Fleet.release(a, :unsubscribe, {:answer, true})
    assert :ok = Task.await(withdrawal, 10_000)

    Fleet.script(a, "eth_unsubscribe", [], {:answer, true})
    assert :ok = Source.push({source, 3, [stays, leaves]})
    assert Catalog.lookup_instance_id(leaves.profile_id, @chain, "node") == leaves_id
    await_connected(leaves_id)

    readded = subscribe!(leaves.slug)
    upstream = await_subscribe(a)
    Fleet.notify(upstream, header(31))
    assert_head!(readded, 31)

    Rpc.close!(readded)
    assert :ok = Source.push({source, 4, []})
  end

  test "a retained staleness edit on a non-leading instance sets the shared socket's policy",
       %{source: source} do
    [a, b] = fixtures(["policy-a", "policy-b"])
    one = profile("policy-one", :system, [provider("node", a.url, a)])
    two = profile("policy-two", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [one, two]})

    id = &Catalog.lookup_instance_id(&1.profile_id, @chain, "node")
    [lead, trailing] = Enum.sort_by([one, two], id)
    [socket] = Enum.uniq(for p <- [lead, trailing], do: Catalog.ws_socket_id(id.(p)))
    for p <- [lead, trailing], do: await_connected(id.(p))
    connected_sockets(a)

    wire = subscribe!(lead.slug)
    upstream = await_subscribe(a)
    Fleet.notify(upstream, header(40))
    assert_head!(wire, 40)

    stale = Settle.listen([:lasso, :upstream_subscriptions, :staleness_detected])
    [node] = trailing.chains["anvil"].providers
    edited = profile(trailing.slug, :system, [node], new_heads_timeout_ms: 300)
    assert :ok = Source.push({source, 2, [lead, edited]})
    assert id.(edited) == id.(trailing)
    assert connected_sockets(a) == 0

    {_, %{stale_duration_ms: waited}, _} = Settle.event(stale, &(&1.socket_id == socket))
    assert waited < 5_000
    assert_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 5_000

    assert :ok = Source.push({source, 3, []})
  end

  test "background-only withdrawal is acknowledged only after its upstream unsubscribe",
       %{source: source} do
    [a, b] = fixtures(["background-a", "background-b"])
    stays = profile("background-stays", :system, [provider("node", a.url, a)])

    leaves =
      profile("background-leaves", :system, [
        provider("node", b.url, a, background_observations: true)
      ])

    assert :ok = Source.push({source, 1, [stays, leaves]})
    leaves_id = Catalog.lookup_instance_id(leaves.profile_id, @chain, "node")

    assert Catalog.ws_socket_id(leaves_id) ==
             Catalog.ws_socket_id(Catalog.lookup_instance_id(stays.profile_id, @chain, "node"))

    await_subscribe(a)

    Fleet.script(a, "eth_unsubscribe", [], {:hold, :unsubscribe})
    withdrawal = Task.async(fn -> Source.push({source, 2, [stays]}) end)

    assert_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 5_000
    assert Task.yield(withdrawal, 500) == nil

    Fleet.release(a, :unsubscribe, {:answer, true})
    assert :ok = Task.await(withdrawal, 10_000)
    assert :ok = Source.push({source, 3, []})
  end

  test "releasing one instance's membership keeps another instance's on the same socket",
       %{source: source} do
    [a, b] = fixtures(["release-a", "release-b"])
    one = profile("release-one", :system, [provider("node", a.url, a)])
    two = profile("release-two", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [one, two]})

    [one_id, two_id] =
      ids = for p <- [one, two], do: Catalog.lookup_instance_id(p.profile_id, @chain, "node")

    for id <- ids, do: await_connected(id)

    for {p, id} <- [{one, one_id}, {two, two_id}] do
      member = {self(), :slot, {p.profile_id, @chain, "node", id}}
      assert {:ok, _} = InstanceSubscriptionManager.acquire(id, {:newHeads}, member, 1, 5_000)
    end

    await_subscribe(a)
    InstanceSubscriptionManager.release(one_id, :slot, "node", 1)
    InstanceSubscriptionManager.release(one_id, :slot)

    assert %{consumer_count: 1, marked_for_teardown: false} =
             InstanceSubscriptionManager.get_status(two_id).active_subscriptions[{:newHeads}]

    InstanceSubscriptionManager.release(two_id, :slot)
    assert :ok = Source.push({source, 2, []})
  end

  test "one owner's default memberships on two instances of a socket are independent",
       %{source: source} do
    [a, b] = fixtures(["default-a", "default-b"])
    stays = profile("default-stays", :system, [provider("node", a.url, a)])
    leaves = profile("default-leaves", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [stays, leaves]})

    [stays_id, leaves_id] =
      ids = for p <- [stays, leaves], do: Catalog.lookup_instance_id(p.profile_id, @chain, "node")

    for id <- ids, do: await_connected(id)
    :ok = InstanceSubscriptionRegistry.register_consumer(stays_id, {:newHeads})
    for id <- ids, do: assert({:ok, _} = InstanceSubscriptionManager.acquire(id, {:newHeads}))
    assert {:ok, :existing} = InstanceSubscriptionManager.acquire(leaves_id, {:newHeads})
    upstream = await_subscribe(a)

    InstanceSubscriptionManager.release(leaves_id, {:newHeads})
    assert :ok = Source.push({source, 2, [stays]})
    refute_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 300

    assert %{consumer_count: 1, marked_for_teardown: false} =
             InstanceSubscriptionManager.get_status(stays_id).active_subscriptions[{:newHeads}]

    Fleet.notify(upstream, header(50))

    assert_receive {:stream_ingress, token,
                    {:instance_subscription_event, ^stays_id, {:newHeads}, _, _}},
                   5_000

    Ingress.release(token)
    InstanceSubscriptionManager.release(stays_id, {:newHeads})
    assert :ok = Source.push({source, 3, []})
  end

  test "a shared socket's failures open the circuit of every attached instance until it retires",
       %{source: source} do
    original = Application.get_env(:lasso, :circuit_breaker)
    thresholds = Map.new([:network_error, :server_error, :connect_failure], &{&1, 2})

    Application.put_env(:lasso, :circuit_breaker,
      failure_threshold: 2,
      category_thresholds: thresholds
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :circuit_breaker, original),
        else: Application.delete_env(:lasso, :circuit_breaker)
    end)

    [a, b] = fixtures(["circuit-a", "circuit-b"])
    stays = profile("circuit-stays", :system, [provider("node", a.url, a)])
    leaves = profile("circuit-leaves", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [stays, leaves]})

    [stays_id, leaves_id] =
      ids = for p <- [stays, leaves], do: Catalog.lookup_instance_id(p.profile_id, @chain, "node")

    [socket] = Enum.uniq(Enum.map(ids, &Catalog.ws_socket_id/1))
    for id <- ids, do: await_connected(id)

    disconnect_until_open(a, stays_id, 4)

    for id <- ids, do: assert(%{state: :open} = InstanceState.read_circuit(id, :ws))
    scrape = Prometheus.scrape()

    for p <- [stays, leaves] do
      assert scrape =~
               ~r/lasso_circuit_state\{[^}]*profile="#{p.slug}"[^}]*transport="ws",state="open"\} 1/
    end

    assert {:ok, opened} = Snapshot.lookup({socket, :ws})
    assert :ok = Source.push({source, 2, [stays]})
    assert Catalog.physical_sockets() == %{socket => [stays_id]}
    assert CircuitBreaker.owner({leaves_id, :ws}) == {nil, :ws}

    assert {:ok, after_withdrawal} = Snapshot.lookup({socket, :ws})

    assert Map.take(after_withdrawal, [:state, :failure_count, :generation, :epoch, :owner_pid]) ==
             Map.take(opened, [:state, :failure_count, :generation, :epoch, :owner_pid])

    assert %{state: :open} = InstanceState.read_circuit(stays_id, :ws)

    assert :ok = Source.push({source, 3, []})
    assert Snapshot.lookup({socket, :ws}) == :missing
  end

  test "a refused upgrade parks the shared socket with its reason for every attached instance",
       %{source: source} do
    [a, b] = fixtures(["refused-a", "refused-b"])
    Fleet.script(a, "fixture_upgrade", [], {:status, 402, [], "plan does not include websockets"})

    one = profile("refused-one", :system, [provider("node", a.url, a)])
    two = profile("refused-two", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [one, two]})

    ids = for p <- [one, two], do: Catalog.lookup_instance_id(p.profile_id, @chain, "node")
    assert [_socket] = Enum.uniq(Enum.map(ids, &Catalog.ws_socket_id/1))

    for id <- ids do
      Eventually.assert_eventually(fn ->
        match?(
          %{
            status: :disconnected,
            reconnect_attempts: 0,
            last_close: %{code: 402, recovery: :terminal, reconnect_scheduled?: false}
          },
          InstanceState.read_ws_status(id)
        )
      end)
    end

    assert Enum.count(Fleet.drain(a), &(&1.request["method"] == "fixture_upgrade")) == 1
    assert :ok = Source.push({source, 2, []})
  end

  test "an upgrade answered 429 for capacity defers the socket and counts the deferral",
       %{source: source} do
    [a] = fixtures(["deferred"])
    Fleet.script(a, "fixture_upgrade", [], {:status, 429, [{"retry-after", "30"}], "busy"})

    node = profile("deferred", :system, [provider("node", a.url, a)])
    assert :ok = Source.push({source, 1, [node]})
    id = Catalog.lookup_instance_id(node.profile_id, @chain, "node")

    Eventually.assert_eventually(fn ->
      match?(
        %{status: :reconnecting, reconnect_deferrals: 1, reconnect_attempts: 0, last_close: nil},
        InstanceState.read_ws_status(id)
      )
    end)

    assert :ok = Source.push({source, 2, []})
  end

  test "a withdrawn instance's verdicts are deleted once its retirement finishes",
       %{source: source} do
    [a] = fixtures(["retired"])
    node = profile("retired", :system, [provider("node", a.url, a)])
    assert :ok = Source.push({source, 1, [node]})
    id = Catalog.lookup_instance_id(node.profile_id, @chain, "node")

    ChainIdentity.record(ChainIdentity.capture(id, Catalog.snapshot()), :rejected)
    assert :ok = Source.push({source, 2, []})
    assert ChainIdentity.check(id, :http) == :ok
  end

  test "an endpoint re-added after its publisher exited mid-withdrawal starts with clean verdicts",
       %{source: source} do
    [a] = fixtures(["interrupted"])
    node = profile("interrupted", :system, [provider("node", a.url, a)])
    assert :ok = Source.push({source, 1, [node]})
    id = Catalog.lookup_instance_id(node.profile_id, @chain, "node")
    await_connected(id)

    ChainIdentity.record(ChainIdentity.capture(id, Catalog.snapshot()), :rejected)
    InstanceState.record_rate_limit(id, :http, 60_000)
    assert ChainIdentity.check(id, :http) == {:error, :chain_identity_rejected}

    publisher = Process.whereis(Catalog.Owner)
    :ok = :meck.new(Tables, [:passthrough])

    :ok =
      :meck.expect(Tables, :commit, fn snapshot ->
        committed = :meck.passthrough([snapshot])
        if self() == publisher, do: Process.exit(self(), :kill)
        committed
      end)

    try do
      assert {:error, {:publisher_unavailable, _}} = Source.push({source, 2, []})
    after
      :meck.unload(Tables)
    end

    assert Catalog.get_instance(id) == {:error, :not_found}

    Eventually.assert_eventually(fn ->
      successor = Process.whereis(Catalog.Owner)
      is_pid(successor) and successor != publisher
    end)

    assert :ok = Source.push({source, 3, [node]})
    assert Catalog.lookup_instance_id(node.profile_id, @chain, "node") == id
    assert ChainIdentity.check(id, :http) == :ok
    assert %{status: 200, body: %{"result" => "0x3e8"}} = http(node.slug, "eth_blockNumber")

    assert :ok = Source.push({source, 4, []})
  end

  test "an endpoint republished while its withdrawal awaits an unsubscribe serves with clean verdicts",
       %{source: source} do
    [a, b, backup] = fixtures(["pending-a", "pending-b", "pending-backup"])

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

    Fleet.script(b, "eth_gasPrice", [], {:answer, "0xb"})
    stays = profile("pending-stays", :system, [provider("node", a.url, a)])
    spare = provider("backup", backup.url, backup, priority: 2)
    leaves = profile("pending-leaves", :system, [provider("node", b.url, a), spare])
    assert :ok = Source.push({source, 1, [stays, leaves]})

    id = Catalog.lookup_instance_id(leaves.profile_id, @chain, "node")
    await_connected(id)
    wire = subscribe!(leaves.slug)
    upstream = await_subscribe(a)
    Fleet.notify(upstream, header(100))
    assert_head!(wire, 100)

    ChainIdentity.record(ChainIdentity.capture(id, Catalog.snapshot()), :rejected)
    InstanceState.record_rate_limit(id, :http, 60_000)

    Fleet.script(a, "eth_unsubscribe", [], {:hold, :unsubscribe})
    withdrawn = profile(leaves.slug, :system, [spare])
    withdrawal = Task.async(fn -> Source.push({source, 2, [stays, withdrawn]}) end)

    backup_pid = backup.pid

    assert_receive {:fleet, ^backup_pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = replacement},
                   10_000

    assert_head!(wire, 101)
    assert_head!(wire, 102)
    Fleet.notify(replacement, header(103))
    assert_head!(wire, 103)

    assert_receive {:fleet, _, %{request: %{"method" => "eth_unsubscribe"}}}, 5_000
    republish = Task.async(fn -> Source.push({source, 3, [stays, leaves]}) end)

    Eventually.assert_eventually(fn ->
      Catalog.lookup_instance_id(leaves.profile_id, @chain, "node") == id
    end)

    assert Task.yield(withdrawal, 0) == nil
    assert ChainIdentity.check(id, :http) == :ok
    assert %{status: 200, body: %{"result" => "0xb"}} = http(leaves.slug, "eth_gasPrice")

    ChainIdentity.record(ChainIdentity.capture(id, Catalog.snapshot()), :rejected)
    Fleet.release(a, :unsubscribe, {:answer, true})
    assert :ok = Task.await(withdrawal, 10_000)
    assert :ok = Task.await(republish, 10_000)
    assert ChainIdentity.check(id, :http) == {:error, :chain_identity_rejected}

    Rpc.close!(wire)
    assert :ok = Source.push({source, 4, []})
  end

  test "HTTP-only and isolated providers keep their own transports", %{source: source} do
    [a, b] = fixtures(["own-a", "own-b"])

    shared = profile("own-shared", :system, [provider("node", a.url, a)])

    isolated =
      profile("own-isolated", :system, [provider("node", a.url, a, sharing_mode: :isolated)])

    plain = profile("own-plain", :system, [provider("plain", b.url, nil)])
    assert :ok = Source.push({source, 1, [shared, isolated, plain]})

    shared_id = Catalog.lookup_instance_id(shared.profile_id, @chain, "node")
    isolated_id = Catalog.lookup_instance_id(isolated.profile_id, @chain, "node")
    plain_id = Catalog.lookup_instance_id(plain.profile_id, @chain, "plain")
    assert isolated_id != shared_id
    assert Catalog.ws_socket_id(plain_id) == nil

    assert Catalog.physical_sockets() == %{
             Catalog.ws_socket_id(shared_id) => [shared_id],
             Catalog.ws_socket_id(isolated_id) => [isolated_id]
           }

    for id <- [shared_id, isolated_id], do: await_connected(id)
    assert map_size(connection_leases(2)) == 2
    assert connected_sockets(a) == 2

    assert %{status: 200, body: %{"result" => "0x3e8"}} = http(plain.slug, "eth_blockNumber")
    assert Enum.any?(Fleet.drain(b), &(&1.transport == :http))
    assert GenServer.whereis(Connection.via_instance_name(plain_id)) == nil

    assert :ok = Source.push({source, 2, []})
  end

  test "without a capacity adapter a shared socket answers and forwards unchanged",
       %{source: source} do
    Application.delete_env(:lasso, :provider_capacity)
    [a, b] = fixtures(["bare-a", "bare-b"])
    Fleet.script(a, "eth_blockNumber", [], {:answer, "0x2a"})

    one = profile("bare-one", :system, [provider("node", a.url, a)])
    two = profile("bare-two", :system, [provider("node", b.url, a)])
    assert :ok = Source.push({source, 1, [one, two]})

    ids = for p <- [one, two], do: Catalog.lookup_instance_id(p.profile_id, @chain, "node")
    assert [socket] = Enum.uniq(Enum.map(ids, &Catalog.ws_socket_id/1))
    for id <- ids, do: await_connected(id)
    assert connected_sockets(a) == 1

    assert %{id: id, status: 200, body: body} = http(one.slug, "eth_blockNumber")
    assert body == %{"jsonrpc" => "2.0", "id" => id, "result" => "0x2a"}

    wire_one = subscribe!(one.slug)
    upstream = await_subscribe(a)
    assert upstream.request["params"] == ["newHeads"]
    wire_two = subscribe!(two.slug)

    Fleet.notify(upstream, header(50))

    for wire <- [wire_one, wire_two] do
      assert %{"params" => %{"result" => result}} = frame!(wire)
      assert result == header(50)
    end

    refute_receive {:capacity, _, _, _, _}, 100
    assert Catalog.physical_sockets() == %{socket => Enum.sort(ids)}

    Enum.each([wire_one, wire_two], &Rpc.close!/1)
    assert :ok = Source.push({source, 2, []})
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

  defp profile(slug, scope, providers, websocket \\ []) do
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
          websocket: struct!(ChainConfig.Websocket, websocket)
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
          ws_url: ws_fleet && ws_fleet.ws_url,
          priority: 1,
          background_observations: false,
          subscribe_new_heads: ws_fleet != nil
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

  # Each accepted connection is dropped at once, so the socket keeps failing without ever
  # staying connected.
  defp disconnect_until_open(fleet, instance_id, attempts) when attempts > 0 do
    pid = fleet.pid

    assert_receive {:fleet, ^pid,
                    %{request: %{"method" => "fixture_connected"}, connection: connection}},
                   15_000

    send(connection, :fixture_disconnect)

    open? =
      Enum.any?(1..20, fn _ ->
        Process.sleep(50)
        match?(%{state: :open}, InstanceState.read_circuit(instance_id, :ws))
      end)

    unless open?, do: disconnect_until_open(fleet, instance_id, attempts - 1)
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
