defmodule Lasso.Harness.ProfileReloadTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.{Catalog, InstanceId}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @method "eth_gasPrice"
  @chain 31_337

  test "cold boot serves HTTP with an offline WebSocket-only secondary" do
    with_fleets(["primary"], fn [primary] ->
      Fleet.script(primary, @method, [], {:answer, "0x1"})

      directory =
        Path.join(System.tmp_dir!(), "lasso-cold-boot-#{System.pid()}-#{Unique.integer()}")

      profiles = Path.join(directory, "profiles")
      File.mkdir_p!(profiles)
      on_exit(fn -> File.rm_rf!(directory) end)

      secondary = offline_secondary()

      config = %{
        chains: %{
          anvil: %{
            chain_id: @chain,
            head_policy: "off",
            providers: [
              %{id: primary.name, name: primary.name, url: primary.url, priority: 1},
              secondary
            ]
          }
        }
      }

      File.write!(
        Path.join(profiles, "public.yml"),
        "---\nname: Public\nslug: public\n---\n" <> Jason.encode!(config)
      )

      port = free_port()

      app =
        Port.open({:spawn_executable, System.find_executable("mix")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:args, ["run", "--no-compile", "--no-deps-check", "-e", "IO.gets(\"\")"]},
          {:env,
           Enum.map(
             [
               {"MIX_ENV", "test"},
               {"PORT", Integer.to_string(port)},
               {"LASSO_PROFILES_DIR", profiles},
               {"LASSO_SNAPSHOTS_DIR", Path.join(directory, "snapshots")}
             ],
             fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end
           )}
        ])

      try do
        request =
          Finch.build(
            :post,
            "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{@chain}",
            [{"content-type", "application/json"}],
            Jason.encode!(%{jsonrpc: "2.0", id: 1, method: @method, params: []})
          )

        Settle.await(
          "cold boot HTTP RPC with offline WS secondary",
          fn ->
            with {:ok, %{body: body}} <-
                   Finch.request(request, Lasso.Finch, receive_timeout: 500),
                 {:ok, %{"result" => "0x1"}} <- Jason.decode(body) do
              {:ok, :served}
            end
          end,
          12_000
        )
      after
        with {:os_pid, pid} <- Port.info(app, :os_pid) do
          System.cmd("kill", ["-KILL", Integer.to_string(pid)])
          assert_receive {^app, {:exit_status, _}}, 5_000
        end
      end
    end)
  end

  test "reload publishes an offline WebSocket-only secondary and keeps HTTP serving" do
    with_fleets(["primary"], fn [primary] ->
      Fleet.script(primary, @method, [], {:answer, "0x1"})
      secondary = offline_secondary()
      tenant = Tenant.open!([primary])

      try do
        assert_result(tenant, "0x1")

        assert tenant ==
                 Tenant.replace!(tenant, [primary, %{name: secondary.id, url: nil}],
                   providers: %{secondary.id => %{"ws_url" => secondary.ws_url}}
                 )

        assert {:ok, %{url: nil, ws_url: url}} =
                 ConfigStore.get_provider(tenant.profile, @chain, secondary.id)

        assert url == secondary.ws_url

        assert {:ok, providers} = Lasso.Providers.list_providers(tenant.profile, @chain)
        assert Enum.sort(Enum.map(providers, & &1.id)) == Enum.sort([primary.name, secondary.id])

        for provider <- providers do
          assert provider.instance_id ==
                   Catalog.lookup_instance_id(tenant.profile, @chain, provider.id)

          assert is_atom(provider.status)
        end

        assert_result(tenant, "0x1")
      after
        Tenant.close!(tenant)
      end
    end)
  end

  @tag timeout: 65_000
  test "an added WebSocket instance keeps its stream past the default heads timeout" do
    with_fleets(["primary", "added"], fn [primary, added] ->
      tenant = Tenant.open!([primary])

      Tenant.replace!(tenant, [primary, added],
        chain: %{"websocket" => %{"new_heads_timeout_ms" => 120_000}},
        providers: %{added.name => %{"ws_url" => added.ws_url, "subscribe_new_heads" => true}}
      )

      uri = %{
        URI.parse(tenant.rpc_url)
        | scheme: "ws",
          path: "/ws/rpc/profile/#{tenant.profile}/priority/#{@chain}"
      }

      wire = Rpc.wire!(URI.to_string(uri))
      ref = wire.reference

      try do
        Rpc.await_upstream_websocket(tenant, added)
        Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
        assert_receive {:rpc_frame, ^ref, {:text, reply}}, 5_000
        assert %{"id" => 1, "result" => subscription} = Jason.decode!(reply)

        report =
          Settle.await("added upstream subscription", fn ->
            if report = Enum.find(Fleet.drain(added), &(&1.request["method"] == "eth_subscribe")),
              do: {:ok, report}
          end)

        Fleet.notify(report, head(1000))
        assert_head(ref, subscription, 1000)

        stale = Settle.listen([:lasso, :upstream_subscriptions, :staleness_detected]).id
        instance = Catalog.lookup_instance_id(tenant.profile, @chain, added.name)

        refute_receive {:surface, ^stale, _, _,
                        %{instance_id: ^instance, sub_key: "{:newHeads}"}},
                       43_000

        Fleet.notify(report, head(1001))
        assert_head(ref, subscription, 1001)
      after
        if Process.alive?(wire.pid), do: Rpc.close!(wire)
        Tenant.close!(tenant)
      end
    end)
  end

  defp head(height) do
    hex = fn n -> "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0") end

    %{
      "number" => "0x" <> Integer.to_string(height, 16),
      "hash" => hex.(height),
      "parentHash" => hex.(height - 1),
      "timestamp" => Fleet.block_timestamp()
    }
  end

  defp assert_head(ref, subscription, height) do
    assert_receive {:rpc_frame, ^ref, {:text, frame}}, 5_000

    assert %{
             "method" => "eth_subscription",
             "params" => %{
               "subscription" => ^subscription,
               "result" => %{"number" => "0x" <> number}
             }
           } = Jason.decode!(frame)

    assert String.to_integer(number, 16) == height
  end

  test "a single-provider replacement serves without failed requests while its worker is held" do
    with_fleets(["previous", "replacement"], fn [previous, replacement] ->
      Fleet.script(previous, @method, [], {:answer, "0x1"})
      Fleet.script(replacement, @method, [], {:answer, "0x2"})
      tenant = Tenant.open!([previous])

      try do
        supervisor = Process.whereis(Lasso.Providers.InstanceDynamicSupervisor)
        assert :ok = :sys.suspend(supervisor)
        reload = Task.async(fn -> Tenant.replace!(tenant, [replacement], []) end)

        try do
          await_supervisor_call(supervisor)
          assert_result(tenant, "0x1")

          traffic = Task.async(fn -> stream_requests(tenant) end)

          try do
            :ok = :sys.resume(supervisor)
            assert tenant == Task.await(reload)
            send(traffic.pid, :stop)
            assert :ok == Task.await(traffic)
            assert_result(tenant, "0x2")
          after
            Task.shutdown(traffic, :brutal_kill)
          end
        after
          :sys.resume(supervisor)
          Task.shutdown(reload, :brutal_kill)
        end
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "worker startup failure leaves the committed fleet serving and rolls back preparations" do
    with_fleets(["previous", "new", "blocked"], fn [previous, new, blocked] ->
      Fleet.script(previous, @method, [], {:answer, "0x1"})
      tenant = Tenant.open!([previous])
      generation = ConfigStore.route_generation()
      id = InstanceId.derive(@chain, %{url: blocked.url})
      {:via, Registry, {Lasso.Registry, key}} = CircuitBreaker.via_name({id, :http})
      {:ok, _} = Registry.register(Lasso.Registry, key, nil)

      try do
        assert {:provider_start_failed, ^id, _} =
                 Tenant.reject_replace!(tenant, [new, blocked], [])

        assert ConfigStore.route_generation() == generation
        assert_result(tenant, "0x1")
        new_id = InstanceId.derive(@chain, %{url: new.url})
        refute GenServer.whereis(CircuitBreaker.via_name({new_id, :http}))
      after
        Registry.unregister(Lasso.Registry, key)
        Tenant.close!(tenant)
      end
    end)
  end

  test "a removed provider can answer in flight before commit and its breaker then retires" do
    with_fleets(["previous", "replacement"], fn [previous, replacement] ->
      token = make_ref()
      Fleet.script(previous, @method, [], {:hold, token})
      Fleet.script(replacement, @method, [], {:answer, "0x2"})
      tenant = Tenant.open!([previous])
      id = Catalog.lookup_instance_id(tenant.profile, @chain, previous.name)
      worker = GenServer.whereis(CircuitBreaker.via_name({id, :http}))
      ref = Process.monitor(worker)
      request = Task.async(fn -> Rpc.call(tenant, @method) end)

      try do
        assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 5_000

        at_publication(
          fn owner, barrier, reload ->
            assert Process.alive?(worker)
            assert :ok = Fleet.release(previous, token, {:answer, "0x1"})
            assert %{status: 200, body: %{"result" => "0x1"}} = Task.await(request)
            send(owner, {:catalog_publication_continue, barrier, :before_pointer_swap})
            assert tenant == Task.await(reload)
            assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000
            assert_result(tenant, "0x2")
          end,
          fn -> Tenant.replace!(tenant, [replacement], []) end
        )
      after
        Task.shutdown(request, :brutal_kill)
        Tenant.close!(tenant)
      end
    end)
  end

  test "concurrent runtime edits each publish a generation and keep both providers" do
    with_fleets(["previous", "added-a", "added-b"], fn [previous, first, second] ->
      Fleet.script(previous, @method, [], {:answer, "0x1"})
      Fleet.script(first, @method, [], {:answer, "0x2"})
      Fleet.script(second, @method, [], {:answer, "0x3"})
      tenant = Tenant.open!([previous])
      generation = ConfigStore.route_generation()

      try do
        at_publication(
          fn owner, barrier, editing ->
            other = Task.async(fn -> add(tenant, second) end)

            try do
              assert ConfigStore.route_generation() == generation
              assert Catalog.active_generation() == generation

              assert {:error, :not_found} =
                       ConfigStore.get_provider(tenant.profile, @chain, first.name)

              refute Catalog.lookup_instance_id(tenant.profile, @chain, first.name)
              assert_result(tenant, "0x1")
              Application.delete_env(:lasso, :catalog_publication_barrier)
              send(owner, {:catalog_publication_continue, barrier, :before_pointer_swap})
              assert :ok == Task.await(editing)
              assert :ok == Task.await(other)
              assert ConfigStore.route_generation() == generation + 2
              assert_result(pinned(tenant, first), "0x2")
              assert_result(pinned(tenant, second), "0x3")
            after
              Task.shutdown(other, :brutal_kill)
            end
          end,
          fn -> add(tenant, first) end
        )
      after
        Tenant.close!(tenant)
      end
    end)
  end

  defp at_publication(check, operation) do
    ref = make_ref()
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})
    task = Task.async(operation)
    owner = Process.whereis(Catalog.Owner)

    try do
      for phase <- [:after_catalog_populate, :after_control_populate] do
        assert_receive {:catalog_publication_phase, ^owner, ^ref, ^phase, _}, 5_000
        send(owner, {:catalog_publication_continue, ref, phase})
      end

      assert_receive {:catalog_publication_phase, ^owner, ^ref, :before_pointer_swap, _}, 5_000
      check.(owner, ref, task)
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(owner, {:catalog_publication_continue, ref, phase})

      Task.shutdown(task, :brutal_kill)
    end
  end

  defp add(tenant, fleet) do
    ConfigStore.register_provider_runtime(tenant.profile, @chain, %{
      id: fleet.name,
      name: fleet.name,
      url: fleet.url,
      priority: if(String.contains?(fleet.name, "added-a"), do: 2, else: 3),
      background_observations: false,
      subscribe_new_heads: false
    })
  end

  defp await_supervisor_call(supervisor) do
    Settle.await("reload reached the suspended instance supervisor", fn ->
      {:messages, messages} = Process.info(supervisor, :messages)

      if Enum.any?(messages, &match?({:"$gen_call", _, :which_children}, &1)),
        do: {:ok, :held}
    end)
  end

  defp offline_secondary do
    %{
      id: "offline-secondary",
      name: "Offline secondary",
      ws_url: "ws://127.0.0.1:#{free_port()}",
      priority: 2
    }
  end

  defp free_port do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  defp with_fleets(names, run) do
    fleets = Enum.map(names, &Fleet.start!(self(), "#{&1}-reload-#{Unique.integer()}"))

    try do
      run.(fleets)
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp pinned(tenant, provider) do
    %{rpc_url: tenant.rpc_url <> "?" <> URI.encode_query(provider_override: provider.name)}
  end

  defp assert_result(tenant, result) do
    assert %{status: 200, body: %{"result" => ^result}} = Rpc.call(tenant, @method)
  end

  defp stream_requests(tenant) do
    assert %{status: 200, body: %{"result" => result}} = Rpc.call(tenant, @method)
    assert result in ["0x1", "0x2"]

    receive do
      :stop -> :ok
    after
      0 -> stream_requests(tenant)
    end
  end
end
