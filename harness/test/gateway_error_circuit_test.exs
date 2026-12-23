defmodule Lasso.Harness.GatewayErrorCircuitTest do
  @moduledoc """
  A provider that is down behind its own gateway answers every read with HTTP 503 and a
  JSON-RPC error body. Its circuit opens as it would for an HTML 503, its healthy peer serves
  the reads while it is open, and the provider serves reads again once it answers.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-4"]

  @unavailable {:status, 503, [], %{error: %{code: -32_000, message: "Service unavailable"}}}

  # Breakers read their recovery timeout when an upstream's instance starts. Three seconds
  # keeps the circuit open across the reads that check it is avoided.
  setup do
    previous = Application.get_env(:lasso, :circuit_breaker, [])
    Application.put_env(:lasso, :circuit_breaker, Keyword.put(previous, :recovery_timeout, 3_000))
    on_exit(fn -> Application.put_env(:lasso, :circuit_breaker, previous) end)
  end

  test "a 503 with a JSON-RPC error body opens the circuit until the provider answers again" do
    unique = Lasso.Test.Harness.Unique.integer()

    [down, healthy] =
      fleets = for name <- ["down", "healthy"], do: Fleet.start!(self(), "#{name}-#{unique}")

    tenant = Tenant.open!(fleets)

    try do
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, down.name)
      opened = Settle.listen([:lasso, :circuit_breaker, :open])
      Fleet.script(down, "eth_getBalance", [], @unavailable)
      Fleet.script(healthy, "eth_getBalance", [], {:answer, "0x20"})

      opened_after =
        Enum.find(1..30, fn n ->
          assert {"0x20", sends} = read(tenant, fleets, n)
          assert List.last(sends) == healthy.name
          opened?(opened, instance)
        end)

      assert opened_after, "30 reads answered 503 without opening the circuit"

      for n <- 31..33, do: assert({"0x20", [healthy.name]} == read(tenant, fleets, n))

      Fleet.script(down, "eth_getBalance", [], {:answer, "0x30"})

      Settle.await(
        "the recovered provider serves reads again",
        fn ->
          case read(tenant, fleets, 34) do
            {"0x30", [name]} when name == down.name ->
              {:ok, :served}

            other ->
              Process.sleep(100)
              other
          end
        end,
        20_000
      )
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp read(tenant, fleets, n) do
    params = ["0x#{n}", "latest"]

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    {response.body["result"], Enum.map(sends, & &1.fleet)}
  end

  defp opened?(%{id: ref}, instance) do
    receive do
      {:surface, ^ref, _event, _measurements, %{instance_id: ^instance, transport: :http}} -> true
    after
      0 -> false
    end
  end
end
