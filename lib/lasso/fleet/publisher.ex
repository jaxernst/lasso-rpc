defmodule Lasso.Fleet.Publisher do
  @moduledoc "Prepares provider workers and commits a single configuration and catalog snapshot."

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Config.ConfigStore.Owner
  alias Lasso.Fleet.{ConfigView, Reconciler, Runtime, Source}
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.{AttemptProjection, RequestAggregate}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @owner Catalog.Owner
  @catalog_grace_ms 2_000
  @compat_timeout_ms 2_000
  @recovery_timeout_ms 10_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: @owner)

  @spec push(Source.snapshot(), non_neg_integer()) :: :ok | {:error, term()}
  def push(snapshot, timeout) do
    GenServer.call(@owner, {:push, snapshot, :retired, deadline(timeout)}, timeout)
  end

  @doc false
  @spec push_core(Source.snapshot(), :committed | :reload) :: :ok | {:error, term()}
  def push_core(snapshot, mode),
    do: GenServer.call(@owner, {:push, snapshot, mode, nil}, :infinity)

  @doc false
  @spec verify_profile_runtime([map()]) :: {:ok, map()} | {:error, term()}
  def verify_profile_runtime(specs), do: GenServer.call(@owner, {:verify, specs}, :infinity)

  @doc false
  @spec recovery_pending?() :: boolean()
  def recovery_pending? do
    GenServer.call(@owner, :recovery_pending, 500)
  catch
    :exit, _ -> true
  end

  @spec rebuild() :: :ok | {:error, term()}
  def rebuild, do: GenServer.call(@owner, :rebuild, :infinity)

  @impl true
  def init(_) do
    {:ok,
     %{monitors: monitor_workers(%{}), retry: nil, attempt: 0, retirements: %{}, waiters: []},
     {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, state) do
    case Catalog.snapshot() do
      nil ->
        {:noreply, state}

      _snapshot ->
        case rebuild_current() do
          :ok ->
            state =
              if Runtime.pending_cleanups() == [],
                do: state,
                else: schedule_recovery(state, {:error, :pending_provider_cleanup})

            {:noreply, state}

          {:error, _} = error ->
            {:noreply, schedule_recovery(state, error)}
        end
    end
  end

  @impl true
  def handle_call(:rebuild, _from, state), do: {:reply, rebuild_current(), state}

  def handle_call(:recovery_pending, _from, state), do: {:reply, state.retry != nil, state}

  def handle_call({:verify, specs}, _from, state) do
    result = Runtime.verify_profile_runtime(specs)
    {:reply, result, schedule_recovery(state, result)}
  end

  def handle_call({:push, {source, revision, documents}, ack, deadline}, from, state) do
    revisions = revisions()

    with :ok <- check_revision(revisions, source, revision),
         {:ok, fleet} <- Source.build(documents),
         {:ok, physical, previous, removed} <-
           publish_documents(fleet, Map.put(revisions, source, revision), deadline) do
      deadline = deadline || deadline(@compat_timeout_ms)
      if removed != [], do: Runtime.runtime_provider_removal_barrier()

      records = if ack == :retired, do: Runtime.pending_cleanups(), else: removed
      {close, closed} = close_available(state, records, deadline)
      runtime = Runtime.reconcile(previous, fleet, ack == :reload)
      state = state |> schedule_recovery(physical) |> start_retirement(closed, deadline)

      result =
        if ack == :retired,
          do: Runtime.runtime_reconcile_status([physical, runtime, close]),
          else: Runtime.runtime_reconcile_status([runtime, close])

      state = schedule_recovery(state, result)

      if ack == :retired and result == :ok and Runtime.pending_cleanups() != [] do
        {:noreply, %{state | waiters: [{from, deadline} | live_waiters(state.waiters)]}}
      else
        {:reply, result, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp publish_documents(fleet, revisions, deadline) do
    previous = Catalog.snapshot()
    generation = ConfigStore.route_generation() + 1

    with {:ok, config} <- prepare_config_view(fleet, generation) do
      case publish_fleet(fleet, config, generation, :all, revisions, deadline) do
        {:ok, retirement, removed} ->
          {:ok, retirement, previous, removed}

        {:error, _} = error ->
          :ets.delete(config)
          error
      end
    end
  end

  defp prepare_config_view(fleet, generation) do
    table = :ets.new(:lasso_config_store, [:protected, :set, read_concurrency: true])

    try do
      :ok = ConfigView.populate(table, fleet, generation)
      {:ok, table}
    catch
      kind, reason ->
        :ets.delete(table)
        {:error, {:config_view_preparation_failed, Exception.format_banner(kind, reason)}}
    end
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
  def handle_info(:retry_runtime_reconcile, state) do
    emit_recovery(:attempted, :all)
    state = %{state | retry: nil, monitors: monitor_workers(state.monitors)}
    {:noreply, recover_pending(state)}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    if Map.has_key?(state.retirements, ref) do
      Process.demonitor(ref, [:flush])
      {:noreply, finish_retirement(state, ref, result)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    if Map.has_key?(state.retirements, ref) do
      {:noreply, finish_retirement(state, ref, {:error, {:retirement_exit, reason}})}
    else
      case Map.pop(state.monitors, ref) do
        {nil, _} ->
          {:noreply, state}

        {worker, monitors} ->
          {:noreply,
           schedule_recovery(%{state | monitors: monitors}, {:error, {:worker_down, worker}})}
      end
    end
  end

  def handle_info({:delete_table, table}, state) do
    if :ets.info(table, :owner) == self(), do: :ets.delete(table)
    {:noreply, state}
  end

  def handle_info(:config_view_owner_ready, state) do
    if snapshot = Catalog.snapshot() do
      for table <- [snapshot.table, snapshot[:config_table]],
          table != nil and :ets.info(table, :owner) == self() do
        set_heir(table)
      end
    end

    {:noreply, state}
  end

  def handle_info({:catalog_publication_continue, _ref, _phase}, state), do: {:noreply, state}

  defp close_available(state, records, deadline) do
    active =
      for {_ref, {_deadline, keys}} <- state.retirements, key <- keys, into: MapSet.new(), do: key

    records
    |> Enum.reject(fn {key, _} -> MapSet.member?(active, key) end)
    |> Runtime.close_attachments(deadline)
  end

  defp start_retirement(state, [], deadline) do
    schedule_recovery(state, Runtime.stop_withdrawn_chains(deadline))
  end

  defp start_retirement(state, records, deadline) do
    task = Task.async(fn -> Runtime.retire_attachments(records, deadline) end)
    put_in(state.retirements[task.ref], {deadline, Enum.map(records, &elem(&1, 0))})
  end

  defp finish_retirement(state, ref, result) do
    {{deadline, _keys}, retirements} = Map.pop!(state.retirements, ref)
    chains = Runtime.stop_withdrawn_chains(deadline)
    result = if result == :ok, do: chains, else: result
    state = schedule_recovery(%{state | retirements: retirements}, result)
    waiters = live_waiters(state.waiters)

    case Runtime.pending_cleanups() do
      [] ->
        Enum.each(waiters, fn {from, _} -> GenServer.reply(from, result) end)
        %{state | waiters: []}

      _ when map_size(retirements) == 0 ->
        schedule_recovery(%{state | waiters: waiters}, {:error, :pending_provider_cleanup})

      _ ->
        %{state | waiters: waiters}
    end
  end

  defp live_waiters(waiters) do
    now = System.monotonic_time(:millisecond)
    Enum.filter(waiters, fn {_, deadline} -> deadline > now end)
  end

  defp recover_pending(state) do
    fleet = (Catalog.snapshot() || %{})[:fleet]

    result =
      if fleet do
        with :ok <- rebuild_current(), do: Runtime.repair(fleet)
      else
        :ok
      end

    waiters = live_waiters(state.waiters)
    state = schedule_recovery(%{state | waiters: waiters}, result)

    if map_size(state.retirements) == 0 do
      deadline =
        Enum.reduce(waiters, deadline(@recovery_timeout_ms), fn {_, wait}, acc ->
          max(wait, acc)
        end)

      {closed_result, closed} = close_available(state, Runtime.pending_cleanups(), deadline)
      state = if result == :ok and closed_result == :ok, do: %{state | attempt: 0}, else: state

      state
      |> schedule_recovery(closed_result)
      |> start_retirement(closed, deadline)
    else
      state
    end
  end

  defp monitor_workers(monitors) do
    Enum.reduce(Runtime.supervisors() -- Map.values(monitors), monitors, fn worker, acc ->
      case Process.whereis(worker) do
        pid when is_pid(pid) -> Map.put(acc, Process.monitor(pid), worker)
        nil -> acc
      end
    end)
  end

  defp schedule_recovery(%{retry: nil} = state, {:error, reason}) do
    emit_recovery(:scheduled, reason)
    delay = min(1_000 * Integer.pow(2, min(state.attempt, 5)), 30_000)
    timer = Process.send_after(self(), :retry_runtime_reconcile, delay)
    %{state | retry: timer, attempt: state.attempt + 1}
  end

  defp schedule_recovery(state, _result), do: state

  defp emit_recovery(event, operation) do
    :telemetry.execute([:lasso, :config, :runtime_reconcile, event], %{count: 1}, %{
      operation: operation
    })
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp rebuild_current do
    previous = Catalog.snapshot()
    {:ok, empty} = Lasso.Fleet.build([])
    fleet = if previous, do: Map.get(previous, :fleet, empty), else: empty
    generation = ConfigStore.route_generation()

    case ConfigStore.published_table() do
      nil ->
        rebuild_view(fleet, nil, generation)

      view ->
        if :ets.info(view, :size) == :undefined do
          with {:ok, replacement} <- prepare_config_view(fleet, generation) do
            case rebuild_view(fleet, replacement, generation) do
              :ok ->
                :ok

              {:error, _} = error ->
                if ConfigStore.published_table() != replacement, do: :ets.delete(replacement)
                error
            end
          end
        else
          rebuild_view(fleet, view, generation)
        end
    end
  end

  defp rebuild_view(fleet, view, generation) do
    with {:ok, retirement, _removed} <-
           publish_fleet(fleet, view, generation, :instances, revisions(), nil) do
      retirement
    end
  end

  defp publish_fleet(fleet, config, generation, workers, revisions, deadline) do
    with {:ok, started, stopped} <- Reconciler.prepare(fleet) do
      case Reconciler.prepare_chains(fleet, workers) do
        {:ok, chains} ->
          case commit(fleet, config, generation, stopped, revisions, deadline) do
            {:ok, _, _} = committed ->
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

  defp commit(fleet, config, generation, stopped, revisions, deadline) do
    previous = Catalog.snapshot()

    with {:ok, snapshot, routes} <-
           prepare_snapshot(fleet, config, generation, previous, revisions) do
      if config && :ets.info(config, :owner) == self(), do: set_heir(config)
      set_heir(snapshot.table)
      removed = Runtime.record_withdrawals(previous, fleet)
      :persistent_term.put(Catalog.persistent_term_key(), snapshot)
      AttemptProjection.commit_routes(generation, routes)
      Lasso.BlockSync.Registry.clear_scoped_head_snapshots()
      Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
      announce_websocket_routes(fleet)

      if previous, do: Owner.schedule_delete(previous.table, @catalog_grace_ms)

      if previous && previous[:config_table] && previous[:config_table] != config do
        Owner.schedule_delete(previous[:config_table], 30_000)
      end

      {:ok, Reconciler.retire(stopped, previous, deadline), removed}
    end
  end

  defp set_heir(table) do
    if owner = Process.whereis(Owner) do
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
