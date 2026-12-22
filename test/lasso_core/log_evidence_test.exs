defmodule LassoCore.LogEvidenceTest do
  @moduledoc """
  Coverage and verdict vectors for `LassoCore.LogEvidence`, judged against a real Arbitrum
  block verified through `Lasso.RPC.LogProof`.
  """
  use ExUnit.Case, async: true

  alias Lasso.RPC.LogProof, as: Shell
  alias LassoCore.LogEvidence

  @path Path.expand("log_proof/arbitrum_535543687.json.gz", __DIR__)
  @other_path Path.expand("log_proof/arbitrum_535535424.json.gz", __DIR__)
  @external_resource @path
  @external_resource @other_path

  @wanted "0xe844701934d9c6085b292e428f41b911cc0b3872"
  @fork "0x" <> String.duplicate("03", 32)
  @some_hash "0x" <> String.duplicate("02", 32)

  setup_all do
    fixture = load(@path)
    {:verified, block} = Shell.verify_block(fixture["header"], fixture["receipts"])
    {:verified, header} = Shell.verify_header(fixture["header"])
    other = load(@other_path)
    {:verified, other_block} = Shell.verify_block(other["header"], other["receipts"])
    {:verified, other_header} = Shell.verify_header(other["header"])
    logs = Enum.filter(fixture["logs"], &(String.downcase(&1["address"]) == @wanted))
    number = block.number

    %{
      block: block,
      header: header,
      other_block: other_block,
      other_header: other_header,
      logs: logs,
      number: number,
      filter: %{"address" => @wanted, "fromBlock" => hex(number), "toBlock" => hex(number)}
    }
  end

  describe "coverage/1" do
    test "names a block hash, a single block and a two-block range", %{block: block} do
      hash = "0x" <> Base.encode16(block.hash, case: :lower)
      hash_bytes = block.hash

      assert {:covered, [{:hash, ^hash_bytes}], _} =
               LogEvidence.coverage([%{"blockHash" => hash}])

      assert {:covered, [{:number, 500}], _} =
               LogEvidence.coverage([%{"fromBlock" => "0x1f4", "toBlock" => "0x1f4"}])

      assert {:covered, [{:number, 499}, {:number, 500}], _} =
               LogEvidence.coverage([%{"fromBlock" => "0x1f3", "toBlock" => "0x1f4"}])

      assert {:covered, [{:number, 500}], _} =
               LogEvidence.coverage([%{"fromBlock" => "0x01f4", "toBlock" => "0x1F4"}])
    end

    for {label, filter, reason} <- [
          {"wide range", %{"fromBlock" => "0x1f0", "toBlock" => "0x1f4"}, :span_too_wide},
          {"moving bound", %{"fromBlock" => "0x1f4", "toBlock" => "latest"}, :moving_bound},
          {"filter without bounds", %{}, :moving_bound},
          {"reversed range", %{"fromBlock" => "0x1f5", "toBlock" => "0x1f4"}, :invalid_range},
          {"case-folded key", %{"blockhash" => @some_hash}, :unsupported_filter},
          {"empty topic alternative",
           %{"fromBlock" => "0x1f4", "toBlock" => "0x1f4", "topics" => [[]]}, :ambiguous_filter},
          {"hash with a bound", %{"blockHash" => @some_hash, "fromBlock" => "0x1"},
           :ambiguous_filter}
        ] do
      test "leaves a #{label} unverified" do
        assert {:uncovered, unquote(reason)} =
                 LogEvidence.coverage([unquote(Macro.escape(filter))])
      end
    end

    test "leaves params that are not one filter unverified" do
      assert {:uncovered, :unsupported_filter} = LogEvidence.coverage([])
      assert {:uncovered, :unsupported_filter} = LogEvidence.coverage(["0x1"])
    end
  end

  describe "judge/4" do
    test "matches an honest answer and contradicts an omitted log", ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}

      assert :matched = LogEvidence.judge([selector], evidence, ctx.filter, ctx.logs)

      assert {:contradicted, :missing} =
               LogEvidence.judge([selector], evidence, ctx.filter, Enum.drop(ctx.logs, 1))

      assert {:contradicted, :missing} = LogEvidence.judge([selector], evidence, ctx.filter, [])
    end

    test "a requested block hash binds an empty answer at any height", ctx do
      selector = {:hash, ctx.block.hash}
      filter = %{"address" => @wanted, "blockHash" => "0x" <> Base.encode16(ctx.block.hash)}
      evidence = %{selector => {:verified, ctx.block}}

      assert {:contradicted, :missing} =
               LogEvidence.judge([selector], evidence, filter, [])
    end

    test "evidence for another block is never used", ctx do
      number = {:number, ctx.number}
      hash = {:hash, ctx.block.hash}

      for {selector, evidence} <- [
            {number, {:verified, ctx.other_block}},
            {number, {:ruled_out, ctx.other_header}},
            {hash, {:verified, ctx.other_block}}
          ] do
        assert {:unverified, :evidence_mismatch} =
                 LogEvidence.judge([selector], %{selector => evidence}, ctx.filter, [])
      end
    end

    test "rows from another block at a requested height are a possible fork", ctx do
      selector = {:number, ctx.number}
      forked = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))
      evidence = %{selector => {:verified, ctx.block}}

      assert {:unverified, :different_block} =
               LogEvidence.judge([selector], evidence, ctx.filter, forked)
    end

    test "a row outside the requested blocks contradicts", ctx do
      selector = {:number, ctx.number}
      stray = Map.put(hd(ctx.logs), "blockNumber", hex(ctx.number + 1))
      evidence = %{selector => {:verified, ctx.block}}

      assert {:contradicted, :extra} =
               LogEvidence.judge([selector], evidence, ctx.filter, ctx.logs ++ [stray])
    end

    test "a header whose bloom rules the filter out settles only an empty answer", ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:ruled_out, ctx.header}}

      assert :matched = LogEvidence.judge([selector], evidence, ctx.filter, [])

      assert {:unverified, :bloom_only} =
               LogEvidence.judge([selector], evidence, ctx.filter, ctx.logs)
    end

    test "rows past the block's receipts are unverified, an extra row within them convicts",
         ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}
      last = List.last(ctx.logs)
      within = Map.put(last, "logIndex", hex(10_000))
      past = Map.put(within, "transactionIndex", hex(ctx.block.receipts))
      data = "0x" <> String.duplicate("ff", 32)
      altered = List.update_at(ctx.logs, 0, &Map.put(&1, "data", data))
      judge = &LogEvidence.judge([selector], evidence, ctx.filter, &1)

      assert {:unverified, :beyond_receipts} = judge.(ctx.logs ++ [past])
      assert {:contradicted, :extra} = judge.(ctx.logs ++ [within])
      assert {:contradicted, :altered} = judge.(altered ++ [past])
    end

    test "missing or failed evidence leaves the answer unverified", ctx do
      first = {:number, ctx.number}
      second = {:number, ctx.number + 1}
      filter = %{ctx.filter | "toBlock" => hex(ctx.number + 1)}
      verified = {:verified, ctx.block}

      assert {:unverified, :evidence_late} =
               LogEvidence.judge([first, second], %{first => verified}, filter, ctx.logs)

      failed = %{first => verified, second => {:unverified, :evidence_error}}

      assert {:unverified, :evidence_error} =
               LogEvidence.judge([first, second], failed, filter, ctx.logs)
    end

    test "an unreadable row never hides that the rows name another block", ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}
      [first | rest] = ctx.logs
      odd = Map.put(first, "data", "0xz")
      judge = &LogEvidence.judge([selector], evidence, ctx.filter, &1)

      assert {:unverified, :malformed_answer} = judge.([odd | rest])

      fork = Enum.map([odd | rest], &Map.put(&1, "blockHash", @fork))
      assert {:unverified, :different_block} = judge.(fork)
    end

    test "receipts that name no transaction leave the rows' names unjudged", ctx do
      %{number: number, filter: filter, logs: logs} = ctx
      fixture = load(@path)
      receipts = Enum.map(fixture["receipts"], &Map.delete(&1, "transactionHash"))
      {:verified, block} = Shell.verify_block(fixture["header"], receipts)
      evidence = %{{:number, number} => {:verified, block}}

      assert :matched = LogEvidence.judge([{:number, number}], evidence, filter, logs)
    end

    test "rows naming another transaction are neither proven nor convicted", ctx do
      %{block: block, logs: logs, number: number, filter: filter} = ctx
      evidence = %{{:number, number} => {:verified, block}}
      renamed = List.update_at(logs, -1, &Map.put(&1, "transactionHash", @some_hash))

      assert {:unverified, :transaction_hash_mismatch} =
               LogEvidence.judge([{:number, number}], evidence, filter, renamed)
    end
  end

  describe "to_confirm/5" do
    test "names a block whose evidence rows naming another block dispute", ctx do
      selector = {:number, ctx.number}
      forked = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))
      evidence = %{selector => {:verified, ctx.block}}
      hash = ctx.block.hash
      verdict = {:unverified, :different_block}
      confirm = &LogEvidence.to_confirm(verdict, [selector], &1, ctx.filter, &2)

      assert [{^selector, ^hash}] = confirm.(evidence, forked)
      assert [] = confirm.(evidence, ctx.logs)
      assert [] = confirm.(%{}, forked)

      by_hash = {:hash, hash}
      by_hash_evidence = %{by_hash => {:verified, ctx.block}}

      assert [] =
               LogEvidence.to_confirm(verdict, [by_hash], by_hash_evidence, ctx.filter, forked)
    end

    test "names a numbered block the answer left empty where the evidence selects a log", ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}
      hash = ctx.block.hash
      absent = %{ctx.filter | "address" => "0x" <> String.duplicate("cc", 20)}
      verdict = {:contradicted, :missing}
      confirm = &LogEvidence.to_confirm(verdict, [selector], &1, &2, &3)

      assert [{^selector, ^hash}] = confirm.(evidence, ctx.filter, [])
      assert [] = confirm.(evidence, ctx.filter, Enum.drop(ctx.logs, 1))
      assert [] = confirm.(evidence, absent, [])
      assert [] = confirm.(%{selector => {:ruled_out, ctx.header}}, ctx.filter, [])

      for other <- [:matched, {:contradicted, :altered}, {:unverified, :evidence_late}] do
        assert [] = LogEvidence.to_confirm(other, [selector], evidence, ctx.filter, [])
      end

      by_hash = {:hash, hash}
      by_hash_evidence = %{by_hash => {:verified, ctx.block}}

      assert [] =
               LogEvidence.to_confirm(verdict, [by_hash], by_hash_evidence, ctx.filter, [])
    end
  end

  test "confirmed/2 refuses only when every fresh header names the evidence's hash" do
    missing = {:contradicted, :missing}
    fork = {:unverified, :different_block}

    assert ^missing = LogEvidence.confirmed(missing, [:same, :same])
    assert {:contradicted, :different_block} = LogEvidence.confirmed(fork, [:same])

    for verdict <- [missing, fork] do
      assert {:unverified, :sources_disagree} = LogEvidence.confirmed(verdict, [:same, :other])
      assert {:unverified, :sources_disagree} = LogEvidence.confirmed(verdict, [:none, :other])
      assert {:unverified, :unconfirmed} = LogEvidence.confirmed(verdict, [:same, :none])
    end
  end

  describe "source_order/3" do
    @now 1_000_000_000
    @stale @now - 300_000_001
    @old @now - 3_600_000_001

    for {label, routes, expected} <- [
          {"unknown independent routes in request order, the answering one last",
           [{"b", nil}, {"c", nil}, {"a", nil}], ~w(b c a)},
          {"a quick independent route before the answering one",
           [{"b", {60, @now}}, {"a", {20, @now}}], ~w(b a)},
          {"an unknown answering route before a slow independent one",
           [{"b", {700, @now}}, {"a", nil}], ~w(a b)},
          {"a quick third before a slow second",
           [{"b", {700, @now}}, {"c", {40, @now}}, {"a", nil}], ~w(c a b)},
          {"the fastest known route when no independent one is quick",
           [{"b", {900, @now}}, {"c", {400, @now}}, {"a", {600, @now}}], ~w(c a b)},
          {"a slow time older than five minutes as unknown", [{"b", {700, @stale}}, {"a", nil}],
           ~w(b a)},
          {"a quick time older than five minutes as still quick",
           [{"b", nil}, {"c", {60, @stale}}, {"a", nil}], ~w(c b a)},
          {"a quick time older than an hour as unknown",
           [{"b", nil}, {"c", {60, @old}}, {"a", nil}], ~w(b c a)},
          {"a route at 200 ms as quick", [{"b", {200, @now}}, {"a", nil}], ~w(b a)},
          {"a quicker answering route before one at 250 ms",
           [{"b", {250, @now}}, {"a", {50, @now}}], ~w(a b)},
          {"routes within twice the quickest one's time in request order",
           [{"b", {160, @now}}, {"c", {80, @now}}, {"a", nil}], ~w(b c a)},
          {"a quick route over twice the quickest one's time after it, before an unknown one",
           [{"b", {180, @now}}, {"d", nil}, {"e", {240, @now}}, {"c", {80, @now}}, {"a", nil}],
           ~w(c b d a e)},
          {"routes under 50 ms in request order",
           [{"b", {50, @now}}, {"c", {4, @now}}, {"a", nil}], ~w(b c a)},
          {"a known quick route before an unknown one",
           [{"b", nil}, {"c", {40, @now}}, {"a", nil}], ~w(c b a)},
          {"a failed route after a slow one",
           [{"b", {:failed, @now}}, {"c", {1_900, @now}}, {"a", nil}], ~w(a c b)},
          {"a failed answering route last", [{"b", {700, @now}}, {"a", {:failed, @now}}],
           ~w(b a)},
          {"a failure older than five minutes as unknown", [{"b", {:failed, @stale}}, {"a", nil}],
           ~w(b a)},
          {"a lapsed route after a slow one",
           [{"b", {:lapsed, @now}}, {"c", {1_900, @now}}, {"a", nil}], ~w(a c b)},
          {"a lapse older than 30 s as unknown",
           [{"b", {:lapsed, @now - 30_000_001}}, {"c", {700, @now}}, {"a", nil}], ~w(b a c)}
        ] do
      test "puts #{label}" do
        assert LogEvidence.source_order(unquote(Macro.escape(routes)), "a", @now) ==
                 unquote(expected)
      end
    end
  end

  describe "speed/3" do
    for {label, evidence, receipts, ms, expected} <- [
          {"a whole block's time", {:verified, %{}}, true, 20, 20},
          {"a slow whole block's time", {:verified, %{}}, true, 700, 700},
          {"no time for a quick header alone", {:header, %{}}, false, 20, nil},
          {"a slow header's time", {:header, %{}}, false, 700, 700},
          {"a header's time over 200 ms", {:header, %{}}, false, 250, 250},
          {"no time for a held block read quickly", {:verified, %{}}, false, 20, nil},
          {"no time for a quick route out of time", {:unverified, :evidence_late}, false, 20,
           nil},
          {"no time for a quick null", {:unverified, :evidence_unavailable}, false, 20, nil},
          {"a failure for an error answer", {:unverified, :evidence_error}, true, 20, :failed},
          {"a failure for an unreadable answer", {:unverified, :unreadable_evidence}, false, 20,
           :failed},
          {"a failure for a header of another block", {:unverified, :evidence_mismatch}, false,
           20, :failed},
          {"a failure for a header that does not hash to itself",
           {:unverified, :header_hash_mismatch}, false, 20, :failed},
          {"a failure for receipts that do not rebuild the root",
           {:unverified, :receipts_root_mismatch}, true, 20, :failed},
          {"nothing for a local refusal, however slow", {:unverified, :evidence_busy}, true,
           1_900, nil},
          {"nothing for a crashed read", {:unverified, :evidence_failed}, true, 1_900, nil},
          {"no failure for a format Lasso cannot read", {:unverified, :unknown_receipt_type},
           true, 20, nil}
        ] do
      test "keeps #{label}" do
        assert LogEvidence.speed(
                 unquote(Macro.escape(evidence)),
                 unquote(receipts),
                 unquote(ms)
               ) == unquote(expected)
      end
    end
  end

  describe "kept_time/3" do
    @now 1_000_000_000
    @old @now - 3_600_000_001

    for {label, reads, expected} <- [
          {"a first slow time as it is", [700], 700},
          {"a quick route quick after one slow read", [20, 847], 50},
          {"a slow route slow after one lucky read", [300, 19], 159},
          {"a really slow route slow after a few reads", [20, 900, 900, 900, 900], 400},
          {"a route kept at 0 ms slow after a few slow reads", [0, 900, 900, 900, 900], 400},
          {"a route quicker after a run of quick reads", [700, 20, 20, 20], 105},
          {"a first failure as failed", [:failed], :failed},
          {"a timed route's failure as a lapse", [20, :failed], :lapsed},
          {"a slow route's failure as a lapse", [700, :failed], :lapsed},
          {"failures at once as one lapse", [20, :failed, :failed], :lapsed},
          {"a time after a failure as it is", [:failed, 700], 700},
          {"a time after a lapse as it is", [20, :failed, 700], 700}
        ] do
      test "keeps #{label}" do
        kept =
          Enum.reduce(unquote(reads), nil, fn ms, last ->
            {LogEvidence.kept_time(last, ms, @now), @now}
          end)

        assert elem(kept, 0) == unquote(expected)
      end
    end

    test "keeps a read as it is once a quick time is an hour old or a slow one five minutes" do
      stale = @now - 300_000_001
      assert LogEvidence.kept_time({20, stale}, 847, @now) == 50
      assert LogEvidence.kept_time({20, @old}, 847, @now) == 847
      assert LogEvidence.kept_time({700, stale}, 20, @now) == 20
    end

    test "keeps a failure after a lapse's 30 s as failed" do
      assert LogEvidence.kept_time({:lapsed, @now - 30_000_000}, :failed, @now) == :lapsed
      assert LogEvidence.kept_time({:lapsed, @now - 30_000_001}, :failed, @now) == :failed
    end
  end

  test "vouched/3 keeps what a header said of a hash for five seconds" do
    now = 1_000_000_000
    assert LogEvidence.vouched({"h", :other, now - 5_000_000}, "h", now) == :other
    assert LogEvidence.vouched({"h", :none, now}, "h", now) == :none
    assert LogEvidence.vouched({"h", :same, now - 5_000_001}, "h", now) == nil
    assert LogEvidence.vouched({"h", :same, now}, "other", now) == nil
    assert LogEvidence.vouched(nil, "h", now) == nil
  end

  test "spare?/2 reads a second route unless every route's last read failed" do
    now = 1_000_000_000
    stale = now - 300_000_001
    assert LogEvidence.spare?([{"b", {:failed, now}}, {"a", nil}], now)
    assert LogEvidence.spare?([{"b", {:failed, now}}, {"a", {:failed, stale}}], now)
    assert LogEvidence.spare?([{"b", {:failed, now}}, {"a", {700, now}}], now)
    refute LogEvidence.spare?([{"b", {:failed, now}}, {"a", {:failed, now}}], now)
    refute LogEvidence.spare?([{"b", {:lapsed, now}}, {"a", {:failed, now}}], now)
    assert LogEvidence.spare?([{"b", {:lapsed, now - 30_000_001}}, {"a", {:failed, now}}], now)
  end

  test "settled?/2 waits for every requested block", ctx do
    first = {:number, ctx.number}
    second = {:number, ctx.number + 1}
    verified = {:verified, ctx.block}

    refute LogEvidence.settled?([first, second], %{first => verified})

    assert LogEvidence.settled?([first, second], %{
             first => verified,
             second => {:unverified, :evidence_error}
           })
  end

  test "finding/5 names whose evidence a verdict rests on and the blocks it checked", ctx do
    first = {:number, ctx.number}
    second = {:number, ctx.number + 1}
    evidence = %{first => {:verified, ctx.block}, second => {:unverified, :evidence_late}}
    sources = %{first => :b, second => :c}

    assert LogEvidence.finding(:matched, [first, second], evidence, sources, :a) ==
             %{verdict: :matched, basis: :independent, blocks: [ctx.block.hash]}

    assert %{basis: :same_source} =
             LogEvidence.finding(:matched, [first, second], evidence, sources, :c)

    ruled_out = %{first => {:ruled_out, ctx.header}}

    assert %{basis: :none, blocks: [hash]} =
             LogEvidence.finding(:matched, [first], ruled_out, %{}, :a)

    assert hash == ctx.header.hash
  end

  test "facts/1 reports a match as verified only with whose headers it rests on" do
    hash = <<1::256>>

    for basis <- [:independent, :same_source] do
      assert LogEvidence.facts(%{verdict: :matched, basis: basis, blocks: [hash]}) ==
               %{completeness: :verified, log_contents: :verified, basis: basis, blocks: [hash]}
    end

    assert %{completeness: :unverified, log_contents: :unverified, basis: :none} =
             LogEvidence.facts(%{verdict: :matched, basis: :none, blocks: []})

    for verdict <- [{:unverified, :evidence_late}, {:contradicted, :missing}] do
      assert %{completeness: :unverified, log_contents: :unverified, basis: :independent} =
               LogEvidence.facts(%{verdict: verdict, basis: :independent, blocks: [hash]})
    end
  end

  defp load(path), do: path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()
  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
