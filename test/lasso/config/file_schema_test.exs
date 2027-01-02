defmodule Lasso.Config.FileSchemaTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Operator.Commands

  setup do
    root = Path.join(System.tmp_dir!(), "lasso-schema-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, state} = FileBackend.init(profiles_dir: root, legacy_config_path: root <> "/absent")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, backend: state}
  end

  defp write_profile(ctx, body, metadata \\ "name: Public\nslug: public") do
    File.write!(Path.join(ctx.root, "public.yml"), "---\n#{metadata}\n---\n#{body}")
  end

  defp body(provider \\ "url: https://rpc.example.com", chain \\ "") do
    """
    chains:
      local:
        chain_id: 31337
        #{chain}
        providers:
          - id: primary
            #{provider}
    """
  end

  test "block continuity modes survive file loading and reject unknown values", ctx do
    for mode <- ["off", "local", "global"] do
      write_profile(ctx, body("url: https://rpc.example.com", "head_policy: #{mode}"))
      assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
      assert spec.chains["local"].head_policy == mode
    end

    for mode <- ["false", "null", "GLOBAL", "fresh"] do
      write_profile(ctx, body("url: https://rpc.example.com", "head_policy: #{mode}"))
      assert {:error, {:invalid_profile_config, _, _}} = FileBackend.load(ctx.backend, "public")
    end
  end

  test "timeouts load by method name and refuse values outside 1 to 300000", ctx do
    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].timeouts == %{}

    write_profile(ctx, body("url: https://rpc.example.com", "timeouts: {eth_getLogs: 60000}"))
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].timeouts == %{"eth_getLogs" => 60_000}

    write_profile(
      ctx,
      body("url: https://rpc.example.com", "timeouts: {\"*\": 300000, default: 1}")
    )

    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].timeouts == %{"*" => 300_000, "default" => 1}

    for key <- ["eth_getLogs", "*"], value <- ["0", "300001", "\"60000\"", "1.5", "null"] do
      write_profile(
        ctx,
        body("url: https://rpc.example.com", "timeouts: {\"#{key}\": #{value}}")
      )

      path = "profile.public.chains.local.timeouts." <> key

      assert {:error, {:invalid_profile_config, ^path, reason}} =
               FileBackend.load(ctx.backend, "public")

      assert reason =~ "1 to 300000"
    end

    for timeouts <- [
          "{\"eth getLogs\": 1000}",
          "{\"eth_*\": 1000}",
          "{\"**\": 1000}",
          "[eth_getLogs]",
          "60000"
        ] do
      write_profile(ctx, body("url: https://rpc.example.com", "timeouts: #{timeouts}"))

      assert {:error, {:invalid_profile_config, "profile.public.chains.local.timeouts" <> _, _}} =
               FileBackend.load(ctx.backend, "public")
    end
  end

  test "a published profile's timeouts follow the same rules as a file's", ctx do
    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    publish = &Lasso.Fleet.validate_profile_spec(put_in(spec.chains["local"].timeouts, &1), false)

    assert :ok = publish.(%{})
    assert :ok = publish.(%{"eth_getLogs" => 60_000, "*" => 300_000})

    for timeouts <- [
          %{"eth_getLogs" => "60000"},
          %{"*" => 0},
          %{"*" => 300_001},
          %{"eth_*" => 1_000},
          %{eth_getLogs: 60_000},
          [{"eth_getLogs", 60_000}],
          nil
        ] do
      assert {:error, :invalid_timeouts} = publish.(timeouts)
    end
  end

  test "try_hung_providers_last is off unless set, and takes only a boolean", ctx do
    for {metadata, on?} <- [
          {"", false},
          {"\ntry_hung_providers_last: false", false},
          {"\ntry_hung_providers_last: true", true}
        ] do
      write_profile(ctx, body(), "name: Public\nslug: public" <> metadata)
      assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
      assert spec.try_hung_providers_last == on?
    end

    write_profile(ctx, body(), "name: Public\nslug: public\ntry_hung_providers_last: 5")
    assert {:error, {:invalid_profile_config, path, _}} = FileBackend.load(ctx.backend, "public")
    assert path =~ "try_hung_providers_last"

    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    published = %{spec | try_hung_providers_last: "true"}

    assert {:error, :invalid_try_hung_providers_last} =
             Lasso.Fleet.validate_profile_spec(published, false)
  end

  test "verify_logs is off unless set, and an unknown level is refused by name", ctx do
    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].verify_logs == "off"

    write_profile(ctx, body("url: https://rpc.example.com", "verify_logs: light"))
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].verify_logs == "light"

    write_profile(ctx, body("url: https://rpc.example.com", "verify_logs: full"))
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].verify_logs == "full"
    assert :ok = Lasso.Fleet.validate_profile_spec(spec, false)

    for value <- ["true", "LIGHT", "partial"] do
      write_profile(ctx, body("url: https://rpc.example.com", "verify_logs: #{value}"))

      assert {:error, {:invalid_profile_config, path, _reason}} =
               FileBackend.load(ctx.backend, "public")

      assert path =~ "verify_logs"
    end

    published = put_in(spec.chains["local"].verify_logs, "yes")
    assert {:error, :invalid_verify_logs} = Lasso.Fleet.validate_profile_spec(published, false)
  end

  test "retry_null_latest is off unless set, and takes only a boolean", ctx do
    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].retry_null_latest == false

    write_profile(ctx, body("url: https://rpc.example.com", "retry_null_latest: true"))
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].retry_null_latest == true

    write_profile(ctx, body("url: https://rpc.example.com", "retry_null_latest: latest"))

    assert {:error, {:invalid_profile_config, path, _reason}} =
             FileBackend.load(ctx.backend, "public")

    assert path =~ "retry_null_latest"
  end

  test "verify_logs: after checks every answer unless told", ctx do
    write_profile(ctx, body("url: https://rpc.example.com", "verify_logs: after"))
    assert {:ok, %{chains: %{"local" => chain}}} = FileBackend.load(ctx.backend, "public")

    assert %{verify_logs: "after", verify_logs_sample: 1} = chain

    write_profile(ctx, body("url: https://rpc.example.com", "verify_logs_sample: 10"))
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    assert spec.chains["local"].verify_logs_sample == 10

    for setting <- ["verify_logs_sample: 0", "verify_logs_sample: 0.1"] do
      write_profile(ctx, body("url: https://rpc.example.com", setting))

      assert {:error, {:invalid_profile_config, path, _reason}} =
               FileBackend.load(ctx.backend, "public")

      assert path =~ "verify_logs_sample"
    end

    published = put_in(spec.chains["local"].verify_logs_sample, 0)
    assert {:error, :invalid_verify_logs} = Lasso.Fleet.validate_profile_spec(published, false)
  end

  test "a chain's strategy wins over its profile's, and an unknown one is refused by name", ctx do
    public = "name: Public\nslug: public"

    for {chain, profile, expected} <- [
          {"", public, nil},
          {"", public <> "\nstrategy: priority", :priority},
          {"strategy: fastest", public, :fastest},
          {"strategy: latency-weighted", public <> "\nstrategy: priority", :balanced_fast}
        ] do
      write_profile(ctx, body("url: https://rpc.example.com", chain), profile)
      assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
      assert spec.chains["local"].strategy == expected
    end

    for {chain, profile, field} <- [
          {"strategy: cheapest", public, "chains.local.strategy"},
          {"", public <> "\nstrategy: load_balanced", "profile.strategy"}
        ] do
      write_profile(ctx, body("url: https://rpc.example.com", chain), profile)

      assert {:error, {:invalid_profile_config, path, reason}} =
               FileBackend.load(ctx.backend, "public")

      assert path =~ field

      for slug <- ~w(balanced-fast fastest latency-weighted load-balanced priority round-robin),
          do: assert(reason =~ inspect(slug))
    end

    write_profile(ctx, body())
    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    published = put_in(spec.chains["local"].strategy, :cheapest)
    assert {:error, :invalid_strategy} = Lasso.Fleet.validate_profile_spec(published, false)
  end

  test "shipped profiles pass strict validation", _ctx do
    assert {:ok, profiles} = FileBackend.load_all(%{profiles_dir: "config/profiles"})
    assert Enum.any?(profiles, &(&1.slug == "public"))
  end

  test "rejects unsupported routing and capability controls and malformed types", ctx do
    for yaml <- [
          body() <> "routing:\n  default_strategy: fastest\n",
          body("url: https://rpc.example.com\n        archival: nope"),
          body("url: https://rpc.example.com\n        credentials: secret"),
          body(
            "url: https://rpc.example.com\n        capabilities:\n          methods: [eth_call]"
          ),
          body("url: https://rpc.example.com", "monitoring:\n      probe_interval_ms: 0"),
          body("url: https://rpc.example.com", "selection:\n      max_lag_block: 2")
        ] do
      write_profile(ctx, yaml)
      assert {:error, {:invalid_profile_config, _, _}} = FileBackend.load(ctx.backend, "public")
    end
  end

  test "a method allow list loads from a file, and a bad one names the provider",
       ctx do
    list = &body("url: https://rpc.example.com\n        capabilities: {supported_methods: #{&1}}")

    write_profile(ctx, list.(~s([eth_getLogs, "eth_getBlock*"])))
    assert {:ok, profile} = FileBackend.load(ctx.backend, "public")
    assert [provider] = profile.chains["local"].providers
    assert provider.capabilities.supported_methods == ["eth_getLogs", "eth_getBlock*"]

    for value <- ["eth_call", "[1]", "null"] do
      write_profile(ctx, list.(value))

      assert {:error, {:invalid_profile_config, path, _reason}} =
               FileBackend.load(ctx.backend, "public")

      assert path =~ "primary.capabilities.supported_methods"
    end

    for value <- ["[]", ~s(["*"]), ~s(["eth_*Block"])] do
      write_profile(ctx, list.(value))

      assert_raise RuntimeError, ~r/"primary": supported_methods/, fn ->
        FileBackend.load(ctx.backend, "public")
      end
    end
  end

  test "a published allow list follows the file's rules, under its atom key", ctx do
    write_profile(
      ctx,
      body("url: https://rpc.example.com", "routes: {eth_call: {only: [primary]}}")
    )

    assert {:ok, spec} = FileBackend.load(ctx.backend, "public")
    chain = spec.chains["local"]

    publish = fn capabilities, routing ->
      providers = Enum.map(chain.providers, &%{&1 | capabilities: capabilities})

      Lasso.Config.ConfigStore.validate_profile_specs([
        put_in(spec.chains["local"], %{chain | providers: providers, routing: routing})
      ])
    end

    for capabilities <- [
          nil,
          %{},
          %{supported_methods: ["eth_getLogs", "eth_getBlock*"]},
          # The older fields are still published as they are.
          %{"unsupported_methods" => ["eth_getLogs"]},
          %{unsupported_methods: nil}
        ] do
      assert :ok = publish.(capabilities, nil)
    end

    for capabilities <- [
          %{"supported_methods" => ["eth_getLogs"]},
          %{"supported_methods" => nil},
          %{:supported_methods => ["eth_getLogs"], "supported_methods" => ["eth_call"]},
          %{supported_methods: "eth_getLogs"},
          %{supported_methods: MapSet.new(["eth_getLogs"])},
          %{supported_methods: %{"eth_getLogs" => true}},
          %{supported_methods: nil},
          %{supported_methods: ["*"]},
          %{supported_methods: []},
          %{supported_methods: [123]},
          %{supported_methods: [""]},
          %{supported_methods: ["eth_*Block"]}
        ],
        # A route that names the provider matches its method against the list.
        routing <- [nil, chain.routing] do
      assert {:error, {:invalid_supported_methods, "local", "primary"}} =
               publish.(capabilities, routing)
    end
  end

  test "explicit history wins over legacy fields and validation names the provider", ctx do
    legacy =
      "url: https://rpc.example.com\n        archival: false\n        capabilities:\n          limits:\n            max_block_age: 64\n            block_age_methods: [eth_getBalance]\n            history_from: "

    write_profile(ctx, body(legacy <> "{logs: genesis, blocks: {block: 45}}"))
    assert {:ok, profile} = FileBackend.load(ctx.backend, "public")
    assert [provider] = profile.chains["local"].providers

    assert Lasso.RPC.HistoryFrom.of_capabilities(provider.capabilities) ==
             %{logs: :genesis, blocks: {:block, 45}}

    write_profile(ctx, body(legacy <> "{state: {age: -1}}"))

    assert {:error, {:invalid_profile_config, path, reason}} =
             FileBackend.load(ctx.backend, "public")

    assert path =~ "primary.capabilities.limits.history_from"
    assert reason =~ "state"
  end

  test "validates tester limits and duplicate provider IDs", ctx do
    for limit <- ["0", "-1", "false", "\"100\""] do
      write_profile(ctx, body(), "name: Public\nslug: public\nrps_limit: #{limit}")

      assert {:error, {:invalid_profile_config, "profile.rps_limit", _}} =
               FileBackend.load(ctx.backend, "public")
    end

    write_profile(ctx, body() <> "      - id: primary\n        url: https://other.example.com\n")

    assert {:error, {:invalid_profile_config, _, "duplicate provider IDs"}} =
             FileBackend.load(ctx.backend, "public")
  end

  test "provider defaults, WS-only endpoints, false flags, and empty monitoring are honored",
       ctx do
    write_profile(
      ctx,
      body("ws_url: wss://rpc.example.com\n        archival: false", "monitoring: {}")
    )

    assert {:ok, profile} = FileBackend.load(ctx.backend, "public")
    chain = profile.chains["local"]
    assert chain.monitoring.probe_interval_ms == 12_000
    assert [provider] = chain.providers
    assert provider.name == "primary"
    assert Lasso.RPC.HistoryFrom.of_capabilities(provider.capabilities).state == {:age, 128}
    assert provider.url == nil
  end

  test "header credentials are substituted and unresolved values never activate on reload", ctx do
    env = "LASSO_SCHEMA_TEST_SECRET"
    System.put_env(env, "resolved-token")
    on_exit(fn -> System.delete_env(env) end)

    write_profile(
      ctx,
      body(
        "url: https://rpc.example.com\n        auth_headers:\n          authorization: Bearer ${#{env}}"
      )
    )

    assert {:ok, profile} = FileBackend.load(ctx.backend, "public")

    assert hd(profile.chains["local"].providers).auth_headers["authorization"] ==
             "Bearer resolved-token"

    System.delete_env(env)
    previous_state = :sys.get_state(ConfigStore)
    previous_profile = ConfigStore.get_profile("public")
    generation = ConfigStore.route_generation()
    on_exit(fn -> TestHelper.restore_config_store_backend(previous_state) end)

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: ctx.backend}
    end)

    assert {:error, {_, {:invalid_profile_config, path, reason}}} = ConfigStore.reload()
    assert path =~ "auth_headers"
    refute reason =~ "resolved-token"
    assert ConfigStore.route_generation() == generation
    assert ConfigStore.get_profile("public") == previous_profile
    assert Process.alive?(Process.whereis(ConfigStore))
  end

  test "frontmatter supports CRLF line endings", ctx do
    write_profile(ctx, body())
    path = Path.join(ctx.root, "public.yml")
    File.write!(path, File.read!(path) |> String.replace("\n", "\r\n"))
    assert {:ok, _} = FileBackend.load(ctx.backend, "public")
  end

  test "an empty profile directory cannot replace the running configuration", ctx do
    original = :sys.get_state(ConfigStore)
    generation = ConfigStore.route_generation()
    on_exit(fn -> TestHelper.restore_config_store_backend(original) end)

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: ctx.backend}
    end)

    assert {:error, :public_profile_missing} = ConfigStore.reload()
    assert ConfigStore.route_generation() == generation
    assert {:ok, _} = ConfigStore.get_profile("public")
  end

  test "operator check and reload reject bad files without changing the active profile", ctx do
    write_profile(ctx, body())
    assert {:ok, 1} = Commands.check_config(ctx.root)

    original_state = :sys.get_state(ConfigStore)
    original_backend = Application.get_env(:lasso, :backend_config)
    generation = ConfigStore.route_generation()
    profile = ConfigStore.get_profile("public")

    on_exit(fn ->
      TestHelper.restore_config_store_backend(original_state)

      if is_nil(original_backend),
        do: Application.delete_env(:lasso, :backend_config),
        else: Application.put_env(:lasso, :backend_config, original_backend)
    end)

    Application.put_env(:lasso, :backend_config,
      backend: FileBackend,
      config: [profiles_dir: ctx.root]
    )

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: ctx.backend}
    end)

    write_profile(ctx, body() <> "unsupported: true\n")
    assert {:error, _} = Commands.check_config()
    assert {:error, _} = Commands.reload()
    assert ConfigStore.route_generation() == generation
    assert ConfigStore.get_profile("public") == profile

    write_profile(ctx, body())
    assert {:ok, 1} = Commands.check_config()
    assert ConfigStore.route_generation() == generation
    assert ConfigStore.get_profile("public") == profile
  end
end
