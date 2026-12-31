defmodule Lasso.Test.Harness.DeclaredRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.BlockSync.Worker
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.{Catalog, HeadEvidence}
  alias Lasso.RPC.Providers.CapabilityObservation
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-declared-refusal-1"]
  @address "0x0000000000000000000000000000000000000001"
  @slow_budget %{"requests_per_second" => 0.0833, "burst" => 1}
  @chain_id 31_337
  @no_subscribe %{"supported_methods" => ["eth_gasPrice", "eth_blockNumber"]}
  @observing %{
    "monitoring" => %{
      "http_heads_interval_ms" => 1_000,
      "http_backup_interval_ms" => 3_000,
      "chain_identity_interval_ms" => 1_000
    }
  }
  @capped %{"capabilities" => %{"limits" => %{"max_block_range" => 10}}}

  test "a log range every declared cap refuses is answered locally without spending a budget" do
    providers = %{
      "node" => %{"capabilities" => %{"limits" => %{"max_block_range" => 1_000}}},
      "indexer" => %{
        "capabilities" => %{"limits" => %{"max_block_range" => 10_000}},
        "request_budget" => @slow_budget
      }
    }

    world(~w(node indexer), providers, fn tenant, fleets ->
      for _ <- 1..3 do
        assert {%{"error" => error}, []} = call(tenant, fleets, "eth_getLogs", logs(50_000))
        assert error["code"] == -32_005
        assert error["data"]["reason"] == "log_range_too_large"
        assert error["data"]["max_block_range"] == 10_000
      end

      # The budget's single token is still there for a range the indexer declares it serves.
      Fleet.script(fleets["indexer"], "eth_getLogs", [], {:answer, []})
      assert {%{"result" => []}, ["indexer"]} = call(tenant, fleets, "eth_getLogs", logs(5_000))
    end)
  end

  test "a declared state window skips old reads and still serves the tip" do
    declaration = %{
      "capabilities" => %{"limits" => %{"history_from" => %{"state" => %{"age" => 128}}}}
    }

    world(~w(primary peer), %{"primary" => declaration}, fn tenant, fleets ->
      observe_qualified_head(tenant, fleets, 1_000)

      assert {%{"result" => "0x10"}, ["peer"]} =
               call(tenant, fleets, "eth_getBalance", [@address, "0x0"])

      assert {%{"result" => "0x10"}, ["primary"]} =
               call(tenant, fleets, "eth_getBalance", balance())

      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=primary"}

      assert {%{"error" => %{"data" => %{"reason" => "archive_required"}}}, []} =
               call(pinned, fleets, "eth_getBalance", [@address, "0x0"])

      hash = "0x" <> String.duplicate("ab", 32)

      for selector <- [hash, %{"blockHash" => hash}] do
        assert {%{"result" => "0x10"}, ["peer"]} =
                 call(tenant, fleets, "eth_getBalance", [@address, selector])
      end
    end)
  end

  test "a partial legacy depth keeps other state methods available" do
    limits = %{"max_block_age" => 64, "block_age_methods" => ["eth_call"]}
    providers = Map.new(~w(primary peer), &{&1, %{"capabilities" => %{"limits" => limits}}})

    world(~w(primary peer), providers, fn tenant, fleets ->
      observe_qualified_head(tenant, fleets, 1_000)
      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=primary"}

      for target <- [tenant, pinned] do
        assert {%{"result" => "0x10"}, ["primary"]} =
                 call(target, fleets, "eth_getBalance", [@address, "0x1"])
      end
    end)
  end

  test "a single head observation does not enforce a declared age" do
    declaration = %{
      "capabilities" => %{"limits" => %{"history_from" => %{"state" => %{"age" => 64}}}}
    }

    world(["primary"], %{"primary" => declaration}, fn tenant, fleets ->
      assert Rpc.call(tenant, "eth_blockNumber").body["result"] == "0x3e8"

      Settle.await("single head stays uncorroborated", fn ->
        case HeadEvidence.snapshot(tenant.profile, @chain_id) do
          {:ok, %{qualification: :uncorroborated, reference_height: 1_000}} -> {:ok, true}
          _ -> :pending
        end
      end)

      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=primary"}

      for target <- [tenant, pinned] do
        assert {%{"result" => "0x10"}, ["primary"]} =
                 call(target, fleets, "eth_getBalance", [@address, "0x1"])
      end
    end)
  end

  test "a bare debug block hash defers a finite-depth provider" do
    declaration = %{
      "capabilities" => %{"limits" => %{"history_from" => %{"debug" => %{"age" => 128}}}}
    }

    world(~w(primary peer), %{"primary" => declaration}, fn tenant, fleets ->
      method = "debug_storageRangeAt"
      hash = "0x" <> String.duplicate("ab", 32)
      params = [hash, 0, @address, "0x" <> String.duplicate("00", 32), 1]

      for name <- ~w(primary peer), do: Fleet.script(fleets[name], method, [], {:answer, %{}})

      assert {%{"result" => %{}}, ["peer"]} = call(tenant, fleets, method, params)
    end)
  end

  test "history excluding every method-capable provider returns an archive refusal" do
    floor = %{
      "capabilities" => %{"limits" => %{"history_from" => %{"state" => %{"block" => 128}}}}
    }

    unsupported = %{"capabilities" => %{"unsupported_methods" => ["eth_getBalance"]}}

    world(~w(primary peer), %{"primary" => floor, "peer" => unsupported}, fn tenant, fleets ->
      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=primary"}

      for target <- [tenant, pinned] do
        assert {%{
                  "error" => %{
                    "code" => -32_000,
                    "data" => %{"reason" => "archive_required", "upstream_attempts" => 0}
                  }
                }, []} = call(target, fleets, "eth_getBalance", [@address, "0x1"])
      end
    end)
  end

  test "a method every provider declares unsupported is refused without a send" do
    unsupported = %{"capabilities" => %{"unsupported_categories" => ["trace", "debug"]}}
    names = ~w(full-a full-b full-c)

    world(names, Map.new(names, &{&1, unsupported}), fn tenant, fleets ->
      for strategy <- ~w(priority load-balanced fastest balanced-fast) do
        routed = %{
          tenant
          | rpc_url: String.replace(tenant.rpc_url, "/priority/", "/#{strategy}/")
        }

        params = [%{"fromBlock" => "0x1", "toBlock" => "0x2"}]

        assert {%{"error" => error}, []} = call(routed, fleets, "trace_filter", params)
        assert error["code"] == -32_601
        assert error["message"] == "Method not supported by proxy"
      end
    end)
  end

  test "a provider with an allow list gets only the methods it names" do
    listed = %{"capabilities" => %{"supported_methods" => ["eth_getLogs", "eth_getBlock*"]}}

    world(~w(listed rest), %{"listed" => listed}, fn tenant, fleets ->
      for fleet <- fleets.ordered, do: Fleet.script(fleet, "eth_getLogs", [], {:answer, []})

      assert {%{"result" => []}, ["listed"]} = call(tenant, fleets, "eth_getLogs", logs(5))

      assert {%{"result" => %{}}, ["listed"]} =
               call(tenant, fleets, "eth_getBlockByNumber", ["0x1", false])

      assert {%{"result" => "0x10"}, ["rest"]} =
               call(tenant, fleets, "eth_getBalance", balance())
    end)
  end

  test "a method no allow list names is refused without a send, alone and in a batch" do
    reads = %{
      "capabilities" => %{
        "supported_methods" => ["eth_get*"],
        "unsupported_methods" => ["eth_getProof*"]
      }
    }

    world(~w(a b), %{"a" => reads, "b" => reads}, fn tenant, fleets ->
      for {method, params} <- [
            {"eth_gasPrice", []},
            {"eth_getProof", [@address, [], "latest"]},
            {"foo_bar", []}
          ] do
        assert {%{"error" => %{"code" => -32_601}}, []} = call(tenant, fleets, method, params)
      end

      batch =
        for {{method, params}, id} <-
              Enum.with_index([
                {"eth_getBalance", balance()},
                {"eth_gasPrice", []},
                {"eth_chainId", []}
              ]),
            do: %{jsonrpc: "2.0", id: id, method: method, params: params}

      wire = wire!(tenant)

      try do
        for send_batch <- [&http_batch(tenant, &1), &ws_batch(wire, &1)] do
          {replies, sends} =
            Settle.closed(
              fn -> send_batch.(batch) end,
              fleets.ordered,
              %{method: "eth_gasPrice", params: []}
            )

          assert [
                   %{"id" => 0, "result" => "0x10"},
                   %{"id" => 1, "error" => %{"code" => -32_601}},
                   %{"id" => 2, "result" => "0x" <> chain_id}
                 ] = replies

          assert String.to_integer(chain_id, 16) == @chain_id
          assert sends == []
        end
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "an allow list without eth_subscribe keeps client subscriptions off its provider" do
    world(~w(listed rest), %{}, fn tenant, %{"listed" => listed, "rest" => rest} = fleets ->
      Tenant.replace!(tenant, fleets.ordered,
        providers: %{
          "listed" => %{
            "ws_url" => listed.ws_url,
            "capabilities" => %{"supported_methods" => ["eth_gasPrice"]}
          },
          "rest" => %{"ws_url" => rest.ws_url}
        }
      )

      Enum.each(fleets.ordered, &Rpc.await_upstream_websocket(tenant, &1))
      wire = wire!(tenant)

      try do
        Rpc.send!(wire, "eth_subscribe", ["logs", %{}], "sub")
        assert %{"id" => "sub", "result" => _} = ws_reply(wire)

        assert ["rest"] =
                 for(
                   fleet <- fleets.ordered,
                   %{request: %{"method" => "eth_subscribe"}} <- Fleet.drain(fleet),
                   do: fleet.name
                 )
      after
        Rpc.close!(wire)
      end
    end)
  end

  test "a subscription every WebSocket provider's allow list leaves out is refused without a send" do
    world(~w(a b http), %{}, fn tenant, %{"a" => a, "b" => b} = fleets ->
      listed = %{"supported_methods" => ["eth_gasPrice"]}

      Tenant.replace!(tenant, fleets.ordered,
        providers: %{
          "a" => %{"ws_url" => a.ws_url, "capabilities" => listed},
          "b" => %{"ws_url" => b.ws_url, "capabilities" => listed}
        }
      )

      Enum.each([a, b], &Rpc.await_upstream_websocket(tenant, &1))

      for target <- [tenant, %{tenant | rpc_url: tenant.rpc_url <> "?provider=a"}] do
        wire = wire!(target)

        try do
          for params <- [["newHeads"], ["logs", %{}]] do
            Rpc.send!(wire, "eth_subscribe", params, "sub")

            assert %{
                     "id" => "sub",
                     "error" => %{"code" => -32_601, "message" => "Method not supported by proxy"}
                   } = ws_reply(wire)
          end
        after
          Rpc.close!(wire)
        end
      end

      assert [] =
               for(
                 fleet <- fleets.ordered,
                 %{request: %{"method" => "eth_subscribe"}} <- Fleet.drain(fleet),
                 do: fleet.name
               )
    end)
  end

  test "background newHeads stays off a provider whose list leaves out eth_subscribe" do
    world(~w(listed rest), %{}, fn tenant, %{"listed" => listed, "rest" => rest} = fleets ->
      record_connections(fleets.ordered)

      Tenant.replace!(tenant, fleets.ordered,
        providers: %{"listed" => observed(listed, @no_subscribe), "rest" => observed(rest)},
        chain: @observing
      )

      instance = Catalog.lookup_instance_id(tenant.profile, @chain_id, "listed")

      await_sends(rest, "eth_subscribe", 1)
      settle_socket(tenant, listed, instance)
      await_feed(instance, false)
      assert sends(listed, "eth_subscribe") == []

      before = length(sends(rest, "eth_subscribe"))
      Enum.each(fleets.ordered, &reconnect!/1)
      await_sends(rest, "eth_subscribe", before + 1)
      settle_socket(tenant, listed, instance)
      await_feed(instance, false)
      assert sends(listed, "eth_subscribe") == []

      # With its socket up and no feed, the head comes from polls at the normal interval.
      assert %{poll_interval_ms: 1_000} = await_polled_head(instance)
    end)
  end

  test "a profile that may not subscribe leaves another profile's background newHeads alone" do
    world(~w(shared), %{}, fn denied, %{"shared" => shared} = fleets ->
      record_connections(fleets.ordered)
      configure = &[providers: %{"shared" => observed(shared, &1)}, chain: @observing]
      Tenant.replace!(denied, fleets.ordered, configure.(@no_subscribe))
      other = Tenant.open!(fleets.ordered, configure.(%{}))

      try do
        instance = Catalog.lookup_instance_id(denied.profile, @chain_id, "shared")
        assert Catalog.lookup_instance_id(other.profile, @chain_id, "shared") == instance

        await_feed(instance, true)
        await_sends(shared, "eth_subscribe", 1)

        before = length(sends(shared, "eth_subscribe"))
        reconnect!(shared)
        await_sends(shared, "eth_subscribe", before + 1)
        assert %{ws_active_poll_interval_ms: 1_000} = await_feed(instance, true)

        # Neither profile may subscribe now, so the feed ends and a reconnect brings none back.
        Tenant.replace!(other, fleets.ordered, configure.(@no_subscribe))
        assert %{poll_interval_ms: 1_000} = await_feed(instance, false)
        before = length(sends(shared, "eth_subscribe"))
        reconnect!(shared)
        settle_socket(other, shared, instance)
        await_feed(instance, false)
        assert length(sends(shared, "eth_subscribe")) == before
        assert %{poll_interval_ms: 1_000} = await_polled_head(instance)

        Tenant.replace!(other, fleets.ordered, configure.(%{}))
        await_feed(instance, true)
        await_sends(shared, "eth_subscribe", before + 1)
      after
        Tenant.close!(other)
      end
    end)
  end

  test "a shared upstream's head polls use a profile that asks for them and allows them" do
    world(~w(shared), %{}, fn one, %{"shared" => shared} = fleets ->
      other = Tenant.open!(fleets.ordered)
      polling = observed(shared, @no_subscribe)
      denying = observed(shared, %{"supported_methods" => ["eth_gasPrice"]})
      silent = %{polling | "background_observations" => false}

      replace! =
        &Tenant.replace!(&1, fleets.ordered, providers: %{"shared" => &2}, chain: @observing)

      try do
        # The profile that must not carry the poll sorts first in one of the two orders.
        for refused <- [denying, silent], {quiet, eligible} <- [{one, other}, {other, one}] do
          replace!.(quiet, refused)
          replace!.(eligible, polling)
          instance = Catalog.lookup_instance_id(eligible.profile, @chain_id, "shared")
          assert Catalog.lookup_instance_id(quiet.profile, @chain_id, "shared") == instance
          settle_socket(eligible, shared, instance)
          await_feed(instance, false)
          polls = Settle.listen([:lasso, :block_sync, :poll, :completed])

          assert {_event, _measurements, %{outcome: :success, height: 1_000}} =
                   Settle.event(
                     polls,
                     &(&1.instance_id == instance and &1.profile == eligible.profile),
                     15_000
                   )

          Settle.unlisten(polls)
          assert %{poll_interval_ms: 1_000} = await_polled_head(instance)
        end

        # Once no profile allows the poll, nothing asks for one.
        Enum.each([one, other], &replace!.(&1, denying))
        instance = Catalog.lookup_instance_id(one.profile, @chain_id, "shared")

        Settle.await("head polls stopped", fn ->
          case Worker.get_status(@chain_id, instance) do
            {:ok, %{mode: :standby, http_status: nil}} -> {:ok, :stopped}
            status -> {:waiting, status}
          end
        end)
      after
        Tenant.close!(other)
      end
    end)
  end

  test "a private send no routed provider allows is refused and never leaves the route" do
    listed = %{"capabilities" => %{"supported_methods" => ["eth_sendRawTransaction"]}}
    raw = "0x02f86c0180843b9aca0082520894111111111111111111111111111111111180c0"

    world(~w(relay open), %{}, fn tenant, %{"relay" => relay} = fleets ->
      Fleet.script(
        relay,
        "eth_sendRawTransaction",
        [],
        {:answer, "0x" <> String.duplicate("ab", 32)}
      )

      Tenant.replace!(tenant, fleets.ordered,
        providers: %{"relay" => listed},
        chain: %{"routes" => %{"sends" => %{"only" => ["relay"]}}}
      )

      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=relay"}

      for target <- [tenant, pinned] do
        assert {%{"error" => error}, []} =
                 call(target, fleets, "eth_sendPrivateTransaction", [%{"tx" => raw}])

        assert %{"code" => -32_601, "message" => "Method not supported by proxy"} = error
        refute error["data"]["retryable"]
      end

      # The pool still can't be reached by naming it.
      outside = %{tenant | rpc_url: tenant.rpc_url <> "?provider=open"}

      assert {%{"error" => %{"code" => -32_602}}, []} =
               call(outside, fleets, "eth_sendPrivateTransaction", [%{"tx" => raw}])

      assert {%{"result" => _}, ["relay"]} =
               call(tenant, fleets, "eth_sendRawTransaction", [raw])
    end)
  end

  test "a subscription route left with no WebSocket provider refuses, and says why to a pin" do
    world(~w(http ws), %{}, fn tenant, %{"ws" => ws} = fleets ->
      Tenant.replace!(tenant, fleets.ordered,
        providers: %{
          "ws" => %{
            "ws_url" => ws.ws_url,
            "capabilities" => %{"supported_methods" => ["eth_gasPrice"]}
          }
        },
        chain: %{"routes" => %{"eth_subscribe" => %{"prefer" => ["http"]}}}
      )

      Rpc.await_upstream_websocket(tenant, ws)
      pinned = &%{tenant | rpc_url: tenant.rpc_url <> "?provider=" <> &1}

      for {target, code, reason} <- [
            {tenant, -32_000, "no_websocket_provider"},
            {pinned.("ws"), -32_601, "unsupported_method"},
            {pinned.("http"), -32_602, nil}
          ] do
        wire = wire!(target)

        try do
          for params <- [["newHeads"], ["logs", %{}]] do
            Rpc.send!(wire, "eth_subscribe", params, "sub")
            assert %{"id" => "sub", "error" => %{"code" => ^code} = error} = ws_reply(wire)
            if reason, do: assert(error["data"]["reason"] == reason)
          end
        after
          Rpc.close!(wire)
        end
      end

      for fleet <- fleets.ordered, do: assert(sends(fleet, "eth_subscribe") == [])
    end)
  end

  test "only a pinned HTTP eth_chainId follows the provider's list" do
    listed = %{"capabilities" => %{"supported_methods" => ["eth_gasPrice"]}}

    world(~w(listed open), %{"listed" => listed}, fn tenant, fleets ->
      pinned = &%{tenant | rpc_url: tenant.rpc_url <> "?provider=" <> &1}
      batch = [%{jsonrpc: "2.0", id: 1, method: "eth_chainId", params: []}]

      assert {%{"error" => %{"code" => -32_601}}, []} =
               call(pinned.("listed"), fleets, "eth_chainId", [])

      assert [%{"error" => %{"code" => -32_601}}] = http_batch(pinned.("listed"), batch)

      assert {%{"result" => _}, ["open"]} = call(pinned.("open"), fleets, "eth_chainId", [])

      wire = wire!(pinned.("listed"))

      try do
        {replies, sends} =
          Settle.closed(
            fn ->
              Rpc.send!(wire, "eth_chainId", [], 1)
              [ws_reply(wire) | ws_batch(wire, batch)]
            end,
            fleets.ordered,
            %{method: "eth_chainId", params: []}
          )

        assert [@chain_id, @chain_id] =
                 for(%{"result" => "0x" <> id} <- replies, do: String.to_integer(id, 16))

        assert sends == []
      after
        Rpc.close!(wire)
      end
    end)
  end

  defp observed(fleet, capabilities \\ %{}) do
    %{
      "ws_url" => fleet.ws_url,
      "background_observations" => true,
      "subscribe_new_heads" => true,
      "capabilities" => capabilities
    }
  end

  # A fleet records its WebSocket connections only once the event has a script.
  defp record_connections(fleets),
    do: Enum.each(fleets, &Fleet.script(&1, "fixture_connected", [], {:answer, true}))

  defp reconnect!(fleet) do
    connections = sends(fleet, "fixture_connected")
    send(List.last(connections).connection, :fixture_disconnect)
    await_sends(fleet, "fixture_connected", length(connections) + 1)
  end

  defp sends(fleet, method),
    do: Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == method))

  defp await_sends(fleet, method, count) do
    Settle.await(
      "#{fleet.name} received #{count} #{method}",
      fn ->
        found = length(sends(fleet, method))
        if found >= count, do: {:ok, found}, else: {:waiting, found}
      end,
      15_000
    )
  end

  # The connection announces itself before it reports connected, so the worker has
  # acted on it once it answers here. The read then crosses the same socket behind any
  # eth_subscribe the worker asked for.
  defp settle_socket(tenant, fleet, instance) do
    Tenant.connected!(tenant, fleet)
    assert {:ok, _status} = Worker.get_status(@chain_id, instance)
    Rpc.await_upstream_websocket(tenant, fleet)
  end

  defp await_polled_head(instance) do
    Settle.await(
      "a head from an HTTP poll",
      fn ->
        case Worker.get_status(@chain_id, instance) do
          {:ok, %{mode: :http_only, http_status: %{last_height: 1_000, healthy: true} = polls}} ->
            {:ok, polls}

          status ->
            {:waiting, status}
        end
      end,
      15_000
    )
  end

  defp await_feed(instance, on?) do
    Settle.await(
      "background newHeads #{if on?, do: "on", else: "off"}",
      fn ->
        case Worker.get_status(@chain_id, instance) do
          {:ok, %{mode: mode, config: %{subscribe_new_heads: ^on?} = config, ws_status: ws}}
          when mode != nil and is_nil(ws) != on? ->
            {:ok, config}

          other ->
            {:waiting, other}
        end
      end,
      15_000
    )
  end

  # WebSocket URLs name a pinned provider in the path, not in the query.
  defp wire!(tenant) do
    tenant.rpc_url
    |> String.replace(~r"/[^/]+/(\d+)\?provider=(.+)$", "/provider/\\2/\\1")
    |> String.replace("http://", "ws://")
    |> String.replace("/rpc/", "/ws/rpc/")
    |> Rpc.wire!()
  end

  defp http_batch(tenant, batch) do
    {:ok, %{status: 200, body: body}} =
      Finch.build(
        :post,
        tenant.rpc_url,
        [{"content-type", "application/json"}],
        Jason.encode!(batch)
      )
      |> Finch.request(Lasso.Finch)

    Jason.decode!(body)
  end

  defp ws_batch(wire, batch) do
    Client.cast(wire.pid, {:send, batch})
    ws_reply(wire)
  end

  defp ws_reply(%{reference: ref}) do
    assert_receive {:rpc_frame, ^ref, {:text, bytes}}, 5_000
    Jason.decode!(bytes)
  end

  test "a capable provider behind an open breaker keeps a declared range cap from refusing" do
    world(~w(capped open), %{"capped" => @capped}, fn tenant, fleets ->
      open_circuit!(tenant, "open")

      assert {%{"error" => error}, []} = call(tenant, fleets, "eth_getLogs", logs(100))
      refute error["data"]["reason"] == "log_range_too_large"
    end)
  end

  test "a declared range cap refuses locally when every circuit is open" do
    world(~w(capped-a capped-b), Map.new(~w(capped-a capped-b), &{&1, @capped}), fn tenant,
                                                                                    fleets ->
      Enum.each(~w(capped-a capped-b), &open_circuit!(tenant, &1))

      assert {%{"error" => error}, []} = call(tenant, fleets, "eth_getLogs", logs(100))
      assert error["code"] == -32_005
      assert error["data"]["reason"] == "log_range_too_large"
      assert error["data"]["max_block_range"] == 10
    end)
  end

  test "a pin to a provider whose declaration refuses the request is refused locally" do
    capabilities = %{
      "limits" => %{"max_block_range" => 10},
      "unsupported_categories" => ["trace"]
    }

    providers = %{"capped" => %{"capabilities" => capabilities}}

    world(~w(capped open), providers, fn tenant, fleets ->
      pinned = %{tenant | rpc_url: tenant.rpc_url <> "?provider=capped"}

      assert {%{"error" => range}, []} = call(pinned, fleets, "eth_getLogs", logs(100))
      assert range["data"]["reason"] == "log_range_too_large"

      params = [%{"fromBlock" => "0x1", "toBlock" => "0x2"}]
      assert {%{"error" => method}, []} = call(pinned, fleets, "trace_filter", params)
      assert method["code"] == -32_601

      Fleet.script(fleets["capped"], "eth_getLogs", [], {:answer, []})
      assert {%{"result" => []}, ["capped"]} = call(pinned, fleets, "eth_getLogs", logs(5))
    end)
  end

  test "a failover pin whose declaration refuses the method goes on to a peer that serves it" do
    providers = %{"pin" => %{"capabilities" => %{"unsupported_methods" => ["eth_getCode"]}}}
    params = [@address, "latest"]

    world(~w(pin peer), providers, fn tenant, %{"pin" => pin, "peer" => peer} = fleets ->
      Fleet.script(pin, "eth_getCode", [], {:answer, "0x11"})
      Fleet.script(peer, "eth_getCode", [], {:answer, "0x22"})

      options = %RequestOptions{
        profile: tenant.profile,
        strategy: :priority,
        transport: :http,
        timeout_ms: 2_000,
        provider_override: pin.name,
        failover_on_override: true
      }

      {result, sends} =
        Settle.closed(
          fn ->
            RequestPipeline.execute_via_channels(@chain_id, "eth_getCode", params, options)
          end,
          fleets.ordered,
          %{method: "eth_getCode", params: params}
        )

      assert {:ok, %Success{} = response, _ctx} = result
      Capacity.release(response, :test_complete)
      assert Enum.map(sends, & &1.fleet) == [peer.name]
    end)
  end

  test "a probe-observed method refusal with no declaration still serves as a last resort" do
    observed_last_resort(
      %{unsupported_methods: ["eth_getCode"]},
      "eth_getCode",
      [
        @address,
        "latest"
      ],
      "0x10"
    )
  end

  test "a probe-observed log range refusal with no declaration still serves as a last resort" do
    observed_last_resort(%{limits: %{max_block_range: 10}}, "eth_getLogs", logs(100), [])
  end

  defp observed_last_resort(observed, method, params, answer) do
    world(~w(probed), %{}, fn tenant, %{"probed" => probed} = fleets ->
      observe!(tenant, probed, observed)
      Fleet.script(probed, method, [], {:answer, answer})
      assert {%{"result" => ^answer}, ["probed"]} = call(tenant, fleets, method, params)
    end)
  end

  # Publishes a probe observation beside the provider's declarations.
  defp observe!(tenant, fleet, observed) do
    {:ok, provider} = ConfigStore.get_provider(tenant.profile, @chain_id, fleet.name)

    capabilities =
      Map.merge(provider.capabilities || %{}, CapabilityObservation.capture(observed))

    assert :ok =
             ConfigStore.update_provider_runtime(
               tenant.profile,
               @chain_id,
               fleet.name,
               provider,
               %{provider | capabilities: capabilities}
             )
  end

  # The age check reads the profile's corroborated head and lets a read through while there is
  # none. Background polls may record it before the pinned reads, so this waits on the head itself.
  defp observe_qualified_head(tenant, fleets, height) do
    for fleet <- fleets.ordered do
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
      assert Rpc.call(pinned, "eth_blockNumber").body["result"] == "0x3e8"
    end

    Settle.await("both providers corroborate head #{height}", fn ->
      case HeadEvidence.snapshot(tenant.profile, @chain_id) do
        {:ok, %HeadSnapshot{qualification: :qualified, reference_height: ^height}} ->
          {:ok, :qualified}

        {_status, snapshot} ->
          {:waiting, snapshot}
      end
    end)
  end

  defp open_circuit!(tenant, provider) do
    breaker =
      {Catalog.lookup_instance_id(tenant.profile, @chain_id, provider), :http}

    CircuitBreaker.open(breaker)

    Settle.await("#{provider} circuit open", fn ->
      if CircuitBreaker.get_state(breaker).state == :open, do: {:ok, :open}, else: :pending
    end)
  end

  defp world(names, providers, scenario) do
    fleets = Map.new(names, &{&1, Fleet.start!(self(), &1)})
    ordered = Enum.map(names, &fleets[&1])

    try do
      tenant = Tenant.open!(ordered, providers: providers)

      try do
        scenario.(tenant, Map.put(fleets, :ordered, ordered))
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(ordered, &Fleet.stop/1)
    end
  end

  # The response body and the sorted names of the fleets the request reached.
  defp call(tenant, fleets, method, params) do
    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(tenant, method, params) end,
        fleets.ordered,
        %{method: method, params: params}
      )

    {response.body, sends |> Enum.map(& &1.fleet) |> Enum.sort()}
  end

  defp logs(span),
    do: [%{"fromBlock" => "0x1", "toBlock" => "0x" <> Integer.to_string(span + 1, 16)}]

  defp balance, do: [@address, "latest"]
end
