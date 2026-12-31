defmodule Lasso.Testing.Headers do
  @moduledoc "Block headers, as JSON-RPC gives them, that hash to their own `hash`."

  @doc """
  A header at a height. Takes its `:parent` hash, `:receipts_root` and logs `:bloom` as
  bytes, and its `:timestamp`.
  """
  @spec build(non_neg_integer(), keyword()) :: map()
  def build(number, opts \\ []) do
    zero = hex(<<0::256>>)

    header = %{
      "parentHash" => hex(Keyword.get(opts, :parent, <<0::256>>)),
      "sha3Uncles" => zero,
      "miner" => hex(<<0::160>>),
      "stateRoot" => zero,
      "transactionsRoot" => zero,
      "receiptsRoot" => hex(Keyword.get(opts, :receipts_root, <<0::256>>)),
      "logsBloom" => hex(Keyword.get(opts, :bloom, <<1::2048>>)),
      "difficulty" => "0x0",
      "number" => "0x" <> Integer.to_string(number, 16),
      "gasLimit" => "0x1c9c380",
      "gasUsed" => "0x0",
      "timestamp" => "0x" <> Integer.to_string(Keyword.get(opts, :timestamp, 0x65000000), 16),
      "extraData" => "0x",
      "mixHash" => zero,
      "nonce" => "0x0000000000000000"
    }

    {:ok, encoded, _claim} = LassoCore.LogProof.header(header)
    Map.put(header, "hash", hex(ExKeccak.hash_256(encoded)))
  end

  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
