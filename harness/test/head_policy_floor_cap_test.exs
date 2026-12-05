defmodule Lasso.Harness.HeadPolicyFloorCapTest do
  use ExUnit.Case, async: false

  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-head-policy-1"]

  test "an above-reference burst needs another upstream's fresh report" do
    world(%{"head_policy" => "local", "block_time_ms" => 250}, fn tenant, fleets ->
      [first, second, runaway] = fleets

      for fleet <- fleets do
        serve(fleet, 10_000)
        assert read(tenant, fleet)["result"] == hex(10_000)
        observed!(fleet, 10_000)
      end

      # A 75 ms burst outruns the configured cadence credit and the agreement band.
      started_at = System.monotonic_time(:millisecond)
      Process.sleep(3_000)
      burst = 10_000 + div(System.monotonic_time(:millisecond) - started_at, 75)
      for fleet <- [first, second], do: serve(fleet, burst)

      assert read(tenant, first)["error"]["data"]["reason"] == "head_above_reference"
      observed!(first, burst)
      assert read(tenant, second)["result"] == hex(burst)
      observed!(second, burst)

      far_ahead = burst + 1_000
      serve(runaway, far_ahead)

      assert %{
               "reason" => "head_above_reference",
               "answered_height" => ^far_ahead,
               "reference_height" => ^burst,
               "band" => band,
               "reference_credit" => credit
             } = read(tenant, runaway)["error"]["data"]

      assert is_integer(credit) and credit >= 0
      assert far_ahead > burst + band + credit
      observed!(runaway, far_ahead)
      assert read(tenant, runaway)["error"]["data"]["reason"] == "head_above_reference"
    end)
  end

  test "a shared endpoint removed during dispatch cannot corroborate the answer" do
    chain = %{"block_time_ms" => 250}

    world(chain, fn tenant, [first, second, answering] = fleets ->
      alias_route = %{answering | name: "burst-alias"}
      providers = %{alias_route.name => %{"headers" => %{"x-fixture-alias" => "separate"}}}
      Tenant.replace!(tenant, fleets ++ [alias_route], chain: chain, providers: providers)

      for {fleet, height} <- [{first, 10_000}, {second, 10_000}, {alias_route, 11_000}] do
        Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
        assert read(tenant, fleet)["result"] == hex(height)
        observed!(fleet, height)
      end

      chain = Map.put(chain, "head_policy", "local")
      Tenant.replace!(tenant, fleets ++ [alias_route], chain: chain, providers: providers)
      serve(first, 10_000)
      assert read(tenant, first)["result"] == hex(10_000)

      token = make_ref()
      Fleet.script(answering, "eth_getBlockByNumber", [{:hold, token}])
      pending = Task.async(fn -> read(tenant, answering) end)

      try do
        Settle.await("protected request sent before removing the alias", fn ->
          if Enum.any?(Fleet.drain(answering), &(&1.action == {:hold, token})),
            do: {:ok, :held}
        end)

        Tenant.replace!(tenant, fleets, chain: chain)

        assert :ok = Fleet.release(answering, token, {:answer, header(11_000)})

        assert %{
                 "error" => %{
                   "code" => -32_001,
                   "data" => %{
                     "reason" => "head_above_reference",
                     "answered_height" => 11_000,
                     "reference_height" => 10_000
                   }
                 }
               } = Task.await(pending)

        assert read(tenant, first)["result"] == hex(10_000)
      after
        if Process.alive?(pending.pid), do: Task.shutdown(pending, :brutal_kill)
      end
    end)
  end

  @tag timeout: 90_000
  test "three upstreams measuring a fast cadence widen the local response bound" do
    chain = %{"block_time_ms" => 2_000}

    world(chain, fn tenant, [primary | _] = fleets ->
      for step <- 0..1 do
        if step > 0, do: Process.sleep(10_100)
        height = 10_000 + step * 88

        for fleet <- fleets do
          Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
          assert read(tenant, fleet)["result"] == hex(height)
          observed!(fleet, height)
        end
      end

      Tenant.replace!(tenant, fleets, chain: Map.put(chain, "head_policy", "local"))
      serve(primary, 10_100)
      assert read(tenant, primary)["result"] == hex(10_100)
    end)
  end

  defp world(chain, test) do
    fleets = Enum.map(~w(first second runaway), &Fleet.start!(self(), "burst-" <> &1))

    try do
      tenant = Tenant.open!(fleets, chain: chain)
      topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

      try do
        test.(tenant, fleets)
      after
        Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp read(tenant, fleet) do
    pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> fleet.name}
    Rpc.call(pinned, "eth_blockNumber").body
  end

  defp observed!(fleet, height) do
    provider = fleet.name
    assert_receive %HeadObserved{provider_id: ^provider, observation: %{height: ^height}}, 2_000
  end

  defp serve(fleet, height) do
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, header(height)})
  end

  defp header(height) do
    %{
      "number" => hex(height),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
      "timestamp" => Fleet.block_timestamp(),
      "transactions" => []
    }
  end

  defp hex(height), do: "0x" <> Integer.to_string(height, 16)
end
