defmodule Lasso.Fleet.Publisher do
  @moduledoc "Prepares provider workers and commits a single configuration and catalog snapshot."

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.{ConfigView, Reconciler, Runtime, Source}
  alias Lasso.Providers.{Catalog, RestartCounter}
  alias Lasso.RPC.{AttemptProjection, RequestAggregate}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @owner Catalog.Owner
  @catalog_grace_ms 2_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: @owner)

  @spec push(Source.snapshot(), timeout()) :: :ok | {:error, term()}
  def push(snapshot, timeout),
    do: GenServer.call(@owner, {:push, snapshot, :retired}, timeout)

  @doc false
  @spec push_core(Source.snapshot(), :committed | :reload) :: :ok | {:error, term()}
  def push_core(snapshot, mode), do: GenServer.call(@owner, {:push, snapshot, mode}, :infinity)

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

  def handle_call({:push, {source, revision, documents}, ack}, _from, state) do
    revisions = revisions()

    result =
      with :ok <- check_revision(revisions, source, revision),
           {:ok, fleet} <- Lasso.Fleet.build(%{documents: documents, global_publication?: true}),
           :ok <- Source.validate_publication_mode(fleet) do
        generation = ConfigStore.route_generation() + 1
        config = :ets.new(:lasso_config_store, [:protected, :set, read_concurrency: true])
        ConfigView.populate(config, fleet, generation)

        previous = Catalog.snapshot()

        case publish_fleet(fleet, config, generation, :all, Map.put(revisions, source, revision)) do
          {:ok, retirement} ->
            runtime = Runtime.reconcile(previous, fleet, ack)

            if ack == :retired,
              do: Runtime.runtime_reconcile_status([retirement, runtime]),
              else: runtime

          {:error, _} = error ->
            :ets.delete(config)
            error
        end
      end

    {:reply, result, state}
  end

  defp revisions do
    case Catalog.snapshot() do
      %{source_revisions: revisions} -> revisions
      _ -> %{}
    end
  end

  defp check_revision(revisions, source, revision) do
    case Map.fetch(revisions, source) do
      {:ok, committed} when revision <= committed -> {:error, {:stale_revision, committed}}
      _ -> :ok
    end
  end

  @impl true
  def handle_info(:recover, state), do: handle_continue(:recover, state)

  def handle_info({:delete_table, table}, state) do
    if :ets.info(table, :owner) == self(), do: :ets.delete(table)
    {:noreply, state}
  end

  def handle_info(:config_view_owner_ready, state) do
    case ConfigStore.published_table() do
      table when not is_nil(table) ->
        if :ets.info(table, :owner) == self(), do: set_heir(table)

      nil ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:catalog_publication_continue, _ref, _phase}, state), do: {:noreply, state}

  defp rebuild_current do
    previous = Catalog.snapshot()
    {:ok, empty} = Lasso.Fleet.build([])
    fleet = if previous, do: Map.get(previous, :fleet, empty), else: empty
    generation = ConfigStore.route_generation()

    config =
      case ConfigStore.published_table() do
        nil ->
          nil

        table ->
          if :ets.info(table, :owner) == self() do
            table
          else
            replacement =
              :ets.new(:lasso_config_store, [:protected, :set, read_concurrency: true])

            ConfigView.populate(replacement, fleet, generation)
            replacement
          end
      end

    with {:ok, retirement} <- publish_fleet(fleet, config, generation, :instances, revisions()) do
      retirement
    end
  end

  defp publish_fleet(fleet, config, generation, workers, revisions) do
    with {:ok, started, stopped} <- Reconciler.prepare(fleet) do
      case Reconciler.prepare_chains(fleet, workers) do
        {:ok, chains} ->
          case commit(fleet, config, generation, stopped, revisions) do
            {:ok, _retirement} = committed ->
              committed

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

  defp commit(fleet, config, generation, stopped, revisions) do
    previous = Catalog.snapshot()

    with {:ok, snapshot, routes} <-
           prepare_snapshot(fleet, config, generation, previous, revisions) do
      if config, do: set_heir(config)
      :persistent_term.put(Catalog.persistent_term_key(), snapshot)
      AttemptProjection.commit_routes(generation, routes)
      Lasso.BlockSync.Registry.clear_scoped_head_snapshots()
      Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
      announce_websocket_routes(fleet)

      if previous,
        do: Process.send_after(self(), {:delete_table, previous.table}, @catalog_grace_ms)

      if previous && previous[:config_table] && previous[:config_table] != config do
        Lasso.Config.ConfigStore.Owner.schedule_delete(previous[:config_table], 30_000)
      end

      {:ok, Reconciler.retire(stopped, previous)}
    end
  end

  defp set_heir(table) do
    if owner = Process.whereis(Lasso.Config.ConfigStore.Owner) do
      :ets.setopts(table, {:heir, owner, :config_store})
    end
  end

  defp announce_websocket_routes(fleet) do
    for {{:instance, id}, %{ws_url: url}} <- fleet.rows,
        is_binary(url),
        pid = GenServer.whereis(Connection.via_instance_name(id)) do
      send(pid, :fleet_published)
    end
  end

  defp prepare_snapshot(fleet, config, generation, previous, revisions) do
    table = :ets.new(:lasso_provider_catalog, [:public, :set, read_concurrency: true])

    try do
      :ok = Catalog.populate(table, generation, fleet)
      report_warnings(fleet)
      publication_barrier(:after_catalog_populate, generation)

      routes = Catalog.routing_control_routes(table)
      plans = Catalog.routing_plans(table)

      snapshot = %{
        table: table,
        fleet: fleet,
        source_revisions: revisions,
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
