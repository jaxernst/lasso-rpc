defmodule Lasso.Core.Streaming.Ingress do
  @moduledoc """
  Node-local admission for payload-bearing internal WebSocket messages.

  A message is charged to its recipient before it is sent and released once it is processed. The
  charge is the message's external term size, at least 4 KiB. It bounds admission and isn't a
  measurement of memory.

  Each recipient has one row with the bytes and messages it holds, updated atomically, so senders
  that meet at one recipient never have to try again. The node has one more row: what the last audit
  found in all recipients' rows, and what was admitted since. A message is admitted when both plus
  its own charge fit the node limit, in one conditional update. A refusal takes back only the
  recipient's charge.

  Every 100 ms the audit drops the rows of dead recipients, adds up the rest and takes away what had
  been admitted when it began. A message admitted meanwhile is already in its recipient's row, so it
  is counted once or twice until the next audit, never missed. Released bytes free the node's room at
  that audit, and a restarted auditor starts with one. The application owns the table, so a restart
  keeps what is queued.

  A sender killed between its charge and its send leaves that charge on the recipient until the
  recipient ends.

  This budget is separate from retained replay history and downstream delivery in
  `ContinuityBudget`. Their configured node limits form the combined envelope.
  """

  use GenServer

  @table :lasso_stream_ingress
  @node_bytes 128 * 1_024 * 1_024
  @owner_bytes 32 * 1_024 * 1_024
  @least_charge 4_096

  @type token :: {:ets.tid(), pid(), pos_integer(), reference()}
  @type error ::
          {:error,
           :budget_unavailable
           | :recipient_down
           | :owner_bytes
           | :node_capacity}

  @spec create_tables!(keyword()) :: atom()
  def create_tables!(opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    node_bytes =
      Keyword.get(
        opts,
        :node_bytes,
        Application.get_env(:lasso, :websocket_ingress_node_byte_limit, @node_bytes)
      )

    owner_bytes =
      Keyword.get(
        opts,
        :owner_bytes,
        Application.get_env(:lasso, :websocket_ingress_owner_byte_limit, @owner_bytes)
      )

    unless Enum.all?(
             [node_bytes, owner_bytes],
             &(is_integer(&1) and &1 > 0)
           ) and
             owner_bytes >= @least_charge and owner_bytes <= node_bytes do
      raise ArgumentError, "invalid WebSocket ingress limits"
    end

    table =
      :ets.new(table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    config = %{
      node_bytes: node_bytes,
      owner_bytes: owner_bytes
    }

    :ets.insert(table, {:config, config})
    :ets.insert(table, {:node, 0, 0, 0, 0})
    :ets.insert(table, {:stats, 0, 0, 0})
    table
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Reserves memory before sending; overload must be handled by the stream owner."
  @spec send(GenServer.server(), term(), :info | :cast, atom()) :: :ok | error()
  def send(destination, message, kind \\ :info, table \\ @table) when kind in [:info, :cast] do
    with pid when is_pid(pid) <- GenServer.whereis(destination),
         true <- Process.alive?(pid),
         {:ok, token} <- reserve(table, pid, :erlang.external_size(message)) do
      envelope = {:stream_ingress, token, message}

      case kind do
        :info -> Kernel.send(pid, envelope)
        :cast -> GenServer.cast(pid, envelope)
      end

      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :recipient_down}
    end
  end

  @doc "Releases an admitted envelope exactly once, including on handler failure."
  @spec consume(token() | nil, (-> result)) :: result when result: term()
  def consume(token, fun) when is_function(fun, 0) do
    fun.()
  after
    release(token)
  end

  @spec reserve(atom(), pid(), non_neg_integer()) :: {:ok, token()} | error()
  def reserve(table, owner, bytes) when is_pid(owner) and is_integer(bytes) and bytes >= 0 do
    table = :ets.whereis(table)
    [{:config, config}] = :ets.lookup(table, :config)
    charge = max(bytes, @least_charge)

    cond do
      charge > config.owner_bytes ->
        reject(table, :owner_bytes)

      not Process.alive?(owner) ->
        reject(table, :recipient_down)

      owner_bytes(table, owner) + charge > config.owner_bytes ->
        reject(table, :owner_bytes)

      true ->
        reserve_owner(table, owner, charge, config)
    end
  rescue
    ArgumentError -> {:error, :budget_unavailable}
  end

  defp owner_bytes(table, owner) do
    case :ets.lookup(table, {:owner, owner}) do
      [{_, bytes, _}] -> bytes
      [] -> 0
    end
  end

  defp admit_node(table, charge, limit) do
    :ets.select_replace(table, [
      {{:node, :"$1", :"$2", :"$3", :"$4"}, [{:"=<", {:+, {:+, :"$1", :"$2"}, charge}, limit}],
       [{{:node, :"$1", {:+, :"$2", charge}, :"$3", {:+, :"$4", 1}}}]}
    ])
  end

  defp reserve_owner(table, owner, charge, config) do
    released = :atomics.new(1, signed: false)

    [bytes, _count] =
      :ets.update_counter(table, {:owner, owner}, [{2, charge}, {3, 1}], {{:owner, owner}, 0, 0})

    cond do
      not Process.alive?(owner) ->
        debit_owner(table, owner, charge)
        reject(table, :recipient_down)

      bytes > config.owner_bytes ->
        debit_owner(table, owner, charge)
        reject(table, :owner_bytes)

      true ->
        if admit_node(table, charge, config.node_bytes) == 0 do
          debit_owner(table, owner, charge)
          reject(table, :node_capacity)
        else
          {:ok, {table, owner, charge, released}}
        end
    end
  end

  defp reject(table, reason) do
    :ets.update_counter(table, :stats, {2, 1})
    {:error, reason}
  end

  @spec release(token() | nil) :: :ok
  def release(nil), do: :ok

  def release({table, owner, bytes, released}) do
    if :atomics.compare_exchange(released, 1, 0, 1) == :ok do
      debit_owner(table, owner, bytes)
      :ets.update_counter(table, :stats, {3, 1})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec stats(atom()) :: map()
  def stats(table \\ @table) do
    [{:config, config}] = :ets.lookup(table, :config)

    [{:node, cached_bytes, since_bytes, cached_msgs, since_msgs}] = :ets.lookup(table, :node)

    [{:stats, rejected, released, reclaimed}] = :ets.lookup(table, :stats)

    Map.merge(config, %{
      used_bytes: cached_bytes,
      admission_bytes: cached_bytes + since_bytes,
      cached_bytes: cached_bytes,
      since_bytes: since_bytes,
      cached_messages: cached_msgs,
      since_messages: since_msgs,
      owner_count: :ets.select_count(table, [{{{:owner, :_}, :_, :_}, [], [true]}]),
      messages: cached_msgs,
      admission_messages: cached_msgs + since_msgs,
      rejected: rejected,
      released: released,
      reclaimed: reclaimed
    })
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    audit(table)
    Process.send_after(self(), :audit, 100)
    {:ok, table}
  end

  @impl true
  def handle_info(:audit, table) do
    audit(table)
    Process.send_after(self(), :audit, 100)
    {:noreply, table}
  end

  @spec audit(atom()) :: :ok
  def audit(table \\ @table) do
    [{:node, cached, since, cached_msgs, since_msgs}] = :ets.lookup(table, :node)
    {bytes, messages} = live_usage(table)

    :ets.update_counter(table, :node, [
      {2, bytes - cached},
      {3, -since},
      {4, messages - cached_msgs},
      {5, -since_msgs}
    ])

    :ok
  end

  defp live_usage(table) do
    Enum.reduce(:ets.match_object(table, {{:owner, :_}, :_, :_}), {0, 0}, fn
      {{:owner, owner} = key, used, count}, {bytes, messages} ->
        if Process.alive?(owner) do
          {bytes + used, messages + count}
        else
          case :ets.take(table, key) do
            [{^key, _, reclaimed}] -> :ets.update_counter(table, :stats, {4, reclaimed})
            [] -> :ok
          end

          {bytes, messages}
        end
    end)
  end

  defp debit_owner(table, owner, bytes) do
    :ets.update_counter(table, {:owner, owner}, [{2, -bytes}, {3, -1}])
    :ok
  rescue
    # The audit has dropped this dead recipient's row.
    ArgumentError -> :ok
  end
end
