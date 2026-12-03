defmodule Lasso.Harness.TimingMetadataTest do
  @moduledoc """
  The timings a client reads in `lasso_meta` are possible: none negative, the time spent on
  the upstream inside the request's own duration, and both inside what the client measured.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-1"]
  @moduletag timeout: 30_000

  @pace_ms 30

  test "an answered read's upstream time fits inside its request time and the client's" do
    fleet = Fleet.start!(self(), "timing-#{Unique.integer()}")

    try do
      Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x10"})
      Fleet.pace(fleet, @pace_ms)
      tenant = Tenant.open!([fleet])

      try do
        credentials = Tenant.credentials(tenant)
        meta = %{rpc_url: credentials.rpc_url <> "?include_meta=body"}
        started = System.monotonic_time(:microsecond)
        response = Rpc.call(meta, "eth_getBalance", ["0x1", "latest"])
        client_ms = (System.monotonic_time(:microsecond) - started) / 1_000

        assert response.body["result"] == "0x10"
        timings = response.body["lasso_meta"]

        for {key, value} <- timings,
            String.ends_with?(key, "_ms"),
            is_number(value),
            do: assert(value >= 0, "#{key} is #{value}")

        upstream = timings["upstream_latency_ms"]
        total = timings["end_to_end_latency_ms"]
        assert upstream >= @pace_ms, "upstream #{upstream} ms"
        assert upstream <= total, "upstream #{upstream} ms of #{total} ms"
        assert total <= client_ms, "request #{total} ms, client #{client_ms} ms"
      after
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end
end
