defmodule Lasso.Harness.IdentityRejectionTest do
  @moduledoc """
  A half-open route whose chain identity is quarantined gives back its recovery slot before
  the request moves on to the next route.
  """
  use ExUnit.Case, async: false
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-failover-4"]
  @moduletag timeout: 60_000

  test "a half-open route with a quarantined identity is skipped and the next route answers" do
    unique = Unique.integer()
    [first, second] = fleets = for n <- 1..2, do: Fleet.start!(self(), "identity-#{n}-#{unique}")

    try do
      Fleet.script(second, "eth_getBalance", [], {:answer, "0x20"})
      tenant = Tenant.open!(fleets)

      try do
        credentials = Tenant.credentials(tenant)
        instance = Catalog.lookup_instance_id(tenant.profile, 31_337, first.name)
        opened = Settle.listen([:lasso, :circuit_breaker, :open])
        recovering = Settle.listen([:lasso, :circuit_breaker, :proactive_recovery])
        on_route? = &(&1.instance_id == instance and &1.transport == :http)

        # Refused connections open the first route's circuit, which reopens for one recovery
        # request a second later.
        :ok = Fleet.suspend_listener(first)
        for n <- 1..3, do: assert(balance(credentials, n) == "0x20")
        Settle.event(opened, on_route?, 5_000)
        :ok = Fleet.resume_listener(first)
        Settle.event(recovering, on_route?, 5_000)

        # The recovery request times out on the first route, which asks for a probe; the probe
        # finds the route serving another chain.
        Fleet.script(first, "eth_getBalance", [], {:respond, fn _ -> {:hold, make_ref()} end})
        Fleet.script(first, "eth_chainId", [], {:answer, "0x1"})
        assert balance(credentials, 4) == "0x20"
        pid = first.pid
        assert_receive {:fleet, ^pid, %{request: %{"method" => "eth_chainId"}}}, 10_000

        Settle.await("the first route's identity is quarantined", fn ->
          case Lasso.Providers.ChainIdentity.check(instance, :http) do
            {:error, :chain_identity_rejected} -> {:ok, :quarantined}
            other -> other
          end
        end)

        held = held_reads(first)
        assert balance(credentials, 5) == "0x20"
        assert held_reads(first) == held
      after
        for %{action: {:hold, token}} <- Fleet.drain(first),
            do: Fleet.release(first, token, {:answer, "0x0"})

        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp balance(credentials, n) do
    response = Rpc.call(credentials, "eth_getBalance", ["0x#{n}", "latest"])
    response.body["result"] || response.body["error"]["message"]
  end

  defp held_reads(fleet) do
    for %{action: {:hold, token}, request: %{"method" => "eth_getBalance"}} <- Fleet.drain(fleet),
        do: token
  end
end
