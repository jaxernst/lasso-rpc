defmodule Lasso.Config.ConfigStoreAtomicSwapTest do
  @moduledoc """
  Concurrency guards for ConfigStore atomic reload and single-profile inject
  semantics. Readers must observe either the old complete snapshot or the new
  complete snapshot, never a partially populated ETS table.
  """

  use ExUnit.Case, async: false

  alias Lasso.Testing.ChainHelper
  alias Lasso.Config.{ChainConfig, ConfigStore, ProfileId}
  alias Lasso.Config.ChainConfig.{Monitoring, Provider, Websocket, WebsocketFailover}

  @reads 200

  test "route generation is read from the published snapshot without ETS" do
    traced = :erlang.trace_pattern({:ets, :lookup, 2}, true, [:local])
    assert traced > 0
    assert :erlang.trace(self(), true, [:call]) == 1

    try do
      assert is_integer(ConfigStore.route_generation())
      owner = self()
      delivered = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, ^owner, ^delivered}
      refute_received {:trace, _, :call, {:ets, :lookup, _args}}
    after
      :erlang.trace(self(), false, [:all])
      :erlang.trace_pattern({:ets, :lookup, 2}, false, [:local])
    end
  end

  defmodule AnsweredBackend do
    # The test answers every load: a reload's runs in the config store, a retry's in its own task.
    def load_all(owner) do
      send(owner, {:load, self()})

      receive do
        {:loaded, result} -> result
      after
        2_000 -> {:error, :unanswered}
      end
    end
  end

  describe "a retry after a failed reload" do
    setup :answer_loads

    @tag retry_interval_ms: 50
    test "cannot overwrite runtime mutations made while it loads", ctx do
      chain_id = 876_543_210
      on_exit(fn -> ChainHelper.remove_chain("public", chain_id) end)
      retry = start_retry(ctx)

      assert :ok =
               ChainHelper.put_chain("public", chain_id, %{
                 display_name: "Retry-Safe Runtime Chain",
                 url_aliases: ["retry-safe-runtime"],
                 providers: []
               })

      finish_retry(retry, ctx.stale)
      assert {:ok, _chain} = ConfigStore.get_chain("public", chain_id)
    end

    @tag retry_interval_ms: 500
    test "never starts once a reload succeeds", ctx do
      fail_reload(ctx)
      succeed_reload(ctx)
      refute_receive {:load, _loader}, 1_000
    end

    @tag retry_interval_ms: 500
    test "never starts when it fell due during the reload that succeeds", ctx do
      fail_reload(ctx)
      reload = start_reload(ctx)
      Process.sleep(700)
      send(ctx.store, {:loaded, ctx.current})
      assert :ok = Task.await(reload)
      refute_receive {:load, _loader}, 1_000
    end

    @tag retry_interval_ms: 50
    test "is the last one when it fails after a reload succeeds", ctx do
      retry = start_retry(ctx)
      succeed_reload(ctx)
      finish_retry(retry, {:error, :unavailable})
      refute_receive {:load, _loader}, 500
    end

    @tag retry_interval_ms: 50
    test "publishes nothing when it finishes after a reload succeeds", ctx do
      retry = start_retry(ctx)
      succeed_reload(ctx)
      finish_retry(retry, ctx.stale)
      assert {:ok, _profile} = ConfigStore.get_profile("public")
    end

    @tag retry_interval_ms: 50
    test "publishes nothing when it finishes during the reload that succeeds", ctx do
      retry = start_retry(ctx)
      reload = start_reload(ctx)
      end_retry_task(retry, ctx.stale)
      send(ctx.store, {:loaded, ctx.current})
      assert :ok = Task.await(reload)
      ConfigStore.status()
      assert {:ok, _profile} = ConfigStore.get_profile("public")
      assert Process.whereis(ConfigStore) == ctx.store
    end
  end

  test "concurrent readers never observe a missing system profile across reload" do
    # The file backend serves `public` and `testnet` from
    # `test/support/profiles/`. Both should be present in every
    # snapshot ConfigStore publishes.
    expected = ["public", "testnet"]

    parent = self()

    reader =
      Task.async(fn ->
        observed =
          Enum.map(1..@reads, fn _ ->
            for slug <- expected do
              case ConfigStore.resolve(:system, slug) do
                {:ok, profile_id} -> {slug, ConfigStore.get_profile(profile_id)}
                {:error, _} = err -> {slug, err}
              end
            end
          end)

        send(parent, {:done, observed})
      end)

    # Hammer reload while the reader runs.
    Enum.each(1..10, fn _ -> :ok = ConfigStore.reload() end)

    Task.await(reader, 5_000)
    receive do: ({:done, observed} -> assert_no_partial_snapshot(observed))
  end

  defp assert_no_partial_snapshot(observed) do
    for round <- observed, {slug, get_result} <- round do
      assert {:ok, %{slug: ^slug}} = get_result,
             "resolve+get_profile returned #{inspect(get_result)} for #{slug} mid-reload"
    end
  end

  @tag timeout: 10_000
  test "single-profile inject publishes meta + chains + resolve atomically" do
    # The bug class this defends against: `store_profile/2` writing the
    # three rows as separate `:ets.insert/2` calls. A reader between
    # them could observe meta+chains without the resolve entry, or
    # resolve+meta without chains. Batched into a single `:ets.insert(t,
    # [tup1, tup2, tup3])` it cannot.
    slug = "inject_atomic_#{:rand.uniform(999_999_999)}"
    chain = "test_chain_inject_atomic"
    chain_id = 987_654

    spec = %{
      scope: :system,
      profile_id: ProfileId.for_system(slug),
      slug: slug,
      name: "atomic-inject-#{slug}",
      rps_limit: 100,
      burst_limit: 200,
      unlisted: true,
      chains: %{chain => build_chain(slug, chain, chain_id: chain_id)}
    }

    on_exit(fn -> ConfigStore.remove_profile(spec.profile_id) end)

    parent = self()

    reader =
      Task.async(fn ->
        observed =
          for _ <- 1..@reads do
            case ConfigStore.resolve(:system, slug) do
              {:ok, profile_id} ->
                {ConfigStore.get_profile(profile_id), ConfigStore.get_chain(profile_id, chain)}

              {:error, :not_found} ->
                :pre_publish
            end
          end

        send(parent, {:done, observed})
      end)

    # Hammer inject_profile + remove_profile to maximize the chance of a
    # reader landing inside the write window. Each cycle exercises a
    # full rebuild_shared_infrastructure, so we keep the count modest;
    # the reader runs many more iterations against this writer.
    Enum.each(1..10, fn _ ->
      :ok = ConfigStore.inject_profile(spec)
      :ok = ConfigStore.remove_profile(spec.profile_id)
    end)

    Task.await(reader, 5_000)

    receive do
      {:done, observed} ->
        for result <- observed do
          case result do
            :pre_publish ->
              :ok

            {{:ok, %{slug: ^slug}}, {:ok, %ChainConfig{display_name: ^chain}}} ->
              :ok

            other ->
              flunk(
                "Partial snapshot during inject: #{inspect(other)} — expected either :pre_publish " <>
                  "(resolve = :not_found) or both meta + chain present together"
              )
          end
        end
    end
  end

  test "lookup_chain_id_in_profile honors stored URL aliases" do
    slug = "alias_profile_#{:rand.uniform(999_999_999)}"
    profile_id = ProfileId.for_system(slug)
    chain_slug = "my-stable-chain-slug"
    chain_id = 424_242

    spec = %{
      scope: :system,
      profile_id: profile_id,
      slug: slug,
      name: "alias-profile",
      rps_limit: 100,
      burst_limit: 200,
      unlisted: true,
      chains: %{chain_slug => build_chain(slug, chain_slug, chain_id: chain_id)}
    }

    on_exit(fn -> ConfigStore.remove_profile(profile_id) end)

    assert :ok = ConfigStore.inject_profile(spec)
    assert {:ok, ^chain_id} = ConfigStore.lookup_chain_id_in_profile(profile_id, chain_slug)

    assert {:ok, %ChainConfig{chain_id: ^chain_id}} =
             ConfigStore.get_chain(profile_id, chain_slug)
  end

  test "ConfigStore and Publisher restarts retain a readable committed snapshot" do
    slug = "owner-restart-#{:rand.uniform(999_999_999)}"
    chain_id = 799_999
    spec = alias_spec(slug, chain_id, "owner-restart-chain")

    on_exit(fn -> ConfigStore.remove_profile(spec.profile_id) end)

    assert :ok = ConfigStore.inject_profile(spec)
    assert {:ok, profile_id} = ConfigStore.resolve(:system, slug)
    assert {:ok, profile} = ConfigStore.get_profile(profile_id)
    assert {:ok, %ChainConfig{}} = ConfigStore.get_chain(profile_id, chain_id)

    config_store = Process.whereis(ConfigStore)
    config_monitor = Process.monitor(config_store)
    Process.exit(config_store, :kill)
    assert_receive {:DOWN, ^config_monitor, :process, ^config_store, :killed}, 1_000

    assert eventually(fn -> Process.whereis(ConfigStore) not in [nil, config_store] end)
    assert {:ok, ^profile} = ConfigStore.get_profile(profile_id)

    assert :ok =
             ConfigStore.register_provider_runtime(profile_id, chain_id, %{
               id: "runtime-provider",
               name: "Runtime Provider",
               url: "https://runtime.example",
               priority: 10
             })

    assert {:ok, chain_with_runtime_provider} = ConfigStore.get_chain(profile_id, chain_id)
    assert Enum.any?(chain_with_runtime_provider.providers, &(&1.id == "runtime-provider"))

    owner = Process.whereis(Lasso.Providers.Catalog.Owner)
    owner_monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :killed}, 1_000

    assert eventually(fn ->
             Process.whereis(Lasso.Providers.Catalog.Owner) not in [nil, owner]
           end)

    assert eventually(fn -> ConfigStore.get_profile(profile_id) == {:ok, profile} end)
    assert {:ok, ^profile_id} = ConfigStore.resolve(:system, slug)

    assert eventually(fn ->
             ConfigStore.get_chain(profile_id, chain_id) == {:ok, chain_with_runtime_provider}
           end)

    assert :ok = ConfigStore.reload()
  end

  test "configured aliases are profile-local and decimal collisions retain the last-good snapshot" do
    first = alias_spec("alias-a", 700_001, "shared-alias")
    second = alias_spec("alias-b", 700_002, "shared-alias")

    on_exit(fn ->
      ConfigStore.remove_profile(first.profile_id)
      ConfigStore.remove_profile(second.profile_id)
    end)

    assert :ok = ConfigStore.inject_profile(first)
    assert :ok = ConfigStore.inject_profile(second)

    assert {:ok, 700_001} =
             ConfigStore.lookup_chain_id_in_profile(first.profile_id, "shared-alias")

    assert {:ok, 700_002} =
             ConfigStore.lookup_chain_id_in_profile(second.profile_id, "shared-alias")

    original_state = :sys.get_state(ConfigStore)
    original_specs = Application.get_env(:lasso, :config_store_invalid_chain_specs)

    on_exit(fn ->
      TestHelper.restore_config_store_backend(original_state)
      Application.put_env(:lasso, :config_store_invalid_chain_specs, original_specs)
    end)

    invalid = %{
      first
      | profile_id: "collision",
        slug: "collision",
        chains: %{
          "one" => build_chain("collision", "one", chain_id: 1),
          "other" => %{build_chain("collision", "other", chain_id: 2) | url_aliases: ["1"]}
        }
    }

    assert {:error, {:chain_alias_collides_with_chain_id, 2, "1"}} =
             ConfigStore.inject_profile(invalid)

    assert {:ok, 700_001} =
             ConfigStore.lookup_chain_id_in_profile(first.profile_id, "shared-alias")

    Application.put_env(:lasso, :config_store_invalid_chain_specs, [invalid])

    :sys.replace_state(ConfigStore, fn state ->
      %{
        state
        | backend_module: Lasso.Config.ConfigStoreAtomicSwapTest.InvalidChainBackend,
          backend_state: nil
      }
    end)

    assert {:error, {:chain_alias_collides_with_chain_id, 2, "1"}} = ConfigStore.reload()

    assert {:ok, 700_001} =
             ConfigStore.lookup_chain_id_in_profile(first.profile_id, "shared-alias")
  end

  test "restoring a backend fixture does not resurrect completed runtime reconciliation" do
    original_state = :sys.get_state(ConfigStore)
    on_exit(fn -> TestHelper.restore_config_store_backend(original_state) end)

    pending = Lasso.Fleet.Publisher.recovery_pending?()
    restored = TestHelper.restore_config_store_backend(original_state)

    assert Lasso.Fleet.Publisher.recovery_pending?() == pending
    assert restored.backend_module == original_state.backend_module
  end

  test "restoring a backend fixture cancels its scheduled reload retry" do
    original_state = :sys.get_state(ConfigStore)
    original_specs = Application.get_env(:lasso, :config_store_invalid_chain_specs)

    on_exit(fn ->
      TestHelper.restore_config_store_backend(original_state)
      Application.put_env(:lasso, :config_store_invalid_chain_specs, original_specs)
    end)

    Application.put_env(:lasso, :config_store_invalid_chain_specs, [invalid_spec(nil)])

    :sys.replace_state(ConfigStore, fn state ->
      %{
        state
        | backend_module: Lasso.Config.ConfigStoreAtomicSwapTest.InvalidChainBackend,
          backend_state: nil
      }
    end)

    assert {:error, :invalid_chain_id} = ConfigStore.reload()
    retry_timer = :sys.get_state(ConfigStore).retry_timer
    assert is_reference(retry_timer)
    assert is_integer(Process.read_timer(retry_timer))

    TestHelper.restore_config_store_backend(original_state)

    assert Process.read_timer(retry_timer) == false
    assert :sys.get_state(ConfigStore).retry_timer == original_state.retry_timer
  end

  test "invalid chain IDs leave the last good snapshot active" do
    original_state = :sys.get_state(ConfigStore)
    original_specs = Application.get_env(:lasso, :config_store_invalid_chain_specs)

    on_exit(fn ->
      TestHelper.restore_config_store_backend(original_state)
      Application.put_env(:lasso, :config_store_invalid_chain_specs, original_specs)
    end)

    assert {:ok, profile_id} = ConfigStore.resolve(:system, "public")

    for {chain_id, expected_error} <- [
          {nil, :invalid_chain_id},
          {0, :invalid_chain_id},
          {"1", :invalid_chain_id}
        ] do
      Application.put_env(:lasso, :config_store_invalid_chain_specs, [invalid_spec(chain_id)])

      :sys.replace_state(ConfigStore, fn state ->
        %{
          state
          | backend_module: Lasso.Config.ConfigStoreAtomicSwapTest.InvalidChainBackend,
            backend_state: nil
        }
      end)

      assert {:error, ^expected_error} = ConfigStore.reload()
      assert {:ok, ^profile_id} = ConfigStore.resolve(:system, "public")
    end

    duplicate = %{
      invalid_spec(1)
      | chains: %{
          "one" => build_chain("invalid", "one", chain_id: 1),
          "two" => build_chain("invalid", "two", chain_id: 1)
        }
    }

    Application.put_env(:lasso, :config_store_invalid_chain_specs, [duplicate])

    :sys.replace_state(ConfigStore, fn state ->
      %{
        state
        | backend_module: Lasso.Config.ConfigStoreAtomicSwapTest.InvalidChainBackend,
          backend_state: nil
      }
    end)

    assert {:error, :duplicate_chain_id} = ConfigStore.reload()
    assert {:ok, ^profile_id} = ConfigStore.resolve(:system, "public")
  end

  defp alias_spec(slug, chain_id, alias_name) do
    %{
      scope: :system,
      profile_id: slug,
      slug: slug,
      name: slug,
      rps_limit: 100,
      burst_limit: 200,
      unlisted: true,
      chains: %{alias_name => build_chain(slug, alias_name, chain_id: chain_id)}
    }
  end

  defp invalid_spec(chain_id) do
    %{
      scope: :system,
      profile_id: "invalid",
      slug: "invalid",
      name: "Invalid",
      rps_limit: 1,
      burst_limit: 1,
      chains: %{"invalid" => build_chain("invalid", "invalid", chain_id: chain_id)}
    }
  end

  # `current` is the configuration already loaded; `stale` lacks its `public` profile.
  defp answer_loads(ctx) do
    alias Lasso.Config.Backend.File, as: FileBackend

    {:ok, backend_state} =
      FileBackend.init(
        profiles_dir: "test/support/profiles",
        legacy_config_path: "test/support/chains.yml"
      )

    {:ok, specs} = FileBackend.load_all(backend_state)
    original_state = :sys.get_state(ConfigStore)
    owner = self()
    on_exit(fn -> TestHelper.restore_config_store_backend(original_state) end)

    :sys.replace_state(ConfigStore, fn state ->
      %{
        state
        | backend_module: AnsweredBackend,
          backend_state: owner,
          retry_interval_ms: ctx.retry_interval_ms
      }
    end)

    %{
      store: Process.whereis(ConfigStore),
      current: {:ok, specs},
      stale: {:ok, Enum.reject(specs, &(&1.profile_id == "public"))}
    }
  end

  defp start_reload(%{store: store}) do
    reload = Task.async(&ConfigStore.reload/0)
    assert_receive {:load, ^store}, 1_000
    reload
  end

  defp succeed_reload(ctx) do
    reload = start_reload(ctx)
    send(ctx.store, {:loaded, ctx.current})
    assert :ok = Task.await(reload)
  end

  defp fail_reload(ctx) do
    reload = start_reload(ctx)
    send(ctx.store, {:loaded, {:error, :unavailable}})
    assert {:error, :unavailable} = Task.await(reload)
  end

  defp start_retry(ctx) do
    fail_reload(ctx)
    assert_receive {:load, retry}, 1_000
    assert retry != ctx.store
    retry
  end

  # The store has handled the retry's result once it answers a call made after the task ended.
  defp finish_retry(retry, result) do
    end_retry_task(retry, result)
    ConfigStore.status()
  end

  defp end_retry_task(retry, result) do
    monitor = Process.monitor(retry)
    send(retry, {:loaded, result})
    assert_receive {:DOWN, ^monitor, :process, ^retry, :normal}, 1_000
  end

  defp eventually(fun, attempts \\ 20)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(25)
      eventually(fun, attempts - 1)
    end
  end

  defp build_chain(slug, name, opts) do
    chain_id = Keyword.get(opts, :chain_id)

    %ChainConfig{
      display_name: name,
      chain_id: chain_id,
      url_aliases: [name],
      block_time_ms: 12_000,
      providers: [
        %Provider{
          id: "p1",
          name: "p1",
          priority: 100,
          url: "https://example.invalid/#{slug}/#{name}/p1",
          ws_url: nil,
          capabilities: nil,
          subscribe_new_heads: false,
          archival: false
        }
      ],
      monitoring: %Monitoring{probe_interval_ms: 60_000, lag_alert_threshold_blocks: 5},
      websocket: %Websocket{
        subscribe_new_heads: false,
        new_heads_timeout_ms: 30_000,
        failover: %WebsocketFailover{}
      }
    }
  end

  defmodule InvalidChainBackend do
    @behaviour Lasso.Config.Backend

    @impl true
    def init(_config), do: {:ok, :invalid_chain_test}

    @impl true
    def load_all(:invalid_chain_test),
      do: {:ok, Application.fetch_env!(:lasso, :config_store_invalid_chain_specs)}

    @impl true
    def load(_state, _slug), do: {:error, :not_found}
  end
end
