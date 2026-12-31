defmodule Lasso.Test.Harness.DeclaredRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.HeadEvidence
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
      listed = %{"supported_methods" => ["eth_blockNumber"]}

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

  defp wire!(tenant) do
    tenant.rpc_url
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
      {Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, @chain_id, provider), :http}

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
