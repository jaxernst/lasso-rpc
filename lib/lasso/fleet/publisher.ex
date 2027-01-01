defmodule Lasso.Fleet.Publisher do
  @moduledoc "Prepares provider workers and commits a single configuration and catalog snapshot."

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.InstanceSubscriptionManager
  alias Lasso.Fleet.{ConfigView, Projection, Reconciler, Runtime, Source, Tables}
  alias Lasso.Providers.{Catalog, ChainSleep}
  alias Lasso.RPC.{AttemptProjection, RequestAggregate}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @owner Catalog.Owner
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
        {:noreply, recover_pending(state, snapshot)}

      {:error, _} = error ->
        {:noreply, schedule_recovery(state, error)}
    end
  end

  defp restore_projections(snapshot) do
    AttemptProjection.reconcile_routes(
      snapshot.generation,
      Catalog.routing_control_routes(snapshot)
    )

    Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
    announce_websocket_routes(snapshot.fleet, :fleet_restored)
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def handle_call(:rebuild, _from, state) do
    snapshot =
      Catalog.snapshot() ||
        (
          {:ok, fleet} = Lasso.Fleet.build([])
          %{fleet: fleet, generation: 0}
        )

    result = republish(snapshot)
    {:reply, result, schedule_recovery(state, result)}
  end

  def handle_call(:recovery_pending, _from, state), do: {:reply, state.retry != nil, state}

  def handle_call({:push, {source, revision, documents}, ack, deadline}, from, state) do
    revisions = revisions()

    with :ok <- check_revision(revisions, source, revision),
         {:ok, fleet} <- Source.build(documents),
         :ok <- Source.validate_profile_scopes(documents),
         {:ok, physical, previous, removed} <-
           publish_documents(fleet, Map.put(revisions, source, revision)) do
      if removed != [], do: Runtime.runtime_provider_removal_barrier()

      records = if ack == :retired, do: Runtime.pending_cleanups(), else: removed
      timeout = if ack == :retired, do: @recovery_timeout_ms, else: @compat_timeout_ms
      {close, closed} = close_available(state, records, deadline(timeout))
      runtime = Runtime.reconcile(previous, fleet, ack == :reload)
      state = state |> schedule_recovery(physical) |> start_retirement(closed)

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

  defp publish_documents(fleet, revisions) do
    previous = Catalog.snapshot()
    generation = ConfigStore.route_generation() + 1

    with {:ok, projection} <- Projection.build(fleet, generation),
         {:ok, retirement, removed} <- publish_fleet(fleet, generation, projection, revisions) do
      {:ok, retirement, previous, removed}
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
  def handle_info({:physical_retirement_continue, _ref}, state), do: {:noreply, state}

  defp close_available(state, records, deadline) do
    active = MapSet.new(state.retirements, &elem(&1, 1))
    records |> Enum.reject(&MapSet.member?(active, &1)) |> Runtime.close_attachments(deadline)
  end

  defp start_retirement(%{retirements: retirements} = state, [])
       when map_size(retirements) == 0 do
    schedule_recovery(state, Runtime.stop_withdrawn_chains(deadline(@compat_timeout_ms)))
  end

  defp start_retirement(state, records) do
    Enum.reduce(records, state, fn record, acc ->
      task =
        Task.async(fn -> Runtime.retire_attachment(record, deadline(@recovery_timeout_ms)) end)

      put_in(acc.retirements[task.ref], record)
    end)
  end

  defp finish_retirement(state, ref, attachment_result) do
    state = update_in(state.retirements, &Map.delete(&1, ref))

    state
    |> settle_waiters(pending_records())
    |> schedule_recovery(attachment_result)
    |> schedule_recovery(Runtime.stop_withdrawn_chains(deadline(@compat_timeout_ms)))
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

    {closed_result, closed} = close_available(state, pending, deadline(@recovery_timeout_ms))
    state = if result == :ok and closed_result == :ok, do: %{state | attempt: 0}, else: state

    state
    |> schedule_recovery(result)
    |> schedule_recovery(closed_result)
    |> start_retirement(closed)
  end

  defp monitor_workers(monitors) do
    workers = Runtime.supervisors()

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

  defp recover_workers(%{fleet: fleet} = snapshot) do
    if Tables.published?(snapshot.publication),
      do: reconcile_workers(snapshot, fleet),
      else: republish(snapshot)
  end

  defp reconcile_workers(snapshot, fleet) do
    result =
      with {:ok, _, stopped} <- Reconciler.prepare(fleet),
           {:ok, _} <- Reconciler.prepare_chains(fleet) do
        Runtime.runtime_reconcile_status([
          Reconciler.retire(stopped, snapshot),
          Runtime.reconcile(snapshot, fleet, false)
        ])
      end

    restore_projections(snapshot)
    result
  end

  # A committed generation is republished with the projection it committed.
  defp republish(%{fleet: fleet, generation: generation} = snapshot) do
    previous = Catalog.snapshot()

    with {:ok, retirement, _} <-
           publish_fleet(fleet, generation, snapshot[:projection], revisions()) do
      Runtime.runtime_reconcile_status([retirement, Runtime.reconcile(previous, fleet, false)])
    end
  end

  defp publish_fleet(fleet, generation, projection, revisions) do
    with {:ok, started, stopped} <- Reconciler.prepare(fleet) do
      case Reconciler.prepare_chains(fleet) do
        {:ok, chains} ->
          case commit(fleet, generation, projection, stopped, revisions) do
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

  defp commit(fleet, generation, projection, stopped, revisions) do
    previous = Catalog.snapshot()

    with {:ok, snapshot, routes} <-
           prepare_snapshot(fleet, generation, projection, previous, revisions),
         {:ok, removed} <- Tables.commit(snapshot) do
      AttemptProjection.commit_routes(generation, routes)
      Lasso.BlockSync.Registry.clear_scoped_head_snapshots()
      Lasso.BlockSync.Registry.publish_head_lags(snapshot.routing_plans)
      ChainSleep.released(for {{_, chain, _, id}, _, _} <- removed, uniq: true, do: {chain, id})
      announce_websocket_routes(fleet, :fleet_published)
      if map_size(stopped) > 0, do: Runtime.physical_retirement_barrier()

      {:ok, Reconciler.retire(stopped, previous), removed}
    end
  end

  # `to_socket` is :fleet_published for a commit, or :fleet_restored when workers are
  # reconciled with the publication already committed.
  defp announce_websocket_routes(fleet, to_socket) do
    for {{:ws_socket, id}, _socket} <- fleet.rows,
        {name, message} <- [
          {Connection.via_socket(id), to_socket},
          {InstanceSubscriptionManager.via_socket(id), :fleet_published}
        ],
        pid = GenServer.whereis(name) do
      send(pid, message)
    end
  end

  defp prepare_snapshot(fleet, generation, projection, previous, revisions) do
    {rows, plans, budgets} = Catalog.build_view(generation, fleet)
    config = ConfigView.build(fleet)
    report_warnings(fleet, previous)
    publication_barrier(:after_catalog_populate, generation)

    routes = Catalog.routing_control_routes(rows)

    snapshot = %{
      catalog_rows: Map.put(rows, :control_routes, routes),
      publication: System.unique_integer([:positive, :monotonic]),
      fleet: fleet,
      projection: projection,
      source_revisions: revisions,
      config_rows: config,
      system_view: Lasso.Fleet.SystemView.build(config, rows, plans, generation),
      generation: generation,
      routing_plans: plans,
      request_budgets: budgets,
      request_aggregates: RequestAggregate.prepare(generation, plans, previous),
      head_scopes_by_instance: fleet.head_scopes
    }

    publication_barrier(:after_control_populate, generation)

    :ok = AttemptProjection.prepare_routes(generation, routes)

    unless AttemptProjection.routes_ready?(generation, routes),
      do: raise("incomplete routing control publication")

    publication_barrier(:before_pointer_swap, generation)
    {:ok, snapshot, routes}
  catch
    kind, reason ->
      if previous do
        AttemptProjection.reconcile_routes(
          previous.generation,
          Catalog.routing_control_routes(previous)
        )
      end

      message = Exception.format_banner(kind, reason)

      :telemetry.execute([:lasso, :provider_catalog, :rebuild_failed], %{count: 1}, %{
        trigger: :config_change,
        message: message
      })

      {:error, {:catalog_publication_failed, message}}
  end

  defp report_warnings(fleet, previous) do
    published = published_profiles(previous)

    for warning <- fleet.warnings do
      case warning do
        %{kind: :chain_config, profile: profile, chain: chain, reason: reason} ->
          Logger.warning(
            "Chain #{chain} validation failed for profile #{profile}: #{inspect(reason)}"
          )

        # Logged when the chain is first published or its configuration changes, not again
        # each time another profile is published.
        %{kind: :block_time_unset, profile: profile, chain: chain} ->
          if get_in(published, [profile, chain]) != get_in(fleet.profiles, [profile, chain]) do
            Logger.warning(
              "Chain #{chain} in profile #{profile} sets no block_time_ms and Lasso ships none " <>
                "for it, so head comparison assumes 12 s blocks. On a faster chain that " <>
                "defers upstreams for blocks they already have. Set block_time_ms to the " <>
                "chain's block time."
            )
          end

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

  defp published_profiles(%{fleet: %{profiles: profiles}}), do: profiles
  defp published_profiles(_none), do: %{}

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
