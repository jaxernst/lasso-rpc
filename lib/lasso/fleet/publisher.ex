defmodule Lasso.Fleet.Publisher do
  @moduledoc "Prepares provider workers and commits a single configuration and catalog snapshot."

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.Reconciler
  alias Lasso.Providers.{Catalog, RestartCounter}
  alias Lasso.RPC.{AttemptProjection, RequestAggregate}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @owner Catalog.Owner
  @catalog_grace_ms 2_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: @owner)

  @spec publish(Lasso.Fleet.t(), :ets.tid(), non_neg_integer(), :all | :instances) ::
          :ok | {:error, term()}
  def publish(fleet, config, generation, workers),
    do: GenServer.call(@owner, {:publish, fleet, config, generation, workers}, :infinity)

  @spec rebuild() :: :ok | {:error, term()}
  def rebuild, do: GenServer.call(@owner, :rebuild, :infinity)

  @impl true
  def init(_) do
    RestartCounter.init_table()
    {:ok, nil, {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, state) do
    with %{table: table} <- Catalog.snapshot(),
         :undefined <- :ets.info(table, :size),
         {:error, reason} <- rebuild_current() do
      Logger.warning("Could not recover catalog: #{inspect(reason)}")
      Process.send_after(self(), :recover, 1_000)
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:rebuild, _from, state), do: {:reply, rebuild_current(), state}

  def handle_call({:publish, fleet, config, generation, workers}, _from, state) do
    {:reply, publish_fleet(fleet, config, generation, workers), state}
  end

  @impl true
  def handle_info(:recover, state), do: handle_continue(:recover, state)

  def handle_info({:delete_table, table}, state) do
    if :ets.info(table, :owner) == self(), do: :ets.delete(table)
    {:noreply, state}
  end

  def handle_info({:catalog_publication_continue, _ref, _phase}, state), do: {:noreply, state}

  defp rebuild_current do
    {:ok, empty} = Lasso.Fleet.build([])
    fleet = ConfigStore.published_fleet() || empty
    config = ConfigStore.published_table()
    publish_fleet(fleet, config, ConfigStore.route_generation(), :instances)
  end

  defp publish_fleet(fleet, config, generation, workers) do
    with {:ok, started, stopped} <- Reconciler.prepare(fleet) do
      case Reconciler.prepare_chains(fleet, workers) do
        {:ok, chains} ->
          case commit(fleet, config, generation, stopped) do
            :ok ->
              :ok

            {:error, _} = error ->
              Reconciler.stop_chains(chains)
              Reconciler.stop(started)
              error
          end

        {:error, _} = error ->
          Reconciler.stop(started)
          error
      end
    end
  end

  defp commit(fleet, config, generation, stopped) do
    previous = Catalog.snapshot()

    with {:ok, snapshot, routes} <- prepare_snapshot(fleet, config, generation, previous) do
      :persistent_term.put(Catalog.persistent_term_key(), snapshot)
      AttemptProjection.commit_routes(generation, routes)
      Lasso.BlockSync.Registry.clear_scoped_head_snapshots()
      Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
      announce_websocket_routes(fleet)

      if previous,
        do: Process.send_after(self(), {:delete_table, previous.table}, @catalog_grace_ms)

      Reconciler.retire(stopped, previous)
    end
  end

  defp announce_websocket_routes(fleet) do
    for {{:instance, id}, %{ws_url: url}} <- fleet.rows,
        is_binary(url),
        pid = GenServer.whereis(Connection.via_instance_name(id)) do
      send(pid, :fleet_published)
    end
  end

  defp prepare_snapshot(fleet, config, generation, previous) do
    table = :ets.new(:lasso_provider_catalog, [:public, :set, read_concurrency: true])

    try do
      :ok = Catalog.populate(table, generation, fleet)
      report_warnings(fleet)
      publication_barrier(:after_catalog_populate, generation)

      routes = Catalog.routing_control_routes(table)
      plans = Catalog.routing_plans(table)

      snapshot = %{
        table: table,
        config_table: config,
        generation: generation,
        routing_plans: plans,
        request_budgets: Catalog.request_budgets(table),
        request_aggregates: RequestAggregate.prepare(generation, plans, previous),
        head_scopes_by_instance: fleet.head_scopes
      }

      publication_barrier(:after_control_populate, generation)
      publication_barrier(:before_pointer_swap, generation)

      :ok = AttemptProjection.prepare_routes(generation, routes)

      unless AttemptProjection.routes_ready?(generation, routes),
        do: raise("incomplete routing control publication")

      {:ok, snapshot, routes}
    catch
      kind, reason ->
        :ets.delete(table)

        if previous && :ets.info(previous.table, :size) != :undefined do
          AttemptProjection.reconcile_routes(
            previous.generation,
            Catalog.routing_control_routes(previous.table)
          )
        end

        message = Exception.format_banner(kind, reason)

        :telemetry.execute([:lasso, :provider_catalog, :rebuild_failed], %{count: 1}, %{
          trigger: :config_change,
          message: message
        })

        {:error, {:catalog_publication_failed, message}}
    end
  end

  defp report_warnings(fleet) do
    for warning <- fleet.warnings do
      case warning do
        %{kind: :chain_config, profile: profile, chain: chain, reason: reason} ->
          Logger.warning(
            "Chain #{chain} validation failed for profile #{profile}: #{inspect(reason)}"
          )

        %{reason: :instance_identity_collision} ->
          metadata = %{
            instance_id: warning.instance_id,
            chain_id: warning.chain,
            provider_id: warning.provider
          }

          Logger.error(
            "Provider instance identity collision; keeping existing catalog entry",
            Map.to_list(Map.put(metadata, :profile, warning.profile))
          )

          :telemetry.execute(
            [:lasso, :provider_catalog, :identity_collision],
            %{count: 1},
            metadata
          )

        _ ->
          :ok
      end
    end
  end

  defp publication_barrier(phase, generation) do
    case Application.get_env(:lasso, :catalog_publication_barrier) do
      {observer, ref} when is_pid(observer) and is_reference(ref) ->
        send(observer, {:catalog_publication_phase, self(), ref, phase, generation})

        receive do
          {:catalog_publication_continue, ^ref, ^phase} -> :ok
        end

      _other ->
        :ok
    end
  end
end
