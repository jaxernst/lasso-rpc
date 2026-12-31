defmodule Lasso.Harness.HedgedReadTest do
  use ExUnit.Case, async: false
  import Lasso.Test.Harness.Hedged
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-14"]
  @moduletag timeout: 180_000

  # eth_getBalance has 2 s, so a first try with a fallback is cut at 1.2 s; the hedge goes at
  # 300 ms. An answer between those two moments came from a hedge.
  @balance "eth_getBalance"
  @answer {:answer, "0x20"}
  @broken {:status, 503, [], "unavailable"}
  @late_null {:slow, 600, {:answer, nil}}
  @busy {:status, 429, [{"retry-after", "30"}], "Too Many Requests"}
  # A held answer is released by its read, or for the client's socket if that is noticed first.
  @gone [:caller_abandoned, :owner_down]
  @latest %{"block_time_ms" => 2_000, "monitoring" => %{"http_heads_interval_ms" => 600_000}}
  # A log search is hedged only to a provider with a known span.
  @wide %{"limits" => %{"logs_span" => 20_000}}
  @attempt [:lasso, :rpc, :attempt, :terminal]
  @log_block Path.expand("../../test/lasso_core/log_proof/arbitrum_535543687.json.gz", __DIR__)
  @hash "0x" <> String.duplicate("ab", 32)
  @entry %{
    "address" => "0x" <> String.duplicate("11", 20),
    "topics" => [],
    "data" => "0x",
    "blockNumber" => "0x2",
    "blockHash" => "0x" <> String.duplicate("cd", 32),
    "transactionHash" => "0x" <> String.duplicate("ab", 32),
    "transactionIndex" => "0x0",
    "logIndex" => "0x0",
    "removed" => false
  }

  describe "the setting" do
    test "a read stuck on its first provider is answered by one extra request at the wait" do
      {today, hedged} = both(3, &stuck/1)

      assert today.reply == {:ok, "0x20"}
      assert today.ms >= 1_200 and today.calls == [1, 1, 0]
      assert hedged.reply == {:ok, "0x20"}
      assert hedged.ms in 300..1_000, inspect(hedged)
      assert hedged.calls == [1, 1, 0]
    end

    test "a read answered before the wait makes no extra request" do
      world(2, [after: 300], fn world ->
        behave(world, hd(world.fleets), @balance, {:slow, 100, @answer})
        for _ <- 1..5, do: assert(%{reply: {:ok, "0x20"}, calls: [1, 0]} = read(world))
      end)
    end

    test "a profile's setting covers its chains, and a chain's own setting wins" do
      world(2, fn world ->
        profile_setting!(world, 300)
        assert stuck(world).ms in 300..1_000
      end)

      world(2, [after: 900], fn world ->
        profile_setting!(world, 100)
        assert stuck(world).ms in 900..1_190
      end)

      world(2, [after: false], fn world ->
        profile_setting!(world, 300)
        assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 1]} = stuck(world)
        assert ms >= 1_200
      end)
    end

    test "a provider that opts out serves failover and never the extra request" do
      opts = [after: 300, providers: [%{}, %{"hedge" => false}, %{}]]

      world(3, opts, fn world ->
        assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 0, 1]} = stuck(world)
        assert ms in 300..1_000
      end)

      world(2, opts, fn world ->
        assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 1]} = stuck(world)
        assert ms >= 1_200
      end)
    end

    test "a provider that opts out still serves as the first" do
      world(2, [after: 300, providers: [%{"hedge" => false}, %{}]], fn world ->
        assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 1]} = stuck(world)
        assert ms in 300..1_000
      end)
    end
  end

  # The calls each upstream got at the commit this branch started from.
  test "without the setting, every upstream gets the calls it always got" do
    world(3, fn world ->
      [first, second, third] = world.fleets
      later = [second, third]

      seen =
        for {name, a, b, request} <- [
              {:healthy, @answer, @answer, balance()},
              {:slow, {:slow, 900, @answer}, @answer, balance()},
              {:hung, :hang, @answer, balance()},
              {:missing, {:error, -32_000, "header not found"}, @answer, balance()},
              {:broken_twice, @broken, @broken, balance()},
              {:slow_latest, {:slow, 900, @answer}, @answer, balance("latest")},
              {:slow_logs, {:slow, 900, {:answer, []}}, {:answer, []}, logs(100)}
            ] do
          {method, _} = request
          behave(world, first, method, a)
          behave(world, second, method, b)

          behave(
            world,
            third,
            method,
            if(method == "eth_getLogs", do: {:answer, []}, else: @answer)
          )

          %{reply: {:ok, _}, calls: calls} = read(world, request)
          {name, calls}
        end

      assert seen == [
               healthy: [1, 0, 0],
               slow: [1, 0, 0],
               hung: [1, 1, 0],
               missing: [1, 1, 0],
               broken_twice: [1, 1, 1],
               slow_latest: [1, 0, 0],
               slow_logs: [1, 0, 0]
             ]

      for fleet <- later, do: refute(Enum.any?(Fleet.drain(fleet), &(&1.transport == :ws)))
    end)
  end

  describe "a failed hedge" do
    test "leaves the first provider's later answer to the caller" do
      actions = [
        "a 503": @broken,
        "a refusal": @busy,
        "an error": {:error, -32_000, "upstream failed"},
        "invalid params": {:error, -32_602, "invalid argument"},
        "an unknown method": {:error, -32_601, "method not found"},
        "a missing block": {:error, -32_000, "header not found"},
        "a dropped connection": {:disconnect, 1011},
        "a reply that isn't JSON": {:status, 200, [], "<html>"}
      ]

      results =
        for {name, action} <- actions do
          world(3, [after: 300], fn world ->
            [first, second, _] = world.fleets
            behave(world, first, @balance, {:slow, 800, {:answer, "0x1"}})
            behave(world, second, @balance, action)
            %{reply: reply, calls: calls} = read(world)
            {name, reply, calls}
          end)
        end

      assert results == for({name, _} <- actions, do: {name, {:ok, "0x1"}, [1, 1, 0]})
    end

    test "never replaces the error the caller would have had" do
      for {first, second} <- [
            {{:error, 3, "execution reverted", "0x08c379a0"}, @broken},
            {{:error, -32_602, "invalid argument"}, @broken},
            {{:error, -32_000, "header not found"}, @broken},
            {@broken, {:error, -32_000, "header not found"}}
          ] do
        {today, hedged} =
          both(2, fn world ->
            [a, b] = world.fleets
            behave(world, a, @balance, {:slow, 700, first})
            behave(world, b, @balance, second)
            read(world)
          end)

        assert {:error, was} = today.reply
        assert {:error, now} = hedged.reply
        assert {now["code"], now["message"]} == {was["code"], was["message"]}
      end
    end
  end

  describe "a hedge's refusal" do
    test "loses no later read that is answered without hedging" do
      # The second provider refuses until 1 s, asking for 3 s, and the third is down. The first
      # read is the known loss; the ones after it must not pay for that refusal too.
      busy = {:status, 429, [{"retry-after", "3"}], "Too Many Requests"}

      {today, hedged} =
        both(3, fn world ->
          [a, b, c] = world.fleets
          behave(world, a, @balance, :hang)
          behave(world, b, @balance, [{1_000, busy}, {:infinity, @answer}])
          behave(world, c, @balance, @broken)
          first = read(world)
          behave(world, b, @balance, @answer)
          [first, read(world), read(world)]
        end)

      assert Enum.map(today, & &1.reply) == List.duplicate({:ok, "0x20"}, 3)
      [known_loss | later] = hedged
      assert retryable?(known_loss.reply), inspect(known_loss)
      assert Enum.map(later, & &1.reply) == List.duplicate({:ok, "0x20"}, 2), inspect(later)
    end

    # The known loss. The hedge met the refusal, so its provider rests as it asked and the later
    # read spends its sends on the others. Without hedging nothing asked it before 1.2 s.
    test "rests its provider, so a later read can fail when every other provider is down" do
      busy = {:status, 429, [{"retry-after", "3"}], "Too Many Requests"}

      {today, hedged} =
        both(4, fn world ->
          [a, b, c, d] = world.fleets
          behave(world, a, @balance, :hang)
          behave(world, b, @balance, [{1_000, busy}, {:infinity, @answer}])
          for down <- [c, d], do: behave(world, down, @balance, @broken)
          read(world)
          behave(world, b, @balance, @answer)
          read(world)
        end)

      assert today.reply == {:ok, "0x20"}
      assert retryable?(hedged.reply), inspect(hedged)
      assert hedged.calls == [1, 0, 1, 1]
    end
  end

  describe "a hedge's target" do
    # One profile's head polls serve every profile that shares the upstream.
    test "can be a provider that no read of its profile has reached" do
      polled = %{"background_observations" => true}
      monitoring = %{"http_heads_interval_ms" => 600_000}

      world(2, [after: 300], fn world ->
        other =
          Tenant.open!(world.fleets,
            chain: %{"hedge_after_ms" => 300, "monitoring" => monitoring},
            providers: Map.new(world.fleets, &{&1.name, polled})
          )

        try do
          for tenant <- [world.tenant, other] do
            assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 1]} =
                     stuck(%{world | tenant: tenant})

            assert ms in 300..1_000
          end
        after
          Tenant.close!(other)
        end
      end)
    end

    # The second's connection is not open in this profile, and opening it gets no reply.
    test "is given up when its connection can't be opened at once" do
      closed = %{"background_observations" => false}

      {today, hedged} =
        both(2, [providers: [%{}, closed]], fn world ->
          [first, second] = world.fleets
          behave(world, first, @balance, {:slow, 600, @answer})
          behave(world, second, @balance, {:answer, "0x2"})
          registry = Lasso.RPC.TransportRegistry.via_name(world.tenant.profile, 31_337)
          pid = GenServer.whereis(registry)
          :ok = :sys.suspend(pid)

          try do
            read(world)
          after
            :sys.resume(pid)
          end
        end)

      for read <- [today, hedged] do
        assert %{reply: {:ok, "0x20"}, calls: [1, 0]} = read
        assert read.ms in 600..1_150, inspect(read)
      end
    end

    test "is never a provider that is resting" do
      skips_second(fn world, second ->
        assert %{"error" => _} = pinned(world, second, @balance, params(), @busy).body
      end)
    end

    test "is never a provider whose circuit is open" do
      opened = Settle.listen([:lasso, :circuit_breaker, :open])

      skips_second(fn world, second ->
        for _ <- 1..5, do: pinned(world, second, "fixture_breaker", [], @broken)
        id = instance(world, second)
        Settle.event(opened, &(&1.instance_id == id and &1.transport == :http))
      end)
    end

    test "is never a provider declared to refuse the method" do
      skips_second(fn _, _ -> :ok end, [%{}, %{"limits" => %{"methods_blocked" => [@balance]}}])
    end

    # It still reports its head, so only the list keeps the hedge off it.
    test "is never a provider whose allow list leaves the method out" do
      listed = %{"capabilities" => %{"supported_methods" => ["eth_blockNumber"]}}
      skips_second(fn _, _ -> :ok end, [%{}, listed])
    end
  end

  describe "a read of a numbered block" do
    test "is hedged to a provider whose head is unknown" do
      heads([10_001, nil], fn world ->
        [first, unknown] = world.fleets
        behave(world, first, @balance, :hang)
        behave(world, unknown, @balance, @answer)
        assert %{reply: {:ok, "0x20"}, ms: ms, calls: [1, 1]} = read(world)
        assert ms in 300..1_000
      end)
    end

    # A provider that is behind can answer block receipts with an empty list, as it can logs.
    test "asks for block receipts only from a provider known to have the block" do
      method = "eth_getBlockReceipts"
      receipts = [%{"transactionHash" => @hash, "blockNumber" => "0x2711"}]

      results =
        for second <- [10_000, nil, 10_001] do
          heads([10_001, second], fn world ->
            [first, other] = world.fleets
            behave(world, first, method, {:slow, 800, {:answer, receipts}})
            behave(world, other, method, {:answer, if(second == 10_001, do: receipts, else: [])})
            %{reply: reply, calls: calls} = read(world, {method, ["0x2711"]})
            {second, reply, calls}
          end)
        end

      ok = {:ok, receipts}
      assert results == [{10_000, ok, [1, 0]}, {nil, ok, [1, 0]}, {10_001, ok, [1, 1]}]
    end
  end

  describe "a read of the latest block" do
    test "takes no hedge answer from a provider one block behind" do
      heads([10_001, 10_000], fn world ->
        [first, behind] = world.fleets
        behave(world, first, @balance, {:slow, 800, {:answer, "0x2"}})
        behave(world, behind, @balance, {:answer, "0x1"})
        assert %{reply: {:ok, "0x2"}} = read(world, balance("latest"))
      end)
    end

    test "takes no hedge answer from a provider whose head is unknown" do
      heads([10_001, nil], fn world ->
        [first, unknown] = world.fleets
        behave(world, first, @balance, {:slow, 800, {:answer, "0x2"}})
        behave(world, unknown, @balance, {:answer, "0x1"})
        assert %{reply: {:ok, "0x2"}} = read(world, balance("latest"))
      end)
    end

    test "takes a hedge answer from a provider at the same block" do
      heads([10_001, 10_001], fn world ->
        [first, level] = world.fleets
        behave(world, first, @balance, {:slow, 1_100, {:answer, "0x2"}})
        behave(world, level, @balance, {:answer, "0x1"})
        assert %{reply: {:ok, "0x1"}, ms: ms} = read(world, balance("latest"))
        assert ms in 300..1_000
      end)
    end

    test "still fails over to a provider one block behind" do
      heads([10_001, 10_000], fn world ->
        [first, behind] = world.fleets
        behave(world, first, @balance, :hang)
        behave(world, behind, @balance, @answer)
        assert %{reply: {:ok, "0x20"}} = read(world, balance("latest"))
      end)
    end

    # eth_blockNumber has 1 s, so its first try is cut at 600 ms.
    test "holds for every selector that moves with the head" do
      for {method, params} <- [
            {"eth_getBlockByNumber", ["latest", false]},
            {"eth_call", [%{"to" => @entry["address"]}, "latest"]},
            {"eth_blockNumber", []},
            {"eth_getBalance", [@entry["address"], "pending"]},
            {"eth_getLogs", [%{"fromBlock" => "0x2700", "toBlock" => "latest"}]}
          ] do
        heads([10_001, 10_000], fn world ->
          [first, behind] = world.fleets
          fresh = fresh(method, "0x2711")
          behave(world, first, method, {:slow, 450, {:answer, fresh}})
          behave(world, behind, method, {:answer, fresh(method, "0x2710")})
          assert {method, read(world, {method, params}).reply} == {method, {:ok, fresh}}
        end)
      end
    end
  end

  # Both providers have the same head, so only the selector keeps the hedge away.
  test "a read of the safe or finalized block is never hedged" do
    for {method, params} <- [
          {"eth_getBalance", [@entry["address"], "safe"]},
          {"eth_getBalance", [@entry["address"], "finalized"]},
          {"eth_getBlockByNumber", ["finalized", false]},
          {"eth_call", [%{"to" => @entry["address"]}, "safe"]},
          {"eth_getLogs", [%{"fromBlock" => "0x2700", "toBlock" => "finalized"}]}
        ] do
      heads([10_001, 10_001], fn world ->
        [first, second] = world.fleets
        answer = fresh(method, "0x2710")
        behave(world, first, method, {:slow, 800, {:answer, answer}})
        behave(world, second, method, {:answer, fresh(method, "0x270f")})
        %{reply: reply, calls: calls} = read(world, {method, params})
        assert {method, params, reply, calls} == {method, params, {:ok, answer}, [1, 0]}
      end)
    end
  end

  describe "a log search" do
    @narrow %{"limits" => %{"logs_span" => 100}}

    test "of 1,000 blocks stuck on its first provider is answered by a hedge" do
      {today, hedged} =
        both(2, [providers: [@wide, @wide]], fn world ->
          [first, second] = world.fleets
          behave(world, first, "eth_getLogs", :hang)
          behave(world, second, "eth_getLogs", {:answer, [@entry]})
          read(world, logs(1_000))
        end)

      # eth_getLogs has 5 s, so today's first try is cut at 3 s.
      assert today.reply == {:ok, [@entry]} and today.ms >= 3_000
      assert hedged.reply == {:ok, [@entry]} and hedged.calls == [1, 1]
      assert hedged.ms in 300..1_500, inspect(hedged)
    end

    test "wider than a provider's span sends it no hedge" do
      world(3, [after: 300, providers: [@wide, @narrow, @wide]], fn world ->
        [first, narrow, wide] = world.fleets
        behave(world, first, "eth_getLogs", :hang)
        behave(world, narrow, "eth_getLogs", {:error, -32_005, "range over 100 blocks"})
        behave(world, wide, "eth_getLogs", {:answer, [@entry]})
        assert %{reply: {:ok, [@entry]}, calls: [1, 0, 1], ms: ms} = read(world, logs(1_000))
        assert ms in 300..1_500
      end)
    end

    test "that only its first provider can serve makes no extra call" do
      world(2, [after: 300, providers: [@wide, @narrow]], fn world ->
        [first, narrow] = world.fleets
        behave(world, first, "eth_getLogs", {:slow, 900, {:answer, [@entry]}})
        behave(world, narrow, "eth_getLogs", {:answer, []})
        assert %{reply: {:ok, [@entry]}, calls: [1, 0]} = read(world, logs(1_000))
      end)
    end

    test "that is slow everywhere costs at most one extra call each" do
      {today, hedged} =
        both(3, [providers: List.duplicate(@wide, 3)], fn world ->
          for fleet <- world.fleets,
              do: behave(world, fleet, "eth_getLogs", {:slow, 700, {:answer, [@entry]}})

          for _ <- 1..10, do: read(world, logs(1_000))
        end)

      assert Enum.all?(today ++ hedged, &(&1.reply == {:ok, [@entry]}))
      assert total(today) == 10
      assert total(hedged) == 20
      # The first provider asked still answers first, so it keeps its place.
      assert Enum.all?(hedged, &(hd(&1.calls) == 1)), inspect(hedged)
    end

    test "past the hedge's provider's head takes no empty list from it" do
      heads([10_001, 10_000], fn world ->
        [first, behind] = world.fleets
        behave(world, first, "eth_getLogs", {:slow, 800, {:answer, [@entry]}})
        behave(world, behind, "eth_getLogs", {:answer, []})
        assert %{reply: {:ok, [@entry]}} = read(world, logs(10_001))
      end)
    end

    test "sends no hedge to a provider whose head is unknown" do
      heads([10_001, nil], fn world ->
        [first, unknown] = world.fleets
        behave(world, first, "eth_getLogs", {:slow, 800, {:answer, [@entry]}})
        behave(world, unknown, "eth_getLogs", {:answer, []})
        assert %{reply: {:ok, [@entry]}, calls: [1, 0]} = read(world, logs(1_000))
      end)
    end

    # A block hash gives no height to compare, so no provider is known to have the block.
    test "by block hash sends no hedge" do
      heads([10_001, 10_000], fn world ->
        [first, behind] = world.fleets
        behave(world, first, "eth_getLogs", {:slow, 800, {:answer, [@entry]}})
        behave(world, behind, "eth_getLogs", {:answer, []})
        request = {"eth_getLogs", [%{"blockHash" => @entry["blockHash"]}]}
        assert %{reply: {:ok, [@entry]}, calls: [1, 0]} = read(world, request)
      end)
    end
  end

  describe "what a hedge returns" do
    test "a reverted call from the hedge reaches the caller as it does today" do
      revert = {:error, 3, "execution reverted: paused", "0x08c379a0"}

      {today, hedged} =
        both(2, fn world ->
          [first, second] = world.fleets
          behave(world, first, "eth_call", :hang)
          behave(world, second, "eth_call", revert)
          read(world, {"eth_call", [%{"to" => @entry["address"]}, "0x5"]})
        end)

      assert {:error, %{"code" => 3, "data" => "0x08c379a0"} = error} = today.reply
      assert {:error, now} = hedged.reply

      assert Map.take(now, ["code", "message", "data"]) ==
               Map.take(error, ["code", "message", "data"])
    end

    test "a null receipt from the hedge never beats the first provider's receipt" do
      receipt = %{"transactionHash" => @hash, "blockNumber" => "0x5", "status" => "0x1"}

      {today, hedged} =
        both(3, fn world ->
          [first, second, third] = world.fleets
          behave(world, first, "eth_getTransactionReceipt", {:slow, 800, {:answer, receipt}})

          for null <- [second, third],
              do: behave(world, null, "eth_getTransactionReceipt", {:answer, nil})

          read(world, {"eth_getTransactionReceipt", [@hash]})
        end)

      assert today.reply == {:ok, receipt}
      assert hedged.reply == {:ok, receipt}, inspect(hedged)
    end

    test "a null block from the hedge gives way to the third provider's block" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      hedged = null_block(block, {:answer, block})
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 1]}
    end

    test "a null block from the hedge gives way to an error when the third provider is down" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      hedged = null_block(block, @broken)
      assert hedged.calls == [1, 1, 1], inspect(hedged)
      assert retryable?(hedged.reply), inspect(hedged)
    end

    test "a null block from the hedge gives the last send to a provider known to have the block" do
      block = fresh("eth_getBlockByNumber", "0x2710")

      run = fn world ->
        actions = [:hang, {:answer, nil}, {:answer, nil}, {:answer, block}]

        for {fleet, action} <- Enum.zip(world.fleets, actions),
            do: behave(world, fleet, "eth_getBlockByNumber", action)

        read(world, {"eth_getBlockByNumber", ["0x2710", false]})
      end

      # A provider with no known head keeps its place in the order.
      heights = [10_001, nil, nil, 10_001]
      assert heads(heights, nil, run).reply == {:ok, block}
      hedged = heads(heights, run)
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 0, 1]}
    end

    # Only the first and fourth are known to have the block, and the hedge says null.
    test "a null from the provider known to have the block is returned as it is today" do
      gone = List.duplicate({:answer, nil}, 3)
      today = heads([10_001, nil, nil, 10_001], nil, &block(&1, [:hang | gone]))
      hedged = heads([10_001, nil, nil, 10_001], &block(&1, [:hang | gone]))
      assert {today.reply, today.calls} == {{:ok, nil}, [1, 1, 0, 1]}
      assert {hedged.reply, hedged.calls} == {{:ok, nil}, [1, 1, 0, 1]}
    end

    test "a failure from the provider known to have the block is an error, never the null" do
      actions = [:hang, {:answer, nil}, {:answer, nil}, @broken]
      hedged = heads([10_001, nil, nil, 10_001], &block(&1, actions))
      assert hedged.calls == [1, 1, 0, 1], inspect(hedged)
      assert retryable?(hedged.reply), inspect(hedged)
    end

    test "a null block nobody is known to have leaves the hedge's provider its turn" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      late = [{1_000, {:answer, nil}}, {:infinity, {:answer, block}}]
      today = heads([nil, nil, nil], nil, &block(&1, [:hang, late, {:answer, nil}]))
      hedged = heads([nil, nil, nil], &block(&1, [:hang, late, {:answer, nil}]))
      assert {today.reply, today.calls} == {{:ok, block}, [1, 1, 0]}
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 2, 0]}
    end

    # The third is ready but isn't known to have the block, so it can't take the second's turn.
    test "a null block only the hung first is known to have leaves the hedge's provider its turn" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      late = [{1_000, {:answer, nil}}, {:infinity, {:answer, block}}]
      today = heads([10_001, nil, nil], nil, &block(&1, [:hang, late, {:answer, nil}]))
      hedged = heads([10_001, nil, nil], &block(&1, [:hang, late, {:answer, nil}]))
      assert {today.reply, today.calls} == {{:ok, block}, [1, 1, 0]}
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 2, 0]}
    end

    test "a null block from the hedge leaves the first provider's block to the caller" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      actions = [{:slow, 800, {:answer, block}}, {:answer, nil}, {:answer, nil}]
      hedged = heads([10_001, 10_001, 10_001], &block(&1, actions))
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 0]}
    end

    # The first try is cut at 1.2 s of 2 s. Time kept back for the fourth would cut the last send
    # at 1.68 s, before its answer at 1.8 s.
    test "the send after a null block gets all the time that is left" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      actions = [:hang, {:answer, nil}, {:slow, 600, {:answer, block}}, {:answer, nil}]
      hedged = heads([10_001, nil, 10_001, 10_001], &block(&1, actions))
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 1, 0]}
    end

    # The hedge goes at 300 ms and is cut near 1.3 s, before its answer at 1.4 s. The recovery sent
    # at 600 ms has until 1.975 s, so its answer at 1.7 s is in time.
    test "the first provider's null is recovered in full time from the provider a hedge is out at" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      actions = [{:slow, 600, {:answer, nil}}, {:slow, 1_100, {:answer, block}}]
      today = heads([nil, 10_001], nil, &block(&1, actions))
      hedged = heads([nil, 10_001], &block(&1, actions))
      assert {today.reply, today.calls} == {{:ok, block}, [1, 1]}
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 2]}
    end

    # The request is held from the null at 600 ms until 1.1 s, and the hedge answers at 800 ms.
    test "the first provider's null gives way to an answer the hedge already has" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      actions = [{:slow, 600, {:answer, nil}}, {:slow, 500, {:answer, block}}]
      hedged = held_at_null(fn -> heads([nil, 10_001], &block(&1, actions)) end)
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1]}
    end

    # The refusal rests the second provider, so the recovery asks the third. The second might have
    # had the block, so the third's null must not become the read's answer.
    test "a null is no answer after the hedge was refused and the recovery finds nothing" do
      hedged = heads([nil, 10_001, 10_001], &block(&1, [@late_null, @busy, {:answer, nil}]))
      assert retryable?(hedged.reply), inspect(hedged)
      assert hedged.calls == [1, 1, 1]
    end

    # The request is held from the null at 600 ms until 1.1 s, and the refusal comes at 800 ms.
    test "a null is no answer when the refusal is found as the hedge is called back" do
      actions = [@late_null, {:slow, 500, @busy}, {:answer, nil}]
      hedged = held_at_null(fn -> heads([nil, 10_001, 10_001], &block(&1, actions)) end)
      assert retryable?(hedged.reply), inspect(hedged)
      assert hedged.calls == [1, 1, 1]
    end

    test "a null is no answer when only the provider that refused the hedge might have the block" do
      hedged = heads([nil, 10_001], &block(&1, [@late_null, @busy]))
      assert retryable?(hedged.reply), inspect(hedged)
    end

    # The second takes no hedge, so the read looks at 300 ms and finds nobody. The null at 600 ms
    # then asks the second.
    test "a null is an answer after looking for a hedge only when the recovery says null too" do
      heights = [nil, {10_001, %{"hedge" => false}}]

      for {second, confirmed?} <- [{{:answer, nil}, true}, {@broken, false}] do
        today = heads(heights, nil, &block(&1, [@late_null, second]))
        hedged = heads(heights, &block(&1, [@late_null, second]))
        assert {today.reply, today.calls} == {{:ok, nil}, [1, 1]}
        assert hedged.calls == [1, 1], inspect(hedged)
        assert if(confirmed?, do: hedged.reply == {:ok, nil}, else: retryable?(hedged.reply))
      end
    end

    @tag skip: "this release refuses verify_logs: full when a profile loads or is published"
    # The first's empty list waits until 1.1 s for the block's receipts, then goes to recovery. The
    # receipts are in by 1.4 s and show that the second's rows, at 2.3 s, are altered.
    test "rows the receipts reject confirm no empty list after looking for a hedge" do
      %{"header" => header, "receipts" => receipts, "logs" => logs} =
        @log_block |> File.read!() |> :zlib.gunzip() |> Jason.decode!()

      "0x" <> digits = height = header["number"]
      address = hd(logs)["address"]
      rows = Enum.filter(logs, &(&1["address"] == address))
      altered = List.update_at(rows, -1, &%{&1 | "data" => "0x" <> String.duplicate("ff", 32)})
      heights = [nil, {String.to_integer(digits, 16) + 1, %{"hedge" => false}}]

      run = fn world ->
        [first, second] = world.fleets
        behave(world, first, "eth_getLogs", {:slow, 600, {:answer, []}})
        behave(world, second, "eth_getLogs", {:slow, 1_200, {:answer, altered}})
        behave(world, second, "eth_getBlockByNumber", {:slow, 1_400, {:answer, header}})
        behave(world, second, "eth_getBlockReceipts", {:answer, receipts})
        decisions = Settle.listen([:lasso, :rpc, :null_recovery, :decision])
        filter = %{"fromBlock" => height, "toBlock" => height, "address" => address}
        read = read(world, {"eth_getLogs", [filter]})
        Settle.event(decisions, &(&1.result == :alternate_unproven))
        read
      end

      today = heads(heights, nil, %{"verify_logs" => "full"}, run)
      hedged = heads(heights, 300, %{"verify_logs" => "full"}, run)
      assert {today.reply, today.calls} == {{:ok, []}, [1, 1]}
      assert retryable?(hedged.reply), inspect(hedged)
      assert hedged.calls == [1, 1]
    end

    test "a client that leaves during the recovery frees the null and the recovery once each" do
      for after_ms <- [nil, 300] do
        heads([nil, {10_001, %{"hedge" => false}}], after_ms, fn world ->
          [first, second] = world.fleets
          behave(world, first, "eth_getBlockByNumber", @late_null)
          behave(world, second, "eth_getBlockByNumber", :hang)
          releases = Settle.listen([:lasso, :upstream_admission, :released])
          reads = Settle.listen([:lasso, :rpc, :request, :terminal])
          client = client(world, {"eth_getBlockByNumber", ["0x2710", false]})

          await_asked(second)
          Rpc.close!(client)
          assert_abandoned(reads, world)
          assert_released_once(releases, world, %{first => :held, second => :sent})
        end)
      end
    end

    # The read is held from its first null until its client is gone, so it finds that out as it
    # sends the recovery.
    test "a client gone before the recovery is sent frees the null once and asks nobody else" do
      held_until_gone([:lasso, :rpc, :missing_block, :missing], fn _null -> true end)

      for after_ms <- [nil, 300],
          do: assert(leaves_while_held(after_ms, @answer) == 0)
    end

    # The read is held from its recovery's failure until its client is gone.
    test "a recovery that fails as the client leaves is a client that left, not a failed read" do
      held_until_gone(
        [:lasso, :rpc, :null_recovery, :decision],
        &(&1.result == :alternate_failed)
      )

      for after_ms <- [nil, 300],
          do: assert(leaves_while_held(after_ms, @broken) == 1)
    end

    # The first provider answers null once the hedge is out, or at once without hedging. The read is
    # held from that null until its client is gone and its 2 s are over, so its recovery is
    # declined. An answer dropped for the error is released as superseded.
    test "a client gone when the recovery is declined is a client that left, not a failed read" do
      null = [:lasso, :rpc, :missing_block, :missing]
      held_until_gone(null, fn _null -> true end, 2_000)

      for {after_ms, hedges} <- [{nil, 0}, {300, 1}] do
        heads([nil, 10_001], after_ms, fn world ->
          [first, second] = world.fleets
          token = make_ref()
          behave(world, first, "eth_getBlockByNumber", {:hold, token})
          behave(world, second, "eth_getBlockByNumber", :hang)
          releases = Settle.listen([:lasso, :upstream_admission, :released])
          reads = Settle.listen([:lasso, :rpc, :request, :terminal])
          client = client(world, {"eth_getBlockByNumber", ["0x2710", false]})
          await_asked(if(after_ms, do: second, else: first))
          :ok = Fleet.release(first, token, {:answer, nil})
          assert_receive :held, 5_000
          Rpc.close!(client)
          assert_abandoned(reads, world)
          released = if after_ms, do: %{first => :held, second => :sent}, else: %{first => :held}
          assert_released_once(releases, world, released, [:superseded | @gone])
          assert asked(second, "eth_getBlockByNumber") == hedges
        end)
      end
    end

    test "a null is recovered from a third provider after the hedge was refused" do
      block = fresh("eth_getBlockByNumber", "0x2710")

      for {refusal, run} <- [{@busy, & &1.()}, {{:slow, 500, @busy}, &held_at_null/1}] do
        actions = [@late_null, refusal, {:answer, block}]
        hedged = run.(fn -> heads([nil, 10_001, 10_001], &block(&1, actions)) end)
        assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 1]}
      end
    end

    # The second takes no hedge and is next in the walk, so the null asks it and not the third.
    test "the first provider's null still asks the next provider known to have the block" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      actions = [{:slow, 600, {:answer, nil}}, {:answer, block}, :hang]
      heights = [nil, {10_001, %{"hedge" => false}}, 10_001]
      today = heads(heights, nil, &block(&1, actions))
      hedged = heads(heights, &block(&1, actions))
      assert {today.reply, today.calls} == {{:ok, block}, [1, 1, 0]}
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 1, 1]}
    end

    # Only the first and fourth are known to have the block. A block-receipts read has 10 s, so the
    # new provider is in place well before the first try is cut and the last send goes.
    test "a provider added after a null from the hedge does not take the last send" do
      method = "eth_getBlockReceipts"
      receipts = [%{"transactionHash" => @hash, "blockNumber" => "0x2710"}]

      heads([10_001, 10_001, nil, 10_001], fn world ->
        [first, second, third, fourth] = world.fleets
        added = Fleet.start!(self(), "#{first.name}-added")

        for {fleet, action} <- [
              {first, :hang},
              {second, {:answer, nil}},
              {third, {:answer, nil}},
              {added, {:answer, nil}},
              {fourth, {:answer, receipts}}
            ],
            do: behave(world, fleet, method, action)

        try do
          reading = at_missing(fn -> Task.async(fn -> read(world, {method, ["0x2710"]}) end) end)
          Tenant.replace!(world.tenant, [first, added, second, third, fourth], world.settings)
          assert asked(fourth, method) == 0

          read = Task.await(reading, 20_000)
          assert {read.reply, read.calls} == {{:ok, receipts}, [1, 1, 0, 1]}
          assert asked(added, method) == 0
        after
          Fleet.stop(added)
        end
      end)
    end

    # The fourth is known to have the block and is resting. The third is ready and has no known
    # head, so its null says nothing.
    test "a null block leaves the hedge's provider its turn while the one that has the block rests" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      late = [{1_000, {:answer, nil}}, {:infinity, {:answer, block}}]

      run = fn world ->
        resting = List.last(world.fleets)
        params = ["0x2710", false]

        assert %{"error" => _} =
                 pinned(world, resting, "eth_getBlockByNumber", params, @busy).body

        block(world, [:hang, late, {:answer, nil}, {:answer, block}])
      end

      today = heads([nil, nil, nil, 10_001], nil, run)
      hedged = heads([nil, nil, nil, 10_001], run)
      assert {today.reply, today.calls} == {{:ok, block}, [1, 1, 0, 0]}
      assert {hedged.reply, hedged.calls} == {{:ok, block}, [1, 2, 0, 0]}
    end

    test "every read that says null for a block it lacks goes on to a provider that has it" do
      for {method, answer} <- [
            {"eth_getBlockReceipts", [%{"transactionHash" => @hash, "blockNumber" => "0x2710"}]},
            {"eth_getBlockTransactionCountByNumber", "0x7"}
          ] do
        hedged =
          heads([10_001, 10_001, nil, 10_001], fn world ->
            actions = [{:slow, 900, @broken}, {:answer, nil}, {:answer, nil}, {:answer, answer}]

            for {fleet, action} <- Enum.zip(world.fleets, actions),
                do: behave(world, fleet, method, action)

            read(world, {method, ["0x2710"]})
          end)

        assert {method, hedged.reply, hedged.calls} == {method, {:ok, answer}, [1, 1, 0, 1]}
      end
    end

    # The calls each upstream got before hedged reads existed.
    test "without the setting, a null block is recovered as it always was" do
      block = fresh("eth_getBlockByNumber", "0x2710")
      rest = [{:answer, nil}, {:answer, nil}, {:answer, block}]

      seen =
        for first <- [{:answer, nil}, :hang, @broken] do
          %{reply: reply, calls: calls} =
            heads([10_001, nil, nil, 10_001], nil, &block(&1, [first | rest]))

          {reply, calls}
        end

      assert seen == [
               {{:ok, block}, [1, 0, 0, 1]},
               {{:ok, block}, [1, 1, 0, 1]},
               {{:ok, block}, [1, 1, 0, 1]}
             ]
    end

    test "a null receipt everyone else gives stays a null, not an error" do
      {today, hedged} =
        both(3, fn world ->
          [first, second, third] = world.fleets
          behave(world, first, "eth_getTransactionReceipt", :hang)

          for null <- [second, third],
              do: behave(world, null, "eth_getTransactionReceipt", {:answer, nil})

          read(world, {"eth_getTransactionReceipt", [@hash]})
        end)

      assert {today.reply, hedged.reply} == {{:ok, nil}, {:ok, nil}}
    end
  end

  describe "never doubled" do
    # The first provider answers after the wait and before any cut, so a second call is a hedge.
    setup do
      previous = Application.get_env(:lasso, :method_timeouts, %{})
      timeouts = Map.put(previous, "eth_sendRawTransaction", 3_000)
      Application.put_env(:lasso, :method_timeouts, timeouts)
      on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
    end

    @signed "0x02e2018001028252089411111111111111111111111111111111111111118080c0800101"

    test "a transaction send, an unknown, trace or debug method, or a filter" do
      for {method, _params} = request <- [
            {"eth_sendRawTransaction", [@signed]},
            {"eth_sendTransaction", [%{"to" => "0x" <> String.duplicate("11", 20)}]},
            {"vendor_unknown", ["0x1"]},
            {"vendor_signed_submit", [@signed]},
            {"debug_traceTransaction", [@hash]},
            {"trace_block", ["0x5"]},
            {"eth_newFilter", [%{"fromBlock" => "0x1"}]}
          ] do
        {today, hedged} =
          both(2, fn world ->
            for fleet <- world.fleets,
                do: behave(world, fleet, method, {:slow, 700, {:answer, @hash}})

            read(world, request)
          end)

        assert Enum.sum(today.calls) <= 1, inspect({method, today})
        assert {method, hedged.reply, hedged.calls} == {method, today.reply, today.calls}
      end
    end

    test "a read pinned to one provider" do
      for key <- ["provider", "provider_override"] do
        world(2, [after: 300], fn world ->
          [first, _] = world.fleets
          behave(world, first, @balance, {:slow, 700, @answer})
          query = "?#{key}=#{first.name}"
          assert %{reply: {:ok, "0x20"}, calls: [1, 0]} = read(world, balance(), query: query)
        end)
      end
    end

    # Identity probes skip the request path, so only head checks could be hedged.
    test "head checks" do
      requests = Settle.listen([:lasso, :rpc, :request, :terminal])
      slow_head = {:respond, fn _request -> {:after, 500, {:answer, "0x3e8"}} end}

      opts = [
        after: 100,
        chain: %{"monitoring" => %{"http_heads_interval_ms" => 1_000}},
        prepare: fn fleets ->
          for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], slow_head)
        end
      ]

      world(2, opts, fn world ->
        for fleet <- world.fleets, _ <- 1..3 do
          prefix = "block-sync:#{instance(world, fleet)}:"

          {_, %{elapsed_us: elapsed_us}, check} =
            Settle.event(requests, &String.starts_with?(&1.request_id, prefix))

          assert elapsed_us >= 500_000
          assert {check.candidate_admission_count, check.dispatch_count} == {1, 1}
        end
      end)

      Settle.unlisten(requests)
    end
  end

  test "a hedge and its cancelled loser are each one attempt, and the loser is no failure" do
    world(2, [after: 300], fn world ->
      [first, second] = world.fleets
      behave(world, first, @balance, :hang)
      behave(world, second, @balance, @answer)
      {loser, winner} = {instance(world, first), instance(world, second)}
      attempts = Settle.listen(@attempt)
      requests = Settle.listen([:lasso, :rpc, :request, :terminal])
      assert %{reply: {:ok, "0x20"}} = read(world)

      {_, _, lost} = Settle.event(attempts, &(&1.upstream_instance_id == loser))
      {_, _, request} = Settle.event(requests, &(&1.request_id == lost.request_id))
      assert lost.outcome == :cancelled

      assert {request.instance_id, request.candidate_admission_count, request.dispatch_count} ==
               {winner, 2, 2}

      # An attempt that succeeds sends no event of its own.
      Process.sleep(300)
      refute_received {:surface, _, @attempt, _, %{upstream_instance_id: ^loser}}
      refute_received {:surface, _, @attempt, _, %{upstream_instance_id: ^winner}}
      Settle.unlisten(attempts)
      Settle.unlisten(requests)
    end)
  end

  test "losing to hedges opens no circuit" do
    opened = Settle.listen([:lasso, :circuit_breaker, :open])

    world(2, [after: 50], fn world ->
      [first, second] = world.fleets
      behave(world, first, @balance, {:slow, 400, @answer})
      behave(world, second, @balance, @answer)
      for _ <- 1..30, do: assert(%{reply: {:ok, "0x20"}, calls: [1, 1]} = read(world))
      id = instance(world, first)
      refute_received {:surface, _, [:lasso, :circuit_breaker, :open], _, %{instance_id: ^id}}
    end)

    Settle.unlisten(opened)
  end

  test "an attempt cancelled because the other won is no failure, whichever won" do
    failures = Settle.listen([:lasso, :circuit_breaker, :failure])

    for {first, second, loser} <- [{:hang, @answer, 0}, {{:slow, 600, @answer}, :hang, 1}] do
      world(2, [after: 300], fn world ->
        for {fleet, action} <- Enum.zip(world.fleets, [first, second]),
            do: behave(world, fleet, @balance, action)

        attempts = Settle.listen(@attempt)
        for _ <- 1..5, do: assert(%{reply: {:ok, "0x20"}, calls: [1, 1]} = read(world))
        id = instance(world, Enum.at(world.fleets, loser))

        outcomes =
          for _ <- 1..5 do
            {_, _, seen} = Settle.event(attempts, &(&1.upstream_instance_id == id))
            seen.outcome
          end

        assert {loser, outcomes} == {loser, List.duplicate(:cancelled, 5)}
        Process.sleep(300)

        refute_received {:surface, _, [:lasso, :circuit_breaker, :failure], _,
                         %{instance_id: ^id}}

        Settle.unlisten(attempts)
      end)
    end

    Settle.unlisten(failures)
  end

  # What a provider that hangs on one method for good costs. The counts have no pass mark yet.
  test "every read is answered while the first provider hangs on its method" do
    {today, hedged} =
      both(3, fn world ->
        [first | healthy] = world.fleets
        behave(world, first, @balance, :hang)
        for fleet <- healthy, do: behave(world, fleet, @balance, @answer)
        for _ <- 1..60, do: read(world)
      end)

    for {name, reads} <- [without: today, with: hedged] do
      assert Enum.all?(reads, &(&1.reply == {:ok, "0x20"}))
      to_first = Enum.count(reads, &(hd(&1.calls) > 0))
      waits = reads |> Enum.map(& &1.ms) |> Enum.sort()

      IO.puts(
        "\n#{name} hedging, 60 reads, one after another: #{to_first} asked the hung provider, " <>
          "#{total(reads) - 60} extra requests, median #{Enum.at(waits, 30)} ms, " <>
          "slowest #{List.last(waits)} ms"
      )
    end
  end

  defp stuck(world) do
    [first | rest] = world.fleets
    behave(world, first, @balance, :hang)
    for fleet <- rest, do: behave(world, fleet, @balance, @answer)
    read(world)
  end

  # The second provider in priority order may not be hedged to, so the third is.
  defp skips_second(prepare, providers \\ []) do
    world(3, [after: 300, providers: providers], fn world ->
      [first, second, third] = world.fleets
      prepare.(world, second)
      behave(world, first, @balance, :hang)
      behave(world, second, @balance, {:answer, "0x2"})
      behave(world, third, @balance, {:answer, "0x3"})
      assert %{reply: {:ok, "0x3"}, calls: [1, 0, 1], ms: ms} = read(world)
      assert ms in 300..1_000
    end)
  end

  # All three have reached the block, so the second provider's early null is a gap, not an answer.
  defp null_block(block, third) do
    run = fn world ->
      [first, second, last] = world.fleets
      once = [{1_000, {:answer, nil}}, {:infinity, {:answer, block}}]
      behave(world, first, "eth_getBlockByNumber", :hang)
      behave(world, second, "eth_getBlockByNumber", once)
      behave(world, last, "eth_getBlockByNumber", third)
      read(world, {"eth_getBlockByNumber", ["0x2710", false]})
    end

    heights = [10_001, 10_001, 10_001]
    assert heads(heights, nil, run).reply == {:ok, block}
    heads(heights, run)
  end

  # One read of block 10,000, with an action for each provider in order.
  defp block(world, actions) do
    for {fleet, action} <- Enum.zip(world.fleets, actions),
        do: behave(world, fleet, "eth_getBlockByNumber", action)

    read(world, {"eth_getBlockByNumber", ["0x2710", false]})
  end

  # Runs `fun` with every read held for half a second as its first answer to a numbered block is
  # judged, so that whatever arrives meanwhile is waiting for it.
  defp held_at_null(fun) do
    on_missing_block(:original, fn -> Process.sleep(500) end)
    fun.()
  end

  # Starts a read with `fun`, and returns once the read has dealt with its first contradicted null
  # and waits for its providers again.
  defp at_missing(fun) do
    test = self()
    on_missing_block(:missing, fn -> send(test, {:missing, self()}) end)
    started = fun.()
    assert_receive {:missing, reader}, 5_000

    Settle.await("the read waits again", fn ->
      case Process.info(reader, :current_function) do
        {:current_function, {Lasso.Core.Request.RequestOwner, :await, 2}} -> {:ok, :waiting}
        other -> other
      end
    end)

    started
  end

  # The event is emitted in the process that runs the read.
  defp on_missing_block(event, fun) do
    ref = make_ref()
    handler = fn _event, _measurements, _metadata, _config -> fun.() end
    :ok = :telemetry.attach(ref, [:lasso, :rpc, :missing_block, event], handler, nil)
    on_exit(fn -> :telemetry.detach(ref) end)
  end

  defp asked(fleet, method),
    do: fleet |> Fleet.drain() |> Enum.count(&(&1.request["method"] == method))

  defp await_asked(fleet) do
    Settle.await("a block read reaches the provider", fn ->
      case asked(fleet, "eth_getBlockByNumber") do
        1 -> {:ok, :asked}
        other -> other
      end
    end)
  end

  # A client on a socket of its own, with one read out. `Rpc.close!/1` makes it leave.
  defp client(world, {method, params}) do
    wire =
      world.tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    Rpc.send!(wire, method, params)
    wire
  end

  # Holds the read at the first `event` that `match` accepts until its client is gone, and then for
  # `more_ms`.
  defp held_until_gone(event, match, more_ms \\ 0) do
    test = self()
    ref = make_ref()

    handler = fn _event, _measurements, metadata, _config ->
      if match.(metadata) do
        send(test, :held)

        receive do
          {:DOWN, _monitor, :process, _client, _reason} -> :ok
        after
          5_000 -> :ok
        end

        Process.sleep(more_ms)
      end
    end

    :ok = :telemetry.attach(ref, event, handler, nil)
    on_exit(fn -> :telemetry.detach(ref) end)
  end

  # The client leaves while `held_until_gone/3` holds its read. Returns how often the recovery's
  # provider was asked.
  defp leaves_while_held(after_ms, recovery) do
    heads([nil, {10_001, %{"hedge" => false}}], after_ms, fn world ->
      [first, second] = world.fleets
      behave(world, first, "eth_getBlockByNumber", @late_null)
      behave(world, second, "eth_getBlockByNumber", recovery)
      releases = Settle.listen([:lasso, :upstream_admission, :released])
      reads = Settle.listen([:lasso, :rpc, :request, :terminal])
      client = client(world, {"eth_getBlockByNumber", ["0x2710", false]})
      assert_receive :held, 5_000
      Rpc.close!(client)
      assert_abandoned(reads, world)
      assert_released_once(releases, world, %{first => :held})
      asked(second, "eth_getBlockByNumber")
    end)
  end

  # The read is recorded as its client leaving.
  defp assert_abandoned(reads, %{tenant: %{profile: profile}}) do
    ours? = &(&1.profile == profile and &1.method == "eth_getBlockByNumber")
    assert {_, %{count: 1}, read} = Settle.event(reads, ours?)
    assert {read.diagnostic, read.exhaustion_cause} == {:caller_abandoned, nil}
  end

  # Each provider's one answer held for the client, or request sent, gives its capacity back once.
  defp assert_released_once(releases, world, expected, reasons \\ @gone) do
    expected = Map.new(expected, fn {fleet, use} -> {instance(world, fleet), use} end)
    ours? = &(&1.tracked_attempt? and is_map_key(expected, &1.upstream_instance_id))

    released =
      Map.new(expected, fn _ ->
        assert {_, %{count: 1}, released} = Settle.event(releases, ours?)
        if released.retained?, do: assert(released.reason in reasons)
        {released.upstream_instance_id, if(released.retained?, do: :held, else: :sent)}
      end)

    assert released == expected
    ref = releases.id

    refute_receive {:surface, ^ref, _, _, %{tracked_attempt?: true, upstream_instance_id: id}}
                   when is_map_key(expected, id),
                   100
  end

  # Each provider reports its height before the read; `nil` never reports one. A height may come
  # with more of its provider's fields. `settings` adds to the chain's own.
  defp heads(heights, after_ms \\ 300, settings \\ %{}, fun) do
    {heights, fields} =
      Enum.unzip(for entry <- heights, do: if(is_tuple(entry), do: entry, else: {entry, %{}}))

    opts = [
      after: after_ms,
      chain: Map.merge(@latest, settings),
      providers:
        for {height, fields} <- Enum.zip(heights, fields) do
          Map.merge(%{"background_observations" => height != nil}, Map.merge(@wide, fields))
        end,
      prepare: fn fleets ->
        for {fleet, height} <- Enum.zip(fleets, heights), height do
          head = "0x" <> Integer.to_string(height, 16)
          Fleet.script(fleet, "eth_blockNumber", [], {:answer, head})
        end
      end
    ]

    world(length(heights), opts, fun)
  end

  defp fresh("eth_getBlockByNumber", number),
    do: %{"number" => number, "hash" => @hash, "timestamp" => Fleet.block_timestamp()}

  defp fresh("eth_getLogs", number), do: [%{@entry | "blockNumber" => number}]
  defp fresh(_method, number), do: number

  defp params, do: elem(balance(), 1)
  defp total(reads), do: reads |> Enum.flat_map(& &1.calls) |> Enum.sum()

  # The fixture writes only a name and slug in the front matter, where a profile's settings go.
  defp profile_setting!(%{tenant: tenant}, after_ms) do
    [metadata, document] = tenant.file |> File.read!() |> String.split("\n---\n", parts: 2)
    File.write!(tenant.file, "#{metadata}\nhedge_after_ms: #{after_ms}\n---\n#{document}")
    assert :ok = Lasso.Diagnostics.reload_profiles()
    assert %{status: 200} = Rpc.call(Tenant.credentials(tenant), "eth_chainId")
  end
end
