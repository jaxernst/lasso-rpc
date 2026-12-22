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

  # A read is not attributed to a head when a head poll was answered this close before it was
  # sent, or while it ran: its selection may have seen either head.
  @settle_ms 50

  # The reported setup with a lone observer that is syncing: it reports and serves a head that
  # gains ten blocks for each block the 200 ms chain makes, so its windows measure a cadence
  # of a block every 20 ms and credit an observation with a block every 10 ms of its age. A
  # healthy reserve, last in priority with background observations off, has every block.
  # `block_time_ms` is unset, so the configured rate credits an observation up to 6 s old with
  # one block.
  #
  # Once the cadence is measured, the observer stops three blocks short of the chain. The
  # measured credit puts it first for each new block, which the configured rate's one block of
  # credit would not, and it answers null, or no logs. No observed route reached the block, so
  # the route that went first only on measured credit takes one retry on the next candidate,
  # the reserve that has it. Every read must be answered with the block and its log.
  #
  # Then the observer catches up fully and has every block it reports. A read of the newest
  # block's logs from a contract that emitted none is correctly empty. Throughout, each read is
  # judged against the observer's last head poll before it: a read of a block at most one above
  # that head is within the configured rate's credit, so it must reach the observer alone, as
  # it would without a measurement. Only a read of a block two or more above that head, which
  # the configured rate sends to the reserve first, may reach both upstreams.
  @tag timeout: 240_000
  test "a measured credit the configured rate would not give retries a missing block" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    phase = :atomics.new(1, [])
    polls = :ets.new(:cadence_polls, [:public, :duplicate_bag])

    observed = fn ->
      case :atomics.get(phase, 1) do
        0 -> Chain.genesis() - @behind + 10 * (head.() - Chain.genesis())
        1 -> head.() - 3
        2 -> head.()
      end
    end

    reported = fn ->
      height = observed.()
      :ets.insert(polls, {:poll, System.monotonic_time(:millisecond), height})
      height
    end

    fleets = Enum.map(~w(observer reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    [observer, reserve] = fleets
    Chain.serve(observer, reported, observed)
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

        lacking =
          for _read <- 1..@reads,
              read <- block_and_logs(tenant, fleets, started, Chain.emitter()),
              do: judge(polls, fleets, read)

        assert :retried in lacking, "the observer never went first on measured credit"

        :atomics.put(phase, 1, 2)
        Chain.polled!(observer, 2)

        synced =
          for _read <- 1..@reads do
            [block, logs] = block_and_logs(tenant, fleets, started, quiet)
            {logs_of, proven} = Chain.read_logs!(tenant, fleets, logs.height - 10, quiet)
            assert {logs_of, proven} == {[], [observer.name]}, "block #{logs.height - 10}"
            {judge(polls, fleets, block), judge(polls, fleets, logs)}
          end

        IO.puts(
          "reads of blocks the observer lacked: #{tally(lacking)}; " <>
            "block reads once it caught up: #{tally(Enum.map(synced, &elem(&1, 0)))}; " <>
            "correct empty log reads: #{tally(Enum.map(synced, &elem(&1, 1)))}"
        )
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Reads the next block, then its logs from `address`, which must be its one log for the
  # emitter and none for any other address.
  defp block_and_logs(tenant, fleets, started, address) do
    {height, block} = Chain.read_next!(tenant, fleets, started)
    logs_sent = System.monotonic_time(:millisecond)
    {logs, names} = Chain.read_logs!(tenant, fleets, height, address)
    logs_done = System.monotonic_time(:millisecond)
    expected = if address == Chain.emitter(), do: [Chain.log(height)], else: []
    assert logs == expected, "block #{height} from #{inspect(names)}"

    [
      %{height: height, sent: Chain.sent_at(started, height), done: logs_sent, names: block},
      %{height: height, sent: logs_sent, done: logs_done, names: names}
    ]
  end

  # Compares a read's sends with the configured rate's credit for the observer's last head poll
  # before the read.
  defp judge(polls, [observer, reserve], read) do
    answers = for {:poll, answered, height} <- :ets.lookup(polls, :poll), do: {answered, height}

    unsettled? = fn {answered, _} ->
      answered >= read.sent - @settle_ms and answered <= read.done
    end

    if Enum.any?(answers, unsettled?) do
      :unattributed
    else
      {_answered, seen} = answers |> Enum.filter(&(elem(&1, 0) < read.sent)) |> Enum.max()
      context = "block #{read.height} over #{seen}: #{inspect(read.names)}"

      cond do
        read.height - seen <= 1 ->
          assert read.names == [observer.name], context
          :configured_credit

        read.names == [observer.name, reserve.name] ->
          :retried

        true ->
          assert read.names in [[observer.name], [reserve.name]], context
          :one_send
      end
    end
  end

  defp tally(judged) do
    judged
    |> Enum.frequencies()
    |> Enum.map_join(", ", fn {judgment, count} -> "#{count} #{judgment}" end)
  end
end
