defmodule Lasso.Fleet.Runtime do
  @moduledoc false

  require Logger

  import Lasso.Config.ConfigStore,
    only: [get_provider: 3, list_chain_ids: 0]

  alias Lasso.Core.Streaming.{
    InstanceEventBus,
    InstanceSubscriptionManager,
    UpstreamSubscriptionPool
  }

  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.ChainSupervisor

  @pending_cleanup_table :lasso_runtime_provider_cleanup

  @spec reconcile(Catalog.snapshot() | nil, Lasso.Fleet.t(), :committed | :reload | :retired) ::
          :ok | {:error, term()}
  def reconcile(previous, fleet, ack) do
    previous_fleet = previous && previous.fleet
    old_profiles = if previous_fleet, do: previous_fleet.profiles, else: %{}

    old_pairs =
      for {profile, chains} <- old_profiles, chain <- Map.keys(chains), do: {profile, chain}

    new_pairs =
      for {profile, chains} <- fleet.profiles, chain <- Map.keys(chains), do: {profile, chain}

    old_instances =
      if previous_fleet do
        for {{:instance, id}, instance} <- previous_fleet.rows,
            into: %{},
            do: {id, instance.chain_id}
      else
        %{}
      end

    removals =
      for {{:provider_instance_id, profile, chain, provider} = key, old} <-
            (previous_fleet && previous_fleet.rows) || %{},
          Map.get(fleet.rows, key) != old do
        {{profile, chain, provider}, {old, previous.generation}}
      end

    pending =
      if ack == :retired do
        Enum.map(removals, fn {key, {instance, generation}} ->
          {key, {instance, generation, []}}
        end)
      else
        removals
      end

    :ets.insert(@pending_cleanup_table, pending)
    if removals != [], do: runtime_provider_removal_barrier()
    drain = if ack == :retired, do: Lasso.Fleet.SendDrain.await(removals, 5_000), else: :ok

    cleanup =
      pending
      |> Enum.map(fn {key, work} -> reconcile_provider_cleanup(key, work) end)
      |> runtime_reconcile_status()

    chains =
      for {profile, chain} <- old_pairs -- new_pairs do
        profile
        |> Lasso.ProfileChainSupervisor.stop_profile_chain(chain)
        |> track_runtime_reconcile_result(:profile_chain_stop)
      end

    shared = reconcile_shared(Enum.uniq(Enum.map(old_pairs, &elem(&1, 1))), old_instances)

    for profile <- Map.keys(Map.merge(old_profiles, fleet.profiles)),
        ack == :reload or old_profiles[profile] != fleet.profiles[profile] do
      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.config_profile_updated(profile),
        {:profile_config_updated, profile}
      )
    end

    runtime_reconcile_status([drain, shared, cleanup | chains])
  rescue
    error ->
      runtime_reconcile_status([track_runtime_reconcile_result({:error, error}, :publication)])
  catch
    :exit, reason ->
      runtime_reconcile_status([track_runtime_reconcile_result({:error, reason}, :publication)])
  end

  @spec rebuild([pos_integer()]) :: :ok | {:error, term()}
  def rebuild(old_chain_ids) do
    case Catalog.build_from_config() do
      :ok -> reconcile_shared(old_chain_ids, %{})
      {:error, _} = error -> track_runtime_reconcile_result(error, :catalog_rebuild)
    end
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
    alias Lasso.Providers.Catalog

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

    if source = Process.whereis(Lasso.Config.ConfigStore),
      do: send(source, {:runtime_reconcile_needed, operation})

    error
  end

  def track_runtime_reconcile_result(result, _operation), do: result

  @spec reconcile_profile_channels([{String.t(), pos_integer()}]) :: :ok | {:error, term()}
  def reconcile_profile_channels(profile_chains) do
    pairs = MapSet.new(profile_chains)

    @pending_cleanup_table
    |> :ets.tab2list()
    |> Enum.flat_map(fn {{profile, chain, _provider} = key, pending} ->
      if MapSet.member?(pairs, {profile, chain}),
        do: [reconcile_provider_cleanup(key, pending)],
        else: []
    end)
    |> runtime_reconcile_status()
  end

  @spec reconcile_pending_provider_cleanup() :: :ok | {:error, term()}
  def reconcile_pending_provider_cleanup do
    @pending_cleanup_table
    |> :ets.tab2list()
    |> Enum.map(fn {key, pending} -> reconcile_provider_cleanup(key, pending) end)
    |> runtime_reconcile_status()
  end

  defp reconcile_provider_cleanup(key, {instance, generation}),
    do: reconcile_provider_cleanup(key, {instance, generation, []}, :committed)

  defp reconcile_provider_cleanup(key, {_instance, _generation, _keys} = pending),
    do: reconcile_provider_cleanup(key, pending, :retired)

  defp reconcile_provider_cleanup(
         {profile, chain, provider} = key,
         {instance, generation, remembered},
         ack
       ) do
    result =
      if Catalog.lookup_instance_id(profile, chain, provider) == instance do
        :ok
      else
        with :ok <- close_attachment(ack, key, instance, generation) do
          retire_attachment(ack, key, instance, generation, remembered)
        end
      end

    complete_provider_cleanup(result, key)
  end

  defp close_attachment(ack, {profile, chain, provider} = key, instance, generation) do
    with :ok <- if(ack == :committed, do: notify_removed_provider_alias(key, instance), else: :ok) do
      ChainSupervisor.remove_provider(profile, chain, provider, instance, generation)
    end
  end

  defp retire_attachment(:committed, _key, _instance, _generation, _remembered), do: :ok

  defp retire_attachment(
         :retired,
         {profile, chain, provider} = key,
         instance,
         generation,
         remembered
       ) do
    pool = UpstreamSubscriptionPool.via(profile, chain)

    with {:ok, keys} <- retirement_call(pool, {:retire_attachment, provider, instance}, []),
         keys = Enum.uniq(remembered ++ keys),
         true <- :ets.insert(@pending_cleanup_table, {key, {instance, generation, keys}}),
         :ok <- await_subscription_detach(pool, provider, instance, 200) do
      retire_subscriptions(instance, keys)
    end
  end

  defp await_subscription_detach(pool, provider, instance, remaining) do
    case retirement_call(pool, {:retiring_attachment, provider, instance}, []) do
      {:ok, []} ->
        :ok

      {:ok, _keys} when remaining > 0 ->
        Process.sleep(10)
        await_subscription_detach(pool, provider, instance, remaining - 1)

      {:ok, _keys} ->
        {:error, :subscription_detach_timeout}

      {:error, _} = error ->
        error
    end
  end

  defp retire_subscriptions(instance, keys) do
    manager = InstanceSubscriptionManager.via(instance)

    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case retirement_call(manager, {:retire_subscription, key}, :ok) do
        {:ok, :ok} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp retirement_call(server, request, absent) do
    case GenServer.call(server, request, 2_500) do
      {:error, _} = error -> error
      result -> {:ok, result}
    end
  catch
    :exit, {:noproc, _} -> {:ok, absent}
    :exit, reason -> {:error, {:retirement_unavailable, reason}}
  end

  defp notify_removed_provider_alias({profile_id, chain_id, provider_id}, old_instance_id) do
    current_instance_id =
      Lasso.Providers.Catalog.lookup_instance_id(profile_id, chain_id, provider_id)

    case {get_provider(profile_id, chain_id, provider_id), current_instance_id} do
      {{:error, :not_found}, nil} ->
        broadcast_removed_provider_alias(profile_id, chain_id, provider_id, old_instance_id)

      {{:ok, _provider}, instance_id} when is_binary(instance_id) ->
        if instance_id == old_instance_id do
          :ok
        else
          broadcast_removed_provider_alias(profile_id, chain_id, provider_id, old_instance_id)
        end

      _ ->
        {:error, {:provider_alias_publication_pending, profile_id, chain_id, provider_id}}
    end
  end

  defp broadcast_removed_provider_alias(profile_id, chain_id, provider_id, instance_id) do
    InstanceEventBus.broadcast(
      Lasso.Topics.instance_sub_manager_restarted(chain_id),
      {:runtime_provider_removed, profile_id, provider_id, instance_id}
    )

    :ok
  end

  defp runtime_provider_removal_barrier do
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

  defp complete_provider_cleanup(:ok, key) do
    :ets.delete(@pending_cleanup_table, key)
    :ok
  end

  defp complete_provider_cleanup({:error, _reason} = error, _key) do
    track_runtime_reconcile_result(error, :provider_channel_cleanup)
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
