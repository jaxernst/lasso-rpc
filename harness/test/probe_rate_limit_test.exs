defmodule Lasso.Harness.ProbeRateLimitTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-7"]
  @moduletag timeout: 120_000

  @limited %{jsonrpc: "2.0", id: 1, error: %{code: -32_005, message: "Too many requests"}}

  test "a rate-limited identity probe holds its upstream out only for its retry hint" do
    journey(fn tenant, [primary, backup] = fleets ->
      assert_read(tenant, fleets, primary.name)

      assert held_ms(tenant, fleets, primary, backup, [{"retry-after", "1"}], 1_000) < 1_500
    end)
  end

  test "a rate-limited identity probe without a retry hint holds its upstream for 30 s" do
    journey(fn tenant, [primary, backup] = fleets ->
      assert_read(tenant, fleets, primary.name)

      assert held_ms(tenant, fleets, primary, backup, [], 30_000, 29_000) in 30_000..31_500
    end)
  end

  test "a probe answered 429 after its route was withdrawn and republished holds nothing" do
    journey(fn tenant, [primary, backup] = fleets ->
      assert_read(tenant, fleets, primary.name)

      token = make_ref()
      pid = primary.pid
      Fleet.script(primary, "eth_chainId", [{:hold, token}])
      assert_receive {:fleet, ^pid, %{action: {:hold, ^token}}}, 5_000

      Tenant.replace!(tenant, [backup], options(fleets))
      Tenant.replace!(tenant, fleets, options(fleets))
      :ok = Fleet.release(primary, token, {:status, 429, [{"retry-after", "120"}], @limited})

      Settle.await(
        "the republished route serves reads",
        fn -> if read(tenant, fleets) == [primary.name], do: {:ok, :served} end,
        20_000
      )
    end)
  end

  defp journey(fun) do
    unique = Lasso.Test.Harness.Unique.integer()

    fleets =
      for name <- ["probe-limited", "probe-backup"], do: Fleet.start!(self(), "#{name}-#{unique}")

    # The backup answers each round after the limited route, so its head is the newest of the two.
    Fleet.pace(List.last(fleets), 20)

    try do
      tenant = Tenant.open!(fleets, options(fleets))

      try do
        fun.(tenant, fleets)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp options(fleets) do
    [
      chain: %{"monitoring" => %{"probe_interval_ms" => 1_000}},
      providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
    ]
  end

  # The probe's 429 is held and timed from just before its release, so a late
  # observer only lengthens the measurement. Reads resume checking only after
  # `quiet_ms`, which keeps a long cooldown from costing thousands of reads. Holding or
  # releasing a route changes which upstreams vote on the head at the next round, so a trace
  # differential releases the 429 midway between rounds and reads once well inside the
  # expected hold and once well after it, each before the round that follows.
  defp held_ms(tenant, fleets, fleet, backup, headers, hold_ms, quiet_ms \\ 0) do
    token = make_ref()
    pid = fleet.pid
    Fleet.script(fleet, "eth_chainId", [{:hold, token}])
    assert_receive {:fleet, ^pid, %{action: {:hold, ^token}}}, 5_000
    Settle.between_rounds(tenant, 1_000)

    sent_at = System.monotonic_time(:millisecond)
    :ok = Fleet.release(fleet, token, {:status, 429, headers, @limited})

    Settle.at("the probe's 429 holds the route", sent_at + 200, fn ->
      if read(tenant, fleets) == [backup.name], do: {:ok, :held}
    end)

    receive do
    after
      max(0, sent_at + quiet_ms - System.monotonic_time(:millisecond)) -> :ok
    end

    Settle.at(
      "the cooldown ends and the route serves reads",
      sent_at + hold_ms + 300,
      fn -> if read(tenant, fleets) == [fleet.name], do: {:ok, :released} end,
      40_000
    )

    System.monotonic_time(:millisecond) - sent_at
  end

  defp assert_read(tenant, fleets, expected), do: assert(read(tenant, fleets) == [expected])

  defp read(tenant, fleets) do
    params = [
      "0x" <>
        (Lasso.Test.Harness.Unique.integer()
         |> Integer.to_string(16)
         |> String.pad_leading(40, "0")),
      "latest"
    ]

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    assert %{status: 200, body: %{"result" => "0x10"}} = response
    Enum.map(sends, & &1.fleet)
  end
end
