defmodule Lasso.Test.Harness.RoutesTest do
  use ExUnit.Case, async: false
  alias Lasso.Core.Streaming.UpstreamSubscriptionPool, as: Pool
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-15"]
  @unavailable {:status, 503, [], "Service Unavailable"}
  @refusal {:error, -32_601, "method not found"}
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111180c0"

  test "an only route sends logs to its provider alone while other reads stay in the pool" do
    world(~w(own paid), fn tenant, %{"paid" => paid} = fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"only" => ["paid"]}})

      Fleet.script(paid, "eth_getLogs", [{:answer, []}], @unavailable)
      assert {%{"result" => []}, ["paid"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"error" => _}, ["paid"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"result" => "0x10"}, ["own"]} = call(tenant, fleets, "eth_getBalance", balance())

      pinned =
        Rpc.call(%{rpc_url: tenant.rpc_url <> "?provider=own"}, "eth_getLogs", logs())

      assert pinned.body["error"]["data"]["reason"] == "pin_outside_route"
    end)
  end

  test "a prefer route tries its provider first and falls back to the pool" do
    world(~w(own paid), fn tenant, %{"own" => own, "paid" => paid} = fleets ->
      route!(tenant, fleets, %{"eth_call" => %{"prefer" => ["paid"]}})
      params = [%{"to" => address()}, "latest"]

      Fleet.script(paid, "eth_call", [{:answer, "0x01"}, @unavailable])
      Fleet.script(own, "eth_call", [], {:answer, "0x02"})
      assert {%{"result" => "0x01"}, ["paid"]} = call(tenant, fleets, "eth_call", params)
      assert {%{"result" => "0x02"}, ["own", "paid"]} = call(tenant, fleets, "eth_call", params)
    end)
  end

  test "a reserved provider serves its route and never an ordinary read" do
    world(~w(node indexer), fn tenant, %{"node" => node, "indexer" => indexer} = fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"prefer" => ["indexer"]}}, ["indexer"])

      Fleet.script(indexer, "eth_getLogs", [{:answer, []}, @unavailable])
      Fleet.script(node, "eth_getLogs", [], {:answer, []})
      assert {%{"result" => []}, ["indexer"]} = call(tenant, fleets, "eth_getLogs", logs())

      assert {%{"result" => []}, ["indexer", "node"]} =
               call(tenant, fleets, "eth_getLogs", logs())

      # A failing pool still never reaches the reserved provider.
      Fleet.script(node, "eth_getBalance", [], @unavailable)
      assert {%{"error" => _}, ["node"]} = call(tenant, fleets, "eth_getBalance", balance())

      pinned =
        Rpc.call(%{rpc_url: tenant.rpc_url <> "?provider=indexer"}, "eth_getBalance", balance())

      assert pinned.body["error"]["data"]["reason"] == "provider_reserved"
    end)
  end

  test "a learned refuser's last-resort reach never crosses an only route or reaches a reserved provider" do
    world(~w(listed spare outside), fn tenant,
                                       %{
                                         "listed" => listed,
                                         "outside" => outside,
                                         "spare" => spare
                                       } = fleets ->
      learn(tenant, outside, "eth_getCode")
      learn(tenant, spare, "eth_getCode")
      Fleet.script(listed, "eth_getCode", [], @unavailable)
      Fleet.script(spare, "eth_getCode", [], {:answer, "0x11"})
      Fleet.script(outside, "eth_getCode", [], {:answer, "0x11"})

      # With no route, the learned refusers are the read's last resort, spare first by priority.
      assert {%{"result" => "0x11"}, ["listed", "spare"]} =
               call(tenant, fleets, "eth_getCode", balance())

      route!(
        tenant,
        fleets,
        %{"eth_getCode" => %{"only" => ["listed"]}, "sends" => %{"only" => ["spare"]}},
        ["spare"]
      )

      assert {%{"error" => _}, ["listed"]} = call(tenant, fleets, "eth_getCode", balance())

      # With no route for the read, spare is reserved for sends alone. The last resort that
      # reached it first above now reaches outside: spare is out of the narrowed set.
      route!(tenant, fleets, %{"sends" => %{"only" => ["spare"]}}, ["spare"])

      assert {%{"result" => "0x11"}, ["listed", "outside"]} =
               call(tenant, fleets, "eth_getCode", balance())
    end)
  end

  test "routes and roles the chain's providers contradict are refused at load" do
    world(~w(own paid), fn tenant, fleets ->
      blocked = %{"limits" => %{"methods_blocked" => ["eth_getLogs"]}}

      for {providers, routes, path, message} <- [
            {%{"own" => %{"role" => "reserved"}}, %{}, "providers.own.role", "no route names it"},
            {%{}, %{"eth_getLogs" => %{"only" => ["missing"]}}, "routes.eth_getLogs.only",
             "which this chain does not have"},
            {%{"paid" => blocked}, %{"eth_getLogs" => %{"only" => ["paid"]}},
             "routes.eth_getLogs.only", "declares that it refuses eth_getLogs"},
            {%{"paid" => mempool_refuser()}, %{"eth_callBundle" => %{"only" => ["paid"]}},
             "routes.eth_callBundle.only", "declares that it refuses eth_callBundle"},
            {%{}, %{"reads" => %{"only" => ["paid"]}}, "routes.reads", "is not a route key"},
            {%{}, false, "routes", "expected mapping keyed by method name or sends"},
            {%{"own" => %{"role" => "backup"}}, %{}, "role", ""}
          ] do
        reason =
          Tenant.reject_replace!(tenant, fleets.ordered,
            providers: providers,
            chain: %{"routes" => routes}
          )

        assert inspect(reason) =~ path
        assert inspect(reason) =~ message

        assert {%{"result" => "0x10"}, ["own"]} =
                 call(tenant, fleets, "eth_getBalance", balance())
      end
    end)
  end

  test "runtime provider changes, runtime chains and profile updates meet the checks a file meets" do
    world(~w(own paid), fn tenant, fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"only" => ["paid"]}})
      profile = Lasso.Config.ProfileId.for_system(tenant.profile)

      assert {:error, {:invalid_profile_config, path, reason}} =
               Lasso.Providers.update_provider(
                 profile,
                 31_337,
                 "paid",
                 %{
                   role: "reserved"
                 },
                 []
               )

      assert path =~ "paid.role"
      assert reason =~ "reserve it in the chain's routing"

      assert {:error, {:invalid_routing, path, reason}} =
               Lasso.Providers.update_provider(
                 profile,
                 31_337,
                 "paid",
                 %{
                   capabilities: %{unsupported_methods: ["eth_getLogs"]}
                 },
                 []
               )

      assert path =~ "routes.eth_getLogs.only"
      assert reason =~ "declares that it refuses eth_getLogs"
      assert {_logs, ["paid"]} = call(tenant, fleets, "eth_getLogs", logs())

      store = Process.whereis(Lasso.Config.ConfigStore)

      # A profile update publishes built routing, so a struct the file schema never saw is
      # checked before publication and the working read keeps its provider.
      {:ok, backend} =
        Lasso.Config.Backend.File.init(profiles_dir: System.fetch_env!("LASSO_PROFILES_DIR"))

      {:ok, specs} = Lasso.Config.Backend.File.load_all(backend)
      spec = Enum.find(specs, &(&1.slug == tenant.profile))
      [{name, chain}] = Map.to_list(spec.chains)

      for routing <- [
            %Lasso.Config.ChainConfig.Routing{
              reserved: ["own"],
              routes: %{"reads" => {:only, ["own"]}}
            },
            %Lasso.Config.ChainConfig.Routing{routes: %{"eth_getLogs" => {:only, []}}},
            %Lasso.Config.ChainConfig.Routing{routes: %{"eth_getLogs" => {:first, ["paid"]}}},
            %Lasso.Config.ChainConfig.Routing{
              routes: %{"eth_getLogs" => {:only, ["paid", "paid"]}}
            },
            %Lasso.Config.ChainConfig.Routing{reserved: "own", routes: %{}},
            %Lasso.Config.ChainConfig.Routing{routes: false},
            %Lasso.Config.ChainConfig.Routing{routes: %{{:eth, :getBalance} => {:only, ["own"]}}}
          ] do
        assert {:error, reason} =
                 Lasso.Config.ConfigStore.update_profile(%{
                   spec
                   | chains: %{name => %{chain | routing: routing}}
                 })

        assert inspect(reason) =~ "invalid_routing"

        assert {%{"result" => "0x10"}, ["own"]} =
                 call(tenant, fleets, "eth_getBalance", balance())
      end

      chain_id = 900_000 + Lasso.Test.Harness.Unique.integer()

      relay = %{id: "relay", url: "http://127.0.0.1:9/relay", role: "reserved"}
      node = %{id: "node", url: "http://127.0.0.1:9/node"}

      for {providers, routes} <- [
            {[node, relay], false},
            {[node, relay], %{"reads" => %{"only" => ["relay"]}}},
            {[node, relay], %{"sends" => %{"only" => ["missing"]}}},
            {[node, relay], %{}},
            {[node, %{relay | role: "archive"}], %{"sends" => %{"only" => ["relay"]}}},
            {[node, %{relay | role: false}], %{"sends" => %{"only" => ["relay"]}}},
            {[node, relay], %{{:eth, :getBalance} => %{"only" => ["node"]}}},
            {[node, relay], %{"sends" => %{{:only} => ["relay"]}}}
          ] do
        assert {:error, _reason} =
                 validate_chain_document(chain_id, providers, routes)
      end

      # Malformed provider input returns an error before anything is built from it.
      for providers <- [
            [{:node}],
            [%{node | id: {:node}}],
            [Map.put(node, {:bad}, true)],
            [Map.put(node, :request_budget, %{{:bad} => true})],
            [Map.put(node, :request_budget, %{requests_per_second: 0})],
            :node
          ] do
        assert {:error, {:invalid_profile_config, _path, _reason}} =
                 validate_chain_document(chain_id, providers, %{})
      end

      for attrs <- [%{{:bad} => true}, %{headers: %{{:bad} => "x"}}] do
        assert {:error, {:invalid_profile_config, _path, _reason}} =
                 Lasso.Providers.add_provider(
                   profile,
                   31_337,
                   Map.merge(%{id: "added", url: "http://127.0.0.1:9/added"}, attrs),
                   []
                 )

        assert {:error, {:invalid_profile_config, _path, _reason}} =
                 Lasso.Providers.update_provider(profile, 31_337, "paid", attrs, [])
      end

      assert Process.whereis(Lasso.Config.ConfigStore) == store

      assert :ok =
               Lasso.Testing.ChainHelper.put_chain(profile, chain_id, %{
                 providers: [node, relay],
                 routes: %{"sends" => %{"only" => ["relay"]}}
               })

      try do
        assert {:ok, %{routing: %{reserved: ["relay"], routes: %{"sends" => {:only, ["relay"]}}}}} =
                 Lasso.Config.ConfigStore.get_chain(profile, chain_id)
      after
        Lasso.Testing.ChainHelper.remove_chain(profile, chain_id)
      end
    end)
  end

  test "each batch entry takes its own route" do
    world(~w(own paid), fn tenant, %{"own" => own, "paid" => paid} = fleets ->
      route!(tenant, fleets, %{"eth_getLogs" => %{"only" => ["paid"]}})
      Fleet.script(paid, "eth_getLogs", [], {:answer, []})
      Fleet.script(own, "eth_call", [], {:answer, "0x02"})
      before = cursors(fleets)

      response =
        batch(tenant, [{"eth_getLogs", logs()}, {"eth_call", [%{"to" => address()}, "latest"]}])

      assert Enum.sort_by(response, & &1["id"]) |> Enum.map(& &1["result"]) == [[], "0x02"]
      assert reached(fleets, before, "eth_getLogs") == ["paid"]
      assert reached(fleets, before, "eth_call") == ["own"]
    end)
  end

  test "each batch entry reports the route it took" do
    world(~w(node relay), fn tenant, %{"relay" => relay} = fleets ->
      route!(tenant, fleets, %{"sends" => %{"only" => ["relay"]}}, ["relay"])
      hash = "0x" <> String.duplicate("ab", 32)
      Fleet.script(relay, "eth_sendRawTransaction", [], {:answer, hash})
      chained = %{lasso_meta: %{"selected_provider" => %{"id" => "upstream"}}}
      Fleet.script(fleets["node"], "eth_getBalance", [], {:answer, "0x10", chained})
      sends = %{"key" => "sends", "mode" => "only", "providers" => ["relay"]}
      entries = [{"eth_getBalance", balance()}, {"eth_sendRawTransaction", [@raw]}]

      {_headers, [read, send], raw} = batch_response(tenant, entries, "body")
      assert length(String.split(raw, ~s("lasso_meta"))) == 3
      assert {read["id"], read["result"]} == {0, "0x10"}
      assert {send["id"], send["result"]} == {1, hash}
      assert served(read["lasso_meta"]) == {"node", nil}
      assert served(send["lasso_meta"]) == {"relay", sends}

      {headers, [_read, _send], _raw} = batch_response(tenant, entries, "headers")

      meta =
        headers
        |> header!("x-lasso-meta")
        |> Base.url_decode64!(padding: false)
        |> Jason.decode!()

      assert Enum.map(meta, &served/1) == [{"node", nil}, {"relay", sends}]

      assert header!(headers, "x-lasso-request-id") ==
               Enum.map_join(meta, ", ", & &1["request_id"])
    end)
  end

  test "a provider declaring mempool unsupported is never sent a routed bundle simulation" do
    world(~w(node paid relay), fn tenant, %{"relay" => relay} = fleets ->
      Tenant.replace!(tenant, fleets.ordered,
        providers: %{"node" => mempool_refuser(), "relay" => %{"role" => "reserved"}},
        chain: %{"routes" => %{"sends" => %{"prefer" => ["relay"]}}}
      )

      Fleet.script(relay, "eth_callBundle", [], @unavailable)
      params = [%{"txs" => ["0x02f86c01"], "blockNumber" => "0x1"}]

      assert {%{"result" => "0x10"}, ["paid", "relay"]} =
               call(tenant, fleets, "eth_callBundle", params)

      # A sends route is checked against eth_sendRawTransaction, so a relay that refuses only
      # bundle simulations or the trace API still loads.
      Tenant.replace!(tenant, fleets.ordered,
        providers: %{
          "relay" => %{
            "role" => "reserved",
            "capabilities" => %{
              "unsupported_categories" => ["trace"],
              "unsupported_methods" => ["eth_callBundle"]
            }
          }
        },
        chain: %{"routes" => %{"sends" => %{"only" => ["relay"]}}}
      )
    end)
  end

  test "a pinned subscription stops serving once a reload takes its provider out of the eth_subscribe route" do
    world(~w(own paid), fn tenant, %{"paid" => paid} = fleets ->
      ws = subscribable(tenant, fleets)
      wire = wire!(tenant, "provider/paid")

      try do
        {subscription, upstream} = subscribe!(wire, paid)
        Fleet.notify(upstream, head(1000))
        assert_head(wire, subscription, 1000)

        reserve_for_sends!(tenant, fleets, ws, "paid")
        await_not_serving(tenant, "paid")

        Fleet.notify(upstream, head(1001))
        refute 1001 in heads(wire, subscription)
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "an unpinned subscription fails over to a source the route allows when its provider is reserved" do
    world(~w(paid own), fn tenant, %{"paid" => paid, "own" => own} = fleets ->
      ws = subscribable(tenant, fleets)
      Rpc.await_upstream_websocket(tenant, paid)
      wire = wire!(tenant, "priority")

      try do
        {subscription, upstream} = subscribe!(wire, paid)
        Fleet.notify(upstream, head(1000))
        assert_head(wire, subscription, 1000)

        completed = Settle.listen([:lasso, :subs, :failover, :completed])
        reserve_for_sends!(tenant, fleets, ws, "paid")
        replacement = upstream_subscription(own)
        Settle.event(completed, &(&1.chain_id == 31_337 and &1.key == "{:newHeads}"))
        await_not_serving(tenant, "paid")

        Fleet.notify(upstream, head(1002))
        Fleet.notify(replacement, head(1001))
        received = heads(wire, subscription)
        assert 1001 in received
        refute 1002 in received
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "a failover backfills from a reserved archive whose routes leave eth_blockNumber unnamed" do
    world(~w(paid own archive), fn tenant,
                                   %{"paid" => paid, "own" => own, "archive" => archive} = fleets ->
      ws = subscribable(tenant, fleets)

      archived = %{
        "eth_getBlockByNumber" => %{"only" => ["archive"]},
        "eth_getLogs" => %{"only" => ["archive"]}
      }

      Tenant.replace!(tenant, fleets.ordered,
        providers: Map.update!(ws, "archive", &Map.put(&1, "role", "reserved")),
        chain: %{"routes" => archived}
      )

      Rpc.await_upstream_websocket(tenant, paid)
      wire = wire!(tenant, "priority")

      try do
        {subscription, upstream} = subscribe!(wire, paid)
        Fleet.notify(upstream, head(1000))
        assert_head(wire, subscription, 1000)
        Fleet.drain(archive)

        completed = Settle.listen([:lasso, :subs, :failover, :completed])

        Tenant.replace!(tenant, fleets.ordered,
          providers:
            ws
            |> Map.update!("archive", &Map.put(&1, "role", "reserved"))
            |> Map.update!("paid", &Map.put(&1, "role", "reserved")),
          chain: %{"routes" => Map.put(archived, "sends", %{"only" => ["paid"]})}
        )

        replacement = upstream_subscription(own)
        Settle.event(completed, &(&1.chain_id == 31_337 and &1.key == "{:newHeads}"))
        assert "eth_blockNumber" in Enum.map(Fleet.drain(archive), & &1.request["method"])

        Fleet.notify(replacement, head(1001))
        assert_head(wire, subscription, 1001)
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "a delayed backfill retry takes the first queued source the backfill routes still allow" do
    world(~w(paid own archive mirror), fn tenant, %{"paid" => paid, "own" => own} = fleets ->
      sources = [fleets["archive"], fleets["mirror"]]

      for fleet <- fleets.ordered do
        Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block/1})
        Fleet.script(fleet, "eth_blockNumber", [], {:answer, "0x3e8"})
      end

      ws =
        Map.new([paid, own], &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}})

      backfill = &%{"eth_getBlockByNumber" => %{"only" => &1}}

      Tenant.replace!(tenant, fleets.ordered,
        providers: ws,
        chain: %{"routes" => backfill.(~w(archive mirror))}
      )

      Rpc.await_upstream_websocket(tenant, paid)
      wire = wire!(tenant, "priority")

      try do
        {subscription, upstream} = subscribe!(wire, paid)
        Fleet.notify(upstream, head(1000))
        assert_head(wire, subscription, 1000)

        Fleet.script(own, "eth_blockNumber", [], {:answer, "0x3e9"})

        for fleet <- sources,
            do: Fleet.script(fleet, "eth_blockNumber", [{:hold, :head}], {:answer, "0x3e9"})

        completed = Settle.listen([:lasso, :subs, :failover, :completed])
        reserved = Map.update!(ws, "paid", &Map.put(&1, "role", "reserved"))
        sends = %{"sends" => %{"only" => ["paid"]}}

        Tenant.replace!(tenant, fleets.ordered,
          providers: reserved,
          chain: %{"routes" => Map.merge(sends, backfill.(~w(archive mirror)))}
        )

        # The first source's blocks are refused at connection admission, which queues it, and
        # the retry moves to the other source.
        first = held_head(sources)
        refuse_connections!(tenant, first)
        [second] = sources -- [first]
        ^second = held_head([second])

        # The queued first source leaves the backfill route, and the second is refused too.
        Tenant.replace!(tenant, fleets.ordered,
          providers: reserved,
          chain: %{"routes" => Map.merge(sends, backfill.([second.name]))}
        )

        refuse_connections!(tenant, second)
        upstream_subscription(own)
        Settle.event(completed, &(&1.chain_id == 31_337 and &1.key == "{:newHeads}"), 10_000)
        assert_head(wire, subscription, 1001)
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "a chain transactions block is refused with the route that replaces it" do
    world(~w(own relay), fn tenant, fleets ->
      reason =
        Tenant.reject_replace!(tenant, fleets.ordered,
          chain: %{"transactions" => %{"providers" => ["relay"], "fallback" => "none"}}
        )

      assert inspect(reason) =~ "chains.anvil.transactions"
      assert inspect(reason) =~ "routes: {sends: {only: [relay]}}"
      assert inspect(reason) =~ "role: reserved"
      assert {%{"result" => "0x10"}, ["own"]} = call(tenant, fleets, "eth_getBalance", balance())
    end)
  end

  defp validate_chain_document(chain_id, providers, routes) do
    alias Lasso.Config.{Backend.File, ChainConfig.Routing, FileSchema}

    chain =
      Lasso.Fleet.Document.stringify(%{chain_id: chain_id, providers: providers, routes: routes})

    :ok = FileSchema.validate_chains!(%{"test-chain" => chain})
    configs = Enum.map(chain["providers"], &File.parse_provider/1)

    case Routing.from_chain(chain, configs) do
      {:error, path, reason} -> {:error, {:invalid_routing, path, reason}}
      {:ok, routing} -> {:ok, routing}
    end
  catch
    {:invalid_profile_config, _, _} = reason -> {:error, reason}
  end

  defp world(names, scenario) do
    fleets = Map.new(names, &{&1, Fleet.start!(self(), &1)})
    ordered = Enum.map(names, &fleets[&1])

    try do
      tenant = Tenant.open!(ordered)

      try do
        scenario.(tenant, Map.put(fleets, :ordered, ordered))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(ordered, &Fleet.stop/1)
    end
  end

  defp route!(tenant, fleets, routes, reserved \\ []),
    do:
      Tenant.replace!(tenant, fleets.ordered,
        providers: Map.new(reserved, &{&1, %{"role" => "reserved"}}),
        chain: %{"routes" => routes}
      )

  defp learn(tenant, fleet, method) do
    Fleet.script(fleet, method, [], @refusal)
    pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}

    for _ <- 1..4 do
      assert Rpc.call(pinned, method, balance()).body["error"]["code"] == -32_601

      Settle.await("refusal feedback applied", fn ->
        case Lasso.Core.ProjectionDispatcher.stats(
               Lasso.ExecutionProjectionDispatcher,
               :learned_feedback
             ) do
          %{retained_items: 0} -> {:ok, :drained}
          stats -> stats
        end
      end)
    end

    Settle.await("method refusal learned for #{fleet.name}", fn ->
      if Enum.any?(Tenant.knowledge!(tenant, fleet), &(&1["kind"] == "method_refusal")),
        do: {:ok, :learned},
        else: :pending
    end)
  end

  # The response and the sorted names of the fleets the request reached: fleet ledgers are
  # ordered within each fleet, not across them, so a first choice shows as a single send.
  defp call(tenant, fleets, method, params) do
    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(tenant, method, params) end,
        fleets.ordered,
        %{method: method, params: params}
      )

    {response.body, sends |> Enum.map(& &1.fleet) |> Enum.sort()}
  end

  defp subscribable(tenant, fleets) do
    for fleet <- fleets.ordered do
      Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, head(1000)})
      Fleet.script(fleet, "eth_blockNumber", [], {:answer, "0x3e8"})
    end

    ws =
      Map.new(fleets.ordered, &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}})

    Tenant.replace!(tenant, fleets.ordered, providers: ws)
    ws
  end

  defp reserve_for_sends!(tenant, fleets, ws, name) do
    Tenant.replace!(tenant, fleets.ordered,
      providers: Map.update!(ws, name, &Map.put(&1, "role", "reserved")),
      chain: %{"routes" => %{"sends" => %{"only" => [name]}}}
    )
  end

  # Only the backfill sources hold their head read, so the hold names the source reached.
  defp held_head(fleets) do
    receive do
      {:fleet, pid, %{action: {:hold, :head}}} -> Enum.find(fleets, &(&1.pid == pid))
    after
      5_000 -> flunk("no backfill head read reached #{Enum.map_join(fleets, ", ", & &1.name)}")
    end
  end

  # Opens the source's HTTP circuit with connection failures while its backfill head read is
  # held, then answers the read, so the source's next backfill request meets the open circuit.
  defp refuse_connections!(tenant, fleet) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
    breaker = {instance, :http}
    pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
    :ok = Fleet.suspend_listener(fleet)

    Settle.await("#{fleet.name} connection circuit open", fn ->
      Rpc.call(pinned, "web3_clientVersion")

      if Lasso.Core.Support.CircuitBreaker.get_state(breaker).state == :open,
        do: {:ok, :open},
        else: :pending
    end)

    :ok = Fleet.resume_listener(fleet)
    :ok = Fleet.release(fleet, :head, {:answer, "0x3e9"})
  end

  defp block(%{"params" => ["0x" <> number | _]}),
    do: {:answer, head(String.to_integer(number, 16))}

  defp wire!(tenant, path) do
    uri = %{
      URI.parse(tenant.rpc_url)
      | scheme: "ws",
        path: "/ws/rpc/profile/#{tenant.profile}/#{path}/31337",
        query: nil
    }

    Rpc.wire!(URI.to_string(uri))
  end

  defp subscribe!(wire, fleet) do
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    ref = wire.reference
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    {Jason.decode!(bytes)["result"], upstream_subscription(fleet)}
  end

  defp upstream_subscription(fleet) do
    Settle.await("#{fleet.name} upstream subscription", fn ->
      case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
        nil -> :pending
        report -> {:ok, report}
      end
    end)
  end

  # Joins the pool's membership reconciliation after a reload.
  defp await_not_serving(tenant, name) do
    Settle.await("#{name} no longer serves a subscription", fn ->
      pool = :sys.get_state(Pool.via(tenant.profile, 31_337))

      if Enum.any?(
           Map.values(pool.keys),
           &(&1.status == :active and &1.primary_provider_id == name)
         ),
         do: :pending,
         else: {:ok, :settled}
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

  defp assert_head(wire, subscription, height),
    do: assert(height in heads(wire, subscription, height))

  # The heights delivered on `subscription` within a second, or until `height` arrives.
  defp heads(wire, subscription, height \\ nil, acc \\ []) do
    ref = wire.reference

    receive do
      {:rpc_frame, ^ref, {:text, bytes}} ->
        case Jason.decode!(bytes) do
          %{"params" => %{"subscription" => ^subscription, "result" => %{"number" => number}}} ->
            observed = String.to_integer(String.replace_prefix(number, "0x", ""), 16)

            if observed == height,
              do: [observed | acc],
              else: heads(wire, subscription, height, [observed | acc])

          _other ->
            heads(wire, subscription, height, acc)
        end
    after
      1_000 -> acc
    end
  end

  defp batch(tenant, entries), do: tenant |> batch_response(entries, "none") |> elem(1)

  defp batch_response(tenant, entries, include_meta) do
    body =
      for {{method, params}, id} <- Enum.with_index(entries),
          do: %{jsonrpc: "2.0", id: id, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        tenant.rpc_url <> "?include_meta=" <> include_meta,
        [{"content-type", "application/json"}],
        Jason.encode!(body)
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    {response.headers, Jason.decode!(response.body), response.body}
  end

  defp header!(headers, name), do: headers |> List.keyfind!(name, 0) |> elem(1)
  defp served(meta), do: {meta["selected_provider"]["id"], meta["route"]}

  defp cursors(fleets), do: Enum.map(fleets.ordered, &length(Fleet.drain(&1)))

  defp reached(fleets, cursors, method) do
    for {fleet, cursor} <- Enum.zip(fleets.ordered, cursors),
        report <- fleet |> Fleet.drain() |> Enum.drop(cursor),
        report.request["method"] == method,
        do: fleet.name
  end

  defp mempool_refuser, do: %{"capabilities" => %{"unsupported_categories" => ["mempool"]}}

  defp balance, do: [address(), "latest"]
  defp logs, do: [%{"fromBlock" => "0x1", "toBlock" => "0x2", "address" => address()}]

  defp address do
    "0x" <>
      (Lasso.Test.Harness.Unique.integer()
       |> Integer.to_string(16)
       |> String.pad_leading(40, "0"))
  end
end
