defmodule Lasso.Harness.FleetSourceTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.Source
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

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

      assert {:error, :invalid_or_duplicate_profile_id} =
               Source.push({source, {:revision, 2}, documents ++ documents})

      malformed =
        Enum.map(documents, fn document ->
          if document.profile_id == tenant.profile,
            do: Map.delete(document, :name),
            else: document
        end)

      publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
      assert {:error, :invalid_profile_spec} = Source.push({source, {:revision, 2}, malformed})
      assert Process.whereis(Lasso.Providers.Catalog.Owner) == publisher
      ready = URI.merge(tenant.rpc_url, "/api/ready") |> URI.to_string()
      assert {:ok, %{status: 200}} = Finch.build(:get, ready) |> Finch.request(Lasso.Finch)
      assert %{status: 200, body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)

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

  for {owner, supervisor} <- [
        {ConfigStore, Lasso.Fleet.Source.Supervisor},
        {Lasso.Providers.Catalog.Owner, Lasso.Fleet.Publisher.Supervisor}
      ] do
    test "#{inspect(owner)} restart exhaustion leaves the committed fleet serving" do
      owner = unquote(owner)
      supervisor = unquote(supervisor)
      provider = Fleet.start!(self(), "restart-exhaustion")
      tenant = Tenant.open!([provider])
      root = Process.whereis(Lasso.Supervisor)
      root_monitor = Process.monitor(root)
      child_spec = :supervisor.get_childspec(root, supervisor)

      try do
        for attempt <- 1..4 do
          pid = Process.whereis(owner)
          monitor = Process.monitor(pid)
          Process.exit(pid, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000

          if attempt < 4 do
            Settle.await("control worker restart", fn ->
              case Process.whereis(owner) do
                new when is_pid(new) and new != pid -> {:ok, new}
                current -> current
              end
            end)
          else
            Settle.await("control subtree exhausted its restart budget", fn ->
              if Process.whereis(owner) == nil and Process.whereis(supervisor) == nil,
                do: {:ok, :stopped},
                else: :restarting
            end)

            assert %{active: active} = Supervisor.count_children(root)
            assert active > 0
            refute_received {:DOWN, ^root_monitor, :process, ^root, _}
          end

          assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(tenant, @method)
          assert Process.whereis(Lasso.Supervisor) == root
        end
      after
        Process.demonitor(root_monitor, [:flush])

        if Process.alive?(root) do
          with {:ok, spec} <- child_spec, nil <- Process.whereis(supervisor) do
            assert {:ok, _} = Supervisor.start_child(root, spec)
          end

          if Process.whereis(ConfigStore) && Process.whereis(Lasso.Providers.Catalog.Owner),
            do: Tenant.close!(tenant)
        end

        Fleet.stop(provider)
      end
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

  test "a later revision waits for an earlier drain while replacement channels serve" do
    provider = Fleet.start!(self(), "retirement-timeout")
    replacement = Fleet.start!(self(), "replacement")
    tenant = Tenant.open!([provider])
    token = make_ref()

    try do
      Fleet.script(provider, @method, [{:hold, token}], {:answer, "0x11"})
      Fleet.script(replacement, @method, [], {:answer, "0x22"})
      request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 10_000) end)
      assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 3_000

      docs =
        update_providers(tenant, fn [old] ->
          [%{old | url: replacement.url}]
        end)

      source = make_ref()
      assert {:error, :timeout} = Source.push({source, 1, docs}, 400)

      for _ <- 1..2 do
        assert %{status: 200, body: %{"result" => "0x22"}} = Rpc.call(tenant, @method)
      end

      generation = ConfigStore.route_generation()
      withdrawal = Task.async(fn -> Source.push({source, 2, docs}, 8_000) end)

      Settle.await("second revision committed", fn ->
        if ConfigStore.route_generation() > generation, do: {:ok, :committed}, else: :waiting
      end)

      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(provider, token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(request)
      assert :ok = Task.await(withdrawal)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
      Fleet.stop(replacement)
    end
  end

  test "a crashed source and Publisher leave withdrawal recoverable through a full stream transition" do
    old = Fleet.start!(self(), "shared")
    replacement = Fleet.start!(self(), "stream-replacement")

    options = [
      providers:
        Map.new([old, replacement], fn provider ->
          {provider.name, %{"ws_url" => provider.ws_url, "subscribe_new_heads" => true}}
        end)
    ]

    retiring = Tenant.open!([old, replacement], options)
    survivor = Tenant.open!([old], options)
    target = URI.parse(retiring.rpc_url)
    wire = Rpc.wire!(URI.to_string(%{target | scheme: "ws", path: "/ws" <> target.path}))
    barrier = make_ref()
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)

    try do
      Rpc.await_upstream_websocket(retiring, old)
      Rpc.await_upstream_websocket(retiring, replacement)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      reference = wire.reference
      old_pid = old.pid
      replacement_pid = replacement.pid

      assert_receive {:fleet, ^old_pid, %{request: %{"method" => "eth_subscribe"}}}, 3_000
      assert_receive {:rpc_frame, ^reference, {:text, reply}}, 3_000
      assert %{"result" => _} = Jason.decode!(reply)

      token = make_ref()
      Fleet.script(old, "eth_unsubscribe", [{:hold, token}])
      docs = update_providers(retiring, fn [_old, new] -> [new] end)
      source = make_ref()

      Application.put_env(:lasso, :runtime_provider_removal_barrier, {self(), barrier})

      {source_pid, source_monitor} =
        spawn_monitor(fn -> Source.push({source, 1, docs}, 15_000) end)

      assert_receive {:runtime_provider_removal_published, ^publisher, ^barrier}, 3_000
      publisher_monitor = Process.monitor(publisher)
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)
      Process.exit(source_pid, :kill)
      Process.exit(publisher, :kill)
      assert_receive {:DOWN, ^source_monitor, :process, ^source_pid, :killed}
      assert_receive {:DOWN, ^publisher_monitor, :process, ^publisher, :killed}
      assert %{status: 200, body: %{"result" => _}} = Rpc.call(survivor, @method)

      assert_receive {:fleet, ^replacement_pid, %{request: %{"method" => "eth_subscribe"}}}, 5_000
      started = System.monotonic_time(:millisecond)
      withdrawal = Task.async(fn -> Source.push({source, 2, docs}, 10_000) end)

      assert_receive {:fleet, ^old_pid,
                      %{request: %{"method" => "eth_unsubscribe"}, action: {:hold, ^token}}},
                     8_000

      assert System.monotonic_time(:millisecond) - started >= 4_500
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(old, token, {:answer, true})
      assert :ok = Task.await(withdrawal, 8_000)
      Rpc.await_upstream_websocket(survivor, old)
    after
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)

      send(publisher, {:runtime_provider_removal_continue, barrier})

      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(retiring)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(replacement)
    end
  end

  defp update_providers(tenant, update) do
    Enum.map(ConfigStore.published_fleet().documents, fn document ->
      if document.profile_id == tenant.profile do
        chains =
          Map.new(document.chains, fn {name, chain} ->
            {name, %{chain | providers: update.(chain.providers)}}
          end)

        %{document | chains: chains}
      else
        document
      end
    end)
  end
end
