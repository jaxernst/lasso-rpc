defmodule Lasso.RPC.LogEvidence.Cache do
  @moduledoc """
  The node's verified headers and blocks for log evidence, with the upstream instance each is
  credited to.

  Headers and blocks are kept by hash and shared by a chain's profiles, because a hash proves
  its content. A number is reached through a hint, kept per chain and profile, from the height
  to the hash of the header the profile's own route returned there, together with that route's
  instance. A header proves only its own hash, so one profile's upstream never names the block
  at a height for another profile, and a numbered read is credited to the instance that named
  its hash for the profile, whoever later supplied the same bytes. A read by hash is credited to
  the instance whose bytes the cache holds: the caller chose the hash, so no upstream chose the
  content. A reorg only moves a hint. Entries leave oldest first once the node's total passes
  `bound_bytes/0`.
  """

  @table :lasso_log_evidence_cache
  @order :lasso_log_evidence_order
  @bound_bytes 64 * 1024 * 1024

  @type scope :: {pos_integer(), String.t()}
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

  @doc "The cached block, else header, a selector names for the scope, with its instance."
  @spec get(scope(), LassoCore.LogEvidence.selector()) :: entry()
  def get({chain_id, _profile}, {:hash, hash}), do: by_hash(chain_id, hash)

  def get({chain_id, _profile} = scope, {:number, number}) do
    with {:ok, {source, hash}} <- lookup({scope, :number, number}),
         {kind, value, _supplier} <- by_hash(chain_id, hash) do
      {kind, value, source}
    else
      _missing -> nil
    end
  end

  @doc "Keeps a verified header, and for a numbered read the scope's hint to it."
  @spec put_header(scope(), LassoCore.LogEvidence.selector(), map(), term()) :: :ok
  def put_header({chain_id, _profile} = scope, selector, %{hash: hash} = header, source) do
    put({chain_id, :header, hash}, {source, header})

    case selector do
      {:number, number} -> put({scope, :number, number}, {source, hash})
      {:hash, _hash} -> :ok
    end
  end

  @doc "Keeps what another route's header said of a block at the scope's height, with when."
  @spec put_vouched(scope(), LassoCore.LogEvidence.selector(), LassoCore.LogEvidence.vouched()) ::
          :ok
  def put_vouched(scope, {:number, number}, vouched), do: put({scope, :vouched, number}, vouched)

  @doc "What another route's header last said at the scope's height, or `nil`."
  @spec vouched(scope(), LassoCore.LogEvidence.selector()) ::
          LassoCore.LogEvidence.vouched() | nil
  def vouched(scope, {:number, number}) do
    case lookup({scope, :vouched, number}) do
      {:ok, vouched} -> vouched
      :none -> nil
    end
  end

  @doc "Forgets the scope's hint at a height, so the next read there fetches its header again."
  @spec drop_hint(scope(), non_neg_integer()) :: :ok
  def drop_hint(scope, number) do
    :ets.delete(@table, {scope, :number, number})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Keeps a verified block, and its height for `verified_at?/2`; any other evidence is ignored."
  @spec put_block(pos_integer(), term(), term()) :: :ok
  def put_block(chain_id, {:verified, %{hash: hash, number: number} = block}, source) do
    put({chain_id, :verified, number}, true)
    put({chain_id, :block, hash}, {source, block})
  end

  def put_block(_chain_id, _evidence, _source), do: :ok

  @doc "Whether the node verified a block at the selector's height for any profile of the chain."
  @spec verified_at?(pos_integer(), LassoCore.LogEvidence.selector()) :: boolean()
  def verified_at?(chain_id, {:number, number}),
    do: lookup({chain_id, :verified, number}) != :none

  def verified_at?(_chain_id, {:hash, _hash}), do: false

  # The header is decoded only when the block is missing.
  defp by_hash(chain_id, hash) do
    with :none <- lookup({chain_id, :block, hash}),
         {:ok, {source, header}} <- lookup({chain_id, :header, hash}) do
      {:header, header, source}
    else
      {:ok, {source, block}} -> {:verified, block, source}
      :none -> nil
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
