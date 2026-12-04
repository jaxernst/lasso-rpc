defmodule Lasso.Test.Harness.DifferentialRetryAdviceTest do
  @moduledoc """
  Holds a request its upstream's budget refused at its exhaustion log until that budget has
  refilled, so the retry advice it answers with is the floor of 1 ms rather than a clock
  reading two runs cannot share.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant}

  @moduletag :differential

  # Below one request a second, so idle polls leave the token to client reads; one token
  # every two seconds.
  @budget %{"requests_per_second" => 0.5, "burst" => 1}
  @address "0x1111111111111111111111111111111111111111"

  defmodule Hold do
    @moduledoc false

    def log(%{msg: {:string, message}, meta: meta}, %{config: config}) do
      if IO.chardata_to_string(message) == "All channels exhausted" and
           meta[:method] == config.method,
         do: Process.sleep(config.hold_ms)
    end

    def log(_event, _config), do: :ok
  end

  test "a refused request answered after its budget refills advises the floor" do
    fleet = Fleet.start!(self(), "budget")

    try do
      Fleet.script(fleet, "eth_getBalance", [], {:answer, "0x1"})

      tenant =
        Tenant.open!([fleet], providers: %{fleet.name => %{"request_budget" => @budget}})

      :ok =
        :logger.add_handler(:differential_hold, Hold, %{
          config: %{method: "eth_getBalance", hold_ms: 2_100}
        })

      try do
        admitted = Rpc.call(Tenant.credentials(tenant), "eth_getBalance", [@address, "latest"])
        assert admitted.body["result"] == "0x1"

        refused = Rpc.call(Tenant.credentials(tenant), "eth_getBalance", [@address, "latest"])
        assert refused.body["error"]["data"]["retry_after_ms"] == 1
      after
        :logger.remove_handler(:differential_hold)
        Tenant.close!(tenant)
      end
    after
      Fleet.stop(fleet)
    end
  end
end
