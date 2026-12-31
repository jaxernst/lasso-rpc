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
  its last 64 headers, counted as it sent them, until it leaves the fleet. That covers the newest
  32 heights of a feed without gaps that replaced up to 32 of those blocks, and counting headers
  rather than heights means one absurd height can't push the others out. An instance whose chain
  identity is rejected has none.

  Rows are `{{chain_id, number, instance_id, hash}, order, parent_hash, header}` in an ordered
  table owned by the engine supervisor, plus `{{chain_id}}` for a chain someone asked about. Only
  the instance's own Worker writes its rows.
  """

  alias Lasso.Providers.ChainIdentity
  alias Lasso.RPC.LogProof

  @table :lasso_held_headers
  @per_instance 64
  @max_number 0xFFFFFFFFFFFFFFFF

  @type header :: %{
          hash: <<_::256>>,
          parent_hash: <<_::256>>,
          number: non_neg_integer(),
          timestamp: non_neg_integer(),
          receipts_root: binary(),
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
  Every header held at a height, one for each block and the instance that sent it. The first call
  for a chain starts holding its headers.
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
  Whether a block is still on the held chain: it is the newest held block, or parent links lead
  back to it from there through held headers.

  The newest is the highest of the headers each instance sent last, so an instance that replaced
  its blocks no longer speaks for the old ones. When instances name different blocks at that
  height, each is newest. A gap in the held headers ends the walk, so `false` can also mean that
  Lasso doesn't know.
  """
  @spec on_chain?(pos_integer(), <<_::256>>) :: boolean()
  def on_chain?(chain_id, hash) do
    row = {{chain_id, :"$1", :"$2", :"$3"}, :"$4", :"$5", :_}
    rows = :ets.select(@table, [{row, [], [{{:"$1", :"$2", :"$3", :"$4", :"$5"}}]}])
    rows = for row <- rows, admitted?(elem(row, 1)), do: row
    parents = Map.new(rows, fn {_number, _instance, hash, _order, parent} -> {hash, parent} end)

    latest =
      rows
      |> Enum.group_by(&elem(&1, 1))
      |> Enum.map(fn {_instance, sent} -> Enum.max_by(sent, &elem(&1, 3)) end)

    newest = latest |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> nil end)

    Enum.any?(latest, fn {number, _instance, tip, _order, _parent} ->
      number == newest and leads_to?(tip, hash, parents)
    end)
  end

  @doc "Holds a `newHeads` payload that hashes to its own hash, once someone has asked for the chain."
  @spec put(pos_integer(), String.t(), map()) :: :ok
  def put(chain_id, instance_id, payload) do
    with true <- asked?(chain_id),
         {:verified, %{parent_hash: <<_::256>>, bloom: <<_::2048>>, number: number} = header}
         when number <= @max_number <- LogProof.verify_header(payload) do
      key = {chain_id, number, instance_id, header.hash}
      order = System.unique_integer([:monotonic])
      header = Map.put(header, :instance_id, instance_id)
      :ets.insert(@table, {key, order, header.parent_hash, header})
      drop_oldest(chain_id, instance_id)
    end

    :ok
  end

  @doc "Drops an instance's headers after the final profile releases it."
  @spec remove_instance(pos_integer(), String.t()) :: :ok
  def remove_instance(chain_id, instance_id) do
    :ets.match_delete(@table, {{chain_id, :_, instance_id, :_}, :_, :_, :_})
    :ok
  end

  defp asked?(chain_id), do: :ets.member(@table, {chain_id})

  defp admitted?(instance_id), do: ChainIdentity.check(instance_id, :ws) == :ok

  defp leads_to?(hash, hash, _parents), do: true

  defp leads_to?(from, hash, parents) do
    case parents do
      %{^from => parent} -> leads_to?(parent, hash, parents)
      _gap -> false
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
