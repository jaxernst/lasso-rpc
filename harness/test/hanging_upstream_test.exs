defmodule Lasso.Harness.HangingUpstreamTest do
  use ExUnit.Case, async: false
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-5"]

  # Lets a test script what the upstream's own chain-identity probe learns.
  @probed %{"background_observations" => true, "chain_identity_interval_ms" => 1_000}

  # One request, and no other for a day.
  @one_request %{"request_budget" => %{"requests_per_second" => 1 / 86_400, "burst" => 1}}

  defmodule ByName do
    @moduledoc false
    defdelegate prepare_context(profile, chain, method, timeout), to: Lasso.RPC.Strategies.Fastest

    def rank_channels(channels, _method, _ctx, _profile, _chain),
      do: Enum.sort_by(channels, & &1.provider_id)
  end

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

  test "under priority a slow second upstream answers when the third's circuit is open" do
    slow_second("priority", &open_circuit/2)
  end

  test "under priority a slow second upstream answers while the third rests" do
    slow_second("priority", &rest_after_read/2)
  end

  test "under priority a slow second upstream answers while a third never read rests" do
    slow_second("priority", fn _tenant, third -> rest_after_probe(third) end)
  end

  test "under priority a slow second upstream answers when the third serves another chain" do
    slow_second("priority", &serve_another_chain/2)
  end

  test "under priority a healthy third answers when the second is slow" do
    healthy_third("priority")
  end

  test "under priority a slow second upstream answers when the third entry is the same upstream" do
    same_upstream_third("priority")
  end

  test "under custom a slow second upstream answers when the third's circuit is open" do
    slow_second("custom", &open_circuit/2)
  end

  test "under custom a slow second upstream answers while the third rests" do
    slow_second("custom", &rest_after_read/2)
  end

  test "under custom a slow second upstream answers while a third never read rests" do
    slow_second("custom", fn _tenant, third -> rest_after_probe(third) end)
  end

  test "under custom a slow second upstream answers when the third serves another chain" do
    slow_second("custom", &serve_another_chain/2)
  end

  test "under custom a healthy third answers when the second is slow" do
    healthy_third("custom")
  end

  test "under custom a slow second upstream answers when the third entry is the same upstream" do
    same_upstream_third("custom")
  end

  test "under priority a slow second upstream answers when the third's request budget is spent" do
    spent_budget_third("priority")
  end

  test "under custom a slow second upstream answers when the third's request budget is spent" do
    spent_budget_third("custom")
  end

  test "keeping time back for a third upstream spends none of its request budget" do
    journey(3, [nil, nil, @one_request], fn tenant, [refusing, second, third] = fleets ->
      Fleet.script(refusing, "eth_getBalance", [], {:status, 503, [], "unavailable"})

      assert {"0x10", [refusing.name, second.name]} ==
               sends(fleets, fn -> balance(Tenant.credentials(tenant), 1) end)

      # Its one request is still there to spend, and then it is gone.
      assert {"0x10", [third.name]} ==
               sends(fleets, fn -> balance(pinned(tenant, third), 2) end)

      assert {_refusal, []} = sends(fleets, fn -> balance(pinned(tenant, third), 3) end)
    end)
  end

  test "a slow ninth upstream answers when only an eleventh, past the limit of ten, could" do
    log_read_of_eleven([1, 9, 11], fn read, fleets ->
      # Longer than 60% of a log read's five seconds.
      Fleet.script(Enum.at(fleets, 8), "eth_getLogs", [], {:after, 3_600, {:answer, []}})
      assert {[], [1, 9]} == read.()
    end)
  end

  test "a tenth upstream, the last within the limit, answers when the ninth hangs" do
    log_read_of_eleven([1, 9, 10], fn read, fleets ->
      hang(Enum.at(fleets, 8), "eth_getLogs")
      assert {[], [1, 9, 10]} == read.()
    end)
  end

  test "on the default route a slow second upstream answers while a third never read rests" do
    journey(3, [@probed], fn tenant, [third | others] = fleets ->
      default = %{rpc_url: String.replace(tenant.rpc_url, "/priority/", "/")}

      for fleet <- others do
        only = %{rpc_url: default.rpc_url <> "?provider_override=" <> fleet.name}
        assert balance(only, 1) == "0x10"
      end

      rest_after_probe(third)

      # Whichever of the other two is asked first refuses, and the second is slow.
      asked = :atomics.new(1, [])

      for fleet <- others do
        Fleet.script(
          fleet,
          "eth_getBalance",
          [],
          {:respond,
           fn _ ->
             if :atomics.add_get(asked, 1, 1) == 1,
               do: too_many_requests([]),
               else: {:after, 1_500, {:answer, "0x20"}}
           end}
        )
      end

      assert {"0x20", Enum.map(others, & &1.name)} ==
               sends(fleets, fn -> balance(default, 2) end)
    end)
  end

  test "a slow second upstream answers a refused log read whose range the third refuses" do
    journey(3, [nil, nil, %{"limits" => %{"logs_span" => 10}}], fn tenant,
                                                                   [limited, slow, _third] =
                                                                     fleets ->
      logs = [%{"fromBlock" => "0x1", "toBlock" => "0x65"}]
      Fleet.script(limited, "eth_getLogs", [], too_many_requests([]))
      # Longer than 60% of a log read's five seconds.
      Fleet.script(slow, "eth_getLogs", [], {:after, 3_600, {:answer, []}})
      rejected = Settle.listen([:lasso, :capabilities, :param_reject])

      response = Rpc.call(tenant, "eth_getLogs", logs, receive_timeout: 8_000)
      assert response.body["result"] == []

      asked = for f <- fleets, _ <- reads(f, "eth_getLogs"), do: f.name
      assert asked == [limited.name, slow.name]

      # Looking ahead at the third reports no refusal, because the read never reached it.
      Settle.unlisten(rejected)
      refute_received {:surface, _, [:lasso, :capabilities, :param_reject], _, _}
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

  # The slow second upstream answers only if nothing is kept back for the third.
  defp slow_second(strategy, make_unavailable) do
    refused_then_slow(strategy, make_unavailable, fn read, [limited, slow, _third] ->
      assert {"0x10", [limited.name, slow.name]} == read.()
    end)
  end

  defp healthy_third(strategy) do
    refused_then_slow(strategy, fn _tenant, _third -> :ok end, fn read, fleets ->
      Fleet.script(List.last(fleets), "eth_getBalance", [], {:answer, "0x30"})
      assert {"0x30", Enum.map(fleets, & &1.name)} == read.()
    end)
  end

  defp spent_budget_third(strategy) do
    journey(3, [nil, nil, @one_request], fn tenant, [limited, slow, third] = fleets ->
      credentials = credentials(tenant, strategy)
      assert balance(pinned(tenant, third), 1) == "0x10"
      assert {_refusal, []} = sends(fleets, fn -> balance(pinned(tenant, third), 2) end)

      Fleet.script(limited, "eth_getBalance", [], too_many_requests([]))
      # Longer than 60% of the read's two seconds.
      Fleet.pace(slow, 1_500)
      rejected = Settle.listen([:lasso, :upstream_admission, :rejected])

      assert {"0x10", [limited.name, slow.name]} ==
               sends(fleets, fn -> balance(credentials, 3) end)

      # Looking ahead at the third reports no refusal, because the read never reached it.
      Settle.unlisten(rejected)
      refute_received {:surface, _, [:lasso, :upstream_admission, :rejected], _, _}
    end)
  end

  # Eleven upstreams in priority order. The first answers a log read with a 429, and every one
  # not listed in `accepting` refuses its range before a send. `read` returns the read's result
  # and the positions it was sent to.
  defp log_read_of_eleven(accepting, check) do
    narrow = %{"limits" => %{"logs_span" => 10}}
    fields = for n <- 1..11, do: if(n in accepting, do: nil, else: narrow)

    journey(11, fields, fn tenant, fleets ->
      Fleet.script(hd(fleets), "eth_getLogs", [], too_many_requests([]))
      for fleet <- tl(fleets), do: Fleet.script(fleet, "eth_getLogs", [], {:answer, []})

      read = fn ->
        logs = [%{"fromBlock" => "0x1", "toBlock" => "0x65"}]
        response = Rpc.call(tenant, "eth_getLogs", logs, receive_timeout: 8_000)

        asked =
          for {fleet, n} <- Enum.with_index(fleets, 1), _ <- reads(fleet, "eth_getLogs"), do: n

        {response.body["result"], asked}
      end

      check.(read, fleets)
    end)
  end

  defp same_upstream_third(strategy) do
    unique = Lasso.Test.Harness.Unique.integer()
    [limited, slow] = fleets = for n <- 1..2, do: Fleet.start!(self(), "same-#{n}-#{unique}")

    try do
      tenant = Tenant.open!(fleets ++ [%{slow | name: "same-3-#{unique}"}])

      try do
        credentials = credentials(tenant, strategy)
        Fleet.script(limited, "eth_getBalance", [], too_many_requests([]))
        Fleet.pace(slow, 1_500)

        assert {"0x10", [limited.name, slow.name]} ==
                 sends(fleets, fn -> balance(credentials, 1) end)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # The first upstream refuses at once and the second needs longer than 60% of the read's two
  # seconds.
  defp refused_then_slow(strategy, prepare_third, check) do
    journey(3, [nil, nil, @probed], fn tenant, [limited, slow, third] = fleets ->
      credentials = credentials(tenant, strategy)
      assert {"0x10", [limited.name]} == sends(fleets, fn -> balance(credentials, 1) end)

      prepare_third.(tenant, third)
      Fleet.script(limited, "eth_getBalance", [], too_many_requests([]))
      Fleet.pace(slow, 1_500)
      check.(fn -> sends(fleets, fn -> balance(credentials, 2) end) end, fleets)
    end)
  end

  defp credentials(tenant, "priority"), do: Tenant.credentials(tenant)

  # A strategy of the host's own ranks a whole candidate list before the first send.
  defp credentials(tenant, "custom") do
    previous = Application.get_env(:lasso, :strategy_registry)
    registry = previous || Lasso.RPC.Strategies.Registry.default_registry()
    Application.put_env(:lasso, :strategy_registry, Map.put(registry, :fastest, ByName))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:lasso, :strategy_registry, previous),
        else: Application.delete_env(:lasso, :strategy_registry)
    end)

    %{rpc_url: String.replace(tenant.rpc_url, "/priority/", "/fastest/")}
  end

  defp pinned(tenant, fleet),
    do: %{rpc_url: tenant.rpc_url <> "?transport=http&provider_override=" <> fleet.name}

  defp open_circuit(tenant, fleet) do
    instance = Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
    opened = Settle.listen([:lasso, :circuit_breaker, :open])
    :ok = Fleet.suspend_listener(fleet)
    for n <- 1..3, do: balance(pinned(tenant, fleet), n)
    Settle.event(opened, &(&1.instance_id == instance and &1.transport == :http))
    :ok = Fleet.resume_listener(fleet)
  end

  defp serve_another_chain(tenant, fleet) do
    terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
    Fleet.script(fleet, "eth_chainId", [], {:answer, "0x1"})

    Settle.await(
      "#{fleet.name} refused for its chain",
      fn ->
        case sends([fleet], fn -> balance(pinned(tenant, fleet), 3) end) do
          {_error, []} -> {:ok, :refused}
          other -> other
        end
      end,
      10_000
    )

    Settle.event(
      terminals,
      &(&1.profile == tenant.profile and &1.exhaustion_cause == :chain_identity_rejected)
    )
  end

  defp rest_after_read(tenant, fleet) do
    resting(fleet, fn ->
      Fleet.script(fleet, "eth_getBalance", [], too_many_requests([{"retry-after", "30"}]))
      assert {_refusal, [_ | _]} = sends([fleet], fn -> balance(pinned(tenant, fleet), 3) end)
    end)
  end

  # Its probe's 429 rests the upstream, so the profile under test never reads from it.
  defp rest_after_probe(fleet) do
    resting(fleet, fn ->
      Fleet.script(fleet, "eth_chainId", [], too_many_requests([{"retry-after", "30"}]))
    end)
  end

  # A second profile that lists the upstream first shows when it rests, by passing it over.
  defp resting(fleet, refuse) do
    spare = Fleet.start!(self(), "spare-#{Lasso.Test.Harness.Unique.integer()}")

    try do
      observer = Tenant.open!([fleet, spare])

      try do
        read = fn -> balance(Tenant.credentials(observer), 1) end
        assert {"0x10", [fleet.name]} == sends([fleet, spare], read)
        refuse.()

        Settle.await(
          "#{fleet.name} rests",
          fn ->
            case sends([fleet, spare], read) do
              {"0x10", [name]} when name == spare.name -> {:ok, :resting}
              other -> other
            end
          end,
          10_000
        )
      after
        Tenant.close!(observer)
      end
    after
      Fleet.stop(spare)
    end
  end

  defp too_many_requests(headers),
    do: {:status, 429, headers, %{error: %{code: -32_005, message: "Too many requests"}}}

  defp journey(count, fields \\ [], fun) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = for n <- 1..count, do: Fleet.start!(self(), "hang-#{n}-#{unique}")

    try do
      providers = for {fleet, %{} = extra} <- Enum.zip(fleets, fields), do: {fleet.name, extra}
      tenant = Tenant.open!(fleets, providers: Map.new(providers))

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

  defp balance_reads(fleet), do: length(reads(fleet, "eth_getBalance"))

  defp reads(fleet, method),
    do: Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == method))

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
