defmodule Lasso.Test.Harness.ProvenChain do
  @moduledoc """
  A linked chain whose headers hash to their own hashes and whose receipts rebuild each header's
  receipts root, with the `eth_getLogs` rows of each block.
  """
  alias Lasso.RPC.LogProof

  @zero_hash "0x" <> String.duplicate("0", 64)
  @zero_bloom "0x" <> String.duplicate("0", 512)

  @doc """
  Blocks `range` by number. `logs` maps a number to its logs, each `{address, topic}` or
  `{address, topic, data}` in a transaction of its own. Options: `:quiet`, numbers with a
  transaction and no logs; `:unset_bloom`, numbers whose header leaves the bloom all zero;
  `:unverifiable`, headers that don't hash to their hash; `:genesis`, the timestamp of block 0,
  from which blocks are a second apart; `:new_field`, headers whose hash covers a field no client
  had before.
  """
  def build(range, logs, opts \\ []) do
    {blocks, _parent} =
      Enum.map_reduce(range, @zero_hash, fn number, parent ->
        logs = logs |> Map.get(number, []) |> Enum.map(&with_data/1)
        block = block(number, parent, logs, opts)
        {{number, block}, block.header["hash"]}
      end)

    Map.new(blocks)
  end

  defp with_data({address, topic}), do: {address, topic, "0x"}
  defp with_data({_address, _topic, _data} = log), do: log

  defp block(number, parent, logs, opts) do
    quiet = if number in Keyword.get(opts, :quiet, []), do: [receipt([], 0)], else: []
    receipts = Enum.with_index(logs, fn log, index -> receipt([log], index) end) ++ quiet
    {:ok, root} = LogProof.receipts_root(receipts)

    bloom =
      if number in Keyword.get(opts, :unset_bloom, []), do: @zero_bloom, else: bloom(logs)

    header = %{
      "parentHash" => parent,
      "sha3Uncles" => @zero_hash,
      "miner" => "0x" <> String.duplicate("0", 40),
      "stateRoot" => @zero_hash,
      "transactionsRoot" => @zero_hash,
      "receiptsRoot" => hex_bytes(root),
      "logsBloom" => bloom,
      "difficulty" => "0x0",
      "number" => hex(number),
      "gasLimit" => "0x1c9c380",
      "gasUsed" => "0x0",
      "timestamp" => hex(Keyword.get(opts, :genesis, 1_700_000_000) + number),
      "extraData" => "0x",
      "mixHash" => @zero_hash,
      "nonce" => "0x0000000000000000",
      "baseFeePerGas" => "0x7",
      "transactions" => []
    }

    {:ok, encoded, _claim} = LassoCore.LogProof.header(header)
    new_field? = Keyword.get(opts, :new_field, false)
    changed? = new_field? or Keyword.get(opts, :unverifiable, false)
    encoded = if changed?, do: encoded <> "x", else: encoded
    header = if new_field?, do: Map.put(header, "fieldOfALaterFork", "0x1"), else: header
    header = Map.put(header, "hash", hex_bytes(ExKeccak.hash_256(encoded)))
    %{header: header, receipts: receipts, rows: rows(header, logs)}
  end

  defp receipt(logs, index) do
    %{
      "type" => "0x2",
      "status" => "0x1",
      "cumulativeGasUsed" => hex(21_000 * (index + 1)),
      "logsBloom" => bloom(logs),
      "transactionHash" => transaction(index),
      "logs" =>
        for(
          {address, topic, data} <- logs,
          do: %{"address" => address, "topics" => [topic], "data" => data}
        )
    }
  end

  defp rows(header, logs) do
    Enum.with_index(logs, fn {address, topic, data}, index ->
      %{
        "address" => address,
        "topics" => [topic],
        "data" => data,
        "blockNumber" => header["number"],
        "blockHash" => header["hash"],
        "transactionHash" => transaction(index),
        "transactionIndex" => hex(index),
        "logIndex" => hex(index),
        "removed" => false
      }
    end)
  end

  defp bloom(logs) do
    bits =
      for {address, topic, _data} <- logs,
          value <- [address, topic],
          <<_::5, a::11, _::5, b::11, _::5, c::11, _::binary>> = hash(value),
          bit <- [a, b, c],
          uniq: true,
          do: bit

    number = Enum.reduce(bits, 0, &Bitwise.bor(&2, Bitwise.bsl(1, &1)))
    hex_bytes(<<number::2048>>)
  end

  defp hash("0x" <> hex), do: hex |> Base.decode16!(case: :mixed) |> ExKeccak.hash_256()
  defp transaction(index), do: "0x" <> String.pad_leading("#{index + 1}", 64, "0")
  defp hex(number), do: "0x" <> String.downcase(Integer.to_string(number, 16))
  defp hex_bytes(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
