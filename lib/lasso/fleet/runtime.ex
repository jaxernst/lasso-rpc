defmodule Lasso.Fleet.Runtime do
  @moduledoc false

  require Logger

  import Lasso.Config.ConfigStore,
    only: [get_chain: 2, list_chain_ids: 0, route_generation: 0]

  alias Lasso.Core.Streaming.{
    InstanceSubscriptionManager,
    UpstreamSubscriptionPool
  }

  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Fleet.{Reconciler, SendDrain}
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Transport.WebSocket.Connection
  alias Lasso.RPC.TransportRegistry

  @runtime_supervisors [
    Lasso.BlockSync.DynamicSupervisor,
    Lasso.Providers.InstanceDynamicSupervisor,
    Lasso.Providers.ProbeSupervisor,
    Lasso.ProfileChainSupervisor
  ]

  @spec supervisors() :: [module()]
  def supervisors, do: @runtime_supervisors

  @pending_cleanup_table :lasso_runtime_provider_cleanup

  @type cleanup_key :: {String.t(), pos_integer(), String.t(), String.t()}
  @typedoc "A withdrawn attachment, its publication generation and the instance's socket."
  @type cleanup :: {cleanup_key(), non_neg_integer(), String.t() | nil}

  @spec record_withdrawals(Catalog.snapshot() | nil, Lasso.Fleet.t()) :: [cleanup()]
  def record_withdrawals(previous, fleet) do
    previous_fleet = (previous || %{})[:fleet]

    removals =
      for {{:provider_instance_id, profile, chain, provider} = key, instance} <-
            (previous_fleet && previous_fleet.rows) || %{},
          Map.get(fleet.rows, key) != instance do
        socket = previous_fleet.rows[{:instance, instance}][:ws_socket_id]
        {{profile, chain, provider, instance}, previous.generation, socket}
      end

    :ets.insert(@pending_cleanup_table, removals)
    removals
  end

  @spec reconcile(Catalog.snapshot() | nil, Lasso.Fleet.t(), boolean()) :: :ok | {:error, term()}
  def reconcile(previous, fleet, notify_all?) do
    Phoenix.PubSub.local_broadcast(
      Lasso.PubSub,
      Lasso.Topics.config_profile_changes(),
      {:fleet_updated, Lasso.Fleet.SystemView.current()}
    )

    previous_fleet = (previous || %{})[:fleet]
    old_profiles = if previous_fleet, do: previous_fleet.profiles, else: %{}

    old_pairs =
      for {profile, chains} <- old_profiles, chain <- Map.keys(chains), do: {profile, chain}

    old_instances =
      if previous_fleet do
        for {{:instance, id}, instance} <- previous_fleet.rows,
            into: %{},
            do: {id, instance.chain_id}
      else
        %{}
      end

    shared = reconcile_shared(Enum.uniq(Enum.map(old_pairs, &elem(&1, 1))), old_instances)

    for profile <- Map.keys(Map.merge(old_profiles, fleet.profiles)),
        notify_all? or old_profiles[profile] != fleet.profiles[profile] do
      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.config_profile_updated(profile),
        {:profile_config_updated, profile}
      )
    end

    shared
  rescue
    error -> runtime_reconcile_status([{:error, error}])
  catch
    :exit, reason -> runtime_reconcile_status([{:error, reason}])
  end

  defp catalog_coherent? do
    case Catalog.snapshot() do
      %{generation: generation} = snapshot ->
        Catalog.ready?() and generation == route_generation() and
          Lasso.RPC.AttemptProjection.routes_ready?(
            generation,
            Catalog.routing_control_routes(snapshot)
          )

      nil ->
        false
    end
  end

  @spec verify_profile_runtime([String.t()], map()) :: {:ok, map()} | {:error, term()}
  def verify_profile_runtime(profiles, committed) do
    with true <- Enum.all?(@runtime_supervisors, &is_pid(Process.whereis(&1))),
         true <- catalog_coherent?() do
      runtimes =
        for profile <- profiles, chains = committed[profile], into: %{} do
          {profile, profile_runtime(profile, Map.keys(chains))}
        end

      # Shared physical workers can appear in many tenant profiles. Attempt each
      # dependency once per census, including failures, then attribute that same
      # result to every referencing profile instead of repeating bounded timeouts.
      repairs =
        runtimes
        |> Map.values()
        |> Enum.flat_map(&runtime_dependencies/1)
        |> Enum.uniq()
        |> Map.new(&{&1, repair_runtime_dependency(&1)})

      failures =
        for profile <- profiles, not runtime_ready?(runtimes[profile], repairs), into: %{} do
          {profile, :profile_runtime_unavailable}
        end

      if catalog_coherent?(),
        do: {:ok, failures},
        else: {:error, :profile_runtime_unavailable}
    else
      _ -> {:error, :profile_runtime_unavailable}
    end
  end

  defp runtime_ready?(nil, _), do: false

  defp runtime_ready?(runtime, repairs) do
    repaired = Enum.map(runtime_dependencies(runtime), &Map.fetch!(repairs, &1))
    runtime_reconcile_status(repaired) == :ok and profile_runtime_ready?(runtime)
  end

  defp profile_runtime(profile, chains) do
    profile_chains = Enum.map(chains, &{profile, &1})

    instances =
      for {profile, chain} <- profile_chains,
          provider <- Catalog.get_profile_providers(profile, chain),
          instance <- [provider.instance_id],
          do: {chain, instance}

    %{
      profile_chains: profile_chains,
      chain_ids: chains,
      instances: Enum.uniq(instances)
    }
  end

  defp profile_runtime_ready?(runtime) do
    Enum.all?(runtime.profile_chains, fn {profile, chain} ->
      match?({:ok, _}, Catalog.get_routing_plan(Catalog.snapshot(), profile, chain)) and
        Lasso.ProfileChainSupervisor.running?(profile, chain)
    end) and
      Enum.all?(runtime.chain_ids, fn chain ->
        is_pid(GenServer.whereis(Lasso.Providers.ProbeCoordinator.via_name(chain)))
      end) and
      Enum.all?(runtime.instances, fn {_chain, instance} ->
        is_pid(GenServer.whereis(Lasso.Providers.InstanceSupervisor.via_name(instance)))
      end)
  end

  # Runtime-only recovery never retires instances or republishes persistent_term.
  # A fault outside the warmed profiles is not part of this readiness decision.
  defp runtime_dependencies(runtime) do
    Enum.map(runtime.profile_chains, &{:profile_chain, &1}) ++
      Enum.map(runtime.chain_ids, &{:probe, &1}) ++
      Enum.map(runtime.instances, fn {_chain, instance} -> {:instance, instance} end)
  end

  defp repair_runtime_dependency(dependency) do
    do_repair_runtime_dependency(dependency)
  rescue
    _error -> {:error, :profile_runtime_unavailable}
  catch
    _kind, _reason -> {:error, :profile_runtime_unavailable}
  end

  defp do_repair_runtime_dependency({:profile_chain, {profile, chain}}) do
    if Lasso.ProfileChainSupervisor.running?(profile, chain) do
      :ok
    else
      with {:ok, config} <- get_chain(profile, chain) do
        Lasso.ProfileChainSupervisor.start_profile_chain(profile, chain, config)
      end
    end
  end

  defp do_repair_runtime_dependency({:instance, instance}) do
    Reconciler.ensure(instance)
  end

  defp do_repair_runtime_dependency({:probe, chain}) do
    ensure_runtime_child(
      Lasso.Providers.ProbeCoordinator.via_name(chain),
      Lasso.Providers.ProbeSupervisor,
      {Lasso.Providers.ProbeCoordinator, chain}
    )
  end

  defp ensure_runtime_child(name, supervisor, spec) do
    if is_pid(GenServer.whereis(name)),
      do: :ok,
      else: DynamicSupervisorCall.start_child(supervisor, spec)
  end

  defp reconcile_shared(old_chain_ids, old_instance_chain_ids) do
    probe_chain_ids =
      Enum.filter(list_chain_ids(), fn chain_id ->
        Catalog.list_instances_for_chain(chain_id) != []
      end)

    {probe_starts, probe_stops} = reconcile_probe_coordinators(old_chain_ids, probe_chain_ids)

    block_sync =
      reconcile_block_sync_workers(Map.keys(old_instance_chain_ids), old_instance_chain_ids)

    runtime_reconcile_status(probe_starts ++ probe_stops ++ block_sync)
  rescue
    error ->
      track_runtime_reconcile_result({:error, error}, :shared_infrastructure)
      {:error, {:runtime_reconcile_pending, error}}
  catch
    :exit, reason ->
      track_runtime_reconcile_result({:error, reason}, :shared_infrastructure)
      {:error, {:runtime_reconcile_pending, reason}}
  end

  defp reconcile_probe_coordinators(old_chain_ids, desired_chain_ids) do
    alias Lasso.Providers.ProbeCoordinator

    case DynamicSupervisorCall.children(Lasso.Providers.ProbeSupervisor) do
      {:ok, children} ->
        running_chains =
          for {_, pid, _, _} <- children,
              is_pid(pid),
              {:probe_coordinator, chain_id} <- Registry.keys(Lasso.Registry, pid),
              do: chain_id

        stale_chains =
          Enum.uniq((old_chain_ids -- desired_chain_ids) ++ (running_chains -- desired_chain_ids))

        starts =
          bounded_reconcile(desired_chain_ids, fn chain_id ->
            case DynamicSupervisorCall.start_child(
                   Lasso.Providers.ProbeSupervisor,
                   {ProbeCoordinator, chain_id}
                 ) do
              {:ok, _} -> :ok
              {:error, {:already_started, _}} -> ProbeCoordinator.reload_instances(chain_id)
              {:error, _} = error -> track_runtime_reconcile_result(error, :probe_start)
              _ -> :ok
            end
          end)

        stops =
          if Enum.any?(starts, &match?({:error, _}, &1)) do
            []
          else
            bounded_reconcile(stale_chains, &stop_stale_probe_coordinator/1)
          end

        {starts, stops}

      {:error, _} = error ->
        {[track_runtime_reconcile_result(error, :probe_supervisor)], []}
    end
  end

  defp stop_stale_probe_coordinator(chain_id) do
    alias Lasso.Providers.ProbeCoordinator

    result =
      case GenServer.whereis(ProbeCoordinator.via_name(chain_id)) do
        nil ->
          :ok

        pid ->
          case DynamicSupervisorCall.terminate_child(Lasso.Providers.ProbeSupervisor, pid) do
            {:error, :not_found} -> :ok
            result -> track_runtime_reconcile_result(result, :probe_stop)
          end
      end

    Lasso.Providers.RestartCounter.clear({:probe_coord, chain_id})
    result
  end

  defp reconcile_block_sync_workers(old_instances, old_instance_chain_ids) do
    case Lasso.BlockSync.Supervisor.list_worker_keys() do
      {:ok, running_keys} ->
        reconcile_block_sync_workers(old_instances, old_instance_chain_ids, running_keys)

      {:error, _} = error ->
        [track_runtime_reconcile_result(error, :block_sync_list)]
    end
  end

  defp reconcile_block_sync_workers(old_instances, old_instance_chain_ids, running_keys) do
    new_instances = Catalog.list_all_instance_ids()
    added = new_instances -- old_instances
    retained = new_instances -- added

    desired =
      for instance_id <- new_instances,
          {:ok, %{chain_id: chain_id}} <- [Catalog.get_instance(instance_id)],
          do: {chain_id, instance_id}

    removed_from_catalog =
      for instance_id <- old_instances -- new_instances,
          chain_id = Map.get(old_instance_chain_ids, instance_id),
          is_integer(chain_id),
          do: {chain_id, instance_id}

    removed = Enum.uniq((running_keys -- desired) ++ removed_from_catalog)

    # Reap dropped instances before spawning new ones to enforce the
    # probe-intensity contract: no window where two workers for the same
    # provider URL run concurrently (auth rotation scenario).
    stops =
      for {chain_id, instance_id} <- removed do
        result =
          chain_id
          |> Lasso.BlockSync.Supervisor.stop_worker(instance_id)
          |> track_runtime_reconcile_result(:block_sync_stop)

        Lasso.BlockSync.Registry.remove_instance(chain_id, instance_id)
        Lasso.BlockSync.HeldHeaders.remove_instance(chain_id, instance_id)
        Lasso.Providers.RestartCounter.clear({:block_sync, instance_id})
        result
      end

    starts =
      for {chain_id, instance_id} <- desired do
        chain_id
        |> Lasso.BlockSync.Supervisor.start_worker(instance_id)
        |> track_runtime_reconcile_result(:block_sync_start)
      end

    # Single signal: retained instances whose ref set or config may have
    # changed pick up the new config via :instance_config_updated. Added
    # workers load fresh config in handle_continue; removed are gone.
    broadcasts = broadcast_instance_config_changes(retained)

    if added != [] or removed != [] do
      Logger.info("Reconciled BlockSync workers: +#{length(added)} -#{length(removed)}")
    end

    stops ++ starts ++ broadcasts
  end

  defp broadcast_instance_config_changes(instance_ids) do
    for instance_id <- instance_ids do
      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.instance_config_updated(instance_id),
        :instance_config_updated
      )
      |> track_runtime_reconcile_result(:instance_config_broadcast)
    end
  end

  @spec track_runtime_reconcile_result(result, term()) :: result when result: term()
  def track_runtime_reconcile_result({:error, reason} = error, operation) do
    Logger.warning("Runtime reconciliation pending",
      operation: operation,
      reason: inspect(reason)
    )

    error
  end

  def track_runtime_reconcile_result(result, _operation), do: result

  @spec pending_cleanups() :: [cleanup()]
  def pending_cleanups, do: :ets.tab2list(@pending_cleanup_table)

  @doc """
  Returns the pending withdrawals that cover a membership joined at `joined` and released at
  `released`: those of its attachment, or of every attachment of its instance for a
  background membership that names none.
  """
  @spec withdrawals(cleanup_key() | String.t(), non_neg_integer(), non_neg_integer()) ::
          [cleanup()]
  def withdrawals(attachment_or_instance, joined, released) do
    for {_, generation, _} = record <- pending(attachment_or_instance),
        joined <= generation and generation < released,
        do: record
  end

  defp pending(instance) when is_binary(instance),
    do: :ets.match_object(@pending_cleanup_table, {{:_, :_, :_, instance}, :_, :_})

  defp pending(attachment), do: :ets.lookup(@pending_cleanup_table, attachment)

  @spec close_attachments([cleanup()], integer()) :: {:ok | {:error, term()}, [cleanup()]}
  def close_attachments(records, deadline) do
    {results, closed} =
      Enum.map_reduce(records, [], fn {{profile, chain, provider, instance}, generation, _} =
                                        record,
                                      closed ->
        result =
          if Catalog.lookup_instance_id(profile, chain, provider) == instance do
            :ok
          else
            close_channels(profile, chain, provider, generation, deadline)
          end

        case result do
          :ok -> {:ok, [record | closed]}
          error -> {track_runtime_reconcile_result(error, :provider_channel_cleanup), closed}
        end
      end)

    {runtime_reconcile_status(results), Enum.reverse(closed)}
  rescue
    error -> {runtime_reconcile_status([{:error, error}]), []}
  catch
    :exit, reason -> {runtime_reconcile_status([{:error, reason}]), []}
  end

  defp close_channels(profile, chain, provider, generation, deadline) do
    Enum.reduce_while([:http, :ws], :ok, fn transport, :ok ->
      case TransportRegistry.close_channel_sync(
             profile,
             chain,
             provider,
             transport,
             generation,
             remaining(deadline)
           ) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @spec retire_attachment(cleanup(), integer()) :: :ok | {:error, term()}
  def retire_attachment({{profile, chain, provider, instance}, _, socket} = record, deadline) do
    detach? = Catalog.lookup_instance_id(profile, chain, provider) != instance

    with :ok <- request_detachment(detach?, profile, chain, provider, instance, deadline),
         :ok <- SendDrain.await([record], deadline),
         :ok <- await_subscriptions(socket, record, detach?) do
      :ets.delete_object(@pending_cleanup_table, record)
      :ok
    end
  end

  defp await_subscriptions(nil, _record, _detach?), do: :ok

  defp await_subscriptions(socket_id, record, detach?) do
    socket = GenServer.whereis(Connection.via_socket(socket_id))

    try do
      GenServer.call(
        InstanceSubscriptionManager.via_socket(socket_id),
        {:await_retirement, record, detach?},
        :infinity
      )
    catch
      :exit, _ ->
        # SocketSupervisor shuts down the socket after losing its manager. Wait through
        # that shutdown before treating the lost manager's unsubscribe obligations as complete.
        if socket do
          monitor = Process.monitor(socket)

          receive do
            {:DOWN, ^monitor, :process, ^socket, _} -> :ok
          end
        else
          :ok
        end
    end
  end

  defp request_detachment(false, _, _, _, _, _), do: :ok

  defp request_detachment(true, profile, chain, provider, instance, deadline) do
    retirement_call(
      UpstreamSubscriptionPool.via(profile, chain),
      {:retire_attachment, provider, instance},
      deadline
    )
  end

  defp retirement_call(server, request, deadline) do
    GenServer.call(server, request, remaining(deadline))
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:retirement_unavailable, reason}}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @spec stop_withdrawn_chains(integer()) :: :ok | {:error, term()}
  def stop_withdrawn_chains(deadline) do
    protected =
      MapSet.new(pending_cleanups(), fn {{profile, chain, _, _}, _, _} -> {profile, chain} end)

    with {:ok, children} <-
           DynamicSupervisorCall.children(Lasso.ProfileChainSupervisor, remaining(deadline)) do
      for {_, pid, _, _} <- children,
          is_pid(pid),
          {:chain_supervisor, profile, chain} <- Registry.keys(Lasso.Registry, pid),
          not MapSet.member?(protected, {profile, chain}),
          get_chain(profile, chain) == {:error, :not_found} do
        DynamicSupervisorCall.terminate_child(
          Lasso.ProfileChainSupervisor,
          pid,
          remaining(deadline)
        )
      end
      |> runtime_reconcile_status()
    end
  end

  @spec physical_retirement_barrier() :: :ok
  def physical_retirement_barrier do
    case Application.get_env(:lasso, :physical_retirement_barrier) do
      {observer, ref} when is_pid(observer) and is_reference(ref) ->
        send(observer, {:physical_retirement_pending, self(), ref})

        receive do
          {:physical_retirement_continue, ^ref} -> :ok
        end

      _ ->
        :ok
    end
  end

  @spec runtime_provider_removal_barrier() :: :ok
  def runtime_provider_removal_barrier do
    case Application.get_env(:lasso, :runtime_provider_removal_barrier) do
      {observer, ref} when is_pid(observer) and is_reference(ref) ->
        send(observer, {:runtime_provider_removal_published, self(), ref})

        receive do
          {:runtime_provider_removal_continue, ^ref} -> :ok
        end

      _ ->
        :ok
    end
  end

  defp bounded_reconcile(items, operation) do
    items
    |> Enum.reduce_while([], fn item, results ->
      result = operation.(item)

      if match?({:error, _}, result) do
        {:halt, [result | results]}
      else
        {:cont, [result | results]}
      end
    end)
    |> Enum.reverse()
  end

  @spec runtime_reconcile_status([term()]) :: :ok | {:error, term()}
  def runtime_reconcile_status(results) do
    case Enum.find(results, &match?({:error, _}, &1)) do
      {:error, {:runtime_reconcile_pending, _}} = pending -> pending
      {:error, reason} -> {:error, {:runtime_reconcile_pending, reason}}
      nil -> :ok
    end
  end
end
