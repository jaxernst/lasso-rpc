defmodule Lasso.Harness.FastestUnprovenShareTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness

  @method "eth_getBalance"
  @params ["0x" <> String.duplicate("22", 20), "latest"]

  @tag feature: ["core-routing-9"]
  test "fastest sends no client read to an unproven or unreliable upstream while a measured one answers" do
    measured_only("fastest")
  end

  @tag feature: ["core-routing-4"]
  test "balanced-fast sends no client read to an unproven or unreliable upstream while a measured one answers" do
    measured_only("balanced-fast")
  end

  defp measured_only(strategy) do
    fleets =
      [measured, failing, unproven] =
      Enum.map(["a-measured", "m-failing", "z-unproven"], &Fleet.start!(self(), &1))

    tenant = Tenant.open!(fleets)
    url = String.replace(tenant.rpc_url, "/priority/", "/#{strategy}/")

    try do
      for _ <- 1..3 do
        {response, [%{fleet: name}]} =
          request(fleets, url <> "?provider_override=" <> measured.name)

        assert name == measured.name
        assert response.body["result"] == "0x10"
      end

      # Three consecutive 503s give the failing upstream current unreliable client evidence,
      # below the circuit's server-error threshold, so its circuit stays closed.
      for _ <- 1..3 do
        Fleet.script(failing, @method, [{:status, 503, [], "unavailable"}])
        {response, _sends} = request(fleets, url <> "?provider_override=" <> failing.name)
        assert response.body["error"]
      end

      # -32000 with unrecognized wording is unclassified, so it records no evidence and the
      # unproven upstream stays without latency evidence for the whole run.
      Fleet.script(unproven, @method, [], {:error, -32_000, "internal server error"})

      sends =
        Enum.flat_map(1..200, fn _ ->
          {response, sends} = request(fleets, url)
          assert response.body["result"] == "0x10"
          sends
        end)

      assert Enum.all?(sends, &(&1.fleet == measured.name))
      assert request_sends(unproven) == 0
      assert request_sends(failing) == 3
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp request_sends(fleet) do
    fleet
    |> Fleet.drain()
    |> Enum.count(&(&1.request["method"] == @method and &1.request["params"] == @params))
  end

  defp request(fleets, url) do
    Settle.closed(
      fn -> Rpc.call(%{rpc_url: url}, @method, @params) end,
      fleets,
      %{method: @method, params: @params}
    )
  end
end
