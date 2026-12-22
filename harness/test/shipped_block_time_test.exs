defmodule Lasso.Harness.ShippedBlockTimeTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  # Arbitrum One, which the shipped profile lists with `block_time_ms: 250`.
  @shipped 42_161
  @unknown 31_337
  @reads 20

  # The reported setup on a chain Lasso ships: one upstream observed, and a reserve after it in
  # priority with background observations off. The fixture chain makes a block every 200 ms and
  # the profile leaves `block_time_ms` unset. Head comparison takes the shipped 250 ms, so an
  # observation is credited a block per 125 ms of its age, never fewer than the chain made, and
  # each read of a new block goes to the observed upstream from the first read after its first
  # head poll. At most one read may also reach the reserve, for a stale-route hedge or an
  # observation recorded in the same millisecond as the read. Head polling keeps the 12 s
  # interval of a profile without `block_time_ms`.
  @tag timeout: 120_000
  test "a shipped fast chain without block_time_ms keeps new-block reads on the observed upstream" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    polls = :ets.new(:shipped_block_time_polls, [:public, :duplicate_bag])

    reported = fn ->
      :ets.insert(polls, {:poll, System.monotonic_time(:millisecond)})
      head.()
    end

    fleets = Enum.map(~w(observed reserve), &Fleet.start!(self(), "shipped-#{&1}"))
    [observed, reserve] = fleets
    Chain.serve(observed, @shipped, reported, head)
    Chain.serve(reserve, @shipped, head, head)
    poll_times = fn -> polls |> :ets.lookup(:poll) |> Enum.map(&elem(&1, 1)) |> Enum.sort() end

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"chain_id" => @shipped},
          providers: %{observed.name => %{"background_observations" => true}}
        )

      try do
        Settle.await("the first head poll", fn -> polled(poll_times.(), 1) end, 20_000)

        reached =
          for _read <- 1..@reads,
              {height, names} <- [Chain.read_next!(tenant, fleets, started)],
              reserve.name in names,
              do: {height, names}

        assert length(reached) <= 1, "reads that reached the reserve: #{inspect(reached)}"

        [_first, second, third | _] =
          Settle.await("three head polls", fn -> polled(poll_times.(), 3) end, 40_000)

        assert third - second >= 10_000, "head polls #{third - second} ms apart"
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The block time head comparison credits, from the head decision's explanation: the profile's
  # own `block_time_ms` even when it is wrong for the chain, else the shipped value, else 12 s.
  # Only a chain with neither logs a warning that names the setting when the profile loads.
  @tag timeout: 60_000
  test "a shipped chain without block_time_ms takes the shipped value" do
    assert credited(@shipped, nil) == {250, false}
  end

  @tag timeout: 60_000
  test "block_time_ms set to the shipped value credits the same" do
    assert credited(@shipped, 250) == {250, false}
  end

  @tag timeout: 60_000
  test "an explicit block_time_ms wins over the shipped value" do
    assert credited(@shipped, 2_000) == {2_000, false}
  end

  @tag timeout: 60_000
  test "an unknown chain without block_time_ms assumes 12 s and warns" do
    assert credited(@unknown, nil) == {12_000, true}
  end

  # The warning is logged when a profile's chain is first published. Publishing another profile
  # does not repeat it, a chain with one upstream has no heads to compare, so it gets none, and
  # changing the chain's configuration logs it again.
  @tag timeout: 60_000
  test "the unset-chain warning is logged per published chain configuration, never for one upstream" do
    fleets = Enum.map(~w(first second single extra), &Fleet.start!(self(), "block-time-#{&1}"))
    [first, second, single, extra] = fleets

    try do
      {pair, pair_log} =
        ExUnit.CaptureLog.with_log([level: :warning], fn -> Tenant.open!([first, second]) end)

      try do
        {lone, lone_log} =
          ExUnit.CaptureLog.with_log([level: :warning], fn -> Tenant.open!([single]) end)

        Tenant.close!(lone)
        assert pair.chain_id == @unknown and lone.chain_id == @unknown
        assert pair_log =~ warning(pair)
        refute lone_log =~ warning(pair)
        refute lone_log =~ warning(lone)

        replace_log =
          ExUnit.CaptureLog.capture_log([level: :warning], fn ->
            Tenant.replace!(pair, [first, second, extra])
          end)

        assert replace_log =~ warning(pair)
      after
        Tenant.close!(pair)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The block time the head decision credits for a profile on `chain_id`, and whether loading
  # the profile logged the warning naming `block_time_ms`.
  defp credited(chain_id, block_time_ms) do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    fleets = Enum.map(~w(observed reserve), &Fleet.start!(self(), "block-time-#{&1}"))
    [observed, _reserve] = fleets
    Enum.each(fleets, &Chain.serve(&1, chain_id, head, head))
    chain = %{"chain_id" => chain_id, "block_time_ms" => block_time_ms}

    try do
      {tenant, log} =
        ExUnit.CaptureLog.with_log([level: :warning], fn ->
          Tenant.open!(fleets,
            chain: Map.reject(chain, fn {_key, value} -> is_nil(value) end),
            providers: %{observed.name => %{"background_observations" => true}}
          )
        end)

      try do
        {Chain.credited_block_time!(tenant, started), log =~ warning(tenant)}
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp warning(tenant),
    do: "Chain #{tenant.chain_id} in profile #{tenant.profile} sets no block_time_ms"

  defp polled(times, count) when length(times) >= count, do: {:ok, times}
  defp polled(times, _count), do: length(times)
end
