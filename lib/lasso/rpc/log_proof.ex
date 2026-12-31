defmodule Lasso.RPC.LogProof do
  @moduledoc """
  Hashes for `LassoCore.LogProof`, which decides everything else.

  Keccak is a native function the core may not call, so this module hashes the header
  encoding, the receipts trie plan and the filter's bloom values the core hands it, and
  passes the hashes back. It holds no state and performs no I/O.
  """

  alias LassoCore.{LogBloom, LogProof}

  @type receipts :: {<<_::256>>, [LogProof.log()], non_neg_integer()}

  @doc "The header a decoded header proves, with its hash, number, receipts root and bloom."
  @spec verify_header(term()) :: {:verified, LogProof.header()} | {:unverified, LogProof.reason()}
  def verify_header(header) do
    with {:ok, encoded, claim} <- LogProof.header(header),
         do: LogProof.bind_header(claim, ExKeccak.hash_256(encoded))
  end

  @doc "The block a decoded header and its decoded receipts prove, ready to cache."
  @spec verify_block(term(), term()) ::
          {:verified, LogProof.block()} | {:unverified, LogProof.reason()}
  def verify_block(header, receipts) do
    with {:verified, bound} <- verify_header(header),
         {:ok, proof} <- read_receipts(receipts),
         do: bind_receipts(bound, proof)
  end

  @doc "The root that decoded receipts rebuild, whatever header they claim to belong to."
  @spec receipts_root(term()) :: {:ok, <<_::256>>} | {:unverified, LogProof.reason()}
  def receipts_root(receipts) do
    with {:ok, {root, _logs, _count}} <- read_receipts(receipts), do: {:ok, root}
  end

  @doc "The root, logs and count of decoded receipts, for `bind_receipts/2` once a header is known."
  @spec read_receipts(term()) :: {:ok, receipts()} | {:unverified, LogProof.reason()}
  def read_receipts(receipts) do
    with {:ok, plan, logs} <- LogProof.receipts(receipts),
         do: {:ok, {root(plan), logs, length(receipts)}}
  end

  @doc "The block a verified header and read receipts prove."
  @spec bind_receipts(LogProof.header(), receipts()) ::
          {:verified, LogProof.block()} | {:unverified, LogProof.reason()}
  def bind_receipts(header, {root, logs, count}),
    do: LogProof.bind_receipts(header, root, logs, count)

  @doc "Whether a verified header's bloom rules the filter out for its block."
  @spec bloom(LogProof.header(), term()) ::
          :ruled_out | :possible | {:unverified, LogProof.filter_reason()}
  def bloom(header, filter) do
    with {:ok, compiled} <- compile_bloom(filter), do: LogProof.bloom(header, compiled)
  end

  @doc "A filter's bloom bits, for `LassoCore.LogBloom.match/2` to test against any block's bloom."
  @spec compile_bloom(term()) ::
          {:ok, LogBloom.compiled()} | {:unverified, LogProof.filter_reason()}
  def compile_bloom(filter) do
    with {:ok, groups} <- LogProof.bloom_values(filter) do
      {:ok, LogBloom.compile(Enum.map(groups, &hashes/1))}
    end
  end

  defp hashes(group), do: group |> Map.keys() |> Enum.map(&ExKeccak.hash_256/1)

  defp root(plan) do
    [root] = Enum.reduce(plan, [], &hash_node/2)
    root
  end

  defp hash_node(parts, stack) do
    {children, stack} = Enum.split(stack, Enum.count(parts, &(&1 == :hash)))
    [ExKeccak.hash_256(IO.iodata_to_binary(fill(parts, Enum.reverse(children)))) | stack]
  end

  defp fill([:hash | parts], [hash | hashes]), do: [hash | fill(parts, hashes)]
  defp fill([part | parts], hashes), do: [part | fill(parts, hashes)]
  defp fill([], []), do: []
end
