defmodule Lasso.Harness.HeadPolicyExpiryTest do
  use ExUnit.Case, async: false

  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-head-policy-1"]
  @moduletag timeout: 65_000
  @freshness_ms 30_000

  test "a captured reference expiring in flight releases the response bound" do
    world(3, fn tenant, [first, second, answering] ->
      expires_at = reference!(tenant, first, second)
      assert_live_refusal(tenant, answering)
      sleep_until(expires_at - 300)

      assert_reply_across_expiry(tenant, answering, expires_at, fn body ->
        assert_served(body, 10_000)
      end)
    end)
  end

  test "an expired corroborator cannot support an answer while the reference is fresh" do
    world(4, fn tenant, [voucher, first, second, answering] = fleets ->
      chain = %{"block_time_ms" => 250}
      Tenant.replace!(tenant, fleets, chain: chain)
      expires_at = observe!(tenant, voucher, 11_000) + @freshness_ms

      sleep_until(expires_at - @freshness_ms + 2_000)
      reference_expires_at = reference!(tenant, first, second)
      Tenant.replace!(tenant, fleets, chain: Map.put(chain, "head_policy", "local"))
      sleep_until(expires_at - 300)

      assert_reply_across_expiry(tenant, answering, expires_at, fn body ->
        assert now_ms() < reference_expires_at
        assert_refused(body)
      end)
    end)
  end

  test "a request started after expiry acquires no qualified reference" do
    world(3, fn tenant, [first, second, answering] ->
      expires_at = reference!(tenant, first, second)
      assert_live_refusal(tenant, answering)
      sleep_until(expires_at + 50)

      serve(answering, 11_000)
      assert_served(confirmed_read(tenant, answering), nil)
    end)
  end

  defp world(count, operation) do
    fleets = Enum.map(1..count, &Fleet.start!(self(), "expiry-#{&1}"))

    try do
      tenant = Tenant.open!(fleets, chain: %{"head_policy" => "local", "block_time_ms" => 250})
      topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

      try do
        operation.(tenant, fleets)
      after
        Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp reference!(tenant, first, second) do
    observed_at = observe!(tenant, first, 10_000)
    observe!(tenant, second, 10_000)
    observed_at + @freshness_ms
  end

  defp observe!(tenant, fleet, height) do
    serve(fleet, height)
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
    assert read(tenant, fleet)["result"] == hex(height)
    provider = fleet.name

    assert_receive %HeadObserved{
                     provider_id: ^provider,
                     observation: %{height: ^height, observed_at_ms: observed_at_ms}
                   },
                   2_000

    observed_at_ms
  end

  defp assert_live_refusal(tenant, answering) do
    serve(answering, 11_000)
    assert_refused(confirmed_read(tenant, answering))
  end

  defp assert_reply_across_expiry(tenant, answering, expires_at, check) do
    serve(answering, 11_000)
    Fleet.pace(answering, 550)
    assert now_ms() < expires_at
    body = confirmed_read(tenant, answering)
    assert now_ms() > expires_at
    check.(body)
  end

  defp confirmed_read(tenant, answering) do
    {response, [sent]} =
      Settle.closed(fn -> read_response(tenant, answering) end, [answering], %{
        method: "eth_getBlockByNumber",
        params: ["latest", false]
      })

    assert response.status == 200
    assert sent.fleet == answering.name
    response.body
  end

  defp assert_refused(body) do
    assert %{
             "error" => %{
               "code" => -32_001,
               "data" => %{
                 "reason" => "head_above_reference",
                 "answered_height" => 11_000,
                 "reference_height" => 10_000
               }
             }
           } = body
  end

  defp assert_served(body, reference_height) do
    expected = hex(11_000)

    assert %{
             "result" => ^expected,
             "lasso_meta" => %{"head_policy" => %{"reference_height" => ^reference_height}}
           } = body

    refute Map.has_key?(body, "error")
  end

  defp read(tenant, fleet), do: read_response(tenant, fleet).body

  defp read_response(tenant, fleet) do
    pinned = %{rpc_url: tenant.rpc_url <> "?include_meta=body&provider_override=" <> fleet.name}
    Rpc.call(pinned, "eth_blockNumber")
  end

  defp serve(fleet, height) do
    Fleet.script(
      fleet,
      "eth_getBlockByNumber",
      [],
      {:answer,
       %{
         "number" => hex(height),
         "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
         "timestamp" => Fleet.block_timestamp()
       }}
    )
  end

  defp sleep_until(at), do: Process.sleep(max(at - now_ms(), 0))
  defp now_ms, do: System.system_time(:millisecond)
  defp hex(height), do: "0x" <> Integer.to_string(height, 16)
end
