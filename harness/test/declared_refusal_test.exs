defmodule Lasso.Test.Harness.DeclaredRefusalTest do
  use ExUnit.Case, async: false
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.RPC.Providers.CapabilityObservation
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-declared-refusal-1"]
  @address "0x0000000000000000000000000000000000000001"
  @slow_budget %{"requests_per_second" => 0.0833, "burst" => 1}
  @chain_id 31_337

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

  test "a block older than every declared max_block_age is answered locally" do
    age = %{"limits" => %{"max_block_age" => 100, "block_age_methods" => ["eth_getBalance"]}}

    world(
      ~w(pruned-a pruned-b),
      Map.new(~w(pruned-a pruned-b), &{&1, %{"capabilities" => age}}),
      fn tenant, fleets ->
        for fleet <- fleets.ordered do
          pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
          assert Rpc.call(pinned, "eth_blockNumber").body["result"] == "0x3e8"
        end

        assert {%{"error" => error}, []} =
                 call(tenant, fleets, "eth_getBalance", [@address, "0x1"])

        assert error["data"]["reason"] == "archive_required"
        assert error["data"]["max_block_age"] == 100
        assert {%{"result" => "0x10"}, [_]} = call(tenant, fleets, "eth_getBalance", balance())
      end
    )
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

  test "a capable provider behind an open breaker keeps a declared range cap from refusing" do
    capped = %{"capabilities" => %{"limits" => %{"max_block_range" => 10}}}

    world(~w(capped open), %{"capped" => capped}, fn tenant, fleets ->
      instance =
        Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, @chain_id, "open")

      breaker = {instance, :http}
      CircuitBreaker.open(breaker)

      Settle.await("open circuit", fn ->
        if CircuitBreaker.get_state(breaker).state == :open, do: {:ok, :open}, else: :pending
      end)

      assert {%{"error" => error}, []} = call(tenant, fleets, "eth_getLogs", logs(100))
      refute error["data"]["reason"] == "log_range_too_large"
    end)
  end

  for {name, observed, method, params, answer} <- [
        {"method", %{unsupported_methods: ["eth_getCode"]}, "eth_getCode", [@address, "latest"],
         "0x10"},
        {"log range", %{limits: %{max_block_range: 10}}, "eth_getLogs",
         [%{"fromBlock" => "0x1", "toBlock" => "0x65"}], []}
      ] do
    @observed observed
    @method method
    @params params
    @answer answer

    test "a probe-observed #{name} refusal with no declaration still serves as a last resort" do
      world(~w(probed), %{}, fn tenant, %{"probed" => probed} = fleets ->
        {:ok, provider} = ConfigStore.get_provider(tenant.profile, @chain_id, probed.name)
        capabilities = CapabilityObservation.capture(@observed)

        assert :ok =
                 ConfigStore.update_provider_runtime(
                   tenant.profile,
                   @chain_id,
                   probed.name,
                   provider,
                   %{provider | capabilities: capabilities}
                 )

        Fleet.script(probed, @method, [], {:answer, @answer})
        assert {%{"result" => @answer}, ["probed"]} = call(tenant, fleets, @method, @params)
      end)
    end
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
