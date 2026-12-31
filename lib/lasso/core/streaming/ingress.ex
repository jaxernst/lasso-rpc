defmodule Lasso.Core.Streaming.Ingress do
  @moduledoc """
  Node-local admission for payload-bearing internal WebSocket messages.

  A message is charged to its recipient before it is sent and released once it is processed. The
  charge is the message's external term size, at least 4 KiB. It bounds admission and isn't a
  measurement of memory.

  One process decides every reservation, so the recipient limit and the node limit are both exact:
  senders can't race, a refusal charges nothing, and a sender's death can't leave half a charge.
  Released bytes are free for the next reservation. A recipient that ends gives back what it still
  holds.

  The table has one row for each charged message, and the application owns it. A restarted process
  adds up the rows, so it keeps what is queued. Releasing marks the row before telling the process,
  so a release made while no process runs still counts.

  A sender killed after its charge and before its send leaves that charge on the recipient until the
  recipient ends.

  This budget is separate from retained replay history and downstream delivery in
  `ContinuityBudget`. Their configured node limits form the combined envelope.
  """

  use GenServer

  @table :lasso_stream_ingress
  @node_bytes 128 * 1_024 * 1_024
  @owner_bytes 32 * 1_024 * 1_024
  @least_charge 4_096

  @type token :: {GenServer.server(), atom(), {pid(), reference()}}
  @type error :: {:error, :budget_unavailable | :recipient_down | :owner_bytes | :node_capacity}

  @spec create_table!(atom()) :: atom()
  def create_table!(table \\ @table), do: :ets.new(table, [:named_table, :public, :ordered_set, write_concurrency: true])

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Reserves memory before sending; overload must be handled by the stream owner."
  @spec send(GenServer.server(), term(), :info | :cast, GenServer.server()) :: :ok | error()
  def send(destination, message, kind \\ :info, ingress \\ __MODULE__)
      when kind in [:info, :cast] do
    with pid when is_pid(pid) <- GenServer.whereis(destination),
         true <- Process.alive?(pid),
         {:ok, token} <- reserve(ingress, pid, :erlang.external_size(message)) do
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

  @spec reserve(GenServer.server(), pid(), non_neg_integer()) :: {:ok, token()} | error()
  def reserve(ingress \\ __MODULE__, owner, bytes)
      when is_pid(owner) and is_integer(bytes) and bytes >= 0 do
    with {:ok, table, key} <- call(ingress, {:reserve, owner, max(bytes, @least_charge)}) do
      {:ok, {ingress, table, key}}
    end
  end

  @spec release(token() | nil) :: :ok
  def release(nil), do: :ok

  def release({ingress, table, key}) do
    if :ets.update_element(table, key, {3, true}), do: GenServer.cast(ingress, {:release, key})
    :ok
  rescue
    # The application has stopped, and the table with it.
    ArgumentError -> :ok
  end

  @spec stats(GenServer.server()) :: map() | error()
  def stats(ingress \\ __MODULE__), do: call(ingress, :stats)

  # A late reply would lose a charge, so the caller waits for as long as the process lives.
  defp call(ingress, request) do
    GenServer.call(ingress, request, :infinity)
  catch
    :exit, _reason -> {:error, :budget_unavailable}
  end

  @impl true
  def init(opts) do
    state = %{
      table: Keyword.get(opts, :table, @table),
      node_bytes: limit(opts, :node_bytes, :websocket_ingress_node_byte_limit, @node_bytes),
      owner_bytes: limit(opts, :owner_bytes, :websocket_ingress_owner_byte_limit, @owner_bytes),
      used_bytes: 0,
      owners: %{},
      rejected: 0,
      released: 0,
      reclaimed: 0
    }

    unless state.owner_bytes in @least_charge..state.node_bytes//1 do
      raise ArgumentError, "invalid WebSocket ingress limits"
    end

    {:ok, Enum.reduce(:ets.tab2list(state.table), state, &restore/2)}
  end

  defp limit(opts, option, setting, default) do
    limit = Keyword.get(opts, option, Application.get_env(:lasso, setting, default))
    if is_integer(limit), do: limit, else: raise(ArgumentError, "invalid WebSocket ingress limits")
  end

  defp restore({key, _bytes, true}, state) do
    :ets.delete(state.table, key)
    state
  end

  defp restore({{owner, _ref}, bytes, false}, state), do: charge(state, owner, bytes)

  @impl true
  def handle_call({:reserve, owner, bytes}, {sender, _tag}, state) do
    cond do
      # Nobody would send the message or release it.
      not Process.alive?(sender) ->
        {:noreply, state}

      Map.get(state.owners, owner, 0) + bytes > state.owner_bytes ->
        {:reply, {:error, :owner_bytes}, %{state | rejected: state.rejected + 1}}

      state.used_bytes + bytes > state.node_bytes ->
        {:reply, {:error, :node_capacity}, %{state | rejected: state.rejected + 1}}

      true ->
        key = {owner, make_ref()}
        :ets.insert(state.table, {key, bytes, false})
        {:reply, {:ok, state.table, key}, charge(state, owner, bytes)}
    end
  end

  def handle_call(:stats, _from, state) do
    stats = Map.drop(state, [:table, :owners])
    {:reply, Map.put(stats, :messages, :ets.info(state.table, :size)), state}
  end

  @impl true
  def handle_cast({:release, {owner, _ref} = key}, state) do
    case :ets.take(state.table, key) do
      [{_key, bytes, _released?}] ->
        {:noreply, charge(%{state | released: state.released + 1}, owner, -bytes)}

      [] ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, _monitor, :process, owner, _reason}, state) do
    {bytes, owners} = Map.pop(state.owners, owner, 0)
    messages = :ets.select_delete(state.table, [{{{owner, :_}, :_, :_}, [], [true]}])

    {:noreply,
     %{
       state
       | owners: owners,
         used_bytes: state.used_bytes - bytes,
         reclaimed: state.reclaimed + messages
     }}
  end

  # A recipient is watched from its first charge until it ends.
  defp charge(state, owner, bytes) do
    unless is_map_key(state.owners, owner), do: Process.monitor(owner)

    %{
      state
      | owners: Map.update(state.owners, owner, bytes, &(&1 + bytes)),
        used_bytes: state.used_bytes + bytes
    }
  end
end
