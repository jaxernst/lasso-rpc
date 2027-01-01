defmodule Lasso.Fleet.Tables do
  @moduledoc "Serializes fleet commits and Publisher takeover reads."
  use GenServer

  alias Lasso.Fleet.Runtime
  alias Lasso.Providers.{Catalog, ChainSleep, RestartCounter}

  @views :lasso_fleet_views
  @read_grace_ms 2_000

  @doc false
  @spec create_views() :: atom()
  def create_views do
    :ets.new(@views, [:named_table, :public, :set, read_concurrency: true])
  end

  # A host can replace the table owner between capturing a publication and reading it.
  @doc false
  @spec lookup(pos_integer() | nil, :config | :catalog, term(), term()) :: term()
  def lookup(publication, view, key, default) do
    :ets.lookup_element(@views, {publication, view, key}, 2, default)
  rescue
    ArgumentError -> default
  end

  @doc false
  @spec instance_ids(pos_integer() | nil) :: [String.t()]
  def instance_ids(publication) do
    :ets.select(@views, [{{{publication, :catalog, {:instance, :"$1"}}, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @doc false
  @spec published?(pos_integer() | nil) :: boolean()
  def published?(publication) do
    :ets.member(@views, {:retire, publication})
  rescue
    ArgumentError -> false
  end

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @spec commit(map()) ::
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

  @impl true
  def init(state) do
    RestartCounter.init_table()
    {:ok, schedule_sweep(state)}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, {:ok, Catalog.snapshot()}, state}

  def handle_call({:commit, snapshot}, _from, state) do
    previous = Catalog.snapshot()
    {config, snapshot} = Map.pop!(snapshot, :config_rows)
    {catalog, snapshot} = Map.pop!(snapshot, :catalog_rows)
    publication = snapshot.publication

    # Mark the candidate before inserting any rows. A restart can reclaim an
    # interrupted commit, while sweep always protects the visible publication.
    mark_retired(publication)
    :ets.insert(@views, for({key, value} <- config, do: {{publication, :config, key}, value}))
    :ets.insert(@views, for({key, value} <- catalog, do: {{publication, :catalog, key}, value}))
    if previous, do: mark_retired(previous.publication)

    removed = Runtime.record_withdrawals(previous, snapshot.fleet)
    ChainSleep.carry_over(previous, snapshot.fleet.profiles)
    :persistent_term.put(Catalog.persistent_term_key(), snapshot)
    {:reply, {:ok, removed}, schedule_sweep(state)}
  end

  @impl true
  def handle_info(:sweep, _state) do
    current = Catalog.publication()
    now = System.monotonic_time(:millisecond)

    for publication <-
          :ets.select(@views, [
            {{{:retire, :"$1"}, :"$2"}, [{:"/=", :"$1", current}, {:"=<", :"$2", now}], [:"$1"]}
          ]) do
      :ets.match_delete(@views, {{publication, :_, :_}, :_})
      :ets.delete(@views, {:retire, publication})
    end

    pending =
      :ets.select_count(@views, [{{{:retire, :"$1"}, :_}, [{:"/=", :"$1", current}], [true]}])

    {:noreply, if(pending == 0, do: %{}, else: schedule_sweep(%{}))}
  end

  defp mark_retired(publication) do
    :ets.insert(
      @views,
      {{:retire, publication}, System.monotonic_time(:millisecond) + @read_grace_ms}
    )
  end

  defp schedule_sweep(%{sweep: _} = state), do: state

  defp schedule_sweep(state),
    do: Map.put(state, :sweep, Process.send_after(self(), :sweep, @read_grace_ms))
end
