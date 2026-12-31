defmodule Lasso.Harness.HedgeTurnTest do
  use ExUnit.Case, async: false
  import Lasso.Test.Harness.Hedged
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Test.Harness.{Fleet, Settle}

  @moduletag :harness
  @moduletag feature: ["core-failover-14"]
  @moduletag timeout: 180_000

  # A read has three tries and a hedge spends one. eth_getBalance has 2 s, so a first try with a
  # fallback is cut at 1.2 s; the hedge goes at 300 ms and is cut at 1.32 s. Each case must answer
  # with hedging wherever it answers without, except where a test names the loss.
  @answer {:answer, "0x20"}
  @missing {:error, -32_000, "header not found"}
  @broken {:status, 503, [], "unavailable"}
  @busy {:status, 429, [], "Too Many Requests"}

  # Failures that a fresh send can survive, at once or when the hedge outlives the first try's cut.
  @survivable [
    "never answers": :hang,
    "lacks the block": @missing,
    "is refused": @busy,
    "lacks the block at the cut": {:slow, 950, @missing},
    "is refused at the cut": {:slow, 950, @busy}
  ]

  # The known loss. The hedge was the second provider's turn, so the last try goes to the third,
  # which looks ready and is down. The read must then end in an error the client can retry.
  test "a failed hedge ends the read in a retryable error when the third is down" do
    cut = ["fails at the cut": {:slow, 950, @broken}, "is too slow": {:slow, 1_200, @answer}]

    results =
      for {name, action} <- @survivable ++ cut do
        {today, hedged} = turns(:hang, [{1_000, action}, {:infinity, @answer}], @broken)
        {name, today.reply, retryable?(hedged.reply), hedged.calls}
      end

    assert results ==
             for({name, _} <- @survivable ++ cut, do: {name, {:ok, "0x20"}, true, [1, 1, 1]})
  end

  test "a failed hedge leaves its provider a fresh send when it is the only one left" do
    fresh_send([1, 2], fn action ->
      both(2, fn world ->
        [first, second] = world.fleets
        behave(world, first, "eth_getBalance", :hang)
        behave(world, second, "eth_getBalance", [{1_000, action}, {:infinity, @answer}])
        read(world)
      end)
    end)
  end

  # The fresh send goes at the first try's cut, 1.2 s, and is answered at 1.8 s of 2 s.
  test "the fresh send after a failed hedge gets all the time that is left" do
    for action <- [@missing, @busy] do
      {today, hedged} =
        both(2, fn world ->
          [first, second] = world.fleets
          slow = {:slow, 600, @answer}
          behave(world, first, "eth_getBalance", :hang)
          behave(world, second, "eth_getBalance", [{1_000, action}, {:infinity, slow}])
          read(world)
        end)

      assert {action, today.reply, today.calls} == {action, {:ok, "0x20"}, [1, 1]}
      assert {action, hedged.reply, hedged.calls} == {action, {:ok, "0x20"}, [1, 2]}
    end
  end

  test "a hedge that never left costs no try, and its provider keeps its turn" do
    {today, hedged} =
      both(3, fn world ->
        [first, second, third] = world.fleets
        behave(world, first, "eth_getBalance", :hang)
        behave(world, second, "eth_getBalance", @broken)
        behave(world, third, "eth_getBalance", @answer)
        # Nothing listens while the hedge would connect; the second provider is back at 1 s.
        :ok = Fleet.suspend_listener(second)
        :ok = Fleet.close_connections(second)
        resume = Task.async(fn -> Process.sleep(1_000) && Fleet.resume_listener(second) end)
        result = read(world)
        :ok = Task.await(resume)
        result
      end)

    assert {today.reply, today.calls} == {{:ok, "0x20"}, [1, 1, 1]}
    assert {hedged.reply, hedged.calls} == {{:ok, "0x20"}, [1, 1, 1]}
  end

  test "a failed hedge leaves its provider a fresh send while the third rests" do
    third_unavailable(fn world, third ->
      busy = {:status, 429, [{"retry-after", "30"}], "Too Many Requests"}
      {method, params} = balance()
      assert %{"error" => _} = pinned(world, third, method, params, busy).body
    end)
  end

  test "a failed hedge leaves its provider a fresh send beside an open circuit" do
    CircuitBreakerHelper.hold_open_cooldown()

    third_unavailable(fn world, third ->
      circuit = {instance(world, third), :http}
      CircuitBreaker.open(circuit)

      Settle.await("the third provider's circuit is open", fn ->
        if CircuitBreaker.get_state(circuit).state == :open, do: {:ok, :open}, else: :pending
      end)
    end)
  end

  test "a failed hedge leaves its provider a fresh send beside an allow list without the method" do
    listed = %{"capabilities" => %{"supported_methods" => ["eth_blockNumber"]}}
    third_unavailable(fn _world, _third -> :ok end, [%{}, %{}, listed])
  end

  # A route recovering from refused connections keeps its place in the order, so it is a third
  # provider to go to. The second one's fresh send would fail and be the read's last.
  test "a failed hedge leaves the last try to a third provider back from refused connections" do
    {today, hedged} =
      both(3, fn world ->
        [first, second, third] = world.fleets
        behave(world, first, "eth_getBalance", :hang)
        behave(world, second, "eth_getBalance", [{1_000, @missing}, {:infinity, @broken}])
        behave(world, third, "eth_getBalance", @answer)
        half_open!(world, third)
        read(world)
      end)

    assert {today.reply, today.calls} == {{:ok, "0x20"}, [1, 1, 1]}
    assert {hedged.reply, hedged.calls} == {{:ok, "0x20"}, [1, 1, 1]}
  end

  # eth_getLogs has 5 s, so the first try is cut at 3 s. The hedge can't connect, so it costs no
  # try and the send after it is the read's second. The third provider refuses the range, so that
  # send keeps no time back for it: the answer needs 1.6 s and would be cut at 1.2 s.
  test "a send after a hedge that never left is not cut short for a route that refuses the read" do
    wide = %{"limits" => %{"logs_span" => 10_000}}
    providers = [wide, wide, %{"limits" => %{"logs_span" => 100}}]

    {today, hedged} =
      both(3, [providers: providers], fn world ->
        [first, second, _narrow] = world.fleets
        behave(world, first, "eth_getLogs", :hang)
        behave(world, second, "eth_getLogs", {:slow, 1_600, {:answer, []}})
        :ok = Fleet.suspend_listener(second)
        :ok = Fleet.close_connections(second)
        resume = Task.async(fn -> Process.sleep(1_000) && Fleet.resume_listener(second) end)
        result = read(world, logs(1_000))
        :ok = Task.await(resume)
        result
      end)

    assert {today.reply, today.calls} == {{:ok, []}, [1, 1, 0]}
    assert {hedged.reply, hedged.calls} == {{:ok, []}, [1, 1, 0]}
  end

  test "a read answered on its third try is answered when the hedge fails outright" do
    {today, hedged} = turns(:hang, @broken, @answer)
    assert {today.reply, today.calls} == {{:ok, "0x20"}, [1, 1, 1]}
    assert {hedged.reply, hedged.calls} == {{:ok, "0x20"}, [1, 1, 1]}
  end

  # Each failure is worth asking again, and only the third answers.
  test "the third provider still answers when the hedge's provider keeps failing" do
    for action <- [@missing, @busy, :hang] do
      {today, hedged} = turns(:hang, action, @answer)
      assert today.reply == {:ok, "0x20"}
      assert hedged.reply == {:ok, "0x20"}, inspect({action, hedged})
    end
  end

  # Both hung tries are over by 1.32 s, where one after the other they take 1.68 s.
  test "a read reaches the healthy third provider in time when the first two hang" do
    world(3, [after: 300], fn world ->
      [first, second, third] = world.fleets
      for fleet <- [first, second], do: behave(world, fleet, "eth_getBalance", :hang)
      behave(world, third, "eth_getBalance", {:slow, 200, @answer})
      assert %{reply: {:ok, "0x20"}, ms: ms, calls: calls} = read(world)
      assert ms < 2_000 and calls == [1, 1, 1]
    end)
  end

  test "a first provider that fails while the hedge is pending leaves the read alive" do
    {today, hedged} = turns({:slow, 600, @broken}, {:slow, 700, @answer}, @broken)
    assert today.reply == {:ok, "0x20"}
    assert hedged.reply == {:ok, "0x20"}, inspect(hedged)
  end

  test "both failing leaves the third provider its try" do
    {today, hedged} = turns({:slow, 600, @broken}, {:slow, 500, @broken}, @answer)
    assert today.reply == {:ok, "0x20"}
    assert hedged.reply == {:ok, "0x20"}, inspect(hedged)
  end

  # An exact history refusal spends no send, with hedging or without.
  test "a read that keeps failing costs the sends it costs without hedging" do
    pruned = {:error, 4444, "pruned history unavailable"}

    results =
      for {name, second} <- [
            pruned: pruned,
            broken: @broken,
            missing: @missing,
            busy: @busy,
            hung: :hang
          ] do
        {today, hedged} =
          both(5, fn world ->
            down = [{:slow, 600, @broken}, second, @broken, @broken, @broken]

            for {fleet, action} <- Enum.zip(world.fleets, down),
                do: behave(world, fleet, "eth_getBalance", action)

            read(world)
          end)

        assert {:error, _} = today.reply
        assert {:error, _} = hedged.reply
        {name, today.calls, hedged.calls}
      end

    three = [1, 1, 1, 0, 0]
    four = [1, 1, 1, 1, 0]

    assert results ==
             [{:pruned, four, four}] ++
               for(name <- [:broken, :missing, :busy, :hung], do: {name, three, three})
  end

  test "a hedge refused for history still leaves the read both providers after it" do
    {today, hedged} =
      both(4, fn world ->
        pruned = {:error, 4444, "pruned history unavailable"}

        for {fleet, action} <-
              Enum.zip(world.fleets, [{:slow, 600, @broken}, pruned, @broken, @answer]),
            do: behave(world, fleet, "eth_getBalance", action)

        read(world)
      end)

    assert {today.reply, today.calls} == {{:ok, "0x20"}, [1, 1, 1, 1]}
    assert {hedged.reply, hedged.calls} == {{:ok, "0x20"}, [1, 1, 1, 1]}
  end

  defp third_unavailable(prepare, providers \\ []) do
    fresh_send([1, 2, 0], fn action ->
      both(3, [providers: providers], fn world ->
        [first, second, third] = world.fleets
        prepare.(world, third)
        behave(world, first, "eth_getBalance", :hang)
        behave(world, second, "eth_getBalance", [{1_000, action}, {:infinity, @answer}])
        read(world)
      end)
    end)
  end

  # Refuses connections until the circuit opens, then listens again and waits out the cooldown.
  defp half_open!(world, fleet) do
    circuit = {instance(world, fleet), :http}
    :ok = Fleet.suspend_listener(fleet)
    :ok = Fleet.close_connections(fleet)

    Settle.await("refused connections open the circuit", fn ->
      pinned(world, fleet, "web3_clientVersion", [], @answer)
      circuit_state(circuit, :open)
    end)

    :ok = Fleet.resume_listener(fleet)
    Settle.await("the circuit is half-open", fn -> circuit_state(circuit, :half_open) end)
  end

  defp circuit_state(circuit, state) do
    case Snapshot.lookup(circuit) do
      {:ok,
       %{
         state: ^state,
         opened_by_category: :connect_failure,
         control_health: :healthy,
         half_open_inflight: 0
       }} ->
        {:ok, state}

      other ->
        {:pending, other}
    end
  end

  defp fresh_send(calls, run) do
    results =
      for {name, action} <- @survivable do
        {today, hedged} = run.(action)
        {name, today.reply, hedged.reply, hedged.calls}
      end

    ok = {:ok, "0x20"}
    assert results == for({name, _} <- @survivable, do: {name, ok, ok, calls})
  end

  defp turns(first, second, third) do
    both(3, fn world ->
      for {fleet, behaviour} <- Enum.zip(world.fleets, [first, second, third]),
          do: behave(world, fleet, "eth_getBalance", behaviour)

      read(world)
    end)
  end
end
