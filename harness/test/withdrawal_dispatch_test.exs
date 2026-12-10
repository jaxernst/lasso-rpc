defmodule Lasso.Harness.WithdrawalDispatchTest do
  use ExUnit.Case, async: false

  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @method "eth_gasPrice"
  @refused "eth_getCode"
  @address "0x0000000000000000000000000000000000000001"

  test "a provider withdrawn from a profile gets no new dispatch from that profile" do
    with_fleets(2, fn tenant, [first, second] ->
      retained = Tenant.open!([first])

      try do
        Fleet.script(first, @method, [], {:answer, "0x1"})
        Fleet.script(second, @method, [], {:answer, "0x2"})

        assert Rpc.call(tenant, @method).body["result"] == "0x1"
        assert wire_calls(first, @method) == 1

        Tenant.replace!(tenant, [second])

        for _ <- 1..5, do: assert(Rpc.call(tenant, @method).body["result"] == "0x2")

        assert wire_calls(first, @method) == 1
        assert wire_calls(second, @method) == 5
      after
        Tenant.close!(retained)
      end
    end)
  end

  test "failover after a withdrawing commit skips the withdrawn next candidate" do
    with_fleets(3, fn tenant, [first, second, third] ->
      retained = Tenant.open!([second])

      try do
        token = make_ref()
        Fleet.script(first, @method, [{:hold, token}], {:answer, "0x1"})
        Fleet.script(second, @method, [], {:answer, "0x2"})
        Fleet.script(third, @method, [], {:answer, "0x3"})

        request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 10_000) end)

        try do
          assert_receive {:fleet, pid,
                          %{request: %{"method" => @method}, action: {:hold, ^token}}},
                         5_000

          assert pid == first.pid
          Tenant.replace!(tenant, [first, third])
          :ok = Fleet.release(first, token, {:status, 503, [], "unavailable"})

          assert Task.await(request, 10_000).body["result"] == "0x3"
          assert wire_calls(first, @method) == 1
          assert wire_calls(second, @method) == 0
          assert wire_calls(third, @method) == 1
        after
          Task.shutdown(request, :brutal_kill)
        end
      after
        Tenant.close!(retained)
      end
    end)
  end

  test "learned refusals survive a reload with no change and a reordering" do
    for order <- [[0, 1, 2], [0, 2, 1]] do
      with_fleets(3, fn tenant, fleets ->
        [refusing | others] = fleets
        Fleet.script(refusing, @refused, [], {:error, -32_601, "method not found"})
        for fleet <- others, do: Fleet.script(fleet, @refused, [], {:answer, "0x10"})

        pinned = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> refusing.name}
        for _ <- 1..4, do: Rpc.call(pinned, @refused, [@address, "latest"])

        learned =
          Settle.await("the refusal is learned", fn ->
            case refusal_hint(tenant, refusing) do
              nil -> :pending
              hint -> {:ok, hint}
            end
          end)

        Fleet.script(refusing, @refused, [], {:answer, "0xbad"})
        Tenant.replace!(tenant, Enum.map(order, &Enum.at(fleets, &1)))

        assert refusal_hint(tenant, refusing) == learned

        before = wire_calls(refusing, @refused)
        response = Rpc.call(tenant, @refused, [@address, "latest"])

        assert response.body["result"] == "0x10"
        assert wire_calls(refusing, @refused) == before
      end)
    end
  end

  defp refusal_hint(tenant, fleet),
    do: Enum.find(Tenant.knowledge!(tenant, fleet), &(&1["kind"] == "method_refusal"))

  defp wire_calls(fleet, method),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == method))

  defp with_fleets(count, test) do
    fleets = for n <- 1..count, do: Fleet.start!(self(), "withdrawal-#{n}-#{Unique.integer()}")
    tenant = Tenant.open!(fleets)

    try do
      test.(tenant, fleets)
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
