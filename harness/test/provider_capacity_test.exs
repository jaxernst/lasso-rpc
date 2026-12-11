defmodule Lasso.Harness.ProviderCapacityTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Discovery
  alias Lasso.Fleet.Source
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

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

    def release({owner, ref, used}) do
      :atomics.put(used, 1, 0)
      release({owner, ref})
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
      %{provider_id: "capacity-first", target: {:instance, id, :http}} when is_binary(id) ->
        {:deny, 100, :inflight}

      %{target: {:instance, id, :http}, owner_pid: pid} when is_binary(id) and is_pid(pid) ->
        {:ok, {owner, ref}}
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

  test "a denied discovery run sends nothing and returns its retry interval" do
    fleet = Fleet.start!(self(), "capacity-discovery-denied")
    owner = self()

    discovery_capacity(fn :discovery, facts ->
      send(owner, {:denied_run, facts})
      {:deny, 100, :busy}
    end)

    try do
      for {probe, url, transport} <- [
            {&Discovery.probe/1, fleet.url, :http},
            {&Discovery.probe_methods/1, fleet.url, :http},
            {&Discovery.probe_limits/1, fleet.url, :http},
            {&Discovery.probe_websocket/1, fleet.ws_url, :ws}
          ] do
        assert {:deny, 100, :busy} = denial = probe.(url)
        assert Discovery.generate_capabilities_config(denial) == %{}
        assert_receive {:denied_run, %{target: {:endpoint, ^url, ^transport}, owner_pid: ^owner}}
      end

      assert Fleet.drain(fleet) == []
      refute_received {:denied_run, _}
      refute_received {:released, _}
    after
      Fleet.stop(fleet)
    end
  end

  test "one discovery lease spans both HTTP and WebSocket probes" do
    fleet = Fleet.start!(self(), "capacity-discovery-mixed")
    owner = self()
    lease = make_ref()
    first = make_ref()
    second = make_ref()
    url = fleet.url

    discovery_capacity(fn :discovery, facts ->
      send(owner, {:acquired_run, facts})
      {:ok, {owner, lease}}
    end)

    Fleet.script(fleet, "eth_chainId", [{:hold, first}, {:hold, second}], {:answer, "0x7a69"})

    try do
      task =
        Task.async(fn ->
          Discovery.probe(url,
            probes: [:limits, :websocket],
            tests: [:block_params],
            timeout: 3_000,
            subscription_wait: 20
          )
        end)

      pid = task.pid
      assert_receive {:acquired_run, %{target: {:endpoint, ^url, :http}, owner_pid: ^pid}}, 1_000

      assert_receive {:fleet, _, %{transport: :http, action: {:hold, http}}}, 1_000
      assert_receive {:fleet, _, %{transport: :ws, action: {:hold, ws}}}, 1_000
      assert MapSet.new([http, ws]) == MapSet.new([first, second])
      assert :ok = Fleet.release(fleet, ws, {:answer, "0x7a69"})

      assert_receive {:fleet, _, %{transport: :ws, request: %{"method" => "eth_blockNumber"}}},
                     1_000

      refute_received {:released, ^lease}
      assert :ok = Fleet.release(fleet, http, {:answer, "0x7a69"})

      assert %{limits: %{block_params: %{status: :tested}}, websocket: %{connected: true}} =
               Task.await(task)

      assert_receive {:released, ^lease}
      refute_received {:released, ^lease}
      refute_received {:acquired_run, _}
    after
      Fleet.stop(fleet)
    end
  end

  test "discovery releases its lease once when identity fails or times out" do
    fleet = Fleet.start!(self(), "capacity-discovery-failure")
    owner = self()
    url = fleet.url
    held = make_ref()

    discovery_capacity(fn :discovery, facts ->
      lease = make_ref()
      send(owner, {:acquired_run, facts, lease})
      {:ok, {owner, lease}}
    end)

    try do
      for {action, timeout} <- [
            {{:error, -32_000, "identity failed"}, 1_000},
            {{:hold, held}, 100}
          ] do
        Fleet.script(fleet, "eth_chainId", [action])
        task = Task.async(fn -> Discovery.probe_limits(url, timeout: timeout) end)
        pid = task.pid

        assert_receive {:acquired_run, %{target: {:endpoint, ^url, :http}, owner_pid: ^pid},
                        lease}

        assert_receive {:fleet, _, %{transport: :http, action: ^action}}, 1_000
        assert %{identity: %{status: :error}} = Task.await(task)
        assert_receive {:released, ^lease}
        refute_received {:released, ^lease}
        refute_received {:acquired_run, _, _}
      end
    after
      Fleet.release(fleet, held, {:answer, "0x7a69"})
      Fleet.stop(fleet)
    end
  end

  defp discovery_capacity(hook) do
    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :probe_capacity_fixture, hook)

    on_exit(fn ->
      Application.delete_env(:lasso, :provider_capacity)
      Application.delete_env(:lasso, :probe_capacity_fixture)
    end)
  end

  test "every physical connection needs its own grant and denial leaves HTTP live" do
    fleet = Fleet.start!(self(), "capacity-connection")
    owner = self()
    allowed = :atomics.new(1, [])
    Fleet.script(fleet, "fixture_connected", [], {:answer, true})

    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :capacity_fixture, fn _ -> {:ok, nil} end)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :connection, %{target: {:instance, id, :ws}, owner_pid: pid} when is_binary(id) ->
        if :atomics.get(allowed, 1) == 1 do
          ref = make_ref()
          send(owner, {:connection_granted, pid, ref})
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

      replacement =
        try do
          assert_receive {:connection_denied, pid}, 5_000

          assert %{status: 200, body: %{"result" => "0x7a69"}} =
                   Rpc.call(Tenant.credentials(tenant), "eth_chainId")

          :atomics.put(allowed, 1, 1)
          assert_receive {:connection_granted, ^pid, first}, 5_000

          assert_receive {:fleet, _,
                          %{request: %{"method" => "fixture_connected"}, connection: socket}},
                         5_000

          refute_received {:released, ^first}

          :atomics.put(allowed, 1, 0)
          send(socket, :fixture_disconnect)
          assert_receive {:released, ^first}, 5_000
          assert_receive {:connection_denied, ^pid}, 8_000
          refute_received {:fleet, _, %{request: %{"method" => "fixture_connected"}}}

          :atomics.put(allowed, 1, 1)
          assert_receive {:connection_granted, ^pid, replacement}, 5_000

          assert_receive {:fleet, _,
                          %{request: %{"method" => "fixture_connected"}, connection: other}},
                         5_000

          assert other != socket
          refute_received {:released, ^first}
          replacement
        after
          Tenant.close!(tenant)
        end

      assert_receive {:released, ^replacement}, 5_000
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

  test "a subscribe timeout retains capacity for the unknown upstream subscription" do
    provider = Fleet.start!(self(), "capacity-subscribe-timeout")
    owner = self()
    lease = make_ref()
    held = make_ref()
    used = :atomics.new(1, [])

    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :capacity_fixture, fn _ -> {:ok, nil} end)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :subscription, _ ->
        case :atomics.compare_exchange(used, 1, 0, 1) do
          :ok ->
            {:ok, {owner, lease, used}}

          1 ->
            send(owner, :subscription_denied)
            {:deny, 100, :subscriptions}
        end

      _, _ ->
        {:ok, nil}
    end)

    on_exit(fn ->
      for key <- [:provider_capacity, :capacity_fixture, :probe_capacity_fixture],
          do: Application.delete_env(:lasso, key)
    end)

    Fleet.script(provider, "eth_subscribe", [{:hold, held}], {:answer, "unexpected"})

    tenant =
      Tenant.open!([provider], providers: %{provider.name => %{"ws_url" => provider.ws_url}})

    wire =
      tenant.rpc_url
      |> String.replace_prefix("http:", "ws:")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    marker = Settle.listen([:lasso, :websocket, :request, :timeout])
    ref = wire.reference

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      Rpc.send!(wire, "eth_subscribe", ["logs", %{}], 1)
      assert_receive {:fleet, _, %{action: {:hold, ^held}, connection: socket}}, 5_000
      Settle.event(marker, &(&1.method == "eth_subscribe"), 6_000)
      assert_receive {:rpc_frame, ^ref, {:text, reply}}, 5_000
      assert %{"id" => 1, "error" => _} = Jason.decode!(reply)
      assert :ok = Fleet.release(provider, held, {:answer, "created-upstream"})

      for id <- 2..4 do
        Rpc.send!(wire, "eth_subscribe", ["logs", %{}], id)
        assert_receive :subscription_denied, 5_000
        assert_receive {:rpc_frame, ^ref, {:text, reply}}, 5_000
        assert %{"id" => ^id, "error" => _} = Jason.decode!(reply)
      end

      refute_received {:fleet, _, %{request: %{"method" => "eth_subscribe"}}}
      send(socket, :fixture_disconnect)
      assert_receive {:released, ^lease}, 3_000
      refute_receive {:released, ^lease}
    after
      Settle.unlisten(marker)
      close_wire(wire)
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  defp verify_subscription_release(upstream_reply) do
    provider = Fleet.start!(self(), "capacity-subscription")
    options = [providers: %{provider.name => %{"ws_url" => provider.ws_url}}]
    tenant = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    owner = self()
    token = make_ref()

    aliases = Application.fetch_env!(:lasso, :profile_aliases)
    Application.put_env(:lasso, :profile_aliases, %{})
    Application.put_env(:lasso, :provider_capacity, Adapter)
    Application.put_env(:lasso, :capacity_fixture, fn _ -> {:ok, nil} end)

    Application.put_env(:lasso, :probe_capacity_fixture, fn
      :subscription, %{target: {:instance, id, :ws}, subscription_kind: :logs} = facts
      when is_binary(id) ->
        ref = make_ref()
        send(owner, {:acquired_subscription, ref, facts})
        {:ok, {owner, ref}}

      _, _ ->
        {:ok, nil}
    end)

    on_exit(fn ->
      Application.put_env(:lasso, :profile_aliases, aliases)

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
