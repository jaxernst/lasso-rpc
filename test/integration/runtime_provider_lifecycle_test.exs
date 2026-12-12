defmodule Lasso.Integration.RuntimeProviderLifecycleTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Lasso.Testing.ChainHelper
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers
  alias Lasso.Providers.{Catalog, InstanceSupervisor}
  alias Lasso.RPC.TransportRegistry
  alias Lasso.Test.Harness.{Fleet, Rpc}

  test "a provider edit waits for its stalled worker while the previous provider serves" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "start-stall-#{suffix}"
    previous = Fleet.start!(self(), "previous-#{suffix}")
    replacement = Fleet.start!(self(), "replacement-#{suffix}")
    method = "eth_gasPrice"
    Fleet.script(previous, method, [], {:answer, "0x1"})
    Fleet.script(replacement, method, [], {:answer, "0x2"})
    port = LassoWeb.Endpoint.config(:http)[:port]
    rpc = %{rpc_url: "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain_id}"}

    original_client = Application.fetch_env!(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, original_client)
      ChainHelper.remove_chain("public", chain_id)
    end)

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               providers: [
                 %{
                   id: provider_id,
                   name: provider_id,
                   url: previous.url,
                   background_observations: false
                 }
               ]
             })

    assert %{body: %{"result" => "0x1"}} = Rpc.call(rpc, method)

    test = self()
    gate = make_ref()
    url = replacement.url
    :ok = :meck.new(InstanceSupervisor, [:passthrough])

    :ok =
      :meck.expect(InstanceSupervisor, :init, fn
        {_, %{url: ^url}} = args ->
          send(test, {:starting_replacement, self()})

          receive do
            ^gate -> :meck.passthrough([args])
          after
            10_000 -> exit(:test_start_gate_timeout)
          end

        args ->
          :meck.passthrough([args])
      end)

    try do
      edit = Task.async(fn -> Providers.update_provider(chain_id, provider_id, %{url: url}) end)

      assert_receive {:starting_replacement, worker}, 5_000

      try do
        assert Task.yield(edit, 3_200) == nil
        assert %{body: %{"result" => "0x1"}} = Rpc.call(rpc, method)
      after
        send(worker, gate)
      end

      assert :ok = Task.await(edit)
      assert {:ok, %{url: ^url}} = ConfigStore.get_provider("public", chain_id, provider_id)
      assert %{body: %{"result" => "0x2"}} = Rpc.call(rpc, method)
      assert Enum.count(Fleet.drain(previous), &(&1.request["method"] == method)) == 2
      assert Enum.count(Fleet.drain(replacement), &(&1.request["method"] == method)) == 1
    after
      :meck.unload(InstanceSupervisor)
    end
  end

  test "replacement waits for the removed provider's channels to close" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "lifecycle-#{suffix}"

    provider = %{
      id: provider_id,
      name: provider_id,
      url: "http://127.0.0.1:1/#{suffix}",
      __mock__: true
    }

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               display_name: "Lifecycle test",
               providers: []
             })

    on_exit(fn ->
      Providers.remove_provider(chain_id, provider_id)
      ChainHelper.remove_chain("public", chain_id)
    end)

    assert {:ok, ^provider_id} = Providers.add_provider(chain_id, provider, validate: false)

    registry = GenServer.whereis(TransportRegistry.via_name("public", chain_id))
    assert is_pid(registry)
    :sys.suspend(registry)
    on_exit(fn -> if Process.alive?(registry), do: :sys.resume(registry) end)

    removal = Task.async(fn -> Providers.remove_provider(chain_id, provider_id) end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      ConfigStore.get_provider("public", chain_id, provider_id) == {:error, :not_found}
    end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Catalog.lookup_instance_id("public", chain_id, provider_id) == nil
    end)

    addition = Task.async(fn -> Providers.add_provider(chain_id, provider, validate: false) end)
    assert Task.yield(addition, 100) == nil
    assert ConfigStore.get_provider("public", chain_id, provider_id) == {:error, :not_found}

    :sys.resume(registry)
    assert :ok = Task.await(removal, 7_000)
    assert {:ok, ^provider_id} = Task.await(addition, 7_000)
    assert {:ok, _provider} = ConfigStore.get_provider("public", chain_id, provider_id)
  end

  test "timed-out channel cleanup survives ConfigStore restart" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "restart-cleanup-#{suffix}"

    provider = %{
      id: provider_id,
      name: provider_id,
      url: "http://127.0.0.1:1/#{suffix}"
    }

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               display_name: "Cleanup restart test",
               providers: []
             })

    on_exit(fn ->
      Providers.remove_provider(chain_id, provider_id)
      ChainHelper.remove_chain("public", chain_id)
    end)

    assert {:ok, ^provider_id} = Providers.add_provider(chain_id, provider, validate: false)
    instance_id = Catalog.lookup_instance_id("public", chain_id, provider_id)
    assert is_binary(instance_id)
    old_generation = ConfigStore.route_generation()

    registry = GenServer.whereis(TransportRegistry.via_name("public", chain_id))
    :sys.suspend(registry)
    on_exit(fn -> if Process.alive?(registry), do: :sys.resume(registry) end)

    assert {:error, {:runtime_reconcile_pending, _}} =
             Providers.remove_provider(chain_id, provider_id)

    cleanup_key = {"public", chain_id, provider_id, instance_id}

    assert [{^cleanup_key, ^old_generation, _socket}] =
             :ets.lookup(:lasso_runtime_provider_cleanup, cleanup_key)

    assert Catalog.lookup_instance_id("public", chain_id, provider_id) == nil

    old_store = Process.whereis(ConfigStore)
    Process.exit(old_store, :kill)

    Lasso.Test.Eventually.assert_eventually(fn ->
      restarted = Process.whereis(ConfigStore)
      is_pid(restarted) and restarted != old_store
    end)

    :sys.resume(registry)

    Lasso.Test.Eventually.assert_eventually(
      fn -> :ets.lookup(:lasso_runtime_provider_cleanup, cleanup_key) == [] end,
      timeout: 10_000
    )

    assert {:ok, ^provider_id} = Providers.add_provider(chain_id, provider, validate: false)
    assert {:ok, _provider} = ConfigStore.get_provider("public", chain_id, provider_id)

    assert {:ok, replacement} =
             TransportRegistry.get_channel("public", chain_id, provider_id, :http)

    assert replacement.route_generation > old_generation

    assert :ok =
             TransportRegistry.close_channel_sync(
               "public",
               chain_id,
               provider_id,
               :http,
               old_generation
             )

    assert {:ok, after_cleanup} =
             TransportRegistry.get_channel("public", chain_id, provider_id, :http)

    assert after_cleanup.raw_channel == replacement.raw_channel
  end

  test "failed replacement preparation leaves the original provider configured" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "update-timeout-#{suffix}"
    old_url = "http://127.0.0.1:1/#{suffix}"
    new_url = "http://127.0.0.1:2/#{suffix}"

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               display_name: "Update timeout test",
               providers: []
             })

    on_exit(fn ->
      Providers.remove_provider(chain_id, provider_id)
      ChainHelper.remove_chain("public", chain_id)
    end)

    assert {:ok, ^provider_id} =
             Providers.add_provider(
               chain_id,
               %{id: provider_id, name: provider_id, url: old_url, __mock__: true},
               validate: false
             )

    instance_id = Catalog.lookup_instance_id("public", chain_id, provider_id)
    replacement = Lasso.Providers.InstanceId.derive(chain_id, %{url: new_url})
    {:via, Registry, {Lasso.Registry, key}} = CircuitBreaker.via_name({replacement, :http})
    assert {:ok, _} = Registry.register(Lasso.Registry, key, nil)

    try do
      assert {:error, {:provider_start_failed, ^replacement, _}} =
               Providers.update_provider(chain_id, provider_id, %{url: new_url})

      assert {:ok, %{url: ^old_url}} = ConfigStore.get_provider("public", chain_id, provider_id)
      assert Catalog.lookup_instance_id("public", chain_id, provider_id) == instance_id
    after
      Registry.unregister(Lasso.Registry, key)
    end

    assert :ok = Providers.update_provider(chain_id, provider_id, %{url: new_url})
    assert {:ok, %{url: ^new_url}} = ConfigStore.get_provider("public", chain_id, provider_id)
  end

  test "whole-profile publication cannot let old cleanup close its replacement" do
    suffix = System.unique_integer([:positive])
    profile = "publication-#{suffix}"
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "publication-provider-#{suffix}"

    spec = %{
      scope: :system,
      profile_id: profile,
      slug: profile,
      name: profile,
      rps_limit: 100,
      burst_limit: 100,
      unlisted: true,
      chains: %{}
    }

    assert :ok = ConfigStore.inject_profile(spec)
    assert :ok = Lasso.Testing.ChainHelper.ensure_chain_exists(chain_id, profile: profile)

    assert {:ok, ^provider_id} =
             Providers.add_provider(
               profile,
               chain_id,
               %{
                 id: provider_id,
                 name: provider_id,
                 url: "http://127.0.0.1:1/#{suffix}",
                 __mock__: true
               },
               validate: false
             )

    assert {:ok, old_chain} = ConfigStore.get_chain(profile, chain_id)
    old_generation = ConfigStore.route_generation()
    registry = GenServer.whereis(TransportRegistry.via_name(profile, chain_id))

    on_exit(fn ->
      if Process.alive?(registry), do: :sys.resume(registry)
      ConfigStore.remove_profile(profile)
    end)

    :sys.suspend(registry)

    assert {:error, {:runtime_reconcile_pending, _}} =
             Providers.remove_provider(profile, chain_id, provider_id)

    :sys.resume(registry)
    assert :ok = ConfigStore.update_profile(%{spec | chains: %{"runtime" => old_chain}})
    assert ConfigStore.route_generation() > old_generation
    assert {:ok, _provider} = ConfigStore.get_provider(profile, chain_id, provider_id)

    assert {:ok, replacement} =
             TransportRegistry.get_channel(profile, chain_id, provider_id, :http)

    assert replacement.route_generation > old_generation

    assert :ok =
             TransportRegistry.close_channel_sync(
               profile,
               chain_id,
               provider_id,
               :http,
               old_generation
             )

    assert {:ok, after_cleanup} =
             TransportRegistry.get_channel(profile, chain_id, provider_id, :http)

    assert after_cleanup.raw_channel == replacement.raw_channel
  end

  test "a stalled instance supervisor does not lose final-reference cleanup" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    removed_id = "removed-#{suffix}"
    survivors = for n <- 1..2, do: "survivor-#{n}-#{suffix}"

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               display_name: "Supervisor recovery test",
               providers: []
             })

    on_exit(fn ->
      Providers.remove_provider(chain_id, removed_id)
      Enum.each(survivors, &Providers.remove_provider(chain_id, &1))
      ChainHelper.remove_chain("public", chain_id)
    end)

    for {provider_id, n} <- Enum.with_index([removed_id | survivors], 1) do
      assert {:ok, ^provider_id} =
               Providers.add_provider(
                 chain_id,
                 %{
                   id: provider_id,
                   name: provider_id,
                   url: "http://127.0.0.1:#{n}/#{suffix}"
                 },
                 validate: false
               )
    end

    instance_id = Catalog.lookup_instance_id("public", chain_id, removed_id)
    assert is_pid(GenServer.whereis(InstanceSupervisor.via_name(instance_id)))
    supervisor = Process.whereis(Lasso.Providers.InstanceDynamicSupervisor)
    publisher = Process.whereis(Catalog.Owner)
    ref = make_ref()
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})

    removal = Task.async(fn -> Providers.remove_provider(chain_id, removed_id) end)

    try do
      for phase <- [:after_catalog_populate, :after_control_populate] do
        assert_receive {:catalog_publication_phase, ^publisher, ^ref, ^phase, _}, 5_000
        send(publisher, {:catalog_publication_continue, ref, phase})
      end

      assert_receive {:catalog_publication_phase, ^publisher, ^ref, :before_pointer_swap, _},
                     5_000

      assert :ok = :sys.suspend(supervisor)
      send(publisher, {:catalog_publication_continue, ref, :before_pointer_swap})

      assert :ok = Task.await(removal, 7_000)
      assert ConfigStore.get_provider("public", chain_id, removed_id) == {:error, :not_found}
      assert ConfigStore.status().runtime_reconcile_pending
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(publisher, {:catalog_publication_continue, ref, phase})

      :sys.resume(supervisor)
      Task.shutdown(removal, :brutal_kill)
    end

    Lasso.Test.Eventually.assert_eventually(
      fn -> GenServer.whereis(InstanceSupervisor.via_name(instance_id)) == nil end,
      timeout: 10_000
    )
  end

  test "Publisher recovery retires a shared alias without stopping the surviving instance" do
    suffix = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(suffix, 90_000_000)
    provider_id = "alias-recovery-#{suffix}"
    other_profile = "alias-survivor-#{suffix}"

    spec = %{
      scope: :system,
      profile_id: other_profile,
      slug: other_profile,
      name: other_profile,
      rps_limit: 100,
      burst_limit: 100,
      unlisted: true,
      chains: %{}
    }

    assert :ok = ConfigStore.inject_profile(spec)
    assert :ok = Lasso.Testing.ChainHelper.ensure_chain_exists(chain_id, profile: other_profile)

    assert :ok =
             ChainHelper.put_chain("public", chain_id, %{
               display_name: "Alias recovery test",
               providers: []
             })

    on_exit(fn ->
      # The compatibility caller can still be restarting after its Publisher call exited.
      Lasso.Test.Eventually.assert_eventually(fn ->
        try do
          ConfigStore.remove_profile(other_profile) in [:ok, {:error, :profile_not_found}]
        catch
          :exit, _ -> false
        end
      end)

      ChainHelper.remove_chain("public", chain_id)
    end)

    provider = %{
      id: provider_id,
      name: provider_id,
      url: "http://127.0.0.1:1/#{suffix}",
      __mock__: true
    }

    assert {:ok, ^provider_id} = Providers.add_provider(chain_id, provider, validate: false)

    assert {:ok, ^provider_id} =
             Providers.add_provider(other_profile, chain_id, provider, validate: false)

    instance_id = Catalog.lookup_instance_id("public", chain_id, provider_id)
    assert Catalog.lookup_instance_id(other_profile, chain_id, provider_id) == instance_id

    worker = GenServer.whereis(InstanceSupervisor.via_name(instance_id))
    assert is_pid(worker)

    barrier_ref = make_ref()
    Application.put_env(:lasso, :runtime_provider_removal_barrier, {self(), barrier_ref})
    on_exit(fn -> Application.delete_env(:lasso, :runtime_provider_removal_barrier) end)

    {_remover, remover_ref} =
      spawn_monitor(fn -> Providers.remove_provider(chain_id, provider_id) end)

    assert_receive {:runtime_provider_removal_published, publisher, ^barrier_ref}, 5_000
    assert ConfigStore.get_provider("public", chain_id, provider_id) == {:error, :not_found}
    assert Catalog.get_instance_refs(instance_id) == [other_profile]

    assert {{"public", chain_id, provider_id, instance_id}, _, _} =
             Enum.find(Lasso.Fleet.Runtime.pending_cleanups(), fn {key, _, _} ->
               key == {"public", chain_id, provider_id, instance_id}
             end)

    Application.delete_env(:lasso, :runtime_provider_removal_barrier)
    Process.exit(publisher, :kill)
    assert_receive {:DOWN, ^remover_ref, :process, _pid, _reason}, 5_000

    Lasso.Test.Eventually.assert_eventually(fn ->
      restarted = Process.whereis(Catalog.Owner)
      is_pid(restarted) and restarted != publisher
    end)

    Lasso.Test.Eventually.assert_eventually(fn ->
      Enum.all?(Lasso.Fleet.Runtime.pending_cleanups(), fn {key, _, _} ->
        key != {"public", chain_id, provider_id, instance_id}
      end)
    end)

    assert GenServer.whereis(InstanceSupervisor.via_name(instance_id)) == worker
    assert Catalog.get_instance_refs(instance_id) == [other_profile]
  end
end
