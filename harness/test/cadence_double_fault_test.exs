defmodule Lasso.Harness.CadenceDoubleFaultTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @reads 20

  # Only the lying observer's head advances, so its windows alone measure the cadence, about
  # 80 s after its first poll.
  @measure_timeout_ms 120_000

  # Two faults at once on a 200 ms chain whose profile leaves `block_time_ms` unset. The
  # stalled observer, first in priority, reports the genesis block forever and has no newer
  # block. The lying observer reports a head that runs a hundred times faster than the chain,
  # so its windows alone set a cadence of a block every 2 ms, though it serves the chain's real
  # blocks. A healthy reserve, last in priority with background observations off, has every
  # block too.
  #
  # That cadence credits the stalled observer's second-old observation with up to a thousand
  # blocks, more than it lags, so only the head rounds the two observers answer can defer it.
  # Every read must be answered with its block. Each must reach the lying observer alone: the
  # stalled observer, deferred, takes at most one stale-route hedge in the whole run, where
  # without the rounds it would take most reads and cost each an extra send.
  @tag timeout: 180_000
  test "a stalled observer stays deferred under a lying observer's cadence" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    genesis = fn -> Chain.genesis() end
    lie = fn -> Chain.genesis() + 100 * (head.() - Chain.genesis()) end
    fleets = Enum.map(~w(stalled lying reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    [stalled, lying, reserve] = fleets
    Chain.serve(stalled, genesis, genesis)
    Chain.serve(lying, lie, head)
    Chain.serve(reserve, head, head)

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
          providers: Map.new([stalled, lying], &{&1.name, %{"background_observations" => true}})
        )

      try do
        Settle.identified([stalled, lying])
        Chain.measured!(tenant, started, @measure_timeout_ms)

        sends =
          for _read <- 1..@reads do
            {height, names} = Chain.read_next!(tenant, fleets, started)

            assert Enum.reject(names, &(&1 == stalled.name)) == [lying.name],
                   "block #{height} reached #{inspect(names)}"

            names
          end

        assert sends |> List.flatten() |> Enum.count(&(&1 == stalled.name)) <= 1,
               "the stalled observer took reads: #{inspect(sends)}"
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
