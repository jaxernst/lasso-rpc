defmodule Lasso.Harness.ProfileReloadTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]

  test "an unchanged provider serves through reload and the replacement serves afterward" do
    stable = Fleet.start!(self(), "stable-reload-#{Unique.integer()}")
    previous = Fleet.start!(self(), "before-reload-#{Unique.integer()}")
    replacement = Fleet.start!(self(), "after-reload-#{Unique.integer()}")
    Fleet.script(stable, "eth_gasPrice", [], {:answer, "0x1"})
    Fleet.script(replacement, "eth_gasPrice", [], {:answer, "0x2"})
    tenant = Tenant.open!([stable, previous])

    try do
      stable_route = pinned(tenant, stable)
      parent = self()

      traffic =
        Task.async(fn ->
          assert_stable(stable_route)
          send(parent, :serving)
          stream_requests(stable_route)
        end)

      try do
        assert_receive :serving, 5_000
        Tenant.replace!(tenant, [stable, replacement], [])
        send(traffic.pid, :stop)
        assert :ok = Task.await(traffic)
        assert_stable(stable_route)

        assert %{status: 200, body: %{"result" => "0x2"}} =
                 Rpc.call(pinned(tenant, replacement), "eth_gasPrice")
      after
        Task.shutdown(traffic, :brutal_kill)
      end
    after
      Tenant.close!(tenant)
      Fleet.stop(stable)
      Fleet.stop(previous)
      Fleet.stop(replacement)
    end
  end

  defp pinned(tenant, provider) do
    %{rpc_url: tenant.rpc_url <> "?" <> URI.encode_query(provider_override: provider.name)}
  end

  defp assert_stable(credentials) do
    assert %{status: 200, body: %{"result" => "0x1"}} = Rpc.call(credentials, "eth_gasPrice")
  end

  defp stream_requests(credentials) do
    assert_stable(credentials)

    receive do
      :stop -> :ok
    after
      0 -> stream_requests(credentials)
    end
  end
end
