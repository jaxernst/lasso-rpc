defmodule Lasso.Fleet.Publisher do
  @moduledoc "Prepares provider workers and commits a single configuration and catalog snapshot."

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.{ConfigView, Reconciler, Runtime, Source, Tables}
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

  @spec mutate(([map()] -> {:ok, [map()], term()} | {:error, term()})) :: term()
  def mutate(edit), do: GenServer.call(@owner, {:mutate, edit}, :infinity)

  @doc false
  @spec census(([map()] -> {:ok, [map()], {term(), [String.t()]}} | {:error, term()})) :: term()
  def census(edit), do: GenServer.call(@owner, {:census, edit}, :infinity)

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
    # Wait behind commits already submitted by the previous Publisher.
    case Tables.snapshot() do
      {:ok, snapshot} ->
        state = recover_pending(state, snapshot)
        if snapshot, do: restore_projections(snapshot)
        {:noreply, state}

      {:error, _} = error ->
        {:noreply, schedule_recovery(state, error)}
    end
  end

  defp restore_projections(snapshot) do
    AttemptProjection.reconcile_routes(
      snapshot.generation,
      Catalog.routing_control_routes(snapshot.table)
    )

    Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
    announce_websocket_routes(snapshot.fleet)
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def handle_call(:rebuild, _from, state) do
    {fleet, generation} =
      case Catalog.snapshot() do
        %{fleet: fleet, generation: generation} ->
          {fleet, generation}

        nil ->
          {:ok, fleet} = Lasso.Fleet.build([])
          {fleet, 0}
      end

    result = republish(fleet, generation)
    {:reply, result, schedule_recovery(state, result)}
  end

  def handle_call(:recovery_pending, _from, state), do: {:reply, state.retry != nil, state}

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

      if ack == :retired and result == :ok and records != [] do
        waiter = {from, deadline, MapSet.new(records)}
        state = settle_waiters(%{state | waiters: [waiter | state.waiters]}, pending_records())
        {:noreply, state}
      else
        {:reply, result, state}
      end
    else
      {:error, :fleet_tables_unavailable} = error ->
        {:reply, error, schedule_recovery(state, error)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:mutate, edit}, _from, state) do
    mutate(edit, state)
  end

  def handle_call({:census, edit}, _from, state) do
    case mutate(edit, state) do
      {:reply, {publication, {value, profiles}}, state} ->
        case publication do
          :ok ->
            verify_census(publication, value, profiles, state)

          {:error, {:runtime_reconcile_pending, _}} ->
            verify_census(publication, value, profiles, state)

          error ->
            {:reply, error, state}
        end

      reply ->
        reply
    end
  end

  defp verify_census(publication, value, profiles, state) do
    committed =
      case Catalog.snapshot() do
        %{fleet: fleet} -> fleet.profiles
        nil -> %{}
      end

    result = Runtime.verify_profile_runtime(profiles, committed)
    {:reply, {publication, value, result}, schedule_recovery(state, result)}
  end

  defp mutate(edit, state) do
    documents = Map.get((Catalog.snapshot() || %{})[:fleet] || %{}, :documents, [])

    case apply_mutation(edit, documents) do
      {:ok, ^documents, value} ->
        {:reply, {:ok, value}, state}

      {:ok, next, value} ->
        revision = System.unique_integer([:monotonic, :positive])

        {:reply, result, state} =
          handle_call({:push, {:core, revision, next}, :committed, nil}, nil, state)

        {:reply, {result, value}, state}

      error ->
        {:reply, error, state}
    end
  end

  defp apply_mutation(edit, documents) do
    edit.(documents)
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {:profile_publication_failed, {kind, reason}}}
  end

  defp publish_documents(fleet, revisions, deadline) do
    previous = Catalog.snapshot()
    generation = ConfigStore.route_generation() + 1

    with {:ok, retirement, removed} <- publish_views(fleet, generation, revisions, deadline) do
      {:ok, retirement, previous, removed}
    end
  end

  defp publish_views(fleet, generation, revisions, deadline) do
    with {:ok, config} <- prepare_config_view(fleet) do
      case publish_fleet(fleet, config, generation, revisions, deadline) do
        {:ok, _, _} = result ->
          result

        error ->
          Tables.release(config)
          error
      end
    end
  end

  defp prepare_config_view(fleet) do
    with {:ok, table} <- Tables.allocate(:lasso_config_store) do
      try do
        :ok = ConfigView.populate(table, fleet)
        {:ok, table}
      catch
        kind, reason ->
          Tables.release(table)
          {:error, {:config_view_preparation_failed, Exception.format_banner(kind, reason)}}
      end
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
    state = %{state | retry: nil}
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

        {_worker, monitors} ->
          {:noreply, recover_pending(%{state | monitors: monitors})}
      end
    end
  end

  def handle_info({:catalog_publication_continue, _ref, _phase}, state), do: {:noreply, state}

  def handle_info({:runtime_provider_removal_continue, _ref}, state), do: {:noreply, state}

  defp close_available(state, records, deadline) do
    active = MapSet.new(state.retirements, fn {_ref, {_deadline, {key, _}}} -> key end)

    records
    |> Enum.reject(fn {key, _} -> MapSet.member?(active, key) end)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Runtime.close_attachments(deadline)
  end

  defp start_retirement(%{retirements: retirements} = state, [], deadline)
       when map_size(retirements) == 0 do
    schedule_recovery(state, Runtime.stop_withdrawn_chains(deadline))
  end

  defp start_retirement(state, records, deadline) do
    Enum.reduce(records, state, fn record, acc ->
      task = Task.async(fn -> Runtime.retire_attachment(record, deadline) end)
      put_in(acc.retirements[task.ref], {deadline, record})
    end)
  end

  defp finish_retirement(state, ref, result) do
    {{deadline, {key, _}}, retirements} = Map.pop!(state.retirements, ref)
    pending = pending_records()
    state = settle_waiters(%{state | retirements: retirements}, pending)

    result =
      if result == :ok and Enum.any?(pending, &match?({^key, _}, &1)),
        do: {:error, :pending_provider_cleanup},
        else: result

    state
    |> schedule_recovery(result)
    |> schedule_recovery(Runtime.stop_withdrawn_chains(deadline))
  end

  defp settle_waiters(state, pending) do
    now = System.monotonic_time(:millisecond)

    waiters =
      Enum.flat_map(state.waiters, fn {from, deadline, records} ->
        outstanding = MapSet.intersection(records, pending)

        cond do
          deadline <= now ->
            []

          MapSet.size(outstanding) > 0 ->
            [{from, deadline, outstanding}]

          true ->
            GenServer.reply(from, :ok)
            []
        end
      end)

    %{state | waiters: waiters}
  end

  defp pending_records, do: MapSet.new(Runtime.pending_cleanups())

  defp recover_pending(state, snapshot \\ Catalog.snapshot()) do
    result = recover_workers(snapshot)
    pending = pending_records()
    state = settle_waiters(%{state | monitors: monitor_workers(state.monitors)}, pending)

    deadline =
      Enum.reduce(state.waiters, deadline(@recovery_timeout_ms), fn {_, wait, _}, acc ->
        max(wait, acc)
      end)

    {closed_result, closed} = close_available(state, pending, deadline)
    state = if result == :ok and closed_result == :ok, do: %{state | attempt: 0}, else: state

    state
    |> schedule_recovery(result)
    |> schedule_recovery(closed_result)
    |> start_retirement(closed, deadline)
  end

  defp monitor_workers(monitors) do
    workers = [Tables | Runtime.supervisors()]

    Enum.reduce(workers -- Map.values(monitors), monitors, fn worker, acc ->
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

  defp recover_workers(nil), do: :ok

  defp recover_workers(%{fleet: fleet, generation: generation} = snapshot) do
    owner = Process.whereis(Tables)

    if :ets.info(snapshot.table, :owner) == owner and
         :ets.info(snapshot.config_table, :owner) == owner do
      with {:ok, _, stopped} <- Reconciler.prepare(fleet),
           {:ok, _} <- Reconciler.prepare_chains(fleet) do
        Runtime.runtime_reconcile_status([
          Reconciler.retire(stopped, snapshot, nil),
          Runtime.reconcile(snapshot, fleet, false)
        ])
      end
    else
      republish(fleet, generation)
    end
  end

  defp republish(fleet, generation) do
    previous = Catalog.snapshot()

    with {:ok, retirement, _} <- publish_views(fleet, generation, revisions(), nil) do
      Runtime.runtime_reconcile_status([retirement, Runtime.reconcile(previous, fleet, false)])
    end
  end

  defp publish_fleet(fleet, config, generation, revisions, deadline) do
    with {:ok, started, stopped} <- Reconciler.prepare(fleet) do
      case Reconciler.prepare_chains(fleet) do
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
           prepare_snapshot(fleet, config, generation, previous, revisions),
         {:ok, removed} <- commit_snapshot(snapshot) do
      AttemptProjection.commit_routes(generation, routes)
      Lasso.BlockSync.Registry.clear_scoped_head_snapshots()
      Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
      announce_websocket_routes(fleet)

      if previous, do: Tables.release(previous.table, @catalog_grace_ms)

      if previous && previous[:config_table] && previous[:config_table] != config do
        Tables.release(previous[:config_table], 30_000)
      end

      {:ok, Reconciler.retire(stopped, previous, deadline), removed}
    end
  end

  defp commit_snapshot(snapshot) do
    case Tables.commit(snapshot) do
      {:ok, _} = result ->
        result

      error ->
        Tables.release(snapshot.table)
        error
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
    with {:ok, table} <- Tables.allocate(:lasso_provider_catalog) do
      populate_snapshot(table, fleet, config, generation, previous, revisions)
    end
  end

  defp populate_snapshot(table, fleet, config, generation, previous, revisions) do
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
      Tables.release(table)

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
