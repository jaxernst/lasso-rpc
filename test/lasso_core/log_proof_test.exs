defmodule LassoCore.LogProofTest do
  @moduledoc """
  Real Ethereum, Base and Arbitrum blocks with their receipts and `eth_getLogs` answers, and
  the faults an upstream could inject into either, judged through `Lasso.RPC.LogProof` and
  `LassoCore.LogProof`.
  """
  use ExUnit.Case, async: true

  require LassoCore.LogProof

  alias Lasso.RPC.LogProof, as: Shell
  alias LassoCore.{LogBloom, LogProof}

  @dir Path.expand("log_proof", __DIR__)
  @foreign "0x" <> String.duplicate("fd", 20)
  @other_hash "0x" <> String.duplicate("33", 32)

  for path <- Path.wildcard(Path.join(@dir, "*.json.gz")) do
    @external_resource path
    @path path
    @name Path.basename(path, ".json.gz")

    describe @name do
      setup do
        fixture = @path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()
        {:verified, block} = Shell.verify_block(fixture["header"], fixture["receipts"])

        %{
          header: fixture["header"],
          receipts: fixture["receipts"],
          logs: fixture["logs"],
          block: block
        }
      end

      test "genuine answers match", %{header: header, logs: logs, block: block} do
        hash = header["hash"]

        assert {:matched, %{logs: n, blocks: 1, misnamed: 0, unlisted: 0}} =
                 LogProof.compare([block], %{"blockHash" => hash}, logs)

        assert n == length(logs)
        address = busiest_address(logs)
        narrow = Enum.filter(logs, &(String.downcase(&1["address"]) == address))

        assert {:matched, _} =
                 LogProof.compare([block], %{"blockHash" => hash, "address" => address}, narrow)

        [topic | _] = hd(logs)["topics"]
        by_topic = Enum.filter(logs, &(List.first(&1["topics"]) == topic))

        assert {:matched, _} =
                 LogProof.compare([block], %{"blockHash" => hash, "topics" => [topic]}, by_topic)

        mixed = [@foreign, "0x" <> String.upcase(String.slice(address, 2..-1//1))]

        assert {:matched, _} =
                 LogProof.compare([block], %{"blockHash" => hash, "address" => mixed}, narrow)

        assert {:matched, %{logs: 0}} =
                 LogProof.compare([block], %{"blockHash" => hash, "address" => @foreign}, [])

        number = header["number"]

        assert {:matched, _} =
                 LogProof.compare([block], %{"fromBlock" => number, "toBlock" => number}, logs)
      end

      test "an omission, a false empty, an extra row, a repeat and a reorder contradict", ctx do
        %{header: header, logs: logs, block: block} = ctx
        whole = %{"blockHash" => header["hash"]}
        k = div(length(logs), 2)

        assert {:contradicted, :missing, %{missing: 1}} =
                 LogProof.compare([block], whole, List.delete_at(logs, k))

        address = busiest_address(logs)
        narrow = Map.put(whole, "address", address)
        assert {:contradicted, :missing, _} = LogProof.compare([block], narrow, [])

        assert {:contradicted, :extra, %{extra: 1}} =
                 LogProof.compare([block], whole, logs ++ [List.last(logs)])

        invented = Map.put(List.last(logs), "logIndex", hex(length(block.logs) + 7))

        assert {:contradicted, :extra, %{extra: 1}} =
                 LogProof.compare([block], whole, logs ++ [invented])

        if length(logs) > 1 do
          [a, b | rest] = logs
          assert {:contradicted, :order, _} = LogProof.compare([block], whole, [b, a | rest])
        end
      end

      test "changed data and a foreign log contradict", %{
        header: header,
        logs: logs,
        block: block
      } do
        whole = %{"blockHash" => header["hash"]}
        k = div(length(logs), 2)
        changed = List.update_at(logs, k, &Map.put(&1, "data", flip(&1["data"])))

        assert {:contradicted, :altered, %{altered: 1}} =
                 LogProof.compare([block], whole, changed)

        address = busiest_address(logs)
        narrow = Map.put(whole, "address", address)
        matching = Enum.filter(logs, &(String.downcase(&1["address"]) == address))
        alien = Map.put(hd(matching), "address", @foreign)

        assert {:contradicted, _, _} = LogProof.compare([block], narrow, [alien | matching])
        assert {:contradicted, _, _} = LogProof.compare([block], narrow, matching ++ [alien])
        assert {:contradicted, _, _} = LogProof.compare([block], narrow, [alien])
      end

      test "a row a client could read otherwise than the proof is unreadable", ctx do
        %{header: header, logs: logs, block: block} = ctx
        whole = %{"blockHash" => header["hash"]}
        k = div(length(logs), 2)
        row = Enum.at(logs, k)

        recased =
          for field <-
                ~w(address topics data blockNumber blockHash transactionIndex logIndex removed transactionHash),
              spelling <- [String.upcase(field), String.capitalize(field)],
              spelling != field,
              do: Map.put(row, spelling, Map.get(row, field, false))

        odd = [
          Map.put(row, "data", "0xz"),
          Map.update!(row, "data", fn "0x" <> hex -> "0X" <> hex end),
          Map.put(row, "blockHash", nil),
          Map.put(row, "logIndex", 5),
          Map.put(row, "removed", "false"),
          Map.update!(row, "topics", fn [topic | rest] -> [[topic] | rest] end),
          Map.update!(row, "topics", fn [topic | rest] -> [topic <> "00" | rest] end)
        ]

        for changed <- recased ++ odd do
          assert {:unverified, :malformed_answer} =
                   LogProof.compare([block], whole, List.replace_at(logs, k, changed)),
                 inspect(changed)
        end
      end

      test "spellings every client reads alike match, and a removed log is altered", ctx do
        %{header: header, logs: logs, block: block} = ctx
        whole = %{"blockHash" => header["hash"]}
        k = div(length(logs), 2)
        row = Enum.at(logs, k)

        alike = [
          Map.put(row, "blockTimestamp", "0x1"),
          Map.update!(row, "data", fn "0x" <> hex -> "0x" <> String.upcase(hex) end),
          Map.update!(row, "address", fn "0x" <> hex -> "0X" <> hex end),
          Map.update!(row, "blockNumber", fn "0x" <> hex -> "0x00" <> hex end)
        ]

        for changed <- alike do
          assert {:matched, _} =
                   LogProof.compare([block], whole, List.replace_at(logs, k, changed))
        end

        removed = List.replace_at(logs, k, Map.put(row, "removed", true))
        assert {:contradicted, :altered, _} = LogProof.compare([block], whole, removed)
      end

      test "receipts that lie with the answer fail their root", ctx do
        %{header: header, receipts: receipts, logs: logs} = ctx
        k = div(length(logs), 2)
        {position, local} = locate(receipts, Enum.at(logs, k))

        dropped = update_log(receipts, position, local, :drop)
        assert {:unverified, :receipts_root_mismatch} = Shell.verify_block(header, dropped)

        changed = update_log(receipts, position, local, &Map.put(&1, "data", flip(&1["data"])))
        assert {:unverified, :receipts_root_mismatch} = Shell.verify_block(header, changed)
      end

      test "a header rewritten to match lying receipts fails its hash", ctx do
        %{header: header, receipts: receipts, logs: logs} = ctx
        {position, local} = locate(receipts, Enum.at(logs, div(length(logs), 2)))
        dropped = update_log(receipts, position, local, :drop)
        {:ok, root} = Shell.receipts_root(dropped)
        forged = Map.put(header, "receiptsRoot", hex_bytes(root))

        assert {:unverified, :header_hash_mismatch} = Shell.verify_block(forged, dropped)

        unknown = Map.put(forged, "fooRoot", "0x" <> String.duplicate("22", 32))
        assert {:unverified, :unknown_header_field} = Shell.verify_block(unknown, dropped)

        assert {:unverified, :header_hash_missing} =
                 Shell.verify_block(Map.delete(forged, "hash"), dropped)
      end

      test "both roots rewritten bind another block, never the requested one", ctx do
        %{header: header, receipts: receipts, logs: logs} = ctx
        k = div(length(logs), 2)
        {position, local} = locate(receipts, Enum.at(logs, k))
        dropped = update_log(receipts, position, local, :drop)
        {:ok, root} = Shell.receipts_root(dropped)
        forged = Map.put(header, "receiptsRoot", hex_bytes(root))
        {:ok, encoded, _claim} = LogProof.header(forged)
        forged = Map.put(forged, "hash", hex_bytes(ExKeccak.hash_256(encoded)))

        assert {:verified, fake} = Shell.verify_block(forged, dropped)
        refute hex_bytes(fake.hash) == header["hash"]

        assert {:unverified, :missing_proof} =
                 LogProof.compare([fake], %{"blockHash" => header["hash"]}, logs)

        number = header["number"]
        range = %{"fromBlock" => number, "toBlock" => number}
        assert {:different_block, %{rows: n}} = LogProof.compare([fake], range, logs)
        assert n == length(logs)
      end

      test "unknown receipt layouts and malformed hex leave the block unverified", ctx do
        %{header: header, receipts: receipts, logs: logs} = ctx

        typed = List.update_at(receipts, -1, &Map.put(&1, "type", "0x99"))
        assert {:unverified, :unknown_receipt_type} = Shell.verify_block(header, typed)

        root =
          List.update_at(
            receipts,
            -1,
            &(&1 |> Map.delete("status") |> Map.put("root", "0x" <> String.duplicate("11", 32)))
          )

        assert {:unverified, :unknown_receipt_layout} = Shell.verify_block(header, root)

        {position, local} = locate(receipts, hd(logs))
        bad = update_log(receipts, position, local, &Map.put(&1, "data", "0xzz"))
        assert {:unverified, :malformed_receipts} = Shell.verify_block(header, bad)

        assert {:unverified, :malformed_receipts} = Shell.verify_block(header, %{})

        assert {:unverified, :malformed_header} =
                 Shell.verify_block(Map.put(header, "number", "12"), receipts)

        gap =
          Map.delete(header, "baseFeePerGas")
          |> Map.put("withdrawalsRoot", header["withdrawalsRoot"] || "0x00")

        assert {:unverified, :unknown_header_layout} = Shell.verify_block(gap, receipts)
      end

      test "deposit receipts commit their nonce", %{header: header, receipts: receipts} do
        case Enum.find_index(receipts, &(&1["type"] == "0x7e")) do
          nil ->
            :ok

          i ->
            missing = List.update_at(receipts, i, &Map.delete(&1, "depositNonce"))
            assert {:unverified, :receipts_root_mismatch} = Shell.verify_block(header, missing)
        end
      end

      test "transaction hashes that differ from the header's list never convict",
           %{header: header, logs: logs} = ctx do
        block = ctx.block
        whole = %{"blockHash" => header["hash"]}

        case Enum.uniq_by(logs, & &1["transactionHash"]) do
          [a, b | _] ->
            swap = %{
              a["transactionHash"] => b["transactionHash"],
              b["transactionHash"] => a["transactionHash"]
            }

            swapped =
              Enum.map(logs, &Map.update!(&1, "transactionHash", fn h -> Map.get(swap, h, h) end))

            assert {:matched, %{misnamed: n}} = LogProof.compare([block], whole, swapped)
            assert n > 0

          _ ->
            :ok
        end
      end

      test "a row from another block is a fork in a range, never under a block hash", ctx do
        %{header: header, logs: logs, block: block} = ctx
        other = List.update_at(logs, 0, &Map.put(&1, "blockHash", @other_hash))
        number = header["number"]
        range = %{"fromBlock" => number, "toBlock" => number}
        assert {:different_block, %{rows: 1}} = LogProof.compare([block], range, other)

        assert {:contradicted, :missing, %{missing: 1, extra: 1}} =
                 LogProof.compare([block], %{"blockHash" => header["hash"]}, other)

        assert {:unverified, :missing_proof} =
                 LogProof.compare([block], %{"blockHash" => @other_hash}, logs)
      end

      test "the bloom admits every log and rules out absent values", ctx do
        %{header: header, logs: logs} = ctx
        {:verified, bound} = Shell.verify_header(header)

        for log <- logs do
          assert :possible == Shell.bloom(bound, %{"address" => log["address"]})
          assert :possible == Shell.bloom(bound, %{"topics" => [log["topics"]]})

          padded = Enum.take(log["topics"] ++ List.duplicate(nil, 4), 4)

          assert :possible ==
                   Shell.bloom(bound, %{"address" => log["address"], "topics" => padded})
        end

        assert :possible == Shell.bloom(bound, %{})

        assert :ruled_out ==
                 Shell.bloom(bound, %{"address" => @foreign, "topics" => [@other_hash]})

        assert {:unverified, :ambiguous_filter} = Shell.bloom(bound, %{"topics" => [[]]})
      end
    end
  end

  describe "filters" do
    @hash <<1::256>>
    @a <<0xAA::160>>
    @b <<0xBB::160>>
    @t1 <<1::256>>
    @t2 <<2::256>>

    setup do
      logs = [
        log(@a, [@t1, @t2], 0, 0),
        log(@b, [@t1], 0, 1),
        log(@a, [], 1, 2),
        log(@b, [@t2, @t1, @t1], 1, 3)
      ]

      transactions = named(0) <> named(1)
      block = %{hash: @hash, number: 9, receipts: 2, logs: logs, transactions: transactions}
      %{block: block}
    end

    # Each case names the logs every answer must return and the logs, short only of trailing
    # null positions, that an answer may return or leave out.
    test "Geth's address, topic and arity semantics", %{block: block} do
      t1 = hex_bytes(@t1)

      cases = [
        {%{}, [0, 1, 2, 3], []},
        {%{"address" => hex_bytes(@a)}, [0, 2], []},
        {%{"address" => [hex_bytes(@a), hex_bytes(@b)]}, [0, 1, 2, 3], []},
        {%{"address" => []}, [0, 1, 2, 3], []},
        {%{"address" => nil}, [0, 1, 2, 3], []},
        {%{"topics" => []}, [0, 1, 2, 3], []},
        {%{"topics" => [nil]}, [0, 1, 3], [2]},
        {%{"topics" => [t1]}, [0, 1], []},
        {%{"topics" => [t1, nil]}, [0], [1]},
        {%{"topics" => [[t1, hex_bytes(@t2)]]}, [0, 1, 3], []},
        {%{"topics" => [nil, t1]}, [3], []},
        {%{"topics" => [nil, nil]}, [0, 3], [1, 2]},
        {%{"topics" => [nil, nil, nil, nil]}, [], [0, 1, 2, 3]},
        {%{"address" => hex_bytes(@b), "topics" => [nil, nil, t1]}, [3], []}
      ]

      for {criteria, required, optional} <- cases,
          returned <- [[], Enum.take(optional, 1), optional] do
        filter = Map.put(criteria, "blockHash", hex_bytes(@hash))
        indexes = Enum.sort(required ++ returned)
        rows = for i <- indexes, do: row(block, Enum.at(block.logs, i))

        assert {:matched, %{logs: n}} = LogProof.compare([block], filter, rows),
               "#{inspect(criteria)} returning #{inspect(indexes)}"

        assert n == length(indexes)
        assert LogProof.selects?(block, filter) == (required != [])
      end

      rows = Enum.map(block.logs, &row(block, &1))
      padded = %{"fromBlock" => "0x09", "toBlock" => "0x9"}
      assert {:matched, %{logs: 4}} = LogProof.compare([block], padded, rows)
      assert {:contradicted, :missing, %{missing: 4}} = LogProof.compare([block], padded, [])
    end

    test "a log short of trailing null positions, once returned, is judged like any other", %{
      block: block
    } do
      filter = %{"blockHash" => hex_bytes(@hash), "topics" => [hex_bytes(@t1), nil]}
      [first, short, empty, _other] = Enum.map(block.logs, &row(block, &1))

      altered = Map.put(short, "data", "0x07")
      assert {:contradicted, :altered, _} = LogProof.compare([block], filter, [first, altered])
      assert {:contradicted, :order, _} = LogProof.compare([block], filter, [short, first])
      assert {:contradicted, :extra, _} = LogProof.compare([block], filter, [first, short, short])
      assert {:contradicted, :extra, _} = LogProof.compare([block], filter, [first, empty])
      assert {:contradicted, :missing, _} = LogProof.compare([block], filter, [short])
    end

    test "filters a client could read another way are unverified", %{block: block} do
      hash = hex_bytes(@hash)
      t = hex_bytes(@t1)

      cases = [
        {%{"blockHash" => hash, "topics" => [[]]}, :ambiguous_filter},
        {%{"blockHash" => hash, "topics" => [[nil, t]]}, :ambiguous_filter},
        {%{"blockHash" => hash, "fromBlock" => "0x9"}, :ambiguous_filter},
        {%{"blockHash" => hash, "topics" => [t, t, t, t, t]}, :too_many_topics},
        {%{"blockHash" => hash, "address" => "0x12"}, :malformed_filter},
        {%{"blockHash" => hash, "topics" => ["0x12"]}, :malformed_filter},
        {%{"blockHash" => hash, "topics" => t}, :malformed_filter},
        {%{"blockHash" => "0x12"}, :malformed_filter},
        {%{"blockHash" => hash, "limit" => 5}, :unsupported_filter},
        {%{}, :moving_bound},
        {%{"fromBlock" => "0x9", "toBlock" => "latest"}, :moving_bound},
        {%{"fromBlock" => 9, "toBlock" => "0x9"}, :malformed_filter},
        {%{"fromBlock" => "0xa", "toBlock" => "0x9"}, :invalid_range},
        {%{"fromBlock" => "0x8", "toBlock" => "0x9"}, :missing_proof},
        {[], :unsupported_filter}
      ]

      for {filter, reason} <- cases do
        assert {:unverified, ^reason} = LogProof.compare([block], filter, []),
               "#{inspect(filter)}"
      end
    end

    test "rows compare derived positions, numbers and the removed flag", %{block: block} do
      filter = %{"blockHash" => hex_bytes(@hash)}
      rows = Enum.map(block.logs, &row(block, &1))

      assert {:matched, _} = LogProof.compare([block], filter, rows)

      for {key, value} <- [
            {"transactionIndex", "0x5"},
            {"blockNumber", "0x8"},
            {"removed", true},
            {"topics", []}
          ] do
        changed = List.update_at(rows, 1, &Map.put(&1, key, value))
        assert {:contradicted, :altered, _} = LogProof.compare([block], filter, changed), key
      end

      outside =
        List.update_at(
          rows,
          1,
          &Map.merge(&1, %{"blockHash" => hex_bytes(<<7::256>>), "blockNumber" => "0x20"})
        )

      assert {:contradicted, :missing, %{extra: 1, missing: 1}} =
               LogProof.compare([block], %{"fromBlock" => "0x9", "toBlock" => "0x9"}, outside)

      malformed = List.update_at(rows, 1, &Map.put(&1, "data", "0xz"))
      assert {:unverified, :malformed_answer} = LogProof.compare([block], filter, malformed)
      assert {:unverified, :malformed_answer} = LogProof.compare([block], filter, %{})
    end

    test "a range needs one proof per height and orders rows by block", %{block: block} do
      next = %{
        hash: <<2::256>>,
        number: 10,
        receipts: 1,
        logs: [log(@a, [@t1], 0, 0)],
        transactions: named(0)
      }

      range = %{"fromBlock" => "0x9", "toBlock" => "0xa"}
      rows = Enum.map(block.logs, &row(block, &1)) ++ Enum.map(next.logs, &row(next, &1))

      assert {:matched, %{logs: 5, blocks: 2}} = LogProof.compare([next, block], range, rows)

      assert {:contradicted, :order, _} =
               LogProof.compare([block, next], range, Enum.reverse(rows))

      assert {:unverified, :missing_proof} = LogProof.compare([block], range, rows)
      fork = %{next | hash: <<3::256>>}

      assert {:unverified, :conflicting_proofs} =
               LogProof.compare([block, next, fork], range, rows)
    end
  end

  # The latest block in the execution-apis conformance chain, which has the Amsterdam fields.
  test "a header with a block access list and slot number proves its hash" do
    header = %{
      "baseFeePerGas" => "0xbc78d4",
      "blobGasUsed" => "0x20000",
      "blockAccessListHash" =>
        "0x54306fbc4e818446e59cbd69acd4075fe1be6ca64d968b11da6d1b410ed2a86b",
      "difficulty" => "0x0",
      "excessBlobGas" => "0x0",
      "extraData" => "0x",
      "gasLimit" => "0xbebc200",
      "gasUsed" => "0x37f84",
      "hash" => "0x52bccfc9c4d4874b1898c0fbd0ae3b598a0edc7b94d9b796857dbbe1093c32e0",
      "miner" => "0x0000000000000000000000000000000000000000",
      "mixHash" => "0x0000000000000000000000000000000000000000000000000000000000000000",
      "nonce" => "0x0000000000000000",
      "number" => "0x3c",
      "parentBeaconBlockRoot" =>
        "0xefc50f4fc1430b6d5d043065201692a4a02252fef0699394631f5213a5667547",
      "parentHash" => "0x6e3bd94343c61839a0044d28115f28a7dd4f6a2b2add2335991e9520adcd3d18",
      "receiptsRoot" => "0x2154241b99bb7e50bc6fb658399056c79170d5a9930b3903f138480c169b7905",
      "requestsHash" => "0xe3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "sha3Uncles" => "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347",
      "slotNumber" => "0x3",
      "stateRoot" => "0xa6bd32516beae9780a8c90563bb28c18f4299855f3f9d7c1de2db9a609ce63ec",
      "timestamp" => "0x258",
      "transactionsRoot" => "0x48adddf21f81471c34a0d11acaeadb44e6f7dbddd9b26a0edcdfd802cf32ea3c",
      "withdrawalsRoot" => "0xfa56969d3f9ca7445b2c645d7861e17ecb08fc3ea3dee2a60c4281bde9bafd4e",
      "logsBloom" => "0x" <> String.duplicate("00", 256)
    }

    assert {:verified, %{number: 60}} = Shell.verify_header(header)

    moved = Map.put(header, "slotNumber", "0x4")
    assert {:unverified, :header_hash_mismatch} = Shell.verify_header(moved)
  end

  defp log(address, topics, position, index) do
    LogProof.log(
      address: address,
      topics: topics,
      data: <<index>>,
      transaction_index: position,
      log_index: index
    )
  end

  defp named(position), do: <<position + 100::256>>

  defp row(%{hash: hash, number: number}, found) do
    %{
      "address" => hex_bytes(LogProof.log(found, :address)),
      "topics" => Enum.map(LogProof.log(found, :topics), &hex_bytes/1),
      "data" => hex_bytes(LogProof.log(found, :data)),
      "blockHash" => hex_bytes(hash),
      "blockNumber" => hex(number),
      "transactionIndex" => hex(LogProof.log(found, :transaction_index)),
      "logIndex" => hex(LogProof.log(found, :log_index)),
      "transactionHash" => hex_bytes(named(LogProof.log(found, :transaction_index))),
      "removed" => false
    }
  end

  defp busiest_address(logs) do
    logs
    |> Enum.frequencies_by(&String.downcase(&1["address"]))
    |> Enum.max_by(fn {_address, count} -> count end)
    |> elem(0)
  end

  defp locate(receipts, log) do
    position = String.to_integer(String.slice(log["transactionIndex"], 2..-1//1), 16)
    index = String.to_integer(String.slice(log["logIndex"], 2..-1//1), 16)
    before = receipts |> Enum.take(position) |> Enum.map(&length(&1["logs"])) |> Enum.sum()
    {position, index - before}
  end

  defp update_log(receipts, position, local, :drop),
    do:
      List.update_at(
        receipts,
        position,
        &Map.update!(&1, "logs", fn l -> List.delete_at(l, local) end)
      )

  defp update_log(receipts, position, local, fun),
    do:
      List.update_at(
        receipts,
        position,
        &Map.update!(&1, "logs", fn l -> List.update_at(l, local, fun) end)
      )

  describe "an all-zero bloom" do
    @empty_root <<0x56E81F171BCC55A6FF8345E692C0F86E5B48E01B996CADC001622FB5E363B421::256>>

    for {label, root, filter_groups, expected} <- [
          {"with the empty receipts root rules out a filter", :empty, [[<<1::256>>]], :ruled_out},
          {"with the empty receipts root rules out every log", :empty, [], :ruled_out},
          {"with receipts rules out nothing", :full, [[<<1::256>>]], :possible},
          {"with receipts admits every log", :full, [], :possible}
        ] do
      test label do
        root = if unquote(root) == :empty, do: @empty_root, else: <<7::256>>
        header = %{bloom: <<0::2048>>, receipts_root: root}

        assert LogProof.bloom(header, LogBloom.compile(unquote(filter_groups))) ==
                 unquote(expected)
      end
    end
  end

  defp flip("0x"), do: "0x01"

  defp flip(data) do
    last = String.slice(data, -2..-1//1)
    String.slice(data, 0..-3//1) <> if(last == "00", do: "01", else: "00")
  end

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
  defp hex_bytes(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
