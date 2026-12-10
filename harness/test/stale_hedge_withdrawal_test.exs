defmodule Lasso.Harness.StaleHedgeWithdrawalTest do
  use ExUnit.Case, async: false

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @method "eth_getBalance"
  @params ["0x" <> String.duplicate("22", 20), "latest"]

  test "a stale-route hedge never reaches an attachment withdrawn after its cursor was built" do
    :rand.seed(:exsss, {1, 3, 5})
    best = Fleet.start!(self(), "a-measured")
    other = Fleet.start!(self(), "z-withdrawn")
    tenant = Tenant.open!([best, other])
    retained = Tenant.open!([other])

    try do
      rpc = %{tenant | rpc_url: String.replace(tenant.rpc_url, "/priority/", "/balanced-fast/")}
      pinned = %{rpc | rpc_url: rpc.rpc_url <> "?provider_override=" <> best.name}

      for _ <- 1..3 do
        assert Rpc.call(pinned, @method, @params).body["result"] == "0x10"
      end

      Settle.await("the pinned measurements reach the ranking", fn ->
        if Enum.count(Fleet.drain(best), &(&1.request["method"] == @method)) == 3,
          do: {:ok, :ready},
          else: {:error, :waiting}
      end)

      test = self()

      assert :ok =
               Fleet.script(other, @method, [], {
                 :respond,
                 fn _request ->
                   send(test, {:withdrawn_send, Lasso.Config.ConfigStore.route_generation()})
                   {:answer, "0x10"}
                 end
               })

      assert :ok = Fleet.script(best, @method, [{:hold, :answer}])
      task = Task.async(fn -> Rpc.call(rpc, @method, @params) end)
      best_pid = best.pid
      other_pid = other.pid

      assert_receive {:fleet, ^best_pid, %{action: {:hold, :answer}}}, 2_000
      old = Lasso.Config.ConfigStore.route_generation()
      Tenant.replace!(tenant, [best])
      new = Lasso.Config.ConfigStore.route_generation()
      assert new > old

      assert {:error, :not_found} =
               Lasso.Config.ConfigStore.get_provider(tenant.profile, 31_337, other.name)

      assert {:ok, _provider} =
               Lasso.Config.ConfigStore.get_provider(retained.profile, 31_337, other.name)

      assert :ok = Fleet.release(best, :answer, {:answer, "0x10"})
      assert Task.await(task).body["result"] == "0x10"

      refute_receive {:withdrawn_send, ^new}, 1_000

      refute_receive {:fleet, ^other_pid,
                      %{request: %{"method" => @method, "params" => @params}}},
                     1_000
    after
      Tenant.close!(retained)
      Tenant.close!(tenant)
      Fleet.stop(other)
      Fleet.stop(best)
    end
  end
end
