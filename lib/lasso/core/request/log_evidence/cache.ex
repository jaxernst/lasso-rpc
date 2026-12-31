defmodule Lasso.RPC.LogEvidence.Cache do
  @moduledoc """
  The node's verified headers and blocks for log evidence, kept by hash with the upstream
  instance each is credited to, and shared by a chain's profiles, because a hash proves its
  content. A number is never looked up here: which block a height holds is read from a route
  each time. A read by hash is credited to the instance whose bytes the cache holds: the caller
  chose the hash, so no upstream chose the content. Entries leave oldest first once the node's
  total passes `bound_bytes/0`.
  """

  @table :lasso_log_evidence_cache
  @order :lasso_log_evidence_order
  @bound_bytes 64 * 1024 * 1024

  @type entry ::
          {:verified, map(), term()}
          | {:header, map(), term()}
          | nil

  @spec create_tables!() :: atom()
  def create_tables! do
    :ets.new(@order, [:named_table, :public, :ordered_set, write_concurrency: true])

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])
  end

  @doc """
  The most the cache holds, in bytes: 64 MB unless the `:lasso, :log_evidence_cache_bytes`
  application setting says otherwise.
  """
  @spec bound_bytes() :: pos_integer()
  def bound_bytes, do: Application.get_env(:lasso, :log_evidence_cache_bytes, @bound_bytes)

  @doc "The cached block, else header, under a hash, with its instance."
  @spec get(pos_integer(), binary()) :: entry()
  # The header is decoded only when the block is missing.
  def get(chain_id, hash) do
    with :none <- lookup({chain_id, :block, hash}),
         {:ok, {source, header}} <- lookup({chain_id, :header, hash}) do
      {:header, header, source}
    else
      {:ok, {source, block}} -> {:verified, block, source}
      :none -> nil
    end
  end

  @doc "Keeps a verified header."
  @spec put_header(pos_integer(), map(), term()) :: :ok
  def put_header(chain_id, %{hash: hash} = header, source),
    do: put({chain_id, :header, hash}, {source, header})

  @doc "Keeps a verified block; any other evidence is ignored."
  @spec put_block(pos_integer(), term(), term()) :: :ok
  def put_block(chain_id, {:verified, %{hash: hash} = block}, source),
    do: put({chain_id, :block, hash}, {source, block})

  def put_block(_chain_id, _evidence, _source), do: :ok

  @doc """
  Keeps only the timestamp of a verified header read to name a block. The header itself would
  become evidence credited to its instance.
  """
  @spec put_timestamp(pos_integer(), map()) :: :ok
  def put_timestamp(chain_id, %{hash: hash, timestamp: timestamp}) do
    if timestamp(chain_id, hash) == nil,
      do: put({chain_id, :timestamp, hash}, timestamp),
      else: :ok
  end

  @doc "The timestamp of the block under a hash, from any verified header read of it."
  @spec timestamp(pos_integer(), binary()) :: non_neg_integer() | nil
  def timestamp(chain_id, hash) do
    with :none <- lookup({chain_id, :timestamp, hash}),
         :none <- lookup({chain_id, :header, hash}),
         :none <- lookup({chain_id, :block, hash}) do
      nil
    else
      {:ok, {_source, %{timestamp: timestamp}}} -> timestamp
      {:ok, timestamp} -> timestamp
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, _seq, stored}] -> {:ok, :erlang.binary_to_term(stored)}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  # An entry is kept encoded, so the bytes counted are the bytes held: a decoded response's
  # strings can be slices of the whole response, which would stay alive with them.
  defp put(key, value) do
    stored = :erlang.term_to_binary(value)
    bytes = byte_size(stored)
    seq = :ets.update_counter(@table, :seq, {2, 1}, {:seq, 0})
    :ets.insert(@table, {key, seq, stored})
    :ets.insert(@order, {seq, key, bytes})
    evict(:ets.update_counter(@table, :bytes, {2, bytes}, {:bytes, 0}), bound_bytes())
  rescue
    ArgumentError -> :ok
  end

  # Each evicting writer takes its own oldest entry, so concurrent writers never count a byte
  # twice, and an entry rewritten since is left to its newer sequence number.
  defp evict(total, bound) when total <= bound, do: :ok

  defp evict(_total, bound) do
    with seq when is_integer(seq) <- :ets.first(@order),
         [{^seq, key, bytes}] <- :ets.take(@order, seq) do
      :ets.select_delete(@table, [{{key, seq, :_}, [], [true]}])
      evict(:ets.update_counter(@table, :bytes, {2, -bytes}), bound)
    else
      :"$end_of_table" -> :ok
      [] -> evict(:ets.update_counter(@table, :bytes, {2, 0}), bound)
    end
  end
end
