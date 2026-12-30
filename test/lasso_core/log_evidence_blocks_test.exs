defmodule LassoCore.LogEvidenceBlocksTest do
  @moduledoc """
  Vectors for one block proven inside a wide `eth_getLogs` answer: each fixture block's rows
  sit among rows of other blocks in one raw reply, `Lasso.Core.Transport.LogBlocks.rows/2`
  keeps that block's rows, and `LassoCore.LogEvidence.proven/4` judges them.
  """
  use ExUnit.Case, async: true

  alias Lasso.Core.Transport.LogBlocks
  alias Lasso.RPC.LogProof, as: Shell
  alias LassoCore.LogEvidence

  @fixtures ~w(arbitrum_535535424 arbitrum_535543687 base_73583067 ethereum_26683123)
  @fork "0x" <> String.duplicate("03", 32)

  for name <- @fixtures do
    @external_resource Path.expand("log_proof/#{name}.json.gz", __DIR__)
  end

  setup_all do
    blocks =
      for name <- @fixtures, into: %{} do
        fixture = load(Path.expand("log_proof/#{name}.json.gz", __DIR__))
        {:verified, block} = Shell.verify_block(fixture["header"], fixture["receipts"])
        address = hd(fixture["logs"])["address"]
        logs = Enum.filter(fixture["logs"], &(&1["address"] == address))

        filter = %{
          "address" => address,
          "fromBlock" => hex(block.number - 40),
          "toBlock" => hex(block.number + 40)
        }

        {name, %{block: block, logs: logs, all: fixture["logs"], filter: filter}}
      end

    %{blocks: blocks}
  end

  for name <- @fixtures do
    describe name do
      setup %{blocks: blocks}, do: Map.fetch!(blocks, unquote(name))

      test "an honest block among other blocks' rows matches", ctx do
        assert verdict(ctx, ctx.logs) == :matched
      end

      test "one log missing, altered or added contradicts", ctx do
        [first | rest] = ctx.logs
        altered = Map.put(first, "data", "0x" <> String.duplicate("ab", 32))
        extra = Map.put(first, "logIndex", hex(10_000))

        assert verdict(ctx, rest) == :contradicted
        assert verdict(ctx, [altered | rest]) == :contradicted
        assert verdict(ctx, ctx.logs ++ [extra]) == :contradicted
      end

      test "a whole block left out, or rows of another block there, waits on a header", ctx do
        assert verdict(ctx, []) == :confirm
        assert verdict(ctx, Enum.map(ctx.logs, &Map.put(&1, "blockHash", @fork))) == :confirm
      end

      test "a row past the last receipt, or late evidence, is unproven", ctx do
        beyond =
          ctx.logs
          |> hd()
          |> Map.merge(%{"transactionIndex" => hex(ctx.block.receipts), "logIndex" => hex(9_999)})

        assert verdict(ctx, ctx.logs ++ [beyond]) == :unproven
        assert verdict(ctx, ctx.logs, nil) == :unproven
      end

      test "a row's blockTimestamp is held to the header's", ctx do
        stamped = fn value -> Enum.map(ctx.logs, &Map.put(&1, "blockTimestamp", value)) end
        [first | rest] = stamped.(hex(ctx.block.timestamp))
        wrong = Map.put(first, "blockTimestamp", hex(ctx.block.timestamp + 1))
        forked = Enum.map([wrong | rest], &Map.put(&1, "blockHash", @fork))

        assert verdict(ctx, [first | rest]) == :matched
        assert verdict(ctx, stamped.(hex(ctx.block.timestamp * 1_000))) == :matched
        assert verdict(ctx, stamped.(hex(ctx.block.timestamp * 1_000 + 999))) == :matched
        assert verdict(ctx, stamped.(hex(ctx.block.timestamp * 1_000_000))) == :contradicted
        assert verdict(ctx, [wrong | rest]) == :contradicted
        assert verdict(ctx, Enum.map(ctx.logs, &Map.delete(&1, "blockTimestamp"))) == :matched
        assert verdict(ctx, stamped.("0xzz")) == :unproven
        assert verdict(ctx, forked) == :confirm
      end

      test "a blockTimestamp in another case is held to the header's, beside any other", ctx do
        right = hex(ctx.block.timestamp)
        wrong = hex(ctx.block.timestamp + 1)
        bare = Enum.map(ctx.logs, &Map.delete(&1, "blockTimestamp"))
        stamped = fn stamps -> Enum.map(bare, &Map.merge(&1, stamps)) end

        for name <- ["BlockTimestamp", "blocktimestamp", "bloc\u212Atimestamp"] do
          assert verdict(ctx, stamped.(%{name => right})) == :matched
          assert verdict(ctx, stamped.(%{name => nil})) == :matched
          assert verdict(ctx, stamped.(%{name => wrong})) == :contradicted
          assert verdict(ctx, stamped.(%{name => "0xzz"})) == :unproven

          for {exact, other, expected} <- [
                {right, right, :matched},
                {right, wrong, :contradicted},
                {wrong, right, :contradicted},
                {wrong, "0xzz", :contradicted},
                {"0xzz", wrong, :contradicted},
                {right, "0xzz", :unproven}
              ] do
            rows = stamped.(%{"blockTimestamp" => exact, name => other})
            assert verdict(ctx, rows) == expected
          end
        end
      end

      test "a header dates each row that names its block, whatever the rows beside it", ctx do
        [first | _rest] = ctx.logs
        stamped = fn value -> Map.put(first, "blockTimestamp", value) end
        wrong = stamped.(hex(ctx.block.timestamp + 1))
        misdated? = &LogEvidence.misdated?(&1, ctx.block.hash, ctx.block.timestamp)

        assert misdated?.([wrong])
        assert misdated?.([wrong, stamped.("0xzz")])
        assert misdated?.([stamped.("0xzz"), wrong])
        assert misdated?.([wrong, Map.put(first, "blockHash", "0x")])
        refute misdated?.([stamped.(hex(ctx.block.timestamp)), stamped.("0xzz")])
        refute misdated?.([Map.put(wrong, "blockHash", @fork)])
        refute misdated?.([first])
        assert verdict(ctx, [wrong, stamped.("0xzz")]) == :contradicted
      end

      test "a row with a field that does not read contradicts verified receipts", ctx do
        [first | rest] = ctx.logs
        altered = Map.put(first, "data", "0x" <> String.duplicate("ab", 32))
        past = %{"transactionIndex" => hex(ctx.block.receipts), "logIndex" => nil}
        beyond = Map.merge(first, past)
        unnamed = Map.put(beyond, "blockHash", "0x")
        unsupported = Map.put(ctx.filter, "extra", true)

        for {field, value} <- [
              {"blockHash", "0x"},
              {"transactionIndex", nil},
              {"transactionIndex", "0X" <> String.slice(first["transactionIndex"], 2..-1//1)},
              {"logIndex", nil},
              {"address", "0x"},
              {"topics", ["0x" | tl(first["topics"])]},
              {"topics", nil},
              {"topics", first["topics"] ++ [%{"blockNumber" => "0x1"}]},
              {"data", nil},
              {"removed", "no"}
            ] do
          unread = Map.put(first, field, value)

          assert verdict(ctx, [unread | rest]) == :contradicted
          assert verdict(ctx, [first, unread | rest]) == :contradicted
          assert verdict(ctx, [unread | rest], nil) == :unproven
        end

        assert verdict(ctx, ctx.logs ++ [beyond]) == :unproven
        assert verdict(ctx, [altered | rest] ++ [beyond]) == :contradicted
        assert verdict(ctx, [altered | rest] ++ [unnamed]) == :contradicted
        assert verdict(ctx, rest ++ [unnamed]) == :contradicted

        for field <- ["removed", "blockTimestamp"] do
          assert verdict(ctx, Enum.map(ctx.logs, &Map.put(&1, field, nil))) == :matched
        end

        forked = Map.merge(first, %{"blockHash" => @fork, "topics" => nil})
        assert verdict(ctx, [forked]) == :unproven

        unread = Map.put(first, "logIndex", nil)
        assert verdict(%{ctx | filter: unsupported}, [unread | rest]) == :unproven
      end

      test "a header that counts milliseconds dates rows that do too", ctx do
        [first | _rest] = ctx.logs
        timestamp = ctx.block.timestamp * 1_000
        row = &Map.put(first, "blockTimestamp", hex(&1))

        refute LogEvidence.misdated?([row.(timestamp)], ctx.block.hash, timestamp)
        assert LogEvidence.misdated?([row.(timestamp + 1_000)], ctx.block.hash, timestamp)
      end

      test "rows naming two blocks at one height contradict, whatever the evidence", ctx do
        [first | rest] = ctx.logs
        rows = [Map.put(first, "blockHash", @fork), first | rest]

        assert verdict(ctx, rows) == :contradicted
        assert verdict(ctx, rows, nil) == :contradicted
      end

      test "a 0X-spelled block hash is read as its hash", ctx do
        upper = fn rows ->
          Enum.map(rows, &Map.update!(&1, "blockHash", fn "0x" <> h -> "0X" <> h end))
        end

        [first | rest] = upper.(ctx.logs)
        altered = Map.put(first, "data", "0x" <> String.duplicate("ab", 32))

        stamped =
          Enum.map([first | rest], &Map.put(&1, "blockTimestamp", hex(ctx.block.timestamp + 7)))

        digits =
          Enum.map(ctx.logs, fn row ->
            row
            |> Map.update!("blockHash", fn "0x" <> h -> "0x" <> String.upcase(h) end)
            |> Map.put("blockTimestamp", hex(ctx.block.timestamp + 7))
          end)

        assert verdict(ctx, [first | rest]) == :matched
        assert verdict(ctx, stamped) == :contradicted
        assert verdict(ctx, rest) == :contradicted
        assert verdict(ctx, [altered | rest]) == :contradicted
        assert verdict(ctx, digits) == :contradicted
      end

      test "a repeated or re-cased key contradicts its own block and leaves the others", ctx do
        [first | rest] = ctx.logs

        repeated =
          String.replace(encode(first), ~s("data":), ~s("data":"0x","data":), global: false)

        recased = String.replace(encode(first), ~s("data":), ~s("Data":), global: false)

        two_hashes =
          String.replace_prefix(encode(first), "{", ~s({"transactionHash":"#{@fork}",))

        elsewhere =
          Map.merge(first, %{"blockNumber" => hex(ctx.block.number + 1), "blockHash" => @fork})

        for raw_row <- [repeated, recased, two_hashes] do
          raw = reply([raw_row | Enum.map(rest ++ [elsewhere], &encode/1)])
          rows = LogBlocks.rows(raw, [ctx.block.number, ctx.block.number + 1])

          assert proven(ctx, rows[ctx.block.number]) == :contradicted
          assert [%{"blockHash" => @fork}] = rows[ctx.block.number + 1]
        end
      end

      test "a row clients read in the block but whose first number is elsewhere is not dropped",
           ctx do
        number = ctx.block.number
        forged = encode(Map.merge(hd(ctx.logs), %{"logIndex" => "0x2328", "data" => "0x"}))
        elsewhere = ~s("blockNumber":"#{hex(number + 2)}")

        for last <- ["blockNumber", "BlockNumber"] do
          row =
            forged
            |> String.replace(~s("blockNumber":), ~s("#{last}":), global: false)
            |> String.replace_prefix("{", "{" <> elsewhere <> ",")

          raw = reply(Enum.map(ctx.logs, &encode/1) ++ [row])
          assert LogBlocks.rows(raw, [number]) == :unreadable
        end
      end
    end
  end

  test "a row whose block number cannot be read leaves the whole side unreadable", ctx do
    %{block: block, logs: logs} = ctx.blocks["base_73583067"]
    raw = reply(Enum.map([Map.put(hd(logs), "blockNumber", "0x") | logs], &encode/1))
    assert LogBlocks.rows(raw, [block.number]) == :unreadable
    assert LogBlocks.rows(~s({"jsonrpc":"2.0","id":1,"error":{}}), [block.number]) == :unreadable

    for result <- [encode(hd(logs)), ~s("0x"), "null"] do
      raw = ~s({"jsonrpc":"2.0","id":1,"result":#{result}})
      assert LogBlocks.rows(raw, [block.number]) == :unreadable
    end
  end

  test "both readings of a log short of trailing null topic positions match", ctx do
    %{block: block, all: all} = ctx.blocks["ethereum_26683123"]
    short = Enum.find(all, &(length(&1["topics"]) == 3))
    [topic | _] = short["topics"]
    address = short["address"]

    filter = %{
      "address" => address,
      "topics" => [topic, nil, nil, nil],
      "fromBlock" => hex(block.number - 40),
      "toBlock" => hex(block.number + 40)
    }

    selected = Enum.filter(all, &(&1["address"] == address and hd(&1["topics"]) == topic))
    left_out = Enum.filter(selected, &(length(&1["topics"]) == 4))
    ctx = %{block: block, filter: filter}

    assert verdict(ctx, selected) == :matched
    assert verdict(ctx, left_out) == :matched
  end

  test "rows of unnamed blocks, and fields a log has not, are dropped as the reply is read",
       ctx do
    %{block: block, logs: logs} = ctx.blocks["arbitrum_535543687"]
    raw = wide(block, logs)
    assert %{} = rows = LogBlocks.rows(raw, [block.number])
    assert Map.keys(rows) == [block.number]
    assert rows[block.number] == logs
    assert LogBlocks.rows(raw, [block.number + 1]) |> Map.keys() == [block.number + 1]

    nested = Enum.map(logs, &Map.put(&1, "extra", [[%{"deep" => [1]}]]))
    assert LogBlocks.rows(wide(block, nested), [block.number])[block.number] == logs
  end

  test "a row keeps every blockTimestamp it gives, a key given twice included", ctx do
    ctx = ctx.blocks["arbitrum_535543687"]
    number = ctx.block.number

    read = fn stamps ->
      members = for {key, value} <- stamps, do: ~s(,"#{key}":"#{value}")

      logs =
        for log <- ctx.logs do
          json = log |> Map.delete("blockTimestamp") |> Jason.encode!()
          String.trim_trailing(json, "}") <> Enum.join(members) <> "}"
        end

      raw = ~s({"jsonrpc":"2.0","id":1,"result":[#{Enum.join(logs, ",")}]})
      %{^number => rows} = LogBlocks.rows(raw, [number])
      proven(ctx, rows)
    end

    right = {"blockTimestamp", hex(ctx.block.timestamp)}
    wrong = {"blockTimestamp", hex(ctx.block.timestamp + 1)}
    other = {"BlockTimestamp", hex(ctx.block.timestamp)}

    assert read.([right]) == :matched
    assert read.([right, right]) == :matched
    assert read.([right, right, other]) == :matched

    for stamps <- [[wrong, right], [right, wrong]] do
      assert read.(stamps) == :contradicted
      assert read.(stamps ++ [other]) == :contradicted
      assert read.([other | stamps]) == :contradicted
    end
  end

  defp verdict(ctx, rows, evidence \\ :proof) do
    evidence = if evidence == :proof, do: {:verified, ctx.block}, else: evidence
    %{} = by_block = LogBlocks.rows(wide(ctx.block, rows), [ctx.block.number])
    proven(ctx, Map.get(by_block, ctx.block.number, []), evidence)
  end

  defp proven(ctx, in_block), do: proven(ctx, in_block, {:verified, ctx.block})

  defp proven(ctx, in_block, evidence),
    do: LogEvidence.proven({:hash, ctx.block.hash}, evidence, ctx.filter, in_block)

  # The block's rows between rows of the blocks around it, which name other hashes.
  defp wide(block, rows) do
    filler = fn number ->
      %{
        "address" => "0x" <> String.duplicate("11", 20),
        "topics" => ["0x" <> String.duplicate("22", 32)],
        "data" => "0x",
        "blockNumber" => hex(number),
        "blockHash" => "0x" <> String.duplicate(Integer.to_string(rem(number, 10)), 64),
        "transactionHash" => "0x" <> String.duplicate("44", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }
    end

    before = Enum.map((block.number - 3)..(block.number - 1)//1, filler)
    later = Enum.map((block.number + 1)..(block.number + 3)//1, filler)
    reply(Enum.map(before ++ rows ++ later, &encode/1))
  end

  defp reply(rows), do: ~s({"jsonrpc":"2.0","id":1,"result":[) <> Enum.join(rows, ",") <> "]}"
  defp encode(row), do: Jason.encode!(row)
  defp load(path), do: path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()
  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
