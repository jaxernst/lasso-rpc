defmodule Lasso.Test.Harness.DifferentialClaimCapacityTest do
  @moduledoc """
  Sends a claim audit's peer an answer larger than one retained response may be, so the audit
  ends on a local capacity rejection and the request answers with it, attributed to no upstream.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :differential
  @method "eth_getBalance"
  @params ["0x1111111111111111111111111111111111111111", "latest"]
  # Past the default limit of 16 MiB on one retained response.
  @oversized String.duplicate("a", 17 * 1_024 * 1_024)

  test "a claim peer whose answer is refused retention ends the audit on that refusal" do
    claim_audit = Application.get_env(:lasso, :claim_audit_mode, :off)
    Application.put_env(:lasso, :claim_audit_mode, :on)

    fleets =
      [original, peer] =
      Enum.map(["claim-original", "claim-oversized-peer"], &Fleet.start!(self(), &1))

    try do
      tenant = Tenant.open!(fleets)

      try do
        Fleet.script(original, @method, [], {:error, -32_602, "invalid params"})
        Fleet.script(peer, @method, [], {:answer, @oversized})

        {response, sends} =
          Settle.closed(
            fn -> Rpc.call(Tenant.credentials(tenant), @method, @params) end,
            fleets,
            %{method: @method, params: @params}
          )

        assert Enum.map(sends, & &1.fleet) == [original.name, peer.name]
        assert %{"error" => %{"code" => -32_005}} = response.body
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
      Application.put_env(:lasso, :claim_audit_mode, claim_audit)
    end
  end
end
