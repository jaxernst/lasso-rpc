defmodule Lasso.Harness.FastestUnprovenShareTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness

  @method "eth_getBalance"
  @params ["0x" <> String.duplicate("22", 20), "latest"]

  @tag feature: ["core-routing-9"]
  test "fastest hedges an unproven upstream once per evidence lifetime and never an unreliable one" do
    hedges_once("fastest")
  end

  @tag feature: ["core-routing-4"]
  test "balanced-fast hedges an unproven upstream once per evidence lifetime and never an unreliable one" do
    hedges_once("balanced-fast")
  end

  defp hedges_once(strategy) do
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
      # below the circuit's server-error threshold, so only that evidence keeps it unhedged.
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

      # Every answer came from the measured upstream. The hedge runs beside one read, so its send
      # may land in a read's window or after the last one.
      assert Enum.all?(sends, &(&1.fleet in [measured.name, unproven.name]))

      Settle.await("the unproven upstream's hedge arrives", fn ->
        if request_sends(unproven) >= 1, do: {:ok, :sent}, else: {:error, :waiting}
      end)

      assert request_sends(unproven) == 1
      assert request_sends(failing) == 3

      assert {:ok, hedges} = Lasso.Diagnostics.hedges(tenant.profile, 31_337)
      assert hedges[{unproven.name, :http}] == %{window: 1, total: 1}
      assert hedges[{failing.name, :http}] == %{window: 0, total: 0}
      assert hedges[{measured.name, :http}] == %{window: 0, total: 0}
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
