defmodule Lasso.Harness.CadenceObserverDownTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @reads 20

  # Two observers polled every second each gain a head-advance window every ten seconds or so,
  # and eight windows spanning 30 s measure the cadence, about 40 s after their first polls.
  @measure_timeout_ms 90_000

  # Two observers on a 200 ms chain whose profile leaves `block_time_ms` unset, and a reserve
  # last in priority with background observations off. The first observer, which leads the
  # priority order, goes down once the cadence is measured and stays down: every request to it
  # gets a 503. The surviving observer's observations must still be credited at the measured
  # cadence, so new blocks keep reaching it and never the reserve; at the configured rate the
  # reserve would go ahead of it.
  @tag timeout: 150_000
  test "the cadence stays measured and the reserve stays idle while an observer is down" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    fleets = Enum.map(~w(down surviving reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    [down, surviving, reserve] = fleets
    Enum.each(fleets, &Chain.serve(&1, head, head))

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
          providers:
            Map.new([down, surviving], &{&1.name, %{"background_observations" => true}})
        )

      try do
        Settle.identified([down, surviving])
        Chain.measured!(tenant, started, @measure_timeout_ms)

        for method <- ~w(eth_blockNumber eth_getBlockByNumber eth_chainId) do
          Fleet.script(down, method, [], {:status, 503, [], "unavailable"})
        end

        for _read <- 1..@reads do
          {height, names} = Chain.read_next!(tenant, fleets, started)
          refute reserve.name in names, "block #{height} reached #{inspect(names)}"
        end

        assert Chain.cadence(tenant, started) |> Enum.uniq() == ["measured"]
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
