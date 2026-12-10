defmodule Lasso.Fleet.Tables do
  @moduledoc false
  use GenServer

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @spec allocate(atom()) :: :ets.tid()
  def allocate(name), do: GenServer.call(__MODULE__, {:allocate, name})

  @spec release(:ets.tid(), non_neg_integer()) :: :ok
  def release(table, delay \\ 0), do: GenServer.cast(__MODULE__, {:release, table, delay})

  @impl true
  def init(state) do
    Lasso.Providers.RestartCounter.init_table()
    {:ok, state}
  end

  @impl true
  def handle_call({:allocate, name}, {publisher, _}, state) do
    {monitor, pending} =
      Map.get_lazy(state, publisher, fn -> {Process.monitor(publisher), []} end)

    table = :ets.new(name, [:public, :set, read_concurrency: true])
    {:reply, table, Map.put(state, publisher, {monitor, [table | pending]})}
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
    snapshot = Lasso.Providers.Catalog.snapshot() || %{}

    for table <- pending -- [snapshot[:table], snapshot[:config_table]],
        do: Process.send_after(self(), {:delete, table}, 30_000)

    {:noreply, state}
  end
end
