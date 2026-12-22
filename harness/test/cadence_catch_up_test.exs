defmodule Lasso.Harness.CadenceCatchUpTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7", "core-failover-9"]

  @reads 10

  # The observer's catch-up windows measure the cadence about 80 s after its first poll.
  @measure_timeout_ms 120_000

  # How far behind the chain the observer starts. Gaining nine blocks for every block the chain
  # makes, it would draw level after about 150 s, so it is still behind once the cadence is
  # measured.
  @behind 7_000

  # The reported setup with a lone observer that is syncing: it reports and serves a head that
  # gains ten blocks for each block the 200 ms chain makes, so its windows measure a cadence
  # of a block every 20 ms and credit an observation with a block every 10 ms of its age. A
  # healthy reserve, last in priority with background observations off, has every block.
  #
  # Once the cadence is measured, the observer's catch-up stops one block short of the chain.
  # Its second-old observation is then credited with the newest block, so it ranks first for a
  # read of that block though it does not have it, and answers null, or no logs. No observed
  # route reached the block, so only the credited route's one retry on the next candidate
  # reaches the reserve that has it. Every read must be answered with the block and its log.
  #
  # Then the observer catches up fully and has every block it reports. A read of the newest
  # block's logs from a contract that emitted none is correctly empty; while the observer's
  # observation trails that block, the answer costs at most one retry. A block the observer has
  # reported takes one send.
  @tag timeout: 240_000
  test "a credited observer that lacks a block does not answer for it" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    phase = :atomics.new(1, [])

    observed = fn ->
      case :atomics.get(phase, 1) do
        0 -> Chain.genesis() - @behind + 10 * (head.() - Chain.genesis())
        1 -> head.() - 1
        2 -> head.()
      end
    end

    fleets = Enum.map(~w(observer reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    [observer, reserve] = fleets
    Chain.serve(observer, observed, observed)
    Chain.serve(reserve, head, head)
    quiet = "0x" <> String.duplicate("0a", 20)

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
          providers: %{observer.name => %{"background_observations" => true}}
        )

      try do
        Settle.identified([observer])
        Chain.measured!(tenant, started, @measure_timeout_ms)

        :atomics.put(phase, 1, 1)
        Chain.polled!(observer, 2)

        retried =
          for _read <- 1..@reads do
            tenant
            |> lacking_reads(fleets, started)
            |> Enum.count(&(&1 == [observer.name, reserve.name]))
          end

        assert Enum.sum(retried) > 0, "the observer never went first on credit"

        :atomics.put(phase, 1, 2)
        Chain.polled!(observer, 2)

        extra =
          for _read <- 1..@reads do
            {height, _names} = Chain.read_next!(tenant, fleets, started)

            {logs, names} = Chain.read_logs!(tenant, fleets, height, quiet)
            assert logs == [], "block #{height} from #{inspect(names)}"
            assert names == Enum.uniq(names), "logs of #{height} reached #{inspect(names)}"

            {logs, proven} = Chain.read_logs!(tenant, fleets, height - 10, quiet)
            assert {logs, proven} == {[], [observer.name]}, "block #{height - 10}"
            length(names) - 1
          end

        IO.puts(
          "reads of a block the observer lacked, retried on the reserve: " <>
            "#{Enum.sum(retried)} of #{2 * @reads}; extra sends for #{@reads} correct empty " <>
            "log reads of the newest block: #{Enum.sum(extra)}"
        )
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Reads the next block, then its log, from the observer that lacks it; returns the fleets each
  # read reached.
  defp lacking_reads(tenant, fleets, started) do
    {height, block} = Chain.read_next!(tenant, fleets, started)
    {logs, log} = Chain.read_logs!(tenant, fleets, height, Chain.emitter())
    assert logs == [Chain.log(height)], "block #{height} from #{inspect(log)}"

    for names <- [block, log] do
      assert names == Enum.uniq(names), "block #{height} reached #{inspect(names)}"
      names
    end
  end
end
