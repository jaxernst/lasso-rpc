defmodule Lasso.Harness.MeasuredCadenceTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-routing-7"]

  @genesis 10_000
  @block_ms 200
  @reads 20

  # Head polls every second give each upstream a head-advance window every ten seconds or so,
  # and eight windows spanning 30 s measure the cadence: three upstreams have them within
  # about 35 s of their first poll.
  @measured_after_ms 40_000

  # The chain makes a block every 200 ms and the profile leaves `block_time_ms` unset, so until
  # the cadence is measured an observation is credited a block per 6 s. Three upstreams are
  # polled every second; the reserve comes last in priority with background observations off,
  # so it is never observed. Each read asks for the newest block, half a block after it
  # appears. Credited at the configured rate, the polled upstreams' heads stay short of it and
  # the unobserved reserve goes first; credited at the measured cadence, they cover it.
  @tag timeout: 90_000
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
        Settle.identified(fleets)
        Process.sleep(@measured_after_ms)

        served =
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
            # Sends are listed in fleet order and the reserve is last, so it heads the list only
            # when it alone received the read, not when a hedge copied a polled upstream's read.
            assert [first | _] = Enum.map(sent, & &1.fleet)
            first
          end

        reserve_served = Enum.count(served, &(&1 == reserve.name))
        assert reserve_served <= 1, "the reserve served #{reserve_served} of #{@reads} reads"
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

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
