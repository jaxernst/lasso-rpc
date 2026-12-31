defmodule Lasso.Harness.HangingUpstreamTest do
  use ExUnit.Case, async: false
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-5"]

  test "upstreams that accept requests and never answer leave the priority route" do
    journey(3, fn tenant, [hung_a, hung_b, healthy] ->
      hung = [hung_a, hung_b]
      for fleet <- hung, method <- ["eth_getBalance", "eth_chainId"], do: hang(fleet, method)
      Fleet.script(healthy, "eth_getBalance", [], {:answer, "0x20"})
      opened = Settle.listen([:lasso, :circuit_breaker, :open])

      instances =
        Enum.map(
          hung,
          &Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, &1.name)
        )

      # Both reads time out on each hung upstream within one probe budget and no read follows,
      # so each upstream's second probe comes from a timeout that arrived during its first.
      # The third upstream still answers both, in the time each read keeps back for it.
      assert Enum.map(1..2, &balance(Tenant.credentials(tenant), &1)) == ["0x20", "0x20"]

      Enum.reduce(instances, instances, fn _, waiting ->
        {_, _, %{instance_id: id}} =
          Settle.event(opened, &(&1.transport == :http and &1.instance_id in waiting), 20_000)

        List.delete(waiting, id)
      end)

      held = held_reads(hung)

      assert Enum.map(3..6, &balance(Tenant.credentials(tenant), &1)) ==
               List.duplicate("0x20", 4)

      assert held_reads(hung) == held
    end)
  end

  test "the default route reaches the third upstream when the first two it asks hang" do
    journey(3, fn tenant, fleets ->
      default = %{rpc_url: String.replace(tenant.rpc_url, "/priority/", "/")}

      # Every upstream has a measured latency, so none is ranked last for lack of one.
      for fleet <- fleets, n <- 1..3 do
        only = %{rpc_url: default.rpc_url <> "?provider_override=" <> fleet.name}
        assert {"0x10", [fleet.name]} == sends(fleets, fn -> balance(only, n) end)
      end

      # Control: while every upstream answers, a read costs one send.
      assert {"0x10", [_one]} = sends(fleets, fn -> balance(default, 4) end)

      # The default order is a weighted draw, so whichever two are asked first hang.
      asked = :atomics.new(1, [])

      for fleet <- fleets do
        Fleet.script(
          fleet,
          "eth_getBalance",
          [],
          {:respond,
           fn _ ->
             if :atomics.add_get(asked, 1, 1) <= 2,
               do: {:hold, make_ref()},
               else: {:answer, "0x20"}
           end}
        )
      end

      assert {"0x20", Enum.map(fleets, & &1.name)} ==
               sends(fleets, fn -> balance(default, 5) end)
    end)
  end

  test "a read refused for its rate and then left hanging reaches the third upstream" do
    journey(3, fn tenant, [limited, hung, healthy] = fleets ->
      credentials = Tenant.credentials(tenant)
      assert {"0x10", [limited.name]} == sends(fleets, fn -> balance(credentials, 1) end)

      Fleet.script(limited, "eth_getBalance", [], too_many_requests([]))
      hang(hung, "eth_getBalance")

      assert {"0x10", [limited.name, hung.name, healthy.name]} ==
               sends(fleets, fn -> balance(credentials, 2) end)
    end)
  end

  test "a slow second upstream answers a refused read when the third's circuit is open" do
    slow_second(fn tenant, third ->
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, third.name)
      CircuitBreaker.open({instance, :http})

      Settle.await("third upstream's circuit open", fn ->
        if CircuitBreaker.get_state({instance, :http}).state == :open,
          do: {:ok, :open},
          else: :pending
      end)
    end)
  end

  test "a slow second upstream answers a refused read while the third rests" do
    slow_second(fn tenant, third ->
      Fleet.script(third, "eth_getBalance", [], too_many_requests([{"retry-after", "30"}]))
      only = %{rpc_url: tenant.rpc_url <> "?provider_override=" <> third.name}
      assert {_refusal, [_ | _]} = sends([third], fn -> balance(only, 9) end)
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, third.name)

      Settle.await("third upstream rests", fn ->
        case Lasso.Providers.InstanceState.read_rate_limit(instance, :http) do
          %{rate_limited: true} -> {:ok, :resting}
          other -> other
        end
      end)
    end)
  end

  test "a read that every upstream answers too late asks all three and fails" do
    journey(3, fn tenant, fleets ->
      credentials = Tenant.credentials(tenant)
      assert {"0x10", [_one]} = sends(fleets, fn -> balance(credentials, 1) end)

      # Longer than the 60% of a balance read's two seconds that its first send gets.
      for fleet <- fleets, do: Fleet.pace(fleet, 1_500)
      {answer, sent} = sends(fleets, fn -> balance(credentials, 2) end)
      refute answer == "0x10"
      assert sent == Enum.map(fleets, & &1.name)
    end)
  end

  test "reads that time out for one profile leave a shared provider serving its other profiles" do
    journey(2, fn owner, [slow, fast] ->
      sibling = Tenant.open!([slow])

      try do
        hang(slow, "eth_getBalance")
        Fleet.script(fast, "eth_getBalance", [], {:answer, "0x20"})

        assert Enum.map(1..3, &balance(Tenant.credentials(owner), &1)) ==
                 List.duplicate("0x20", 3)

        held = held_reads([slow])
        read = Task.async(fn -> balance(Tenant.credentials(sibling), 4) end)

        token =
          Settle.await("sibling read reaches the shared provider", fn ->
            case held_reads([slow]) -- held do
              [token] -> {:ok, token}
              other -> other
            end
          end)

        :ok = Fleet.release(slow, token, {:answer, "0x14"})
        assert Task.await(read) == "0x14"
      after
        release_holds([slow])
        Tenant.close!(sibling)
      end
    end)
  end

  # The first upstream refuses at once and the second needs longer than 60% of the read's two
  # seconds, so it answers only if nothing is kept back for the third.
  defp slow_second(make_unavailable) do
    journey(3, fn tenant, [limited, slow, third] = fleets ->
      credentials = Tenant.credentials(tenant)
      assert {"0x10", [limited.name]} == sends(fleets, fn -> balance(credentials, 1) end)

      make_unavailable.(tenant, third)
      Fleet.script(limited, "eth_getBalance", [], too_many_requests([]))
      Fleet.pace(slow, 1_500)

      assert {"0x10", [limited.name, slow.name]} ==
               sends(fleets, fn -> balance(credentials, 2) end)
    end)
  end

  defp too_many_requests(headers),
    do: {:status, 429, headers, %{error: %{code: -32_005, message: "Too many requests"}}}

  defp journey(count, fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = for n <- 1..count, do: Fleet.start!(self(), "hang-#{n}-#{unique}")

    try do
      tenant = Tenant.open!(fleets)

      try do
        fun.(tenant, fleets)
      after
        release_holds(fleets)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp hang(fleet, method),
    do: Fleet.script(fleet, method, [], {:respond, fn _ -> {:hold, make_ref()} end})

  defp balance(credentials, n) do
    response = Rpc.call(credentials, "eth_getBalance", ["0x#{n}", "latest"])
    response.body["result"] || response.body["error"]["message"]
  end

  # The read's result and the upstreams it was sent to, in fleet order rather than send order.
  defp sends(fleets, read) do
    before = Enum.map(fleets, &balance_reads/1)
    result = read.()

    sent =
      for {fleet, seen} <- Enum.zip(fleets, before),
          _ <- 1..(balance_reads(fleet) - seen)//1,
          do: fleet.name

    {result, sent}
  end

  defp balance_reads(fleet),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == "eth_getBalance"))

  defp held_reads(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}, request: %{"method" => "eth_getBalance"}} <- Fleet.drain(fleet),
        do: token
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end
end
