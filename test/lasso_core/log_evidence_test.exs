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
  @pair_path Path.expand("../fixtures/log_evidence_arbitrum_535545763_pair.json.gz", __DIR__)
  @external_resource @pair_path

  @wanted "0xe844701934d9c6085b292e428f41b911cc0b3872"
  @fork "0x" <> String.duplicate("03", 32)
  @some_hash "0x" <> String.duplicate("02", 32)
  @absent "0x" <> String.duplicate("77", 20)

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

    for {label, step} <- [{"after", 1}, {"before", -1}] do
      test "rows its receipts contradict are refused, and a whole omission is left open, beside a block #{label} it whose evidence is missing",
           ctx do
        proven = {:number, ctx.number}
        missing = {:number, ctx.number + unquote(step)}
        selectors = Enum.sort_by([proven, missing], &elem(&1, 1))
        low = ctx.number + min(unquote(step), 0)
        filter = %{ctx.filter | "fromBlock" => hex(low), "toBlock" => hex(low + 1)}

        evidence = %{
          proven => {:verified, ctx.block},
          missing => {:unverified, :evidence_unavailable}
        }

        altered =
          List.update_at(ctx.logs, -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))

        assert {:contradicted, _reason} =
                 LogEvidence.judge(selectors, evidence, filter, altered)

        assert {{:contradicted, _reason}, [^proven]} =
                 LogEvidence.judge_naming(selectors, evidence, filter, altered)

        assert {{:contradicted, :missing}, ^selectors} =
                 LogEvidence.judge_naming(selectors, evidence, filter, [])

        assert {:unverified, :evidence_unavailable} =
                 LogEvidence.judge(selectors, evidence, filter, ctx.logs)

        missing = LogEvidence.judge(selectors, evidence, filter, [])
        assert {:contradicted, :missing} = missing

        assert {:unverified, :omitted} =
                 LogEvidence.omission(missing, selectors, evidence, filter, [])
      end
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

    test "the names receipts give their transactions are never read", ctx do
      %{number: number, filter: filter, logs: logs} = ctx
      fixture = load(@path)

      for name <- [nil, @some_hash] do
        receipts = Enum.map(fixture["receipts"], &Map.put(&1, "transactionHash", name))
        {:verified, block} = Shell.verify_block(fixture["header"], receipts)
        evidence = %{{:number, number} => {:verified, block}}

        assert :matched = LogEvidence.judge([{:number, number}], evidence, filter, logs)
      end
    end

    test "rows are unverified without a usable list of transactions in the header", ctx do
      %{number: number, filter: filter, logs: logs} = ctx
      %{"header" => header, "receipts" => receipts} = load(@path)
      hashes = header["transactions"]
      objects = Enum.map(hashes, &%{"hash" => &1})
      renamed = List.update_at(logs, 0, &Map.put(&1, "transactionHash", @some_hash))
      repeated = List.update_at(logs, 0, &Map.put(&1, :repeated, true))
      past = %{"transactionIndex" => hex(length(receipts)), "logIndex" => hex(10_000)}
      longer = renamed ++ [Map.merge(List.last(logs), past)]
      marked = &Map.put(&1, :repeated, true)

      malformed = [nil, "0x", %{}, objects, List.replace_at(hashes, -1, "0x01")]
      other_length = [[], Enum.drop(hashes, -1), hashes ++ [@some_hash]]

      for list <- malformed ++ other_length do
        header = Map.put(header, "transactions", list)
        {:verified, block} = Shell.verify_block(header, receipts)
        evidence = %{{:number, number} => {:verified, block}}
        judge = &LogEvidence.judge([{:number, number}], evidence, &1, &2)

        assert {:unverified, :transactions_unlisted} = judge.(filter, logs)
        assert {:unverified, :transactions_unlisted} = judge.(filter, renamed)
        assert {:unverified, :malformed_answer} = judge.(filter, repeated)
        assert {:unverified, :beyond_receipts} = judge.(filter, longer)
        unproven? = &LogEvidence.unproven_rows?([{:number, number}], evidence, filter, &1)
        assert Enum.all?([logs, longer, repeated, Enum.map(longer, marked)], unproven?)
        assert {:contradicted, :missing} = judge.(filter, Enum.drop(logs, 1))
        assert :matched = judge.(%{filter | "address" => @absent}, [])
      end
    end

    test "a repeated key is told apart beside a row past the last receipt", ctx do
      %{block: block, number: number, filter: filter, logs: logs} = ctx
      evidence = %{{:number, number} => {:verified, block}}
      past = %{"transactionIndex" => hex(block.receipts), "logIndex" => hex(10_000)}
      rows = logs ++ [Map.merge(List.last(logs), past)]
      repeated = List.update_at(rows, 0, &Map.put(&1, :repeated, true))

      for {rows, expected} <- [{rows, false}, {repeated, true}] do
        assert {:unverified, :beyond_receipts} =
                 LogEvidence.judge([{:number, number}], evidence, filter, rows)

        assert LogEvidence.unproven_rows?([{:number, number}], evidence, filter, rows) == expected
      end
    end

    test "such rows are told apart beside a row only a bloom judges", ctx do
      %{number: number, filter: filter, logs: logs} = ctx
      %{"header" => header, "receipts" => receipts} = load(@path)
      {:verified, unlisted} = Shell.verify_block(Map.delete(header, "transactions"), receipts)
      ruled = %{ctx.header | number: number + 1, hash: <<3::256>>}
      selectors = [{:number, number}, {:number, number + 1}]
      filter = %{filter | "toBlock" => hex(number + 1)}
      hash = "0x" <> Base.encode16(ruled.hash)
      at_ruled = %{"blockNumber" => hex(number + 1), "blockHash" => hash}
      rows = logs ++ [Map.merge(hd(logs), at_ruled)]

      repeated = List.update_at(rows, 0, &Map.put(&1, :repeated, true))

      for {block, rows, expected} <- [
            {unlisted, rows, true},
            {ctx.block, rows, false},
            {ctx.block, repeated, true}
          ] do
        evidence = Map.new(Enum.zip(selectors, [{:verified, block}, {:ruled_out, ruled}]))
        assert {:unverified, :bloom_only} = LogEvidence.judge(selectors, evidence, filter, rows)
        assert LogEvidence.unproven_rows?(selectors, evidence, filter, rows) == expected
      end
    end

    test "rows naming another transaction are neither proven nor convicted", ctx do
      %{block: block, logs: logs, number: number, filter: filter} = ctx
      evidence = %{{:number, number} => {:verified, block}}
      renamed = List.update_at(logs, -1, &Map.put(&1, "transactionHash", @some_hash))

      assert {:unverified, :transaction_hash_mismatch} =
               LogEvidence.judge([{:number, number}], evidence, filter, renamed)
    end

    test "a row that repeated a key is judged on its values, and its marker changes no verdict",
         ctx do
      %{block: block, logs: logs, number: number, filter: filter} = ctx
      selector = {:number, number}
      evidence = %{selector => {:verified, block}}
      marked = fn rows -> List.update_at(rows, -1, &Map.put(&1, :repeated, true)) end
      altered = List.update_at(logs, -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))
      past = %{"transactionIndex" => hex(10_000), "logIndex" => hex(10_000)}
      cases = [logs, altered, Enum.drop(logs, 1), logs ++ [Map.merge(List.last(logs), past)]]

      for rows <- cases do
        unmarked = LogEvidence.judge([selector], evidence, filter, rows)
        repeated = LogEvidence.judge([selector], evidence, filter, marked.(rows))
        expected = if unmarked == :matched, do: {:unverified, :malformed_answer}, else: unmarked
        assert repeated == expected
      end

      assert {:contradicted, :altered} =
               LogEvidence.judge([selector], evidence, filter, marked.(altered))
    end
  end

  describe "omission/5" do
    test "leaves open a numbered block the answer left empty where the evidence selects a log",
         ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}
      absent = %{ctx.filter | "address" => "0x" <> String.duplicate("cc", 20)}
      missing = {:contradicted, :missing}
      omission = &LogEvidence.omission(missing, [selector], &1, &2, &3)

      assert omission.(evidence, ctx.filter, []) == {:unverified, :omitted}

      # Nothing is left open where a row names the block, the filter selects no log there, or only
      # a bloom is in hand.
      assert omission.(evidence, ctx.filter, Enum.drop(ctx.logs, 1)) == missing
      assert omission.(evidence, absent, []) == missing
      assert omission.(%{selector => {:ruled_out, ctx.header}}, ctx.filter, []) == missing
    end

    test "changes no other contradiction, nor rows naming another block", ctx do
      selector = {:number, ctx.number}
      evidence = %{selector => {:verified, ctx.block}}
      forked = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))
      altered = {:contradicted, :altered}
      other = {:unverified, :different_block}

      assert LogEvidence.omission(altered, [selector], evidence, ctx.filter, []) == altered
      assert LogEvidence.omission(other, [selector], evidence, ctx.filter, forked) == other
    end

    test "lets a contradiction stand beside a row at a height nobody asked for", ctx do
      evidence = {:verified, ctx.block}
      stray = [Map.put(hd(ctx.logs), "blockNumber", hex(ctx.number + 7))]
      number = {:number, ctx.number}
      next = {:hash, <<1::256>>}
      missing = {:contradicted, :missing}
      filter = %{ctx.filter | "toBlock" => hex(ctx.number + 1)}
      omission = &LogEvidence.omission(missing, &1, &2, filter, &3)

      assert omission.([number], %{number => evidence}, stray) == missing

      # So does one beside a block judged by hash, though its evidence is not in hand.
      late = %{
        number => evidence,
        {:number, ctx.number + 1} => {:unverified, :evidence_late},
        next => {:unverified, :evidence_late}
      }

      asked = [Map.put(hd(stray), "blockNumber", hex(ctx.number + 1))]
      assert omission.([number, next], late, stray) == missing
      assert omission.([number, next], late, asked) == {:unverified, :omitted}

      # A requested height counts as asked for while its evidence is still on the way.
      selectors = [number, {:number, ctx.number + 1}]
      assert omission.(selectors, %{number => evidence}, asked) == {:unverified, :omitted}
      assert omission.(selectors, %{number => evidence}, stray) == missing

      # A row whose number does not read shows no such row.
      unclear = [
        Map.merge(hd(stray), %{"blocknumber" => hex(ctx.number + 8), "blockHash" => @fork})
      ]

      assert omission.([number], %{number => evidence}, unclear) == {:unverified, :omitted}
    end

    test "refuses an empty answer to a request that names its block by hash", ctx do
      selector = {:hash, ctx.block.hash}
      evidence = %{selector => {:verified, ctx.block}}
      missing = {:contradicted, :missing}

      assert LogEvidence.omission(missing, [selector], evidence, ctx.filter, []) == missing
    end
  end

  # Each block of a two-block range in one of six states, in both orders. A block left out whole
  # stays open whatever the other block holds, except a contradiction there.
  @states [
    :matched,
    :contradicted,
    :other_block,
    :omitted,
    :malformed,
    :no_evidence
  ]
  @ranked [
    :contradicted,
    :omitted,
    :other_block,
    :malformed,
    :no_evidence,
    :matched
  ]

  for first <- @states, second <- @states do
    test "a two-block range with the first block #{first} and the second #{second}" do
      [low, high] = pair_blocks()

      states = [{low, unquote(first)}, {high, unquote(second)}]
      selectors = for {{block, _logs}, _state} <- states, do: {:number, block.number}
      filter = %{"fromBlock" => hex(elem(low, 0).number), "toBlock" => hex(elem(high, 0).number)}

      evidence =
        Map.new(states, fn {{block, _logs}, state} ->
          {{:number, block.number},
           if(state == :no_evidence,
             do: {:unverified, :evidence_unavailable},
             else: {:verified, block}
           )}
        end)

      rows = Enum.flat_map(states, fn {{_block, logs}, state} -> rows_in(state, logs) end)

      verdict = LogEvidence.judge(selectors, evidence, filter, rows)
      outcome = LogEvidence.omission(verdict, selectors, evidence, filter, rows)

      if outcome == {:unverified, :different_block},
        do: assert(LogEvidence.named_blocks(selectors, evidence, rows) != [])

      worst =
        Enum.min_by(
          [unquote(first), unquote(second)],
          &Enum.find_index(@ranked, fn s -> s == &1 end)
        )

      assert outcome ==
               %{
                 contradicted: {:contradicted, :altered},
                 omitted: {:unverified, :omitted},
                 other_block: {:unverified, :different_block},
                 malformed: {:unverified, :malformed_answer},
                 no_evidence: {:unverified, :evidence_unavailable},
                 matched: :matched
               }[worst]
    end
  end

  for {height, at} <- [{"first", 0}, {"second", 1}], hash <- [:named, nil] do
    test "a log whose block number does not read is not missing from a range's #{height} block, hash #{hash || "unreadable"}" do
      blocks = [{low, _}, {high, _}] = pair_blocks()
      selectors = [{:number, low.number}, {:number, high.number}]
      filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}

      evidence =
        Map.new(blocks, fn {block, _} -> {{:number, block.number}, {:verified, block}} end)

      {_block, logs} = Enum.at(blocks, unquote(at))
      {other, other_logs} = Enum.at(blocks, 1 - unquote(at))

      unplaced = fn row ->
        row = Map.put(row, "blockNumber", nil)
        if unquote(hash), do: row, else: Map.put(row, "blockHash", nil)
      end

      judge = fn rows ->
        verdict = LogEvidence.judge(selectors, evidence, filter, rows)
        LogEvidence.omission(verdict, selectors, evidence, filter, rows)
      end

      held = {:unverified, :malformed_answer}
      assert judge.(Enum.map(logs, unplaced) ++ other_logs) == held
      assert judge.(List.update_at(logs, 0, unplaced) ++ other_logs) == held

      # A row past the last receipt, which the receipts do not judge, changes nothing.
      past =
        Map.merge(List.last(logs), %{"transactionIndex" => hex(9_999), "logIndex" => hex(9_999)})

      assert judge.(List.update_at(logs, 0, unplaced) ++ [past] ++ other_logs) == held

      # A row that reads and is wrong still refuses the answer.
      altered = &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32))
      rows = logs |> List.update_at(0, unplaced) |> List.update_at(-1, altered)
      assert {:contradicted, _} = judge.(rows ++ other_logs)

      # A row that names one block does not stand for the other's missing logs.
      if unquote(hash) do
        assert judge.(Enum.map(logs, unplaced)) == {:unverified, :omitted}
      end

      # The same holds while the other block's evidence is missing.
      evidence = Map.put(evidence, {:number, other.number}, {:unverified, :evidence_late})

      assert {:unverified, :malformed_answer} =
               LogEvidence.judge(selectors, evidence, filter, Enum.map(logs, unplaced))
    end
  end

  # Spellings of a row's block number that the proof does not read, or does not take for a row's
  # only one: a block judged alone says no more about such a row than the whole answer does.
  for {label, change} <- [
        {"no number", quote(do: &Map.delete(&1, "blockNumber"))},
        {"an integer number", quote(do: &Map.put(&1, "blockNumber", 1))},
        {"a number that is not hex", quote(do: &Map.put(&1, "blockNumber", "0xzz"))},
        {"a number with no digits", quote(do: &Map.put(&1, "blockNumber", "0x"))},
        {"an uppercase prefix",
         quote(do: &Map.update!(&1, "blockNumber", fn "0x" <> n -> "0X" <> n end))},
        {"a miscased key",
         quote(
           do: &(&1 |> Map.put("blocknumber", &1["blockNumber"]) |> Map.delete("blockNumber"))
         )},
        {"a second, miscased key", quote(do: &Map.put(&1, "blocknumber", &1["blockNumber"]))}
      ],
      hash <- [:named, :unreadable, :other],
      at <- [0, 1] do
    test "a range's block #{at} rows with #{label}, hash #{hash}, are judged as in the whole answer" do
      blocks = [{low, _}, {high, _}] = pair_blocks()
      selectors = [{:number, low.number}, {:number, high.number}]
      filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}

      evidence =
        Map.new(blocks, fn {block, _} -> {{:number, block.number}, {:verified, block}} end)

      hashed =
        case unquote(hash) do
          :named -> & &1
          :unreadable -> &Map.put(&1, "blockHash", nil)
          :other -> &Map.put(&1, "blockHash", @fork)
        end

      change = unquote(change)

      rows =
        blocks
        |> Enum.with_index()
        |> Enum.flat_map(fn {{_block, logs}, i} ->
          if i == unquote(at), do: Enum.map(logs, &(&1 |> change.() |> hashed.())), else: logs
        end)

      # Another hash names another block only beside a number that reads.
      expected =
        if unquote(hash) == :other and unquote(label) == "a second, miscased key",
          do: :different_block,
          else: :malformed_answer

      verdict = LogEvidence.judge(selectors, evidence, filter, rows)
      assert verdict == {:unverified, expected}
      assert LogEvidence.omission(verdict, selectors, evidence, filter, rows) == verdict
    end
  end

  # Every way the exact and the miscased keys can place the logs of one block of a range at that
  # block, at the other, at a fork or nowhere, beside the other block's own logs. A block judged
  # alone calls them missing only when the row can be at the other block alone.
  for at <- [0, 1] do
    test "a range's block #{at} logs that name no single block are judged as in the whole answer" do
      pair = pair_blocks()
      [{low, _}, {high, _}] = pair
      {_here, logs} = Enum.at(pair, unquote(at))
      {there, other_logs} = Enum.at(pair, 1 - unquote(at))
      selectors = [{:number, low.number}, {:number, high.number}]
      filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}
      evidence = Map.new(pair, fn {block, _} -> {{:number, block.number}, {:verified, block}} end)
      late = Map.put(evidence, {:number, there.number}, {:unverified, :evidence_late})

      field = fn name, place ->
        case {name, place} do
          {_name, :none} -> nil
          {"blockHash", :fork} -> @fork
          {_name, :here} -> hd(logs)[name]
          {_name, :there} -> hd(other_logs)[name]
        end
      end

      cases =
        for number <- [:here, :there, :none],
            hash <- [:here, :there, :fork, :none],
            number_alias <- [:absent, :here, :there, :none],
            hash_alias <- [:absent, :here, :there, :fork, :none],
            number == :none or number_alias != :absent or hash_alias != :absent,
            do: {number, hash, number_alias, hash_alias}

      wrong =
        Enum.reject(cases, fn {number, hash, number_alias, hash_alias} ->
          numbers = Enum.reject([number, number_alias], &(&1 == :absent))
          hashes = Enum.reject([hash, hash_alias], &(&1 == :absent))
          by_number? = Enum.all?(numbers, &(&1 == :there)) and :here not in hashes
          by_hash? = Enum.all?(hashes, &(&1 == :there)) and :here not in numbers

          named =
            [
              {"blockNumber", number, "blockNumber"},
              {"blockHash", hash, "blockHash"},
              {"blocknumber", number_alias, "blockNumber"},
              {"blockhash", hash_alias, "blockHash"}
            ]
            |> Enum.reject(fn {_key, place, _name} -> place == :absent end)
            |> Map.new(fn {key, place, name} -> {key, field.(name, place)} end)

          rows = Enum.map(logs, &Map.merge(&1, named)) ++ other_logs

          expected =
            cond do
              hash == :fork and number != :none ->
                {{:unverified, :different_block},
                 {:unverified, if(by_number?, do: :omitted, else: :different_block)}}

              by_number? or by_hash? ->
                {{:contradicted, :missing}, {:unverified, :omitted}}

              true ->
                {{:unverified, :malformed_answer}, {:unverified, :malformed_answer}}
            end

          verdict = LogEvidence.judge(selectors, evidence, filter, rows)
          open = LogEvidence.omission(verdict, selectors, evidence, filter, rows)
          alone = LogEvidence.judge(selectors, late, filter, rows)

          {verdict, open} == expected and match?({:contradicted, _}, alone) == by_number?
        end)

      assert wrong == []
    end
  end

  test "a row that is not an object may be a range's missing log" do
    blocks = [{low, logs}, {high, high_logs}] = pair_blocks()
    selectors = [{:number, low.number}, {:number, high.number}]
    filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}
    evidence = Map.new(blocks, fn {block, _} -> {{:number, block.number}, {:verified, block}} end)

    for row <- [nil, 1, "0x1", []], rows <- [[row | high_logs], [row | tl(logs)] ++ high_logs] do
      verdict = LogEvidence.judge(selectors, evidence, filter, rows)
      assert verdict == {:unverified, :malformed_answer}
      assert LogEvidence.omission(verdict, selectors, evidence, filter, rows) == verdict
    end
  end

  test "block numbers padded with any number of zeros match in a range as in one block" do
    blocks = [{low, _}, {high, _}] = pair_blocks()
    selectors = [{:number, low.number}, {:number, high.number}]
    filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}
    evidence = Map.new(blocks, fn {block, _} -> {{:number, block.number}, {:verified, block}} end)
    pad = fn "0x" <> n -> "0x" <> String.duplicate("0", 70) <> n end
    rows = for {_block, logs} <- blocks, row <- logs, do: Map.update!(row, "blockNumber", pad)

    assert LogEvidence.judge(selectors, evidence, filter, rows) == :matched
  end

  test "a repeated key at one block of a range hides no transaction hash mismatch at the other" do
    [{low, low_logs}, {high, high_logs}] = pair_blocks()
    selectors = [{:number, low.number}, {:number, high.number}]

    evidence = %{
      {:number, low.number} => {:verified, low},
      {:number, high.number} => {:verified, high}
    }

    filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}
    repeated = &Enum.map(&1, fn row -> Map.put(row, :repeated, true) end)
    renamed = &Enum.map(&1, fn row -> Map.put(row, "transactionHash", @some_hash) end)

    for rows <- [
          repeated.(low_logs) ++ renamed.(high_logs),
          renamed.(low_logs) ++ repeated.(high_logs)
        ] do
      assert {:unverified, :transaction_hash_mismatch} =
               LogEvidence.judge(selectors, evidence, filter, rows)
    end
  end

  test "a two-block answer with the second block's logs first is refused, though each block matches" do
    [{low, low_logs}, {high, high_logs}] = pair_blocks()
    selectors = [{:number, low.number}, {:number, high.number}]

    evidence = %{
      {:number, low.number} => {:verified, low},
      {:number, high.number} => {:verified, high}
    }

    filter = %{"fromBlock" => hex(low.number), "toBlock" => hex(high.number)}

    assert :matched = LogEvidence.judge(selectors, evidence, filter, low_logs ++ high_logs)

    assert {:contradicted, :order} =
             LogEvidence.judge(selectors, evidence, filter, high_logs ++ low_logs)
  end

  test "rows naming another block where only the bloom is in hand still name it, beside missing evidence",
       ctx do
    ruled = {:number, ctx.number}
    missing = {:number, ctx.number + 1}
    filter = %{ctx.filter | "toBlock" => hex(ctx.number + 1)}

    evidence = %{
      ruled => {:ruled_out, ctx.header},
      missing => {:unverified, :evidence_unavailable}
    }

    rows = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))

    assert {:unverified, :different_block} =
             LogEvidence.judge([ruled, missing], evidence, filter, rows)
  end

  test "named_blocks/3 lists each numbered block where a row names another hash, with it", ctx do
    selector = {:number, ctx.number}
    next = {:number, ctx.number + 1}
    evidence = %{selector => {:verified, ctx.block}}
    forked = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))
    fork = @fork |> String.trim_leading("0x") |> Base.decode16!(case: :mixed)

    assert [{^selector, ^fork}] = LogEvidence.named_blocks([selector, next], evidence, forked)

    assert [{^selector, ^fork}] =
             LogEvidence.named_blocks([selector], evidence, ctx.logs ++ forked)

    assert [] = LogEvidence.named_blocks([selector], evidence, ctx.logs)
    assert [] = LogEvidence.named_blocks([selector], %{}, forked)
    assert [] = LogEvidence.named_blocks([{:hash, ctx.block.hash}], evidence, forked)
  end

  test "named_blocks/3 leaves out a row that names no single block and has the other's hash" do
    [{first, [log | _]}, {second, [next | _]}] = pair_blocks()
    [n, m] = selectors = [{:number, first.number}, {:number, second.number}]
    evidence = %{n => {:verified, first}, m => {:verified, second}}
    fork = @fork |> String.trim_leading("0x") |> Base.decode16!(case: :mixed)

    forked = Map.put(log, "blockHash", @fork)

    unclear =
      Map.merge(next, %{"blockHash" => log["blockHash"], "blockhash" => next["blockHash"]})

    assert LogEvidence.named_blocks(selectors, evidence, [forked, unclear]) == [{n, fork}]

    # An earlier answer's fork, still among the evidence, is not the range's other block.
    earlier = Map.put(evidence, {:hash, fork}, {:verified, %{first | hash: fork}})
    unclear_fork = Map.put(forked, "blockhash", log["blockHash"])
    assert LogEvidence.named_blocks(selectors, earlier, [unclear_fork]) == [{n, fork}]
  end

  test "unbacked/2 lists the blocks the rows leave out, unless a row names another hash", ctx do
    hash = ctx.block.hash
    n = ctx.number
    forked = Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))

    assert LogEvidence.unbacked([{n, hash}], ctx.logs) == []
    assert LogEvidence.unbacked([{n, hash}], []) == [{n, hash}]
    assert LogEvidence.unbacked([{n, hash}], forked) == :other
    assert LogEvidence.unbacked([{n, hash}], ctx.logs ++ forked) == :other
    assert LogEvidence.unbacked([{n, hash}, {n + 1, hash}], ctx.logs) == [{n + 1, hash}]
  end

  test "unnamed/3 lists each numbered block the answer has no row in, with its evidence's hash",
       ctx do
    selector = {:number, ctx.number}
    next = {:number, ctx.number + 1}
    hash = ctx.block.hash
    evidence = %{selector => {:verified, ctx.block}}

    assert [{^selector, ^hash}, {^next, nil}] =
             LogEvidence.unnamed([selector, next], evidence, [])

    assert [{^next, nil}] = LogEvidence.unnamed([selector, next], evidence, ctx.logs)
    assert [] = LogEvidence.unnamed([{:hash, hash}], %{}, [])
  end

  test "held/2 refuses a known disagreement under :error, and a block left out under either" do
    held = fn reason -> %{verdict: {:unverified, reason}, basis: :independent, blocks: []} end
    disputed = held.(:sources_disagree)

    assert LogEvidence.held(disputed, :error) == :error
    assert LogEvidence.held(disputed, :serve_marked) == :serve_marked
    assert LogEvidence.held(held.(:omitted), :error) == :error
    assert LogEvidence.held(held.(:omitted), :serve_marked) == :error

    for reason <- [
          :evidence_late,
          :evidence_unavailable,
          :unreadable_answer,
          :beyond_receipts,
          :transaction_hash_mismatch,
          :transactions_unlisted,
          :malformed_answer
        ],
        on_dispute <- [:error, :serve_marked] do
      assert LogEvidence.held(held.(reason), on_dispute) == :serve_marked
    end

    assert LogEvidence.on_dispute() in [:error, :serve_marked]
  end

  describe "source_order/3" do
    @now 1_000_000_000

    for {label, routes, expected} <- [
          {"other routes in the given order, the answering one last",
           [{"b", nil}, {"c", nil}, {"a", nil}], ~w(b c a)},
          {"the answering route first in the list still last", [{"a", nil}, {"b", nil}], ~w(b a)},
          {"a route that failed after the answering one", [{"b", @now}, {"c", nil}, {"a", nil}],
           ~w(c a b)},
          {"failed routes last in the given order, the answering one among them",
           [{"a", @now}, {"c", @now - 1}, {"b", nil}], ~w(b a c)},
          {"a failure ten seconds old as failed", [{"b", @now - 10_000_000}, {"a", nil}],
           ~w(a b)},
          {"a failure older than ten seconds as forgotten",
           [{"b", @now - 10_000_001}, {"a", nil}], ~w(b a)}
        ] do
      test "puts #{label}" do
        assert LogEvidence.source_order(unquote(Macro.escape(routes)), "a", @now) ==
                 unquote(expected)
      end
    end
  end

  describe "failed?/2" do
    for {label, evidence, in_time, expected} <- [
          {"a whole block in time is no failure", {:verified, %{}}, true, false},
          {"a header in time is no failure", {:header, %{}}, true, false},
          {"a bloom's header in time is no failure", {:ruled_out, %{}}, true, false},
          {"a whole block after the wait is a failure", {:verified, %{}}, false, true},
          {"reads past the route's time are a failure", {:unverified, :evidence_late}, false,
           true},
          {"an error answer is a failure", {:unverified, :evidence_error}, true, true},
          {"an unreadable answer is a failure", {:unverified, :unreadable_evidence}, true, true},
          {"a header of another block is a failure", {:unverified, :evidence_mismatch}, true,
           true},
          {"a header that does not hash to itself is a failure",
           {:unverified, :header_hash_mismatch}, true, true},
          {"receipts that do not rebuild the root are a failure",
           {:unverified, :receipts_root_mismatch}, true, true},
          {"a block not there yet says nothing", {:unverified, :evidence_unavailable}, true, nil},
          {"a local refusal says nothing", {:unverified, :evidence_busy}, false, nil},
          {"a crashed read says nothing", {:unverified, :evidence_failed}, false, nil},
          {"a format Lasso cannot read says nothing", {:unverified, :unknown_receipt_type}, true,
           nil}
        ] do
      test "finds #{label}" do
        assert LogEvidence.failed?(unquote(Macro.escape(evidence)), unquote(in_time)) ==
                 unquote(expected)
      end
    end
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

  defp pair_blocks do
    for fixture <- load(@pair_path)["blocks"] do
      {:verified, block} = Shell.verify_block(fixture["header"], fixture["receipts"])
      {block, fixture["logs"]}
    end
  end

  defp rows_in(:omitted, _logs), do: []
  defp rows_in(:other_block, logs), do: Enum.map(logs, &Map.put(&1, "blockHash", @fork))
  defp rows_in(:malformed, logs), do: Enum.map(logs, &Map.put(&1, "blockHash", nil))

  defp rows_in(:contradicted, logs),
    do: List.update_at(logs, -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))

  defp rows_in(_state, logs), do: logs

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
