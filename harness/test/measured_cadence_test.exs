defmodule Lasso.Harness.MeasuredCadenceTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Chain, Fleet, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @reads 20

  # Head polls every second give the observed upstream a head-advance window every ten seconds
  # or so, and eight windows measure the cadence, about 80 s after its first poll.
  @measure_timeout_ms 120_000

  # The reported setup: one upstream observed, and a reserve after it in priority with
  # background observations off, so it is never observed. The chain makes a block every 200 ms
  # and the profile leaves `block_time_ms` unset, so until the cadence is measured an
  # observation is credited a block per 6 s. Each read asks for the newest block, half a block
  # after it appears. Credited at the configured rate, the observed upstream's head stays short
  # of it and the unobserved reserve goes first; credited at the measured cadence, it covers it.
  @tag timeout: 180_000
  test "an unobserved reserve does not serve new blocks once the cadence is measured" do
    started = Chain.start()
    head = fn -> Chain.head(started) end
    fleets = Enum.map(~w(observed reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    [observed, reserve] = fleets
    Enum.each(fleets, &Chain.serve(&1, head, head))

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
          providers: %{observed.name => %{"background_observations" => true}}
        )

      try do
        # The identity probe is background work, so the reserve never receives one.
        Settle.identified([observed])
        Chain.measured!(tenant, started, @measure_timeout_ms)

        for _read <- 1..@reads do
          {height, names} = Chain.read_next!(tenant, fleets, started)
          refute reserve.name in names, "block #{height} reached #{inspect(names)}"
        end
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
