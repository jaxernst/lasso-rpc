defmodule Lasso.BlockSync.HeldHeaders do
  @moduledoc """
  The latest `newHeads` headers each upstream sent, kept whole enough to read their logs blooms.

  Lasso holds a chain's headers from the first time `at/2` or `named/2` asks for them, so a chain
  nobody asks about costs one table lookup per header. From then on the process that receives a
  header hashes it and holds it only when it hashes to its own `hash`, which binds the bloom, the
  parent and the height. That doesn't show the block is on the chain, nor that the bloom holds the
  block's logs.

  Upstreams may name different blocks at one height, and one upstream may replace its own, so a
  height can hold several headers, each credited to the instance that sent it. An instance keeps
  its last 64 headers, counted as it sent them, until it leaves the fleet or every chain that uses
  it sleeps. That covers the newest 32 heights of a feed without gaps that replaced up to 32 of
  those blocks, and counting headers rather than heights means one absurd height can't push the
  others out. An instance whose chain identity is rejected has none.

  A head that can't be held still says its instance moved on. Its height counts towards the newest,
  with no hash to walk back from, so an older block another instance sent last can't pass for the
  newest. If the height can't be read either, the instance has no newest header.

  Rows are `{{chain_id, number, instance_id, hash}, order, parent_hash, header}` in an ordered
  table owned by the engine supervisor, plus `{{chain_id, instance_id}, number, hash}` for the
  head an instance sent last, its hash `nil` if it couldn't be held, and `{{chain_id}}` for a chain
  someone asked about. Only the instance's own Worker writes its rows.
  """

  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.ChainIdentity
  alias Lasso.RPC.LogProof

  @table :lasso_held_headers
  @per_instance 64
  @max_uint64 0xFFFFFFFFFFFFFFFF

  # A header of any size can hash to its own hash, so every held field has a fixed size or bound.
  defguardp holdable(header)
            when byte_size(header.parent_hash) == 32 and byte_size(header.receipts_root) == 32 and
                   byte_size(header.bloom) == 256 and header.number <= @max_uint64 and
                   header.timestamp <= @max_uint64

  @type header :: %{
          hash: <<_::256>>,
          parent_hash: <<_::256>>,
          number: non_neg_integer(),
          timestamp: non_neg_integer(),
          receipts_root: <<_::256>>,
          bloom: <<_::2048>>,
          instance_id: String.t()
        }

  @doc false
  @spec create_table!() :: atom()
  def create_table! do
    :ets.new(@table, [
      :named_table,
      :public,
      :ordered_set,
      read_concurrency: true,
      write_concurrency: true
    ])
  end

  @doc """
  Every header held at a height, one for each block and the instance that sent it, including blocks
  since replaced. The first call for a chain starts holding its headers.
  """
  @spec at(pos_integer(), non_neg_integer()) :: [header()]
  def at(chain_id, number), do: held(chain_id, {chain_id, number, :_, :_})

  @doc "Every header held for a block, by its hash. The first call starts holding, as for `at/2`."
  @spec named(pos_integer(), <<_::256>>) :: [header()]
  def named(chain_id, hash), do: held(chain_id, {chain_id, :_, :_, hash})

  defp held(chain_id, key) do
    if not asked?(chain_id), do: :ets.insert(@table, {{chain_id}})

    for header <- :ets.select(@table, [{{key, :_, :_, :"$1"}, [], [:"$1"]}]),
        admitted?(header.instance_id),
        do: header
  end

  @doc """
  Whether a block is on the newest chain Lasso holds: it is the newest block, or parent links lead
  back to it from there through held headers.

  The newest is the highest of the heads each instance sent last, so an instance that replaced its
  blocks no longer speaks for the old ones. When instances name different blocks at that height,
  each is newest. If no head at that height could be held, no block is on the chain until some
  instance sends one that can, at that height or above. A gap in the held headers ends the walk,
  so `false` can also mean that Lasso doesn't know.

  An instance that disconnects or lags keeps its last head, so `true` doesn't mean the block is on
  the chain's current head.
  """
  @spec on_chain?(pos_integer(), <<_::256>>) :: boolean()
  def on_chain?(chain_id, hash) do
    sent = {{{chain_id, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}

    latest =
      for {instance_id, number, tip} <- :ets.select(@table, [sent]),
          admitted?(instance_id),
          uniq: true,
          do: {number, tip}

    newest = latest |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> nil end)

    Enum.any?(latest, fn {number, tip} ->
      number == newest and leads_to?(chain_id, number, tip, hash)
    end)
  end

  @doc """
  Holds a `newHeads` payload that hashes to its own hash, once someone has asked for the chain. Any
  other payload leaves the instance's newest head as a height alone, or clears it if the height can't
  be read.
  """
  @spec put(pos_integer(), String.t(), map()) :: :ok
  def put(chain_id, instance_id, payload) do
    if asked?(chain_id) do
      case LogProof.verify_header(payload) do
        {:verified, header} when holdable(header) -> hold(chain_id, instance_id, header)
        _other -> move_on(chain_id, instance_id, payload)
      end
    end

    :ok
  end

  @doc "Drops an instance's headers once no profile, or only sleeping chains, use it."
  @spec remove_instance(pos_integer(), String.t()) :: :ok
  def remove_instance(chain_id, instance_id) do
    :ets.match_delete(@table, {{chain_id, :_, instance_id, :_}, :_, :_, :_})
    :ets.delete(@table, {chain_id, instance_id})
    :ok
  end

  defp hold(chain_id, instance_id, %{number: number, hash: hash} = header) do
    order = System.unique_integer([:monotonic])
    # The list of transactions has no bound, and the header's hash doesn't cover it.
    held = header |> Map.delete(:transactions) |> Map.put(:instance_id, instance_id)

    :ets.insert(@table, [
      {{chain_id, number, instance_id, hash}, order, header.parent_hash, held},
      {{chain_id, instance_id}, number, hash}
    ])

    drop_oldest(chain_id, instance_id)
  end

  defp move_on(chain_id, instance_id, payload) do
    case Quantity.decode(payload["number"]) do
      {:ok, number} when number <= @max_uint64 ->
        :ets.insert(@table, {{chain_id, instance_id}, number, nil})

      _unreadable ->
        :ets.delete(@table, {chain_id, instance_id})
    end
  end

  defp asked?(chain_id), do: :ets.member(@table, {chain_id})

  defp admitted?(instance_id), do: ChainIdentity.check(instance_id, :ws) == :ok

  defp leads_to?(_chain_id, _number, hash, hash), do: true

  # No header has a `nil` hash, so a head that couldn't be held leads nowhere.
  #
  # A held header hashes to its own hash, so any instance's copy names the same parent. The walk
  # starts from an accepted instance's newest head, and the hash each header names proves the one
  # below it, so a header from an instance rejected since is as good as any other.
  defp leads_to?(chain_id, number, from, hash) do
    held = {{{chain_id, number, :_, from}, :_, :"$1", :_}, [], [:"$1"]}

    case :ets.select(@table, [held], 1) do
      {[parent], _more} -> leads_to?(chain_id, number - 1, parent, hash)
      :"$end_of_table" -> false
    end
  end

  defp drop_oldest(chain_id, instance_id) do
    row = {{chain_id, :"$1", instance_id, :"$2"}, :"$3", :_, :_}

    @table
    |> :ets.select([{row, [], [{{:"$3", :"$1", :"$2"}}]}])
    |> Enum.sort(:desc)
    |> Enum.drop(@per_instance)
    |> Enum.each(fn {_order, number, hash} ->
      :ets.delete(@table, {chain_id, number, instance_id, hash})
    end)
  end
end
