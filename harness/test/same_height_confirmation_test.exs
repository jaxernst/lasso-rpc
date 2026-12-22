defmodule Lasso.Harness.SameHeightConfirmationTest do
  use ExUnit.Case, async: false
  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @chain 31_337
  @height 10_000
  @address "0x" <> String.duplicate("11", 20)
  # A route's client head answers are sampled at most once per 250 ms.
  @sample_window_ms 300
  # An HTTP route's head, and its header, stay fresh for three probe intervals.
  @short_window [chain: %{"monitoring" => %{"probe_interval_ms" => 1_000}}]
  @route_window_ms 3_000

  @tag feature: ["core-routing-17"]
  test "a height-only answer above a minority block carries no hash to the new height" do
    world(fn tenant, [minority, a, b] = fleets ->
      branches(tenant, fleets)
      Process.sleep(@sample_window_ms)
      assert block_number(tenant, fleets, minority, @height + 1) == hex(@height + 1)

      for fleet <- [a, b], do: header(tenant, fleets, fleet, @height + 1, hash("c"))
      assert read(tenant, fleets, @height + 1) == [minority.name]
    end)
  end

  # The majority's headers are refreshed halfway through the window, so they are still fresh
  # when the minority header expires; the minority itself gets no write after its
  # height-only answer.
  @tag feature: ["core-routing-17"]
  test "a height-only answer renews the height but not the minority block's hash" do
    world(@short_window, fn tenant, [minority, a, b] = fleets ->
      branches(tenant, fleets)
      seeded_at = System.monotonic_time(:millisecond)
      assert read(tenant, fleets, @height) == [a.name]

      sleep_until(seeded_at + div(@route_window_ms, 2))
      for fleet <- [a, b], do: header(tenant, fleets, fleet, @height, hash("a"))
      assert block_number(tenant, fleets, minority, @height) == hex(@height)
      assert read(tenant, fleets, @height) == [a.name]

      sleep_until(seeded_at + @route_window_ms + 500)
      assert read(tenant, fleets, @height) == [minority.name]
    end)
  end

  defp sleep_until(deadline),
    do: Process.sleep(max(0, deadline - System.monotonic_time(:millisecond)))

  # Two upstreams agree on one block and the first-priority upstream reports another
  # block at the same height, so a qualified reference marks it as a branch conflict.
  defp branches(tenant, [minority, a, b] = fleets) do
    header(tenant, fleets, a, @height, hash("a"))
    header(tenant, fleets, b, @height, hash("a"))
    header(tenant, fleets, minority, @height, hash("b"))
  end

  defp header(tenant, fleets, fleet, height, block_hash) do
    block = %{
      "number" => hex(height),
      "hash" => block_hash,
      "parentHash" => hash("d"),
      "timestamp" => Fleet.block_timestamp()
    }

    Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, block})
    assert report(tenant, fleets, fleet, "eth_getBlockByNumber", ["latest", false]) == block
    observed(tenant, fleet, height, block_hash)
  end

  defp block_number(tenant, fleets, fleet, height) do
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
    result = report(tenant, fleets, fleet, "eth_blockNumber", [])
    observed(tenant, fleet, height, nil)
    result
  end

  defp report(tenant, fleets, fleet, method, params) do
    pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=#{fleet.name}&transport=http"}

    {response, sends} =
      Settle.closed(fn -> Rpc.call(pinned, method, params) end, fleets, %{
        method: method,
        params: params
      })

    name = fleet.name
    assert [%{fleet: ^name, transport: :http}] = sends
    response.body["result"]
  end

  # The client head's full publication has landed once its event is delivered.
  defp observed(tenant, fleet, height, block_hash) do
    profile = tenant.profile
    name = fleet.name

    assert_receive %HeadObserved{
                     profile: ^profile,
                     provider_id: ^name,
                     observation: %{height: ^height, transport: :http, block_hash: ^block_hash}
                   },
                   5_000
  end

  # The upstreams the read reached; with every upstream answering, only the first.
  defp read(tenant, fleets, height) do
    params = [@address, hex(height)]
    url = %{rpc_url: tenant.rpc_url <> "?transport=http"}

    {response, sends} =
      Settle.closed(fn -> Rpc.call(url, "eth_getBalance", params) end, fleets, %{
        method: "eth_getBalance",
        params: params
      })

    assert response.body["result"] == "0x10"
    Enum.map(sends, & &1.fleet)
  end

  defp world(opts \\ [], fun) do
    fleets =
      for name <- ~w(minority a b),
          do: Fleet.start!(self(), "#{name}-#{Lasso.Test.Harness.Unique.integer()}")

    for fleet <- fleets, do: Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x10"})
    tenant = Tenant.open!(fleets, opts)
    topic = Lasso.Topics.block_sync(tenant.profile, @chain)
    :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

    try do
      fun.(tenant, fleets)
    after
      Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp hash(byte), do: "0x" <> String.duplicate(byte <> byte, 32)
  defp hex(n), do: "0x" <> Integer.to_string(n, 16)
end
