defmodule Lasso.Test.Harness.ExcludedProvidersTest do
  use ExUnit.Case, async: false
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.Test.Harness.{Fleet, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-16"]
  @chain_id 31_337
  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @unavailable {:status, 503, [], "<html>unavailable</html>"}

  test "an excluded provider receives no send through selection or failover" do
    world(~w(first second third), %{}, fn tenant, fleets ->
      Fleet.script(fleets["second"], "eth_getBalance", [], @unavailable)

      # Before `second` has failed three reads in a row, which would move it behind `third`.
      priority = options(tenant, exclude_providers: ["first"])
      assert {{:ok, "0x10"}, ["second", "third"]} = call(fleets, priority)

      pinned =
        options(tenant,
          provider_override: "first",
          failover_on_override: true,
          exclude_providers: ["first"]
        )

      assert {{:ok, "0x10"}, ["second", "third"]} = call(fleets, pinned)

      for strategy <- [:priority, :load_balanced, :fastest, :balanced_fast] do
        options = options(tenant, strategy: strategy, exclude_providers: ["first"])
        assert {{:ok, "0x10"}, sends} = call(fleets, options)
        refute "first" in sends
        assert "third" in sends
      end
    end)
  end

  test "excluding every provider answers without a send" do
    world(~w(first second), %{}, fn tenant, fleets ->
      options = options(tenant, exclude_providers: ["first", "second"])
      assert {{:error, %JError{} = error}, []} = call(fleets, options)
      assert error.data.reason == :providers_excluded
      assert error.retriable? == false
    end)
  end

  test "an excluded strict pin is refused before dispatch" do
    world(~w(first second), %{}, fn tenant, fleets ->
      options = options(tenant, provider_override: "first", exclude_providers: ["first"])
      assert {{:error, %JError{} = error}, []} = call(fleets, options)
      assert error.code == -32_602
      assert error.data.reason == "provider_excluded"
    end)
  end

  test "an empty exclusion list routes as before" do
    world(~w(first second), %{}, fn tenant, fleets ->
      assert {{:ok, "0x10"}, ["first"]} = call(fleets, options(tenant, exclude_providers: []))
      assert {{:ok, "0x10"}, ["first"]} = call(fleets, options(tenant, []))
    end)
  end

  test "an excluded provider's declarations neither serve nor refuse" do
    providers = %{
      "wide" => %{"capabilities" => %{"limits" => %{"max_block_range" => 10_000}}},
      "narrow" => %{"capabilities" => %{"limits" => %{"max_block_range" => 1_000}}}
    }

    world(~w(wide narrow), providers, fn tenant, fleets ->
      Fleet.script(fleets["wide"], "eth_getLogs", [], {:answer, []})
      logs = logs(5_000)

      assert {{:ok, []}, ["wide"]} = call(fleets, options(tenant, []), "eth_getLogs", logs)

      excluded = options(tenant, exclude_providers: ["wide"])

      assert {{:error, %JError{code: -32_005} = error}, []} =
               call(fleets, excluded, "eth_getLogs", logs)

      assert error.data.max_block_range == 1_000
    end)
  end

  defp options(tenant, overrides) do
    struct!(
      %RequestOptions{
        profile: tenant.profile,
        strategy: :priority,
        transport: :http,
        timeout_ms: 2_000
      },
      overrides
    )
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

  # The result and the names of the fleets the request reached, in send order.
  defp call(fleets, options, method \\ "eth_getBalance", params \\ @balance) do
    {result, sends} =
      Settle.closed(
        fn -> RequestPipeline.execute_via_channels(@chain_id, method, params, options) end,
        fleets.ordered,
        %{method: method, params: params}
      )

    {outcome(result), Enum.map(sends, & &1.fleet)}
  end

  defp outcome({:ok, %Success{} = response, _ctx}) do
    {:ok, result} = Success.decode_result(response)
    Capacity.release(response, :test_complete)
    {:ok, result}
  end

  defp outcome({:error, %JError{} = error, _ctx}), do: {:error, error}

  defp logs(span),
    do: [%{"fromBlock" => "0x1", "toBlock" => "0x" <> Integer.to_string(span + 1, 16)}]
end
