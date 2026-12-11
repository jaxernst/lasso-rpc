defmodule Lasso.Fleet.Tables do
  @moduledoc false
  use GenServer

  alias Lasso.Fleet.Runtime
  alias Lasso.Providers.{Catalog, RestartCounter}

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @spec allocate(atom()) :: {:ok, :ets.tid()} | {:error, :fleet_tables_unavailable}
  def allocate(name), do: call({:allocate, name})

  @spec commit(Catalog.snapshot()) ::
          {:ok, [Runtime.cleanup()]}
          | {:error, :fleet_tables_unavailable}
  def commit(snapshot), do: call({:commit, snapshot})

  @spec snapshot() :: {:ok, Catalog.snapshot() | nil} | {:error, :fleet_tables_unavailable}
  def snapshot, do: call(:snapshot)

  defp call(message) do
    GenServer.call(__MODULE__, message, :infinity)
  catch
    :exit, _ -> {:error, :fleet_tables_unavailable}
  end

  @spec release(:ets.tid(), non_neg_integer()) :: :ok
  def release(table, delay \\ 0), do: GenServer.cast(__MODULE__, {:release, table, delay})

  @impl true
  def init(state) do
    RestartCounter.init_table()
    {:ok, state}
  end

  @impl true
  def handle_call({:allocate, name}, {publisher, _}, state) do
    {monitor, pending} =
      Map.get_lazy(state, publisher, fn -> {Process.monitor(publisher), []} end)

    table = :ets.new(name, [:public, :set, read_concurrency: true])
    {:reply, {:ok, table}, Map.put(state, publisher, {monitor, [table | pending]})}
  end

  def handle_call(:snapshot, _from, state), do: {:reply, {:ok, Catalog.snapshot()}, state}

  def handle_call({:commit, snapshot}, _from, state) do
    result =
      if :ets.info(snapshot.table, :owner) == self() and
           :ets.info(snapshot.config_table, :owner) == self() do
        previous = Catalog.snapshot()
        removed = Runtime.record_withdrawals(previous, snapshot.fleet)
        :persistent_term.put(Catalog.persistent_term_key(), snapshot)
        {:ok, removed}
      else
        {:error, :fleet_tables_unavailable}
      end

    {:reply, result, state}
  end

  @impl true
  def handle_cast({:release, table, delay}, state) do
    Process.send_after(self(), {:delete, table}, delay)
    {:noreply, state}
  end

  @impl true
  def handle_info({:delete, table}, state) do
    if :ets.info(table, :owner) == self(), do: :ets.delete(table)

    {:noreply,
     Map.new(state, fn {pid, {monitor, pending}} ->
       {pid, {monitor, List.delete(pending, table)}}
     end)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {{_, pending}, state} = Map.pop!(state, pid)
    snapshot = Catalog.snapshot() || %{}

    for table <- pending -- [snapshot[:table], snapshot[:config_table]],
        do: Process.send_after(self(), {:delete, table}, 30_000)

    {:noreply, state}
  end
end
