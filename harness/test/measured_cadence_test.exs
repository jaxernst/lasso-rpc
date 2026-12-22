defmodule Lasso.Harness.MeasuredCadenceTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @genesis 10_000
  @block_ms 200
  @reads 20

  # Head polls every second give each upstream a head-advance window every ten seconds or so,
  # and eight windows from two or more upstreams spanning 30 s measure the cadence: three
  # upstreams have them about 30 s after their first poll.
  @measure_timeout_ms 60_000

  # The chain makes a block every 200 ms and the profile leaves `block_time_ms` unset, so until
  # the cadence is measured an observation is credited a block per 6 s. Three upstreams are
  # polled every second; the reserve comes last in priority with background observations off,
  # so it is never observed. Each read asks for the newest block, half a block after it
  # appears. Credited at the configured rate, the polled upstreams' heads stay short of it and
  # the unobserved reserve goes first; credited at the measured cadence, they cover it.
  @tag timeout: 120_000
  test "an unobserved reserve does not serve new blocks once the cadence is measured" do
    started = System.monotonic_time(:millisecond)
    head = fn -> @genesis + div(System.monotonic_time(:millisecond) - started, @block_ms) end
    fleets = Enum.map(~w(first second third reserve), &Fleet.start!(self(), "cadence-#{&1}"))
    reserve = List.last(fleets)

    for fleet <- fleets do
      Fleet.script(fleet, "eth_blockNumber", [], {:respond, fn _ -> {:answer, hex(head.())} end})
      Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &block(&1, head.())})
    end

    try do
      tenant =
        Tenant.open!(fleets,
          chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
          providers:
            Map.new(fleets -- [reserve], &{&1.name, %{"background_observations" => true}})
        )

      try do
        # The identity probe is background work, so the reserve never receives one.
        Settle.identified(fleets -- [reserve])
        measured!(tenant, head)

        for _read <- 1..@reads do
          height = next_block(started)
          params = [hex(height), false]

          {response, sent} =
            Settle.closed(
              fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBlockByNumber", params) end,
              fleets,
              %{method: "eth_getBlockByNumber", params: params}
            )

          assert response.status == 200
          assert get_in(response.body, ["result", "number"]) == hex(height)
          names = Enum.map(sent, & &1.fleet)
          assert names != [], "block #{height} reached no upstream"
          refute reserve.name in names, "block #{height} reached #{inspect(names)}"
        end
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # A read of a block far above the chain's head is beyond every polled upstream's credit, so
  # head suitability moves the unobserved reserve first and explains that order with the
  # cadence it credited. Probes repeat, a second apart, until that cadence is measured. The
  # reserve answers them, so it has latency evidence and draws no stale-route hedge later.
  defp measured!(tenant, head) do
    meta = %{rpc_url: Tenant.credentials(tenant).rpc_url <> "?include_meta=body"}

    Settle.await(
      "the head polls measure the chain's cadence",
      fn ->
        response = Rpc.call(meta, "eth_getBlockByNumber", [hex(head.() + 100_000), false])
        sources = cadence_sources(response.body["lasso_meta"])

        if "measured" in sources do
          {:ok, :measured}
        else
          Process.sleep(1_000)
          sources
        end
      end,
      @measure_timeout_ms
    )
  end

  defp cadence_sources(%{"cadence" => %{"source" => source}} = meta),
    do: [source | cadence_sources(Map.delete(meta, "cadence"))]

  defp cadence_sources(meta) when is_map(meta),
    do: Enum.flat_map(Map.values(meta), &cadence_sources/1)

  defp cadence_sources(meta) when is_list(meta), do: Enum.flat_map(meta, &cadence_sources/1)
  defp cadence_sources(_value), do: []

  # Sleeps to the middle of the next block and returns that block's number.
  defp next_block(started) do
    elapsed = System.monotonic_time(:millisecond) - started
    middle = (div(elapsed, @block_ms) + 1) * @block_ms + div(@block_ms, 2)
    Process.sleep(middle - elapsed)
    @genesis + div(middle, @block_ms)
  end

  defp block(%{"params" => [selector | _]}, have) do
    wanted = if String.starts_with?(selector, "0x"), do: number(selector), else: have

    {:answer,
     if(wanted <= have,
       do: %{
         "number" => hex(wanted),
         "hash" => hash(wanted),
         "timestamp" => Fleet.block_timestamp(),
         "transactions" => []
       }
     )}
  end

  defp number("0x" <> digits), do: String.to_integer(digits, 16)

  defp hash(height), do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0")

  defp hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))
end
