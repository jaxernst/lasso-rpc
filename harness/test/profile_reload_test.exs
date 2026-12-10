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
