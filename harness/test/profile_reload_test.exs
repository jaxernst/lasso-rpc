defmodule Lasso.Harness.ProfileReloadTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]

  test "requests continue while a file reload replaces the provider set" do
    previous = Fleet.start!(self(), "before-reload-#{Unique.integer()}")
    replacement = Fleet.start!(self(), "after-reload-#{Unique.integer()}")
    Fleet.script(previous, "eth_gasPrice", [], {:answer, "0x1"})
    Fleet.script(replacement, "eth_gasPrice", [], {:answer, "0x2"})
    tenant = Tenant.open!([previous])

    try do
      credentials = Tenant.credentials(tenant)
      parent = self()
      assert %{status: 200, body: %{"result" => "0x1"}} = Rpc.call(credentials, "eth_gasPrice")

      traffic =
        Task.async(fn ->
          stream_requests(credentials, parent)
        end)

      try do
        assert_receive {:serving, "0x1"}, 5_000
        Tenant.replace!(tenant, [replacement], [])
        assert_receive {:serving, "0x2"}, 5_000
        send(traffic.pid, :stop)
        assert :ok = Task.await(traffic)
        assert %{status: 200, body: %{"result" => "0x2"}} = Rpc.call(credentials, "eth_gasPrice")
      after
        Task.shutdown(traffic, :brutal_kill)
      end
    after
      Tenant.close!(tenant)
      Fleet.stop(previous)
      Fleet.stop(replacement)
    end
  end

  defp stream_requests(credentials, parent) do
    assert %{status: 200, body: %{"result" => result}} = Rpc.call(credentials, "eth_gasPrice")
    assert result in ["0x1", "0x2"]
    send(parent, {:serving, result})

    receive do
      :stop -> :ok
    after
      0 -> stream_requests(credentials, parent)
    end
  end
end
