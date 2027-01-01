defmodule Lasso.Config.ProviderLineTest do
  @moduledoc """
  Loads profile directories through the file backend with a provider line, from
  `LASSO_PROVIDERS` or a profile's `providers` list, and checks the providers, chains
  and errors it gives. Expected addresses are typed from each provider's docs.
  """
  use ExUnit.Case, async: false

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.{ProviderLine, ProviderTable}
  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.Operator.Commands

  @moduletag :tmp_dir

  @key "lineKEYplanted0123456789abcdef"
  @other "otherKEYplanted9876543210fedcba"
  @shipped "config/profiles/public.yml"

  setup do
    previous = System.get_env("LASSO_PROVIDERS")

    on_exit(fn ->
      if previous,
        do: System.put_env("LASSO_PROVIDERS", previous),
        else: System.delete_env("LASSO_PROVIDERS")

      System.delete_env("LINE_TEST_KEY")
      TestHelper.forget_chain_sleep()
    end)

    System.delete_env("LASSO_PROVIDERS")
    :ok
  end

  describe "LASSO_PROVIDERS" do
    test "the public profile serves only the named providers on every chain they serve", ctx do
      dir = shipped_dir(ctx)
      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}, drpc://#{@other}")

      chains = public!(dir).chains

      assert Enum.sort(Map.keys(chains)) ==
               Enum.sort(~w(ethereum ethereum-sepolia base base-sepolia arbitrum
                 arbitrum-sepolia optimism bsc unichain world tempo robinhood polygon
                 avalanche linea monad mantle plasma sonic berachain
                 etherlink megaeth arc plume pharos bsc-testnet polygon-amoy
                 avalanche-fuji abstract adi anime apechain bob boba celo citrea flow frax
                 gensyn gnosis ink lens metis mode opbnb rise rootstock sei shape soneium
                 stable story zksync zora astar
                 abstract-testnet alpen-testnet arc-testnet berachain-bepolia bob-sepolia boba-sepolia celo-sepolia citrea-testnet ethereum-hoodi flow-testnet
                 gnosis-chiado ink-sepolia lens-sepolia linea-sepolia mantle-sepolia megaeth-testnet mode-sepolia monad-testnet opbnb-testnet optimism-sepolia
                 plasma-testnet rise-testnet robinhood-testnet ronin-saigon rootstock-testnet sei-testnet shape-sepolia soneium-minato sonic-testnet stable-testnet story-aeneid
                 tempo-moderato unichain-sepolia zksync-testnet zora-sepolia))

      base = chains["base"]
      assert Enum.map(base.providers, &{&1.id, &1.priority}) == [{"alchemy", 1}, {"drpc", 2}]
      assert url(base, "alchemy") == "https://base-mainnet.g.alchemy.com/v2/#{@key}"
      assert url(base, "drpc") == "https://lb.drpc.live/base/#{@other}"

      assert Enum.map(chains["world"].providers, & &1.id) == ["alchemy", "drpc"]
      assert url(chains["world"], "drpc") == "https://lb.drpc.live/worldchain/#{@other}"
      assert ws(chains["world"], "drpc") == "wss://lb.drpc.org/worldchain/#{@other}"
      assert ws(base, "alchemy") == "wss://base-mainnet.g.alchemy.com/v2/#{@key}"
      assert ws(chains["world"], "alchemy") == "wss://worldchain-mainnet.g.alchemy.com/v2/#{@key}"

      assert ws(chains["unichain"], "alchemy") ==
               "wss://unichain-mainnet.g.alchemy.com/v2/#{@key}"
    end

    test "public adds the shipped free providers in list order", ctx do
      dir = shipped_dir(ctx)
      System.put_env("LASSO_PROVIDERS", "drpc://#{@key},public")

      chains = public!(dir).chains
      shipped = shipped_chains()

      line_only = ~w(polygon avalanche linea monad mantle plasma sonic berachain
        etherlink megaeth arc plume pharos bsc-testnet polygon-amoy avalanche-fuji
        abstract adi apechain bob boba celo frax gnosis ink lens metis mode opbnb rootstock sei
        soneium stable story zksync zora astar
        abstract-testnet alpen-testnet arc-testnet berachain-bepolia celo-sepolia ethereum-hoodi
        gnosis-chiado ink-sepolia lens-sepolia linea-sepolia mantle-sepolia mode-sepolia monad-testnet opbnb-testnet optimism-sepolia plasma-testnet robinhood-testnet
        rootstock-testnet sei-testnet soneium-minato tempo-moderato unichain-sepolia zora-sepolia)

      assert Enum.sort(Map.keys(chains)) == Enum.sort(Map.keys(shipped) ++ line_only)

      for {name, chain} <- chains do
        free = for p <- get_in(shipped, [name, "providers"]) || [], do: p["id"]

        assert Enum.map(chain.providers, & &1.id) == ["drpc" | free]
        priorities = Enum.map(chain.providers, & &1.priority)
        assert priorities == Enum.sort(priorities)
      end
    end

    test "chain settings come from the shipped public profile", ctx do
      dir = profile_dir(ctx, "chains: {}\n")
      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")

      shipped = shipped_chains()["base"]
      base = public!(dir).chains["base"]

      assert base.chain_id == 8453
      assert base.block_time_ms == shipped["block_time_ms"]
      assert base.websocket.new_heads_timeout_ms == shipped["websocket"]["new_heads_timeout_ms"]
      assert base.topology.color == shipped["ui-topology"]["color"]
    end

    test "unset or blank, every shipped and test profile's body is returned exactly as given",
         ctx do
      for value <- [nil, "", "  "], file <- profile_files(ctx) do
        if value,
          do: System.put_env("LASSO_PROVIDERS", value),
          else: System.delete_env("LASSO_PROVIDERS")

        content = File.read!(file)

        body =
          case String.split(content, ~r/\r?\n---\r?\n/, parts: 2) do
            [_meta, body] -> body
            [body] -> body
          end
          |> YamlElixir.read_from_string!()

        assert ProviderLine.expand(body, Path.basename(file, ".yml")) == body, file
      end
    end

    test "unset or blank, every profile loads exactly as it does with the expand step taken out",
         ctx do
      previous = System.get_env("CHAINSTACK_MULTICHAIN_TOKEN")
      System.put_env("CHAINSTACK_MULTICHAIN_TOKEN", @key)

      on_exit(fn ->
        if previous,
          do: System.put_env("CHAINSTACK_MULTICHAIN_TOKEN", previous),
          else: System.delete_env("CHAINSTACK_MULTICHAIN_TOKEN")
      end)

      files = profile_files(ctx)

      for value <- [nil, "", "  "] do
        if value,
          do: System.put_env("LASSO_PROVIDERS", value),
          else: System.delete_env("LASSO_PROVIDERS")

        loaded = Map.new(files, &{&1, load_one!(&1)})
        :meck.new(ProviderLine, [:passthrough])

        try do
          :meck.expect(ProviderLine, :expand, fn body, _slug -> body end)
          for file <- files, do: assert(load_one!(file) == loaded[file], file)
        after
          :meck.unload(ProviderLine)
        end
      end
    end

    test "unset or blank, the public profile loads as written", ctx do
      dir = shipped_dir(ctx)

      for value <- [nil, "", "  "] do
        if value, do: System.put_env("LASSO_PROVIDERS", value)

        for {name, chain} <- public!(dir).chains do
          written = for p <- shipped_chains()[name]["providers"], do: {p["id"], p["url"]}
          assert Enum.map(chain.providers, &{&1.id, &1.url}) == written
        end
      end
    end

    test "a warning names the file's own providers it leaves out, by id only", ctx do
      profile_dir(ctx, """
      chains:
        base:
          chain_id: 8453
          providers:
            - id: my_node
              url: http://my-node.example/#{@other}
            - id: base_publicnode
              url: https://base-rpc.publicnode.com
      """)

      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")

      log = ExUnit.CaptureLog.capture_log(fn -> loaded!(ctx.tmp_dir, "public") end)
      assert [warning] = FileBackend.line_warnings(ctx.tmp_dir)

      assert warning ==
               "LASSO_PROVIDERS is set, so the public profile leaves out providers its file lists: my_node"

      assert log =~ warning
      refute log =~ "my-node.example"

      System.delete_env("LASSO_PROVIDERS")
      assert FileBackend.line_warnings(ctx.tmp_dir) == []
    end

    test "the warning names the file's own providers list by position", ctx do
      System.put_env("LINE_TEST_KEY", @other)

      profile_dir(ctx, """
      providers:
        - infura://${LINE_TEST_KEY}
        - public
      chains: {}
      """)

      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")

      assert FileBackend.line_warnings(ctx.tmp_dir) == [
               "LASSO_PROVIDERS is set, so the public profile leaves out providers its file lists: providers[1], providers[2]"
             ]
    end

    test "a line-only chain appears only for a provider that serves it, with its own settings",
         ctx do
      dir = shipped_dir(ctx)

      System.put_env("LASSO_PROVIDERS", "public")
      refute Map.has_key?(public!(dir).chains, "polygon")

      System.put_env("LASSO_PROVIDERS", "drpc://#{@key}")
      polygon = public!(dir).chains["polygon"]
      assert polygon.chain_id == 137
      assert polygon.block_time_ms == 1500

      assert Enum.map(polygon.providers, &{&1.id, &1.url}) == [
               {"drpc", "https://lb.drpc.live/polygon/#{@key}"}
             ]

      System.delete_env("LASSO_PROVIDERS")
      refute Map.has_key?(public!(dir).chains, "polygon")
    end

    test "keys with reserved characters are percent-encoded in the path", ctx do
      dir = shipped_dir(ctx)

      for key <- ["plant/key+mark0123456789==", "plant key%41#?&=0123456789"] do
        System.put_env("LASSO_PROVIDERS", "infura://#{key}")
        url = url(public!(dir).chains["ethereum"], "infura")
        %URI{host: "mainnet.infura.io", path: "/v3/" <> segment} = URI.parse(url)

        refute segment =~ "/"
        assert URI.decode(segment) == key
      end
    end
  end

  describe "a profile's providers list" do
    test "only, order and hand-written entries", ctx do
      System.put_env("LINE_TEST_KEY", @key)

      write!(ctx.tmp_dir, "keyed", """
      providers:
        - url: tenderly://${LINE_TEST_KEY}
          only: [base, ethereum]
        - infura://#{@other}
      chains:
        base:
          block_time_ms: 1000
          providers:
            - id: infura
              url: https://my-node.example/rpc
              priority: 0
      """)

      chains = profile!(ctx.tmp_dir, "keyed").chains

      assert Enum.map(chains["base"].providers, &{&1.id, &1.priority}) ==
               [{"infura", 0}, {"tenderly", 1}]

      assert url(chains["base"], "infura") == "https://my-node.example/rpc"
      assert chains["base"].block_time_ms == 1000
      assert chains["base"].chain_id == 8453

      ethereum = chains["ethereum"]

      assert Enum.map(ethereum.providers, &{&1.id, &1.priority}) == [
               {"tenderly", 1},
               {"infura", 2}
             ]

      assert url(ethereum, "tenderly") == "https://mainnet.gateway.tenderly.co/#{@key}"
      assert ws(ethereum, "tenderly") == "wss://mainnet.gateway.tenderly.co/#{@key}"
      assert ws(ethereum, "infura") == "wss://mainnet.infura.io/ws/v3/#{@other}"

      assert Enum.map(chains["unichain"].providers, & &1.id) == ["infura"]
      assert ws(chains["unichain"], "infura") == nil
    end

    test "chains the list adds take the profile's default strategy", ctx do
      File.write!(Path.join(ctx.tmp_dir, "ordered.yml"), """
      ---
      name: Ordered
      slug: ordered
      strategy: priority
      ---
      providers: ["infura://#{@other}"]
      chains:
        base:
          strategy: fastest
      """)

      chains = loaded!(ctx.tmp_dir, "ordered").chains
      assert chains["ethereum"].strategy == :priority
      assert chains["base"].strategy == :fastest
    end
  end

  describe "which chains sleep" do
    test "every LASSO_PROVIDERS chain, a profile's chains without providers of their own, and nothing else",
         ctx do
      System.put_env("LINE_TEST_KEY", @key)

      write!(ctx.tmp_dir, "keyed", """
      providers:
        - infura://${LINE_TEST_KEY}
      chains:
        base:
          block_time_ms: 1000
        ethereum:
          providers:
            - id: my_node
              url: https://my-node.example/rpc
      """)

      write!(ctx.tmp_dir, "typed", """
      chains:
        base:
          chain_id: 8453
          providers:
            - id: my_node
              url: https://my-node.example/rpc
      """)

      sleeps = fn slug ->
        for {name, chain} <- profile!(ctx.tmp_dir, slug).chains, chain.sleeps, do: name
      end

      assert "base" in sleeps.("keyed")
      assert "unichain" in sleeps.("keyed")
      refute "ethereum" in sleeps.("keyed")
      assert sleeps.("typed") == []

      System.put_env("LASSO_PROVIDERS", "drpc://#{@other},public")
      shipped_dir(ctx)
      line_chains = Map.keys(ProviderTable.fetch("drpc").chains)
      assert "polygon" in line_chains

      assert Enum.sort(sleeps.("public")) ==
               Enum.sort(Enum.uniq(Map.keys(shipped_chains()) ++ line_chains))
    end

    test "a chain matched by chain id sleeps under that id", ctx do
      write!(ctx.tmp_dir, "keyed", """
      providers: [alchemy://#{@key}]
      chains:
        my-base:
          chain_id: 8453
        base:
          chain_id: 84532
      """)

      chains = profile!(ctx.tmp_dir, "keyed").chains

      assert %{chain_id: 8453, sleeps: true} = chains["my-base"]
      assert url(chains["my-base"], "alchemy") == "https://base-mainnet.g.alchemy.com/v2/#{@key}"
      assert %{chain_id: 84532, sleeps: true} = chains["base"]
      assert url(chains["base"], "alchemy") == "https://base-sepolia.g.alchemy.com/v2/#{@key}"
      refute Map.has_key?(chains, "base-sepolia")
    end
  end

  describe "providers are matched to a chain by its chain id" do
    # A chain's own provider, indented to sit under a chain written at the top of `chains`.
    @my_node "    providers:\n      - id: my_node\n        url: http://my-node.example/rpc"

    test "a chain with another chain's id gets that chain's providers and settings", ctx do
      base_sepolia = "https://base-sepolia.g.alchemy.com/v2/#{@key}"

      for {own, ids} <- [{@my_node, ["my_node", "alchemy"]}, {"", ["alchemy"]}] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          base:
            chain_id: 84532
        #{own}
        """)

        chains = profile!(ctx.tmp_dir, "keyed").chains

        assert chains["base"].chain_id == 84532
        assert Enum.map(chains["base"].providers, & &1.id) == ids
        assert url(chains["base"], "alchemy") == base_sepolia
        assert ws(chains["base"], "alchemy") == "wss://base-sepolia.g.alchemy.com/v2/#{@key}"
        refute Map.has_key?(chains, "base-sepolia")

        assert url(chains["ethereum"], "alchemy") ==
                 "https://eth-mainnet.g.alchemy.com/v2/#{@key}"
      end
    end

    test "a line-only chain's id gets that chain's providers and settings", ctx do
      for {own, ids} <- [{@my_node, ["my_node", "alchemy"]}, {"", ["alchemy"]}] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          monad:
            chain_id: 10143
        #{own}
        """)

        chains = profile!(ctx.tmp_dir, "keyed").chains
        monad = chains["monad"]

        assert monad.chain_id == 10143
        assert Enum.map(monad.providers, & &1.id) == ids
        assert url(monad, "alchemy") == "https://monad-testnet.g.alchemy.com/v2/#{@key}"
        # monad-testnet's block time; monad's is 300
        assert monad.block_time_ms == 302
        refute Map.has_key?(chains, "monad-testnet")
      end
    end

    test "settings come from the chain with that id, not from the name", ctx do
      write!(ctx.tmp_dir, "plain", "providers: [alchemy://#{@key}]\n")

      write!(ctx.tmp_dir, "keyed", """
      providers: [alchemy://#{@key}]
      chains:
        ethereum:
          chain_id: 8453
      """)

      base = profile!(ctx.tmp_dir, "plain").chains["base"]
      chains = profile!(ctx.tmp_dir, "keyed").chains
      ethereum = chains["ethereum"]

      assert url(ethereum, "alchemy") == "https://base-mainnet.g.alchemy.com/v2/#{@key}"
      assert ethereum.block_time_ms == base.block_time_ms
      assert ethereum.websocket == base.websocket
      assert ethereum.monitoring == base.monitoring
      refute Map.has_key?(chains, "base")
    end

    test "a name the line doesn't know, with a chain id it serves, gets its providers", ctx do
      for own <- [@my_node, ""] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          my-base:
            chain_id: 8453
        #{own}
        """)

        chains = profile!(ctx.tmp_dir, "keyed").chains

        assert url(chains["my-base"], "alchemy") ==
                 "https://base-mainnet.g.alchemy.com/v2/#{@key}"

        assert chains["my-base"].block_time_ms == 200
        refute Map.has_key?(chains, "base")
      end
    end

    test "a chain id the line doesn't serve gets nothing, and its name stays taken", ctx do
      write!(ctx.tmp_dir, "keyed", """
      providers: [alchemy://#{@key}]
      chains:
        base:
          chain_id: 31337
          block_time_ms: 1000
      #{@my_node}
      """)

      chains = profile!(ctx.tmp_dir, "keyed").chains

      assert Enum.map(chains["base"].providers, & &1.id) == ["my_node"]
      assert chains["base"].chain_id == 31337

      assert url(chains["base-sepolia"], "alchemy") ==
               "https://base-sepolia.g.alchemy.com/v2/#{@key}"

      write!(ctx.tmp_dir, "keyed", """
      providers: [alchemy://#{@key}]
      chains:
        base:
          chain_id: 31337
          block_time_ms: 1000
      """)

      assert {:error, {_file, {:invalid_profile_config, "profile.keyed.chains.base", reason}}} =
               FileBackend.validate_all(ctx.tmp_dir)

      assert reason =~ "has no providers"
    end

    test "a written chain left without providers is refused, and dropped under LASSO_PROVIDERS",
         ctx do
      for chain <- ["null", "{}", "{chain_id: 31337}"] do
        write!(ctx.tmp_dir, "keyed", "providers: [public]\nchains: {custom: #{chain}}\n")

        assert {:error, {_file, {:invalid_profile_config, field, reason}}} =
                 FileBackend.validate_all(ctx.tmp_dir)

        assert field == "profile.keyed.chains.custom"
        assert reason =~ "has no providers"
      end

      File.rm!(Path.join(ctx.tmp_dir, "keyed.yml"))
      dir = profile_dir(ctx, "chains: {custom: {chain_id: 31337}, base: null}\n")
      System.put_env("LASSO_PROVIDERS", "public")

      chains = public!(dir).chains
      refute Map.has_key?(chains, "custom")
      assert chains["base"].providers != []
    end

    test "a chain without a chain id takes its name's and gets that chain's providers", ctx do
      for {own, ids} <- [
            {@my_node, ["my_node", "alchemy"]},
            {"    block_time_ms: 1000", ["alchemy"]}
          ] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          base:
        #{own}
        """)

        base = profile!(ctx.tmp_dir, "keyed").chains["base"]

        assert base.chain_id == 8453
        assert Enum.map(base.providers, & &1.id) == ids
        assert url(base, "alchemy") == "https://base-mainnet.g.alchemy.com/v2/#{@key}"
      end
    end

    test "only names the line's chains, which are matched by id", ctx do
      write!(ctx.tmp_dir, "keyed", """
      providers:
        - url: alchemy://#{@key}
          only: [base-sepolia]
      chains:
        base:
          chain_id: 84532
      """)

      chains = profile!(ctx.tmp_dir, "keyed").chains

      assert Map.keys(chains) == ["base"]
      assert url(chains["base"], "alchemy") == "https://base-sepolia.g.alchemy.com/v2/#{@key}"
    end

    test "the public profile gets every chain the provider serves, matched by id", ctx do
      dir = shipped_dir(ctx)
      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")
      row = ProviderTable.fetch("alchemy")
      chains = public!(dir).chains

      assert Enum.sort(Map.keys(chains)) == Enum.sort(Map.keys(row.chains))

      for {name, shipped} <- shipped_chains() do
        assert chains[name].chain_id == shipped["chain_id"], name

        assert url(chains[name], "alchemy") == ProviderTable.provider(row, name, @key)["url"],
               name
      end
    end

    test "is warned about once per load, and not by validating", ctx do
      profile_dir(ctx, """
      chains:
        base:
          chain_id: 8453
      #{@my_node}
      """)

      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")

      refute ExUnit.CaptureLog.capture_log(fn -> public!(ctx.tmp_dir) end) =~ "leaves out"
      log = ExUnit.CaptureLog.capture_log(fn -> loaded!(ctx.tmp_dir, "public") end)
      assert [_] = Regex.scan(~r/leaves out providers/, log)
    end
  end

  describe "a chain that writes settings under their older names" do
    test "keeps them, and the shipped settings it leaves out", ctx do
      write!(ctx.tmp_dir, "plain", "providers: [alchemy://#{@key}]\n")
      shipped = profile!(ctx.tmp_dir, "plain").chains["base"]

      for {own, monitoring, websocket} <- [
            {"monitoring: {lag_threshold_blocks: 77}", %{lag_alert_threshold_blocks: 77}, %{}},
            {"monitoring: {subscribe_new_heads: false}", %{}, %{subscribe_new_heads: false}},
            {"monitoring: {new_heads_staleness_threshold_ms: 7777}", %{},
             %{new_heads_timeout_ms: 7777}},
            {"failover: {backfill_timeout: 7777}", %{},
             %{failover: %{shipped.websocket.failover | backfill_timeout_ms: 7777}}},
            {"websocket: {failover: {backfill_timeout: 7777}}", %{},
             %{failover: %{shipped.websocket.failover | backfill_timeout_ms: 7777}}},
            {"monitoring: {lag_threshold_blocks: 77, subscribe_new_heads: false}",
             %{lag_alert_threshold_blocks: 77}, %{subscribe_new_heads: false}}
          ] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          base:
            #{own}
        """)

        base = profile!(ctx.tmp_dir, "keyed").chains["base"]

        fields = [:lag_alert_threshold_blocks, :probe_interval_ms]
        expected = shipped.monitoring |> Map.take(fields) |> Map.merge(monitoring)
        assert Map.take(base.monitoring, fields) == expected, own
        assert base.websocket == Map.merge(shipped.websocket, websocket), own
      end
    end

    test "works for the public profile under LASSO_PROVIDERS", ctx do
      profile_dir(ctx, """
      chains:
        base:
          monitoring:
            lag_threshold_blocks: 77
            subscribe_new_heads: false
      """)

      System.put_env("LASSO_PROVIDERS", "alchemy://#{@key}")
      base = public!(ctx.tmp_dir).chains["base"]

      assert base.monitoring.lag_alert_threshold_blocks == 77
      refute base.websocket.subscribe_new_heads
    end

    test "is still refused when it writes both names itself", ctx do
      for {own, reason} <- [
            {"monitoring: {lag_threshold_blocks: 7, lag_alert_threshold_blocks: 7}",
             "specify only one of lag_alert_threshold_blocks and lag_threshold_blocks"},
            {"failover: {backfill_timeout: 7, backfill_timeout_ms: 7}",
             "specify only one of backfill_timeout_ms and backfill_timeout"},
            {"monitoring: {subscribe_new_heads: true}\n    websocket: {subscribe_new_heads: true}",
             "use websocket settings without legacy monitoring/failover settings"}
          ] do
        write!(ctx.tmp_dir, "keyed", """
        providers: [alchemy://#{@key}]
        chains:
          base:
            #{own}
        """)

        assert {:error, {_file, {:invalid_profile_config, "profile.keyed.chains.base", ^reason}}} =
                 FileBackend.validate_all(ctx.tmp_dir)
      end
    end
  end

  test "a one-line list takes quoted entries with variables", ctx do
    System.put_env("LINE_TEST_KEY", @key)
    write!(ctx.tmp_dir, "keyed", ~s(providers: ["drpc://${LINE_TEST_KEY}", public]\n))

    base = profile!(ctx.tmp_dir, "keyed").chains["base"]
    assert url(base, "drpc") == "https://lb.drpc.live/base/#{@key}"
  end

  describe "a chain a profile writes itself" do
    test "keeps its own settings, chain id and providers, with or without a line", ctx do
      own = """
      chains:
        polygon:
          chain_id: 137
          block_time_ms: 2500
          providers:
            - id: mine
              url: https://my-polygon.example/rpc
      """

      write!(ctx.tmp_dir, "plain", own)
      write!(ctx.tmp_dir, "keyed", "providers:\n  - alchemy://#{@key}\n" <> own)

      plain = profile!(ctx.tmp_dir, "plain").chains["polygon"]
      assert {plain.chain_id, plain.block_time_ms} == {137, 2500}

      assert Enum.map(plain.providers, &{&1.id, &1.url}) == [
               {"mine", "https://my-polygon.example/rpc"}
             ]

      keyed = profile!(ctx.tmp_dir, "keyed").chains["polygon"]
      assert {keyed.chain_id, keyed.block_time_ms} == {137, 2500}

      assert Enum.map(keyed.providers, &{&1.id, &1.url}) == [
               {"mine", "https://my-polygon.example/rpc"},
               {"alchemy", "https://polygon-mainnet.g.alchemy.com/v2/#{@key}"}
             ]
    end
  end

  describe "errors name the entry and never its text" do
    for {line, field, message} <- [
          {"alchemy://K, alchmy://K", "LASSO_PROVIDERS[2]",
           "unknown provider; expected one of alchemy, infura"},
          {"K", "LASSO_PROVIDERS[1]", "expected <provider>://<key> or public"},
          {"ankr://", "LASSO_PROVIDERS[1]", "ankr has an empty key"},
          {"ankr://short", "LASSO_PROVIDERS[1]", "ankr key is shorter than 16 characters"},
          {"ankr://abcdefghijklmno-pqrstuvwxyzabcd", "LASSO_PROVIDERS[1]",
           "ankr key is made only of letters"},
          {"alchemy://AbcDefGhiJklMno_PqrStuVwxYzAbc", "LASSO_PROVIDERS[1]",
           "alchemy key is made only of letters"},
          {"drpc://0x5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed", "LASSO_PROVIDERS[1]",
           "drpc key reads as 0x hex data"},
          {"drpc://5eed5eed5eed5eed5eed5eed5eed5eed", "LASSO_PROVIDERS[1]",
           "drpc key is hex of fewer than 4 distinct digits"},
          {"drpc://K, ankr://K, drpc://K", "LASSO_PROVIDERS[3]", "drpc is listed twice"},
          {"public,public", "LASSO_PROVIDERS[2]", "public is listed twice"},
          {"ankr://${LINE_TEST_ABSENT}", "LASSO_PROVIDERS[1]",
           "unresolved environment variable LINE_TEST_ABSENT"},
          {",", "LASSO_PROVIDERS", "lists no providers"}
        ] do
      test "#{message}", ctx do
        dir = shipped_dir(ctx)
        System.put_env("LASSO_PROVIDERS", String.replace(unquote(line), "K", @key))

        assert {:error, {_file, {:invalid_profile_config, unquote(field), reason}} = error} =
                 FileBackend.validate_all(dir)

        assert reason =~ unquote(message)
        refute inspect(error) =~ "KEYplanted"
        refute inspect(error) =~ "pqrstuvwxyz"
        refute inspect(error) =~ "PqrStuVwx"
        refute inspect(error) =~ "5eed5eed"
      end
    end

    test "a chain name Lasso doesn't know is given by position alone", ctx do
      write!(ctx.tmp_dir, "keyed", """
      providers:
        - url: tenderly://#{@key}
          only: [base, typed-#{@other}]
      """)

      assert {:error, {_file, {:invalid_profile_config, field, reason} = error}} =
               FileBackend.validate_all(ctx.tmp_dir)

      assert field == "profile.keyed.providers[1].only[2]"

      assert reason =~
               ~r/^expected a chain name; tenderly serves arbitrum, arbitrum-sepolia, arc, [a-z, -]+ and \d+ more, listed in docs\/CONFIGURATION.md under One-line provider setup$/

      refute inspect(error) =~ @other
    end

    test "a chain the provider doesn't serve", ctx do
      write!(ctx.tmp_dir, "keyed", """
      providers:
        - url: tenderly://#{@key}
          only: [base, world]
      """)

      assert {:error, {_file, {:invalid_profile_config, field, reason}} = error} =
               FileBackend.validate_all(ctx.tmp_dir)

      assert field == "profile.keyed.providers[1].only[2]"

      assert reason =~
               "tenderly has no world chain; tenderly serves arbitrum, arbitrum-sepolia, arc"

      refute inspect(error) =~ @key
    end

    test "a chain that isn't a mapping is refused, not dropped", ctx do
      write!(ctx.tmp_dir, "keyed", "providers: [public]\nchains: {base: false}\n")

      assert {:error, {_file, {:invalid_profile_config, field, "expected mapping"}}} =
               FileBackend.validate_all(ctx.tmp_dir)

      assert field == "profile.keyed.chains.base"

      File.rm!(Path.join(ctx.tmp_dir, "keyed.yml"))
      dir = profile_dir(ctx, "chains: {base: false}\n")
      System.put_env("LASSO_PROVIDERS", "public")

      assert {:error, {_file, {:invalid_profile_config, field, "expected mapping"}}} =
               FileBackend.validate_all(dir)

      assert field == "profile.public.chains.base"
    end
  end

  test "check-config --expand prints the result with endpoints cut to their origin", ctx do
    dir = shipped_dir(ctx)
    System.put_env("LASSO_PROVIDERS", "alchemy://#{@key},public")

    out = Commands.expanded_config(dir)
    expanded = Jason.decode!(out)

    base = expanded["public"]["chains"]["base"]
    assert base["block_time_ms"] == shipped_chains()["base"]["block_time_ms"]

    assert hd(base["providers"]) == %{
             "id" => "alchemy",
             "name" => "Alchemy",
             "priority" => 1,
             "url" => "https://base-mainnet.g.alchemy.com",
             "ws_url" => "wss://base-mainnet.g.alchemy.com"
           }

    refute out =~ "KEYplanted"
  end

  describe "the table" do
    test "serves only chains Lasso has settings for, from dated docs" do
      for row <- ProviderTable.rows() do
        assert row.chains |> Map.keys() |> Enum.all?(&(&1 in ProviderTable.chains())), row.id

        assert [_ | _] = row.docs
        assert %Date{} = row.read_on
      end
    end

    test "the compile-time check of line chains" do
      public = %{"base" => %{"chain_id" => 8453, "block_time_ms" => 200}}
      ok = %{"name" => "Ok", "block_time_ms" => 12_000}

      line = %{
        "base" => Map.put(ok, "chain_id", 1),
        "copy" => Map.put(ok, "chain_id", 8453),
        "slow" => %{"chain_id" => 7, "name" => "Slow"},
        "idle" => Map.merge(ok, %{"chain_id" => 8, "block_time_ms" => 12_001}),
        "ok" => Map.put(ok, "chain_id", 9),
        "twin" => Map.put(ok, "chain_id", 9),
        "blank" => Map.merge(ok, %{"chain_id" => 10, "name" => " "}),
        "nameless" => %{"chain_id" => 11, "block_time_ms" => 1000},
        "extra" => Map.merge(ok, %{"chain_id" => 12, "providers" => [], "block_time" => 1}),
        "orphan" => Map.put(ok, "chain_id", 13),
        "unnumbered" => Map.delete(ok, "chain_id"),
        "unnumbered-too" => Map.delete(ok, "chain_id")
      }

      served = Map.keys(line) -- ["orphan"]

      assert ProviderTable.chain_errors(public, line, served) == [
               "base is also a chain of the public profile",
               "blank needs a name",
               "copy has the chain id of a chain of the public profile",
               "extra has unknown keys: block_time, providers",
               "idle has a block_time_ms above 12000",
               "nameless needs a name",
               "orphan is served by no provider",
               "slow needs a block_time_ms",
               "twin has the chain id of ok",
               "unnumbered needs a chain_id",
               "unnumbered-too needs a chain_id"
             ]
    end

    test "every address hides its key in replies and logs" do
      for row <- ProviderTable.rows(), chain <- Map.keys(row.chains) do
        provider = ProviderTable.provider(row, chain, @key)
        values = ConfiguredValues.of(%{url: provider["url"], ws_url: provider["ws_url"]})

        for address <- [provider["url"], provider["ws_url"]], address do
          assert address =~ @key
          refute ConfiguredValues.mask(address, values) =~ @key, "#{row.id} #{chain}"
        end
      end
    end

    test "builds each provider's documented address" do
      for {id, chain, url, ws} <- [
            {"alchemy", "arbitrum", "https://arb-mainnet.g.alchemy.com/v2/K",
             "wss://arb-mainnet.g.alchemy.com/v2/K"},
            {"alchemy", "bsc", "https://bnb-mainnet.g.alchemy.com/v2/K",
             "wss://bnb-mainnet.g.alchemy.com/v2/K"},
            {"alchemy", "ethereum", "https://eth-mainnet.g.alchemy.com/v2/K",
             "wss://eth-mainnet.g.alchemy.com/v2/K"},
            {"infura", "base", "https://base-mainnet.infura.io/v3/K",
             "wss://base-mainnet.infura.io/ws/v3/K"},
            {"ankr", "ethereum-sepolia", "https://rpc.ankr.com/eth_sepolia/K",
             "wss://rpc.ankr.com/eth_sepolia/ws/K"},
            {"ankr", "world", "https://rpc.ankr.com/worldchain/K",
             "wss://rpc.ankr.com/worldchain/ws/K"},
            {"drpc", "tempo", "https://lb.drpc.live/tempo-mainnet/K",
             "wss://lb.drpc.org/tempo-mainnet/K"},
            {"tenderly", "arbitrum-sepolia", "https://arbitrum-sepolia.gateway.tenderly.co/K",
             "wss://arbitrum-sepolia.gateway.tenderly.co/K"},
            {"blockpi", "unichain", "https://unichain.blockpi.network/v1/rpc/K",
             "wss://unichain.blockpi.network/v1/ws/K"},
            {"dwellir", "base", "https://api-base-mainnet-archive.n.dwellir.com/K",
             "wss://api-base-mainnet-archive.n.dwellir.com/K"},
            {"thirdweb", "bsc", "https://56.rpc.thirdweb.com/K", nil},
            {"chainstack", "optimism", "https://optimism-mainnet.core.chainstack.com/K", nil},
            {"chainstack", "base", "https://base-mainnet.core.chainstack.com/K",
             "wss://base-mainnet.core.chainstack.com/K"},
            {"alchemy", "polygon", "https://polygon-mainnet.g.alchemy.com/v2/K",
             "wss://polygon-mainnet.g.alchemy.com/v2/K"},
            {"alchemy", "polygon-amoy", "https://polygon-amoy.g.alchemy.com/v2/K", nil},
            {"alchemy", "rootstock-testnet", "https://rootstock-testnet.g.alchemy.com/v2/K", nil},
            {"alchemy", "pharos", "https://pharos-mainnet.g.alchemy.com/v2/K", nil},
            {"drpc", "alpen-testnet", "https://lb.drpc.live/alpen-testnet/K", nil},
            {"drpc", "berachain-bepolia", "https://lb.drpc.live/berachain-bepolia/K", nil},
            {"drpc", "plasma-testnet", "https://lb.drpc.live/plasma-testnet/K", nil},
            {"drpc", "zora-sepolia", "https://lb.drpc.live/zora-sepolia/K", nil},
            {"alchemy", "zksync-testnet", "https://zksync-testnet.g.alchemy.com/v2/K",
             "wss://zksync-testnet.g.alchemy.com/v2/K"},
            {"drpc", "ethereum-hoodi", "https://lb.drpc.live/hoodi/K",
             "wss://lb.drpc.org/hoodi/K"},
            {"drpc", "astar", "https://lb.drpc.live/astar/K", "wss://lb.drpc.org/astar/K"},
            {"drpc", "plume", "https://lb.drpc.live/plume/K", "wss://lb.drpc.org/plume/K"},
            {"drpc", "boba", "https://lb.drpc.live/boba-eth/K", nil},
            {"drpc", "frax", "https://lb.drpc.live/fraxtal/K", "wss://lb.drpc.org/fraxtal/K"},
            {"alchemy", "zora", "https://zora-mainnet.g.alchemy.com/v2/K",
             "wss://zora-mainnet.g.alchemy.com/v2/K"},
            {"alchemy", "rootstock", "https://rootstock-mainnet.g.alchemy.com/v2/K",
             "wss://rootstock-mainnet.g.alchemy.com/v2/K"},
            {"ankr", "bsc-testnet", "https://rpc.ankr.com/bsc_testnet_chapel/K", nil},
            {"ankr", "plasma", "https://rpc.ankr.com/plasma/K", "wss://rpc.ankr.com/plasma/ws/K"},
            {"dwellir", "bsc-testnet", "https://api-bsc-testnet-full.n.dwellir.com/K",
             "wss://api-bsc-testnet-full.n.dwellir.com/K"},
            {"infura", "monad", "https://monad-mainnet.infura.io/v3/K", nil},
            {"infura", "avalanche", "https://avalanche-mainnet.infura.io/v3/K",
             "wss://avalanche-mainnet.infura.io/ws/v3/K"},
            {"ankr", "sonic", "https://rpc.ankr.com/sonic_mainnet/K", nil},
            {"drpc", "monad", "https://lb.drpc.live/monad-mainnet/K",
             "wss://lb.drpc.org/monad-mainnet/K"},
            {"tenderly", "monad", "https://monad.gateway.tenderly.co/K",
             "wss://monad.gateway.tenderly.co/K"},
            {"blockpi", "monad", "https://monad.blockpi.network/v1/rpc/K", nil},
            {"dwellir", "avalanche",
             "https://api-avalanche-mainnet-archive.n.dwellir.com/K/ext/bc/C/rpc", nil},
            {"dwellir", "etherlink", "https://api-etherlink-mainnet.n.dwellir.com/K",
             "wss://api-etherlink-mainnet.n.dwellir.com/K/ws"},
            {"chainstack", "polygon", "https://polygon-mainnet.core.chainstack.com/K", nil},
            {"chainstack", "avalanche",
             "https://avalanche-mainnet.core.chainstack.com/ext/bc/C/rpc/K", nil},
            {"dwellir", "arbitrum", "https://api-arbitrum-mainnet-archive.n.dwellir.com/K",
             "wss://api-arbitrum-mainnet-archive.n.dwellir.com/K"},
            {"dwellir", "world", "https://api-worldchain-mainnet.n.dwellir.com/K",
             "wss://api-worldchain-mainnet.n.dwellir.com/K"}
          ] do
        provider = ProviderTable.provider(ProviderTable.fetch(id), chain, "K")
        assert provider["url"] == url
        assert provider["ws_url"] == ws
      end
    end
  end

  # Every profile in config/profiles, config/examples and test/support/profiles, and the
  # shipped public profile in the older chains-only format, whose slug falls back to public.
  defp profile_files(ctx) do
    legacy = Path.join(ctx.tmp_dir, "public.yml")
    [_meta, body] = @shipped |> File.read!() |> String.split(~r/\r?\n---\r?\n/, parts: 2)
    File.write!(legacy, body)

    files =
      Path.wildcard("config/profiles/*.yml") ++
        Path.wildcard("config/examples/*.yml") ++ Path.wildcard("test/support/profiles/*.yml")

    assert length(files) >= 6
    files ++ [legacy]
  end

  defp load_one!(file) do
    state = %{profiles_dir: Path.dirname(file)}
    assert {:ok, spec} = FileBackend.load(state, Path.basename(file, ".yml")), file
    spec
  end

  defp shipped_dir(ctx) do
    File.cp!(@shipped, Path.join(ctx.tmp_dir, "public.yml"))
    ctx.tmp_dir
  end

  defp profile_dir(ctx, body) do
    File.write!(
      Path.join(ctx.tmp_dir, "public.yml"),
      "---\nname: Public\nslug: public\n---\n" <> body
    )

    ctx.tmp_dir
  end

  defp write!(dir, slug, body) do
    unless File.exists?(Path.join(dir, "public.yml")),
      do:
        File.write!(
          Path.join(dir, "public.yml"),
          "---\nname: Public\nslug: public\n---\nchains: {}\n"
        )

    File.write!(Path.join(dir, "#{slug}.yml"), "---\nname: #{slug}\nslug: #{slug}\n---\n" <> body)
  end

  defp public!(dir), do: profile!(dir, "public")

  # Loads one profile as the running node does, logging its provider line warnings.
  defp loaded!(dir, slug) do
    {:ok, spec} = FileBackend.load(%{profiles_dir: dir}, slug)
    spec
  end

  defp profile!(dir, slug) do
    {:ok, specs} = FileBackend.validate_all(dir)
    Enum.find(specs, &(&1.slug == slug))
  end

  defp shipped_chains do
    [_meta, body] = @shipped |> File.read!() |> String.split(~r/\r?\n---\r?\n/, parts: 2)
    YamlElixir.read_from_string!(body)["chains"]
  end

  defp url(chain, id), do: Enum.find(chain.providers, &(&1.id == id)).url
  defp ws(chain, id), do: Enum.find(chain.providers, &(&1.id == id)).ws_url
end
