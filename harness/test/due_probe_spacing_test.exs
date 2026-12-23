defmodule Lasso.Harness.DueProbeSpacingTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-11"]
  @moduletag timeout: 180_000

  # A probe may take five seconds to time out.
  @probe_budget_ms 5_000
  @due_cap_ms 60_000
  # Arrival times are read in this process, a few milliseconds after the coordinator's clock.
  @clock_slack_ms 150

  # HTTP `eth_chainId` is answered by Lasso itself, so every `eth_chainId` an upstream receives
  # is an identity probe.
  test "probes after timed-out reads to an upstream that answers probes stay one interval apart, and a hang that follows opens its circuit" do
    interval = 5_000

    journey(interval, fn _tenant, readers, [flapping, backup] ->
      hang(flapping, "eth_getBalance")
      Fleet.script(backup, "eth_getBalance", [], {:answer, "0x20"})
      first_probe(flapping)
      held_before = held_reads(flapping)

      probes = with_pressure(readers, fn -> probe_arrivals(flapping, 17_000) end)

      # Two readers time out together twice, and three failures in a row move the upstream
      # behind the backup for 30 s, longer than this window.
      assert length(held_reads(flapping) -- held_before) == 4
      assert length(probes) >= 3
      assert_spaced(probes, interval)

      opened = Settle.listen([:lasso, :circuit_breaker, :open])
      hung_at = System.monotonic_time(:millisecond)
      hang(flapping, "eth_chainId")

      with_pressure(readers, fn ->
        Settle.event(
          opened,
          &(&1.transport == :http and &1.instance_id == readers.instance),
          25_000
        )
      end)

      assert System.monotonic_time(:millisecond) - hung_at <=
               interval + 2 * @probe_budget_ms + 3_000
    end)
  end

  test "probes after timed-out reads wait at most a minute when the identity interval is longer" do
    journey(120_000, fn _tenant, readers, [flapping, backup] ->
      hang(flapping, "eth_getBalance")
      Fleet.script(backup, "eth_getBalance", [], {:answer, "0x20"})
      first_probe(flapping)
      started = System.monotonic_time(:millisecond)

      [first_due, second_due] =
        with_pressure(readers, fn -> probe_arrivals(flapping, @due_cap_ms + 8_000, 2) end)

      # A scheduled success starts no wait, so the first timeout is probed at once.
      assert first_due - started <= 5_000
      assert (second_due - first_due) in (@due_cap_ms - @clock_slack_ms)..(@due_cap_ms + 3_000)
    end)
  end

  test "an upstream that passed its scheduled probe and then hangs opens its circuit after two probe timeouts" do
    journey(120_000, fn _tenant, readers, [hung, backup] ->
      Fleet.script(backup, "eth_getBalance", [], {:answer, "0x20"})
      first_probe(hung)
      opened = Settle.listen([:lasso, :circuit_breaker, :open])
      for method <- ["eth_getBalance", "eth_chainId"], do: hang(hung, method)
      started = System.monotonic_time(:millisecond)

      with_pressure(readers, fn ->
        Settle.event(
          opened,
          &(&1.transport == :http and &1.instance_id == readers.instance),
          20_000
        )
      end)

      assert System.monotonic_time(:millisecond) - started <= 3 * @probe_budget_ms
    end)
  end

  defp journey(interval, fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = for name <- ["flapping", "backup"], do: Fleet.start!(self(), "#{name}-#{unique}")
    [primary, _backup] = fleets

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"chain_identity_interval_ms" => interval}},
          providers: %{primary.name => %{"background_observations" => true}}
        )

      try do
        instance =
          Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, primary.name)

        fun.(tenant, %{tenant: tenant, instance: instance}, fleets)
      after
        release_holds(fleets)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The scheduler probes a joining upstream on its first visit.
  defp first_probe(fleet) do
    pid = fleet.pid
    assert_receive {:fleet, ^pid, %{request: %{"method" => "eth_chainId"}}}, 5_000
  end

  # Two readers keep timing out on the first upstream, so it is asked for a probe about once a
  # second.
  defp with_pressure(%{tenant: tenant}, fun) do
    stop = :atomics.new(1, [])

    readers =
      for _ <- 1..2 do
        Task.async(fn -> read_until(Tenant.credentials(tenant), stop) end)
      end

    try do
      fun.()
    after
      :atomics.put(stop, 1, 1)
      Enum.each(readers, &Task.await(&1, 10_000))
    end
  end

  defp read_until(credentials, stop) do
    if :atomics.get(stop, 1) == 0 do
      address = Lasso.Test.Harness.Unique.integer() |> Integer.to_string(16)
      Rpc.call(credentials, "eth_getBalance", ["0x" <> address, "latest"])
      read_until(credentials, stop)
    else
      :ok
    end
  end

  defp probe_arrivals(fleet, window_ms, limit \\ :infinity) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    collect(fleet.pid, deadline, limit, [])
  end

  defp collect(_pid, _deadline, limit, arrivals) when length(arrivals) == limit,
    do: Enum.reverse(arrivals)

  defp collect(pid, deadline, limit, arrivals) do
    receive do
      {:fleet, ^pid, %{request: %{"method" => "eth_chainId"}}} ->
        collect(pid, deadline, limit, [System.monotonic_time(:millisecond) | arrivals])
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> Enum.reverse(arrivals)
    end
  end

  # Due probes stay one interval apart. A scheduled probe may fall between two of them, so any
  # three consecutive identity probes span at least one interval.
  defp assert_spaced(arrivals, interval) do
    for [first, _, third] <- Enum.chunk_every(arrivals, 3, 1, :discard) do
      assert third - first >= interval - @clock_slack_ms,
             "three identity probes within #{third - first} ms in #{inspect(arrivals)}"
    end
  end

  defp hang(fleet, method),
    do: Fleet.script(fleet, method, [], {:respond, fn _ -> {:hold, make_ref()} end})

  defp held_reads(fleet) do
    for %{action: {:hold, token}, request: %{"method" => "eth_getBalance"}} <- Fleet.drain(fleet),
        do: token
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end
end
