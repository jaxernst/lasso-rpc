defmodule Lasso.Harness.FarAheadHeadTest do
  @moduledoc """
  A polled head more than an hour of blocks above the upstream's own last polled head, or above
  every fresh peer head, asks for a chain identity check and counts as usual. A wrong chain stops
  answering within one head poll plus the check, a right one is checked once while it stays
  ahead, and a check without a verdict is asked again. The vectors pin how blocks made since a
  head are credited; the healthy cases here show that an upstream back from an outage or a halt,
  or under a profile block time ten times too slow, is served again and asks nothing.
  """
  use ExUnit.Case, async: false

  alias Lasso.Events.HeadObserved
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-18"]
  @moduletag timeout: 60_000

  # On the 2 s chain an hour is 1,800 blocks; every upstream starts at block 1,000. A switch is
  # stopped within one head poll plus the check, which may take its whole probe timeout.
  @height 1_000
  @taller 60_000_000
  @other_chain "0x89"
  @wrong "0xbad"
  @window_ms 12_000
  @probe_timeout_ms 5_000
  @check_ms 1_000 + @probe_timeout_ms

  test "a taller wrong chain stops answering within one poll and the check with one upstream",
    do: wrong_chain(1)

  test "a taller wrong chain stops answering within one poll and the check with two upstreams",
    do: wrong_chain(2)

  test "client eth_blockNumber reads do not hide a taller wrong chain from one upstream" do
    world(1, %{}, fn tenant, [switcher] ->
      started = now()
      switch(switcher)

      reads =
        reads(started, fn ->
          block_number(tenant)
          balance(tenant)
        end)

      wrong_ms = last_ms(reads, @wrong)
      report("1 upstream read with eth_blockNumber: wrong balances", wrong_ms)
      assert wrong_ms < @check_ms
    end)
  end

  test "two upstreams that switch together are both stopped" do
    world(2, %{}, fn tenant, fleets ->
      started = now()
      Enum.each(fleets, &switch/1)
      wrong_ms = last_ms(reads(started, fn -> balance(tenant) end), @wrong)
      report("2 upstreams switching together: wrong balances", wrong_ms)

      assert wrong_ms < @check_ms
    end)
  end

  # The default head poll on a 2 s chain is 5 s.
  test "a taller wrong chain stops answering within one default head poll and the check" do
    world(2, %{}, [default_poll: true], fn tenant, [switcher, _peer] ->
      started = now()
      switch(switcher)
      wrong_ms = last_ms(reads(started, fn -> balance(tenant) end), @wrong)
      report("default 5 s head polls on a 2 s chain: wrong balances", wrong_ms)
      assert wrong_ms < 5_000 + @probe_timeout_ms
    end)
  end

  # A tall block served before the check raises the floor, which gives way to a younger head once
  # its block is older than the 2 s agreement window plus one block time.
  test "under head_policy local the raised floor gives way within its lifetime of the check" do
    world(2, %{"head_policy" => "local"}, fn tenant, [switcher, _peer] ->
      started = now()
      switch(switcher)
      reads = reads(started, fn -> block_number(tenant) end)
      raised_ms = last_ms(reads, &(&1 != hex(@height)))
      report("head_policy local: block numbers other than the peer's", raised_ms)

      assert raised_ms < @check_ms + 2_000 + 2_000
      assert block_number(tenant) == hex(@height)
    end)
  end

  # A rejection stops only the switcher's HTTP route, so the reads measured here ask for HTTP;
  # its WebSocket route keeps serving, as an identity rejection leaves it.
  test "a newHeads head far ahead asks for the check too" do
    world(2, %{}, [ws: true], fn tenant, [switcher, _peer] ->
      probes = count(switcher, "eth_chainId")
      Fleet.script(switcher, "eth_chainId", [], {:answer, @other_chain})
      Fleet.script(switcher, "eth_getBalance", [], {:answer, @wrong})
      started = now()
      Fleet.notify(subscription!(switcher), head(@taller))
      wrong_ms = last_ms(reads(started, fn -> balance(tenant, "http") end), @wrong)
      report("newHeads: wrong balances over HTTP", wrong_ms)

      assert wrong_ms < @probe_timeout_ms
      assert count(switcher, "eth_chainId") > probes
      assert balance(tenant, "http") == "0x2"
    end)
  end

  # Were every poll to ask, the probe backoff would let a probe through every few seconds.
  test "a right chain far ahead is checked once while it stays ahead, and again after a jump" do
    world(2, %{}, fn tenant, [switcher, _peer] ->
      probes = count(switcher, "eth_chainId")
      Fleet.script(switcher, "eth_blockNumber", [], {:answer, hex(@taller)})
      await_count(switcher, "eth_chainId", probes + 1, @check_ms)
      polls = count(switcher, "eth_blockNumber")

      Process.sleep(10_000)
      assert count(switcher, "eth_blockNumber") >= polls + 8
      assert count(switcher, "eth_chainId") == probes + 1

      started = now()
      switch(switcher)
      Fleet.script(switcher, "eth_blockNumber", [], {:answer, hex(2 * @taller)})
      wrong_ms = last_ms(reads(started, fn -> balance(tenant) end), @wrong)
      report("a switch after a verified jump: wrong balances", wrong_ms)
      assert wrong_ms < @check_ms
    end)
  end

  test "a check without a verdict is asked again with one upstream", do: no_verdict(1)
  test "a check without a verdict is asked again with two upstreams", do: no_verdict(2)

  # The healthy cases run on a chain that makes a block every 200 ms in real time, and an
  # observation is fresh for one second, so a peer down for longer stops being a comparison.
  @fast %{"block_time_ms" => 200, "monitoring" => %{"evidence_freshness_ms" => 1_000}}

  test "an upstream back from an outage with its peer still down asks for nothing" do
    world(2, @fast, [live: 200], fn tenant, [switcher, peer], chain ->
      set(chain, [switcher, peer], :down)
      Process.sleep(4_000)
      probes = count(switcher, "eth_chainId")
      set(chain, [switcher], :live)

      steady(tenant, "0x1")
      assert count(switcher, "eth_chainId") == probes
    end)
  end

  test "upstreams back from losing the network together ask for nothing" do
    world(2, @fast, [live: 200], fn tenant, [switcher, peer], chain ->
      set(chain, [switcher, peer], :down)
      Process.sleep(4_000)
      probes = count(switcher, "eth_chainId")
      set(chain, [switcher, peer], :live)

      steady(tenant, "0x1")
      assert count(switcher, "eth_chainId") == probes
    end)
  end

  test "an upstream that halts and catches up asks for nothing and loses no reads" do
    world(2, @fast, [live: 200], fn tenant, [switcher, _peer], chain ->
      probes = count(switcher, "eth_chainId")
      set(chain, [switcher], {:halted, chain.height.()})
      halted = sample(tenant, 30, 200)
      set(chain, [switcher], :live)

      assert Enum.all?(halted, &(&1 in ["0x1", "0x2"])), inspect(halted)
      steady(tenant, "0x1")
      assert count(switcher, "eth_chainId") == probes
    end)
  end

  test "a profile block time ten times too slow asks for nothing" do
    chain = %{@fast | "block_time_ms" => 2_000}

    world(2, chain, [live: 200], fn tenant, [switcher, _peer], _chain ->
      probes = count(switcher, "eth_chainId")
      answers = sample(tenant, 40, 200)

      assert Enum.all?(answers, &(&1 == "0x1")), inspect(answers)
      assert count(switcher, "eth_chainId") == probes
    end)
  end

  # With a peer, every read after the last wrong one returns the peer's balance.
  defp wrong_chain(count) do
    world(count, %{}, fn tenant, [switcher | peers] ->
      started = now()
      switch(switcher)
      reads = reads(started, fn -> balance(tenant) end)
      wrong_ms = last_ms(reads, @wrong)
      report("#{count} upstream(s): wrong balances", wrong_ms)

      assert wrong_ms < @check_ms
      after_wrong = for {at, answer} <- reads, at > wrong_ms, do: answer
      if peers != [], do: assert(Enum.all?(after_wrong, &(&1 == "0x2")), inspect(after_wrong))
      refute balance(tenant) == @wrong
    end)
  end

  defp no_verdict(count) do
    world(count, %{}, fn _tenant, [switcher | _peers] ->
      probes = count(switcher, "eth_chainId")
      Fleet.script(switcher, "eth_chainId", [], {:answer, nil})
      Fleet.script(switcher, "eth_blockNumber", [], {:answer, hex(@taller)})
      await_count(switcher, "eth_chainId", probes + 2, 2 * @check_ms)
    end)
  end

  # The switcher comes first by priority. Each upstream's head is observed before the test runs,
  # so the switcher has a head of its own to be compared with.
  defp world(count, chain, opts \\ [], test) do
    unique = Unique.integer()
    names = Enum.take(["switcher", "peer"], count)
    fleets = for name <- names, do: Fleet.start!(self(), "#{name}-#{unique}")

    for {fleet, balance} <- Enum.zip(fleets, ["0x1", "0x2"]),
        do: Fleet.script(fleet, "eth_getBalance", [], {:answer, balance})

    live = opts[:live] && live!(fleets, opts[:live])
    providers = Map.new(fleets, &{&1.name, provider(&1, opts)})
    polls = if opts[:default_poll], do: %{}, else: %{"http_heads_interval_ms" => 1_000}
    monitoring = Map.merge(polls, chain["monitoring"] || %{})
    chain = Map.merge(%{"block_time_ms" => 2_000}, Map.put(chain, "monitoring", monitoring))

    try do
      tenant = Tenant.open!(fleets, chain: chain, providers: providers)
      topic = Lasso.Topics.block_sync(tenant.profile, 31_337)
      :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)

      try do
        Settle.identified(fleets)

        for %{name: provider} <- fleets,
            do: assert_receive(%HeadObserved{provider_id: ^provider}, 5_000)

        Settle.await("the switcher serves first", fn ->
          if balance(tenant) == "0x1", do: {:ok, :first}, else: :waiting
        end)

        if live, do: test.(tenant, fleets, live), else: test.(tenant, fleets)
      after
        Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
      if live, do: Agent.stop(live.agent)
    end
  end

  defp provider(%{name: "switcher-" <> _} = fleet, ws: true),
    do: %{
      "background_observations" => true,
      "ws_url" => fleet.ws_url,
      "subscribe_new_heads" => true
    }

  defp provider(_fleet, _opts), do: %{"background_observations" => true}

  # Every upstream follows one chain whose head moves with the clock. An upstream that is down
  # drops each connection; a halted one keeps answering the head it halted at.
  defp live!(fleets, block_ms) do
    {:ok, agent} = Agent.start_link(fn -> %{} end)
    started = now()
    chain = %{agent: agent, height: fn -> @height + div(now() - started, block_ms) end}

    for fleet <- fleets do
      answer = fn answer ->
        {:respond,
         fn _request ->
           case Agent.get(agent, &Map.get(&1, fleet.name, :live)) do
             :down -> {:disconnect, 1011}
             mode -> {:answer, answer.(mode)}
           end
         end}
      end

      balance = if fleet == hd(fleets), do: "0x1", else: "0x2"
      Fleet.script(fleet, "eth_getBalance", [], answer.(fn _mode -> balance end))
      Fleet.script(fleet, "eth_chainId", [], answer.(fn _mode -> "0x7a69" end))

      Fleet.script(
        fleet,
        "eth_blockNumber",
        [],
        answer.(fn
          {:halted, height} -> hex(height)
          :live -> hex(chain.height.())
        end)
      )
    end

    chain
  end

  defp set(chain, fleets, mode),
    do:
      Agent.update(
        chain.agent,
        &Enum.reduce(fleets, &1, fn f, acc -> Map.put(acc, f.name, mode) end)
      )

  defp switch(fleet) do
    Fleet.script(fleet, "eth_chainId", [], {:answer, @other_chain})
    Fleet.script(fleet, "eth_getBalance", [], {:answer, @wrong})
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(@taller)})

    Fleet.script(
      fleet,
      "eth_getBlockByNumber",
      [],
      {:respond, fn _ -> {:answer, block(@taller)} end}
    )
  end

  # Reads every 100 ms through the window, returning each answer with how long after `started`
  # it came back.
  defp reads(started, read) do
    Stream.repeatedly(fn ->
      answer = read.()
      at = now()
      Process.sleep(100)
      {at - started, answer}
    end)
    |> Stream.take_while(fn {at, _answer} -> at < @window_ms end)
    |> Enum.to_list()
  end

  # How long after the start the last answer that matches came back, or 0 when none did.
  defp last_ms(reads, matches) when is_function(matches),
    do:
      Enum.reduce(reads, 0, fn {at, answer}, last -> if matches.(answer), do: at, else: last end)

  defp last_ms(reads, value), do: last_ms(reads, &(&1 == value))

  defp steady(tenant, expected) do
    Settle.await(
      "reads are served again",
      fn -> if balance(tenant) == expected, do: {:ok, :served}, else: :waiting end,
      20_000
    )

    answers = sample(tenant, 20, 150)
    assert Enum.all?(answers, &(&1 == expected)), inspect(answers)
  end

  defp sample(tenant, reads, every_ms) do
    for _ <- 1..reads do
      Process.sleep(every_ms)
      balance(tenant)
    end
  end

  defp await_count(fleet, method, at_least, timeout) do
    Settle.await(
      "#{method} reaches #{at_least}",
      fn ->
        seen = count(fleet, method)
        if seen >= at_least, do: {:ok, seen}, else: {:waiting, seen}
      end,
      timeout
    )
  end

  defp report(label, ms),
    do: IO.puts("#{label} for #{Float.round(ms / 1_000, 1)} s after the switch")

  defp subscription!(fleet) do
    Settle.await("the newHeads subscription opens", fn ->
      case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
        nil -> :waiting
        report -> {:ok, report}
      end
    end)
  end

  defp head(height), do: %{"number" => hex(height), "timestamp" => Fleet.block_timestamp()}

  defp block(height),
    do: Map.put(head(height), "hash", "0x" <> String.duplicate("b", 64))

  defp count(fleet, method),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == method))

  defp balance(tenant, transport \\ nil) do
    address = "0x" <> String.duplicate("11", 20)
    result(tenant, "eth_getBalance", [address, "latest"], transport)
  end

  defp block_number(tenant), do: result(tenant, "eth_blockNumber", [])

  defp result(tenant, method, params, transport \\ nil) do
    query = if transport, do: "?transport=" <> transport, else: ""
    body = Rpc.call(%{rpc_url: tenant.rpc_url <> query}, method, params).body
    body["result"] || body["error"]["message"]
  end

  defp hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))
  defp now, do: System.monotonic_time(:millisecond)
end
