defmodule Lasso.LogsReplayCoverageTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.{InstanceSubscriptionManager, LogCoverage}
  alias Lasso.Core.Support.GapFiller
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.LogEvidence.Cache
  alias Lasso.RPC.{LogProof, TransportRegistry}
  alias Lasso.Test.Eventually
  alias Lasso.Test.Harness.{Fleet, ProvenChain, Rpc}
  alias Lasso.Testing.ChainHelper

  @watched "0x" <> String.duplicate("1", 40)
  @other "0x" <> String.duplicate("2", 40)
  @wanted "0x" <> String.duplicate("a", 64)
  @unwanted "0x" <> String.duplicate("b", 64)
  @log {@watched, @wanted}

  # `a` delivers block 100's log and drops. `b` takes the stream, reports `:head`, 105 by default,
  # and can replay over HTTP. `c` has only HTTP and is asked before `b`.

  setup do
    http = Application.get_env(:lasso, :http_client)
    ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, http)
      Application.put_env(:lasso, :ws_client_module, ws)
    end)
  end

  test "each log arrives once, and a last block with logs needs no proof", %{chain: chain} do
    w = open(chain, ["a", "b"], every_block())
    live = drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getBlockReceipts")
    Rpc.close!(w.wire)
  end

  test "a source that leaves out a block in the middle gives way to another", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block())
    serve_logs(w.c, Map.update!(w.blocks, 103, &%{&1 | rows: []}), 106)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "a source that mixes in another branch gives way to another", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block())
    fork = blocks(Map.new(100..106, &{&1, [@log]}), genesis: 1_600_000_000)
    serve_logs(w.c, Map.put(w.blocks, 103, fork[103]), 106)
    drop(w)

    assert Enum.map(101..105, fn _ -> hash(w) end) ==
             Enum.map(101..105, &w.blocks[&1].header["hash"])

    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "another provider's side branch doesn't hide the source's newest logs", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block(), c: small_budget())
    serve_logs(w.c, w.blocks, 104)
    serve_headers(w.a, side_branch(w.blocks, 105))
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "another provider's side branch doesn't count against the source", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block(), c: small_budget())
    for fleet <- [w.a, w.b], do: serve_headers(fleet, side_branch(w.blocks, 103))
    drop(w)

    assert Enum.map(101..105, fn _ -> hash(w) end) ==
             Enum.map(101..105, &w.blocks[&1].header["hash"])

    refute asked?(w.b, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "headers from two branches don't prove a range", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block())
    fork = blocks(Map.new(100..106, &{&1, [@log]}), genesis: 1_600_000_000)
    mixed = Map.put(w.blocks, 103, fork[103])
    serve_headers(w.c, mixed)
    serve_logs(w.c, mixed, 106)
    drop(w)

    assert Enum.map(101..105, fn _ -> hash(w) end) ==
             Enum.map(101..105, &w.blocks[&1].header["hash"])

    Rpc.close!(w.wire)
  end

  test "a gap from before the drop is found among the newest 32 blocks", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], blocks(%{109 => [@log]}, last: 141), head: 140)
    serve_logs(w.c, w.blocks, 108)
    drop(w)

    assert heights(w, 109) == [109]
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "blocks older than the drop and the newest 32 are replayed as answered", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b"], blocks(%{108 => [@log], 120 => [@log]}, last: 141), head: 140)
    serve_logs(w.b, Map.update!(w.blocks, 108, &%{&1 | rows: []}), 141)
    live = drop(w)

    assert heights(w, 120) == [120]
    Fleet.notify(live, log(w, 141))
    assert heights(w, 141) == [141]
    refute_received {^unproven, _}
    Rpc.close!(w.wire)
  end

  test "a gap since the drop is found past the newest 32 blocks", %{chain: chain} do
    now = System.system_time(:second)
    w = open(chain, ["a", "b", "c"], blocks(%{102 => [@log]}, last: 141, genesis: now), head: 140)
    serve_logs(w.c, w.blocks, 101)
    drop(w)

    assert heights(w, 102) == [102]
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "a source that serves its newest logs late is waited for", %{chain: chain} do
    w = open(chain, ["a", "b"], every_block())
    serve_logs(w.b, w.blocks, 102)
    drop(w)

    await_asked(w.b, "eth_getBlockReceipts")
    refute_received {:rpc_frame, _, _}
    serve_logs(w.b, w.blocks, 106)
    assert heights(w, 105) == Enum.to_list(101..105)
    Rpc.close!(w.wire)
  end

  test "a source that never serves its newest logs gives way to another", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block())
    serve_logs(w.c, w.blocks, 102)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  @tag timeout: 90_000
  test "the client is closed when no source serves the newest logs", %{chain: chain} do
    closed = listen([:lasso, :subs, :failover, :degraded])
    w = open(chain, ["a", "b", "c"], every_block())
    for fleet <- [w.b, w.c], do: serve_logs(fleet, w.blocks, 102)
    live = drop(w)
    Fleet.notify(live, log(w, 106))

    assert_closed(w)
    assert_receive {^closed, %{chain_id: ^chain, reason: :logs_missing}}
  end

  test "blocks without matching logs aren't read as missing ones", %{chain: chain} do
    # 102 has no transactions. 103's bloom rules the filter out. 104's bloom admits it, though no
    # single log matches. 105 has a transaction without logs, and so an all-zero bloom.
    logs = %{
      101 => [@log],
      103 => [{@other, @unwanted}],
      104 => [{@watched, @unwanted}, {@other, @wanted}],
      106 => [@log]
    }

    w = open(chain, ["a", "b", "c"], blocks(logs, quiet: [105]))
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getLogs")
    assert length(asked(w.c, "eth_getBlockReceipts")) == 2
    Rpc.close!(w.wire)
  end

  test "an unset bloom doesn't hide a missing log", %{chain: chain} do
    logs = Map.new(100..106, &{&1, [@log]})
    w = open(chain, ["a", "b", "c"], blocks(logs, unset_bloom: [103, 104, 105]))
    serve_logs(w.c, w.blocks, 102)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    Rpc.close!(w.wire)
  end

  test "receipts that fail once are read again", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(%{104 => [{@watched, @unwanted}, {@other, @wanted}]}))
    Fleet.script(w.a, "eth_getBlockReceipts", [], {:status, 503, [], "busy"})
    serve_receipts(w.b, w.blocks, [{:status, 503, [], "busy"}, {:answer, nil}])
    live = drop(w)

    await_asked(w.b, "eth_getBlockReceipts", 3)
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    Rpc.close!(w.wire)
  end

  for {name, refusal} <- [
        {"a gateway's 406", {:status, 406, [], "Not Acceptable"}},
        {"a plan's refusal", {:error, -32_000, "archive node required on the free tier"}}
      ] do
    @refusal refusal
    test "#{name} doesn't settle that receipts can't be read", %{chain: chain} do
      unproven = listen()
      w = open(chain, ["a", "b"], blocks(%{104 => [{@watched, @unwanted}, {@other, @wanted}]}))
      for fleet <- [w.a, w.b], do: serve_receipts(fleet, w.blocks, [@refusal])
      live = drop(w)

      await_asked(w.b, "eth_getLogs", 2)
      Fleet.notify(live, log(w, 106))
      assert heights(w, 106) == [106]
      refute_received {^unproven, _}
      Rpc.close!(w.wire)
    end
  end

  test "a proof one provider stops serving is finished by another", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], blocks(decoys(101..140), last: 141), head: 140)
    limited = {:status, 429, [], "slow down"}
    receipts = receipts_by_hash(w.blocks)

    Fleet.script(w.c, "eth_getBlockReceipts", [receipts, receipts, receipts], limited)
    headers = List.duplicate({:respond, &header(w.blocks, &1)}, 10)
    Fleet.script(w.c, "eth_getBlockByNumber", headers, limited)
    started = System.monotonic_time(:millisecond)
    live = drop(w)

    Fleet.notify(live, log(w, 141))
    assert heights(w, 141) == [141]
    assert System.monotonic_time(:millisecond) - started < 10_000
    refute asked?(w.b, "eth_getLogs")
    # Its ten, block 100's, and those on their way when it first refused.
    assert length(asked(w.c, "eth_getBlockByNumber")) <= 16
    Rpc.close!(w.wire)
  end

  @tag timeout: 90_000
  test "a proof no provider finishes closes the client", %{chain: chain} do
    unproven = listen()
    closed = listen([:lasso, :subs, :failover, :degraded])
    w = open(chain, ["a", "b"], blocks(decoys(101..140), last: 141), head: 140)
    receipts = receipts_by_hash(w.blocks)

    for fleet <- [w.a, w.b],
        do:
          Fleet.script(fleet, "eth_getBlockReceipts", [receipts], {:status, 429, [], "slow down"})

    drop(w)
    assert_closed(w)
    assert_receive {^closed, %{chain_id: ^chain, reason: :logs_unfinished}}
    refute_received {^unproven, _}
  end

  test "a provider that hangs doesn't use up the recovery", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], blocks(decoys(101..140), last: 141), head: 140)

    hang = {:respond, fn _request -> {:hold, make_ref()} end}
    Fleet.script(w.a, "eth_getBlockReceipts", [], hang)
    Fleet.script(w.c, "eth_getBlockReceipts", [], hang)
    started = System.monotonic_time(:millisecond)
    live = drop(w)

    Fleet.notify(live, log(w, 141))
    assert heights(w, 141, 20_000) == [141]
    assert System.monotonic_time(:millisecond) - started < 15_000
    Rpc.close!(w.wire)
  end

  test "one provider that refuses one read in ten is enough", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(decoys(101..140), last: 141), head: 140)
    down(w.a)
    reads = :counters.new(1, [])

    slow_down(w.b, w.blocks, fn reply ->
      :counters.add(reads, 1, 1)
      if rem(:counters.get(reads, 1), 10) == 0, do: {:status, 429, [], "slow down"}, else: reply
    end)

    live = drop(w)
    Fleet.notify(live, log(w, 141))
    assert heights(w, 141, 25_000) == [141]
    assert :counters.get(reads, 1) < 100
    Rpc.close!(w.wire)
  end

  @tag timeout: 90_000
  test "one provider that takes two seconds for each read is enough", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(decoys(101..140), last: 141), head: 140)
    down(w.a)
    slow_down(w.b, w.blocks, &{:after, 2_000, &1})

    live = drop(w)
    Fleet.notify(live, log(w, 141))
    assert heights(w, 141, 30_000) == [141]
    Rpc.close!(w.wire)
  end

  test "receipts held at once are bounded by the reads in flight, not the range", %{chain: chain} do
    chain_blocks = blocks(decoys(101..140, String.duplicate("00", 20_000)), last: 141)
    w = open(chain, ["a", "b"], chain_blocks, head: 140)
    reply = byte_size(Jason.encode!(chain_blocks[120].receipts))
    sampler = Task.async(fn -> peak_response_bytes(0) end)
    live = drop(w)

    Fleet.notify(live, log(w, 141))
    assert heights(w, 141) == [141]
    send(sampler.pid, :stop)
    peak = Task.await(sampler)

    assert length(asked(w.b, "eth_getBlockReceipts")) >= 32
    # Admission charges a reply twice its size.
    assert peak > reply
    assert peak <= 4 * 2 * (reply + 10_000)
    Rpc.close!(w.wire)
  end

  test "filters that fail over together share the reads of their blocks", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(decoys(101..140), last: 141), head: 140)
    others = for n <- 2..10, do: subscribe_beside(w, n)
    for fleet <- [w.a, w.b], do: Fleet.drain(fleet)
    first = drop(w)
    live = [first | for(_ <- others, do: upstream_subscription(w.b))]

    for source <- live, do: Fleet.notify(source, log(w, 141))

    delivered =
      for _ <- live do
        assert %{"params" => %{"subscription" => id, "result" => log}} = frame(w.wire)
        assert log["blockNumber"] == hex(141)
        id
      end

    assert Enum.sort(delivered) == Enum.sort([w.subscription | others])

    calls = Enum.frequencies_by(Fleet.drain(w.a) ++ Fleet.drain(w.b), & &1.request["method"])
    assert calls["eth_getLogs"] == 10
    assert calls["eth_getBlockByNumber"] <= 2 * 36
    assert calls["eth_getBlockReceipts"] <= 2 * 36
    Rpc.close!(w.wire)
  end

  test "a client that leaves mid-replay doesn't hold up another's", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(decoys(101..140), last: 141), head: 140)
    other = %{w | wire: connect(chain)}
    other = %{other | subscription: subscribe_beside(other, 2)}
    held = :counters.new(1, [])

    # The first four checked blocks get no reply. Block 100 is read before the check.
    hold = fn %{"params" => [number | _]} = request ->
      if decode(number) != 100, do: :counters.add(held, 1, 1)

      if decode(number) != 100 and :counters.get(held, 1) <= 4,
        do: {:hold, make_ref()},
        else: header(w.blocks, request)
    end

    Fleet.script(w.b, "eth_getBlockByNumber", [], {:respond, hold})
    live = [drop(w), upstream_subscription(w.b)]

    Eventually.assert_eventually(fn -> :counters.get(held, 1) >= 4 end)
    Rpc.close!(w.wire)
    for source <- live, do: Fleet.notify(source, log(w, 141))
    assert heights(other, 141) == [141]
    Rpc.close!(other.wire)
  end

  test "a branch that changes while replays share reads leaves no wrong log", %{chain: chain} do
    w = open(chain, ["a", "b"], every_block())
    others = for n <- 2..5, do: subscribe_beside(w, n)
    fork = blocks(decoys(100..106), genesis: 1_600_000_000)
    seen = :counters.new(1, [])

    # Block 103 is on the other branch the first time it's asked for.
    changing = fn %{"params" => [number | _]} = request ->
      if decode(number) == 103, do: :counters.add(seen, 1, 1)

      if decode(number) == 103 and :counters.get(seen, 1) == 1,
        do: header(fork, request),
        else: header(w.blocks, request)
    end

    Fleet.script(w.b, "eth_getBlockByNumber", [], {:respond, changing})
    Fleet.script(w.a, "eth_getBlockByNumber", [], {:status, 503, [], "busy"})
    drop(w)

    delivered =
      for _ <- 1..25 do
        assert %{"params" => %{"subscription" => id, "result" => log}} = frame(w.wire)
        {id, log["blockHash"]}
      end

    hashes = Enum.map(101..105, &w.blocks[&1].header["hash"])
    grouped = Enum.group_by(delivered, &elem(&1, 0), &elem(&1, 1))
    assert grouped == Map.new([w.subscription | others], &{&1, hashes})
    Rpc.close!(w.wire)
  end

  test "a header from before a replay's logs doesn't show that they are complete", %{chain: chain} do
    other = "0x" <> String.duplicate("c", 64)
    logs = Map.new(101..106, &{&1, [@log]}) |> Map.put(100, [@log, {@watched, other}])
    w = open(chain, ["a", "b"], blocks(logs))
    beside = subscribe_beside(w, [other])
    replaced = blocks(Map.put(logs, 105, [@log, {@watched, other}]))
    both = Map.put(replaced, :old, w.blocks[105])
    delivered = List.last(replaced[100].rows)
    asked = :counters.new(1, [])

    # Block 105 is replaced after the first replay read its header and before the other's logs,
    # which first come without 105's.
    newest = fn %{"params" => [number | _]} = request ->
      if decode(number) == 105, do: :counters.add(asked, 1, 1)

      if :counters.get(asked, 1) <= 1,
        do: header(w.blocks, request),
        else: header(replaced, request)
    end

    late = fn %{"params" => [%{"topics" => topics}]} ->
      if List.flatten(topics) == [other],
        do: {:after, 400, {:answer, [delivered]}},
        else: {:answer, for(n <- 100..105, do: hd(w.blocks[n].rows))}
    end

    for fleet <- [w.a, w.b] do
      Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, newest})
      Fleet.script(fleet, "eth_getBlockByHash", [], {:respond, &header_by_hash(both, &1)})
      serve_receipts(fleet, both)
      Fleet.script(fleet, "eth_getLogs", [], {:respond, late})
    end

    drop(w)
    first = for _ <- 101..105, do: frame(w.wire)["params"]["subscription"]
    assert Enum.uniq(first) == [w.subscription]

    found = List.last(replaced[105].rows)

    for fleet <- [w.a, w.b],
        do: Fleet.script(fleet, "eth_getLogs", [], {:answer, [delivered, found]})

    assert %{"subscription" => ^beside, "result" => ^found} = frame(w.wire)["params"]
    Rpc.close!(w.wire)
  end

  test "a header an earlier check read isn't taken for the newest block", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(%{106 => [@log]}))
    assert check(w.b, chain, [log(w, 106)], 106) == :covered

    # The chain goes back, and 105 is replaced by a block with a log that the answer lacks.
    replaced = blocks(%{105 => [@log]})
    for fleet <- [w.a, w.b], do: serve_headers(fleet, replaced)
    for fleet <- [w.a, w.b], do: serve_receipts(fleet, replaced)

    assert check(w.b, chain, [], 105) == :missing
    Rpc.close!(w.wire)
  end

  test "sources on two branches aren't judged by one newest header", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(%{105 => [@log]}))
    empty = blocks(%{})

    for {fleet, chain_blocks} <- [{w.a, empty}, {w.b, w.blocks}] do
      newest = fn %{"params" => [number | _]} = request ->
        if decode(number) == 105,
          do: {:after, 300, header(chain_blocks, request)},
          else: header(chain_blocks, request)
      end

      serve_receipts(fleet, chain_blocks)
      Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, newest})
    end

    # The first holds the read, so that the other two wait and start together.
    first = Task.async(fn -> check(w.a, chain, [], 105) end)
    Process.sleep(100)
    others = for fleet <- [w.a, w.b], do: Task.async(fn -> check(fleet, chain, [], 105) end)

    assert Task.await_many([first | others], 10_000) == [:covered, :covered, :missing]
    Rpc.close!(w.wire)
  end

  test "replays that wait for one read share its failure", %{chain: chain} do
    w = open(chain, ["a", "b"], blocks(%{104 => [{@watched, @unwanted}, {@other, @wanted}]}))
    others = for n <- 2..10, do: subscribe_beside(w, n)
    down(w.a)
    failing_until = System.monotonic_time(:millisecond) + 2_000

    receipts = fn %{"params" => [hash]} ->
      if System.monotonic_time(:millisecond) < failing_until,
        do: {:after, 100, {:status, 503, [], "busy"}},
        else:
          {:answer,
           w.blocks
           |> Map.values()
           |> Enum.find(&(&1.header["hash"] == hash))
           |> Map.get(:receipts)}
    end

    Fleet.script(w.b, "eth_getBlockReceipts", [], {:respond, receipts})
    live = [drop(w) | for(_ <- others, do: upstream_subscription(w.b))]
    for source <- live, do: Fleet.notify(source, log(w, 106))
    for _ <- live, do: assert(frame(w.wire)["params"]["result"]["blockNumber"] == hex(106))
    assert length(asked(w.b, "eth_getBlockReceipts")) <= 8
    Rpc.close!(w.wire)
  end

  test "a stream continues where no provider serves receipts", %{chain: chain} do
    unproven = listen()
    declared = %{capabilities: %{unsupported_methods: ["eth_getBlockReceipts"]}}
    w = open(chain, ["a", "b"], sparse(), provider: declared)
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getBlockReceipts")
    assert_receive {^unproven, %{chain_id: ^chain, reason: :unsupported_method}}
    Rpc.close!(w.wire)
  end

  for {name, by_hash} <- [{"has logs it left out", 106}, {"doesn't have the block", 102}] do
    @by_hash by_hash
    test "without a proof, a source that #{name} by hash gives way", %{chain: chain} do
      declared = %{capabilities: %{unsupported_methods: ["eth_getBlockReceipts"]}}
      w = open(chain, ["a", "b", "c"], every_block(), provider: declared)
      serve_logs(w.c, w.blocks, 102, by_hash: @by_hash)
      drop(w)

      assert heights(w, 105) == Enum.to_list(101..105)
      assert asked?(w.c, "eth_getLogs")
      Rpc.close!(w.wire)
    end
  end

  test "without a proof, a source that can't read logs by hash still replays", %{chain: chain} do
    unproven = listen()
    declared = %{capabilities: %{unsupported_methods: ["eth_getBlockReceipts"]}}
    w = open(chain, ["a", "b"], sparse(), provider: declared)
    serve_logs(w.b, w.blocks, 106, by_hash: nil)
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    assert_receive {^unproven, %{chain_id: ^chain, reason: :unsupported_method}}
    Rpc.close!(w.wire)
  end

  for {name, reply} <- [
        {"fails to serve", {:status, 503, [], "busy"}},
        {"refuses", {:error, -32_601, "the method eth_getBlockReceipts does not exist"}}
      ] do
    @reply reply
    test "another provider's receipts prove a source that #{name} them", %{chain: chain} do
      unproven = listen()
      w = open(chain, ["a", "b", "c"], sparse())
      Fleet.script(w.c, "eth_getBlockReceipts", [], @reply)
      live = drop(w)

      assert heights(w, 101) == [101]
      Fleet.notify(live, log(w, 106))
      assert heights(w, 106) == [106]
      refute asked?(w.b, "eth_getLogs")
      refute_received {^unproven, _}
      Rpc.close!(w.wire)
    end
  end

  for {name, refusal} <- [
        {"has no such method", {:error, -32_601, "Method not available on this plan"}},
        {"doesn't support it", {:error, -32_004, "method not supported"}}
      ] do
    @refusal refusal
    test "a stream continues where every provider says it #{name}", %{chain: chain} do
      unproven = listen()
      w = open(chain, ["a", "b"], sparse())
      for fleet <- [w.a, w.b], do: Fleet.script(fleet, "eth_getBlockReceipts", [], @refusal)
      live = drop(w)

      assert heights(w, 101) == [101]
      Fleet.notify(live, log(w, 106))
      assert heights(w, 106) == [106]
      assert_receive {^unproven, %{chain_id: ^chain, reason: :unsupported_method}}
      Rpc.close!(w.wire)
    end
  end

  @tag timeout: 90_000
  test "a refusal by one provider doesn't settle what another fails to serve", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b"], sparse())
    refused = {:error, -32_601, "the method eth_getBlockReceipts does not exist/is not available"}
    Fleet.script(w.a, "eth_getBlockReceipts", [], refused)
    Fleet.script(w.b, "eth_getBlockReceipts", [], {:status, 503, [], "busy"})
    drop(w)

    assert_closed(w)
    refute_received {^unproven, _}
  end

  test "a stream continues where headers don't hash to their hash", %{chain: chain} do
    unproven = listen()
    logs = %{100 => [@log], 101 => [@log], 106 => [@log]}
    w = open(chain, ["a", "b"], blocks(logs, unverifiable: true))
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  test "a stream continues when a fork changes the headers of a proven chain", %{chain: chain} do
    unproven = listen()
    {:verified, proven} = LogProof.verify_header(every_block()[101].header)
    Cache.put_header(chain, proven, "earlier")
    logs = %{100 => [@log], 101 => [@log], 106 => [@log]}
    w = open(chain, ["a", "b"], blocks(logs, new_field: true))
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  @tag timeout: 90_000
  test "wrong header hashes don't settle a proven chain, whoever else sends them", %{chain: chain} do
    unproven = listen()
    {:verified, proven} = LogProof.verify_header(every_block()[101].header)
    Cache.put_header(chain, proven, "earlier")
    w = open(chain, ["a", "b"], blocks(%{101 => [@log]}, unverifiable: true))
    drop(w)

    assert_closed(w)
    refute_received {^unproven, _}
  end

  test "a stream continues where no other provider may be asked for a header", %{chain: chain} do
    unproven = listen()
    without = %{capabilities: %{unsupported_methods: ["eth_getBlockByHash"]}}
    chain_blocks = blocks(Map.put(decoys(102..105), 101, [@log]), unverifiable: true)
    w = open(chain, ["a", "b", "c"], chain_blocks, provider: without, c: %{capabilities: %{}})
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getLogs")
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  test "a chain with its own header fields continues on its last provider", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b"], blocks(Map.put(decoys(102..105), 101, [@log]), new_field: true))
    down(w.a)
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  for {name, opts, verified?, other} <- [
        {"that don't hash to their hash", [unverifiable: true], false, :down},
        {"another provider doesn't have", [new_field: true], false, :without_block},
        {"with a new field on a proven chain", [new_field: true], true, :down}
      ] do
    @opts opts
    @verified verified?
    @other_provider other
    test "one provider's headers #{name} don't settle that none can be proven", %{chain: chain} do
      unproven = listen()

      if @verified do
        {:verified, proven} = LogProof.verify_header(every_block()[101].header)
        Cache.put_header(chain, proven, "earlier")
      end

      w = open(chain, ["a", "b"], blocks(Map.put(decoys(102..105), 101, [@log]), @opts))
      if @other_provider == :down, do: down(w.a), else: serve_headers(w.a, %{})
      live = drop(w)

      await_asked(w.b, "eth_getLogs", 3)
      refute_received {:rpc_frame, _, _}
      refute_received {^unproven, _}

      serve_headers(w.a, w.blocks)
      assert heights(w, 101) == [101]
      Fleet.notify(live, log(w, 106))
      assert heights(w, 106) == [106]
      assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
      Rpc.close!(w.wire)
    end
  end

  test "a chain without proof is settled once, not for every block", %{chain: chain} do
    w =
      open(chain, ["a", "b"], blocks(decoys(101..140), last: 141, unverifiable: true), head: 140)

    live = drop(w)

    Fleet.notify(live, log(w, 141))
    assert heights(w, 141) == [141]
    assert length(asked(w.a, "eth_getBlockByNumber")) == 0
    assert length(asked(w.a, "eth_getBlockByHash")) == 1
    Rpc.close!(w.wire)
  end

  test "a stream continues where its source doesn't serve the newest header", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b", "c"], sparse())

    newest_refused = fn %{"params" => [number | _]} = request ->
      if decode(number) == 105,
        do: {:error, -32_601, "the method eth_getBlockByNumber does not exist"},
        else: header(w.blocks, request)
    end

    Fleet.script(w.c, "eth_getBlockByNumber", [], {:respond, newest_refused})
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getLogs")
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  test "a stream continues where its source's request budget is spent", %{chain: chain} do
    unproven = listen()
    # Enough for the head, block 100 and the logs.
    spent = %{request_budget: %{requests_per_second: 0.01, burst: 3}}
    w = open(chain, ["a", "b", "c"], sparse(), c: spent)
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    assert asked?(w.c, "eth_getLogs")

    refute asked?(w.b, "eth_getLogs")
    assert_receive {^unproven, %{chain_id: ^chain, reason: :header}}
    Rpc.close!(w.wire)
  end

  test "a source without the newest block gives way to another at once", %{chain: chain} do
    w = open(chain, ["a", "b", "c"], every_block())
    serve_headers(w.c, Map.delete(w.blocks, 105))
    started = System.monotonic_time(:millisecond)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert System.monotonic_time(:millisecond) - started < 3_000
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "a provider with a request budget is never asked for proof", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b"], sparse(), provider: small_budget())
    live = drop(w)

    assert heights(w, 101) == [101]
    Fleet.notify(live, log(w, 106))
    assert heights(w, 106) == [106]
    refute asked?(w.b, "eth_getBlockReceipts")
    assert_receive {^unproven, %{chain_id: ^chain, reason: :no_provider}}
    Rpc.close!(w.wire)
  end

  test "another provider proves the logs of a source with a request budget", %{chain: chain} do
    w =
      open(chain, ["a", "b", "c"], every_block(),
        c: %{request_budget: %{requests_per_second: 1, burst: 40}}
      )

    serve_logs(w.c, w.blocks, 102)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert asked?(w.c, "eth_getLogs")
    Rpc.close!(w.wire)
  end

  test "a source whose headers don't verify gives way where another's do", %{chain: chain} do
    unproven = listen()
    w = open(chain, ["a", "b", "c"], every_block())
    broken = blocks(Map.new(100..106, &{&1, [@log]}), unverifiable: true)
    serve_headers(w.c, broken)
    serve_logs(w.c, broken, 102)
    drop(w)

    assert heights(w, 105) == Enum.to_list(101..105)
    assert asked?(w.c, "eth_getLogs")
    refute_received {^unproven, _}
    Rpc.close!(w.wire)
  end

  defp every_block, do: blocks(Map.new(100..106, &{&1, [@log]}))

  # 102 to 105 hold no matching log, and only their receipts can show it.
  defp sparse, do: blocks(Map.put(decoys(102..105), 101, [@log]))

  defp decoys(range, data \\ ""),
    do: Map.new(range, &{&1, [{@watched, @unwanted, "0x" <> data}, {@other, @wanted}]})

  defp peak_response_bytes(peak) do
    peak = max(peak, UpstreamAdmission.stats().response_bytes)

    receive do
      :stop -> peak
    after
      0 -> peak_response_bytes(peak)
    end
  end

  defp blocks(logs, opts \\ []) do
    last = Keyword.get(opts, :last, 106)
    ProvenChain.build(90..last, Map.merge(%{100 => [@log], last => [@log]}, logs), opts)
  end

  defp open(chain, names, blocks, opts \\ []) do
    fleets = Map.new(names, &{&1, Fleet.start!(self(), "#{&1}-#{chain}")})

    on_exit(fn ->
      for {_, fleet} <- fleets do
        monitor = Process.monitor(fleet.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      end
    end)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        block_time_ms: 1_000,
        websocket: %{subscribe_new_heads: false, new_heads_timeout_ms: 30_000},
        providers: []
      })

    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    for {name, priority} <- Enum.with_index(names, 1) do
      fleet = fleets[name]
      Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain)})
      new_id = fn _request -> {:answer, hex(System.unique_integer([:positive]))} end
      Fleet.script(fleet, "eth_subscribe", [], {:respond, new_id})
      Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(Keyword.get(opts, :head, 105))})
      serve_headers(fleet, blocks)
      serve_logs(fleet, blocks, blocks |> Map.keys() |> Enum.max())
      serve_receipts(fleet, blocks)

      config =
        Map.merge(
          %{
            id: fleet.name,
            url: fleet.url,
            ws_url: if(name != "c", do: fleet.ws_url),
            priority: priority,
            background_observations: false
          },
          opts
          |> Keyword.get(:provider, %{})
          |> Map.merge(if name == "c", do: opts[:c] || %{}, else: %{})
        )

      :ok = ConfigStore.register_provider_runtime("public", chain, config)
      :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)
      if name != "c", do: await_connected(chain, fleet)
    end

    wire = connect(chain)
    filter = %{"address" => @watched, "topics" => [@wanted]}
    Rpc.send!(wire, "eth_subscribe", ["logs", filter])
    assert %{"result" => subscription} = frame(wire)

    w = %{
      wire: wire,
      subscription: subscription,
      blocks: blocks,
      a: fleets["a"],
      b: fleets["b"],
      c: fleets["c"]
    }

    source = upstream_subscription(w.a)
    Fleet.notify(source, log(w, 100))
    assert heights(w, 100) == [100]
    Map.put(w, :source, source)
  end

  defp connect(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")

    on_exit(fn ->
      monitor = Process.monitor(wire.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    wire
  end

  # Another filter: for the topics given, or for a number, one that selects the same logs.
  defp subscribe_beside(w, n) when is_integer(n),
    do: subscribe_beside(w, [@wanted, "0x" <> String.pad_leading("#{n}", 64, "0")])

  defp subscribe_beside(w, topics) do
    filter = %{"address" => @watched, "topics" => [topics]}
    Rpc.send!(w.wire, "eth_subscribe", ["logs", filter])
    assert %{"result" => subscription} = frame(w.wire)
    delivered = Enum.find(w.blocks[100].rows, &(hd(&1["topics"]) in topics))
    Fleet.notify(upstream_subscription(w.a), delivered)
    assert %{"params" => %{"subscription" => ^subscription}} = frame(w.wire)
    subscription
  end

  defp await_connected(chain, fleet) do
    Eventually.assert_eventually(fn ->
      status =
        "public"
        |> Catalog.lookup_instance_id(chain, fleet.name)
        |> InstanceSubscriptionManager.get_status()

      match?(%{connection_state: %{status: :connected}}, status)
    end)
  end

  defp drop(w) do
    send(w.source.connection, {:fixture_disconnect, 1013, "going away"})
    upstream_subscription(w.b)
  end

  defp small_budget, do: %{request_budget: %{requests_per_second: 1, burst: 40}}

  # The same chain but for one block, which has the same parent and holds no logs.
  defp side_branch(blocks, number) do
    logs = Map.new(Enum.to_list(100..106) -- [number], &{&1, [@log]})
    Map.put(blocks, number, ProvenChain.build(90..106, logs)[number])
  end

  defp serve_headers(fleet, blocks) do
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, &header(blocks, &1)})
    Fleet.script(fleet, "eth_getBlockByHash", [], {:respond, &header_by_hash(blocks, &1)})
  end

  # Rows up to `top`, and by block hash up to `:by_hash`, or refused when that is nil.
  defp serve_logs(fleet, blocks, top, opts \\ []) do
    by_hash = Keyword.get(opts, :by_hash, top)

    answer = fn
      %{"params" => [%{"blockHash" => hash}]} ->
        {number, block} = Enum.find(blocks, fn {_, block} -> block.header["hash"] == hash end)

        cond do
          is_nil(by_hash) -> {:error, -32_602, "blockHash is not supported"}
          number > by_hash -> {:error, -32_000, "unknown block"}
          true -> {:answer, watched(block)}
        end

      %{"params" => [%{"fromBlock" => from, "toBlock" => to}]} ->
        {:answer,
         Enum.flat_map(decode(from)..decode(to)//1, fn number ->
           if number <= top, do: watched(blocks[number]), else: []
         end)}
    end

    Fleet.script(fleet, "eth_getLogs", [], {:respond, answer})
  end

  defp watched(block),
    do: Enum.filter(block.rows, &(&1["address"] == @watched and &1["topics"] == [@wanted]))

  # Judges an answer from `fleet` to the logs of 101 to `to`.
  defp check(fleet, chain, logs, to) do
    {:ok, channel} = TransportRegistry.get_channel("public", chain, fleet.name, :http, [])
    plan = GapFiller.Plan.new("public", chain, channel, self(), 10_000)
    filter = %{"address" => @watched, "topics" => [@wanted]}
    LogCoverage.check(plan, LogCoverage.new(), filter, logs, 101, to, System.os_time(:second))
  end

  defp down(fleet) do
    for method <- ~w(eth_getBlockByNumber eth_getBlockByHash eth_getBlockReceipts eth_getLogs),
        do: Fleet.script(fleet, method, [], {:status, 503, [], "down"})
  end

  # Passes each answer with a header or receipts through `change`.
  defp slow_down(fleet, blocks, change) do
    {:respond, receipts} = receipts_by_hash(blocks)

    for {method, answer} <- [
          {"eth_getBlockByNumber", &header(blocks, &1)},
          {"eth_getBlockByHash", &header_by_hash(blocks, &1)},
          {"eth_getBlockReceipts", receipts}
        ],
        do: Fleet.script(fleet, method, [], {:respond, &change.(answer.(&1))})
  end

  defp serve_receipts(fleet, blocks, first \\ []),
    do: Fleet.script(fleet, "eth_getBlockReceipts", first, receipts_by_hash(blocks))

  defp receipts_by_hash(blocks) do
    by_hash = Map.new(blocks, fn {_, block} -> {block.header["hash"], block.receipts} end)
    {:respond, fn %{"params" => [hash]} -> {:answer, by_hash[hash]} end}
  end

  defp header(blocks, %{"params" => [number | _]}) do
    block = blocks[decode(number)]
    {:answer, block && block.header}
  end

  defp header_by_hash(blocks, %{"params" => [hash | _]}) do
    {:answer, Enum.find_value(blocks, fn {_, %{header: h}} -> if h["hash"] == hash, do: h end)}
  end

  defp log(w, number), do: Enum.find(w.blocks[number].rows, &(&1["topics"] == [@wanted]))

  defp upstream_subscription(%{pid: pid}) do
    assert_receive {:fleet, ^pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = call},
                   10_000

    call
  end

  defp asked(fleet, method),
    do: Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == method))

  defp asked?(fleet, method), do: asked(fleet, method) != []

  defp await_asked(fleet, method, count \\ 1),
    do: Eventually.assert_eventually(fn -> length(asked(fleet, method)) >= count end)

  defp assert_closed(w) do
    ref = w.wire.reference
    assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1011, _}}}, 40_000
    refute_received {:rpc_frame, ^ref, _}
  end

  defp heights(w, last, wait_ms \\ 10_000) do
    subscription = w.subscription

    assert %{"params" => %{"subscription" => ^subscription, "result" => log}} =
             frame(w.wire, wait_ms)

    case decode(log["blockNumber"]) do
      ^last -> [last]
      earlier -> [earlier | heights(w, last, wait_ms)]
    end
  end

  defp hash(w), do: frame(w.wire)["params"]["result"]["blockHash"]

  defp frame(%{reference: ref}, wait_ms \\ 10_000) do
    receive do
      {:rpc_frame, ^ref, {:text, raw}} -> Jason.decode!(raw)
      {:rpc_disconnect, ^ref, reason} -> flunk("subscription disconnected: #{inspect(reason)}")
    after
      wait_ms -> flunk("no subscription frame")
    end
  end

  defp listen(event \\ [:lasso, :subs, :replay, :unproven]) do
    ref = make_ref()
    owner = self()

    :telemetry.attach(
      ref,
      event,
      fn _event, _count, metadata, _ -> send(owner, {ref, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  defp hex(number), do: "0x" <> String.downcase(Integer.to_string(number, 16))
  defp decode("0x" <> number), do: String.to_integer(number, 16)
end
