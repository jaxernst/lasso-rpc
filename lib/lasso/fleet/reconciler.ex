defmodule Lasso.Fleet.Reconciler do
  @moduledoc false

  alias Lasso.Core.Streaming.InstanceEventBus
  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Fleet.Projection
  alias Lasso.Providers.{Catalog, InstanceState, InstanceSupervisor}
  alias Lasso.RPC.ChainSupervisor
  alias Lasso.RPC.Transport.WebSocket.Connection

  @supervisor Lasso.Providers.InstanceDynamicSupervisor

  @type running :: %{optional(String.t()) => pid()}
  @type profile_chain :: {String.t(), pos_integer()}
  @type worker_result :: {:ok, pid()} | {:existing, pid()} | {:error, term()}

  @spec plan(map(), running()) :: %{starts: map(), stops: running()}
  def plan(instances, running) do
    %{
      starts: Map.drop(instances, Map.keys(running)),
      stops: Map.drop(running, Map.keys(instances))
    }
  end

  @spec prepare(Lasso.Fleet.t(), non_neg_integer(), Projection.t()) ::
          {:ok, running(), running()} | {:error, term()}
  def prepare(fleet, generation, projection) do
    instances = Map.new(for {{:instance, id}, instance} <- fleet.rows, do: {id, instance})

    with {:ok, children} <- DynamicSupervisorCall.children(@supervisor) do
      running =
        for {_, pid, _, _} <- children,
            is_pid(pid),
            {:instance_supervisor, id} <- Registry.keys(Lasso.Registry, pid),
            into: %{},
            do: {id, pid}

      %{starts: starts, stops: stops} = plan(instances, running)

      Enum.reduce_while(starts, {:ok, %{}, stops}, fn {id, instance}, {:ok, started, stops} ->
        [profile | _] = Map.fetch!(fleet.rows, {:instance_refs, id})
        chain = fleet.profiles[profile][instance.chain_id]

        instance =
          instance
          |> Map.put(:prepared_new_heads_timeout_ms, chain.websocket.new_heads_timeout_ms)
          |> mark_prepared(generation, projection)

        case start(id, instance) do
          {:ok, pid} ->
            hand_projection(id, instance, projection)
            {:cont, {:ok, Map.put(started, id, pid), stops}}

          {:existing, _pid} ->
            {:cont, {:ok, started, stops}}

          {:error, reason} ->
            stop(started)
            {:halt, {:error, {:provider_start_failed, id, reason}}}
        end
      end)
    end
  end

  @spec prepare_chains(Lasso.Fleet.t()) ::
          {:ok, [profile_chain()]} | {:error, term()}
  def prepare_chains(fleet) do
    chains =
      for {profile, chains} <- fleet.profiles,
          {chain, config} <- chains,
          not chain_running?(profile, chain),
          do: {profile, chain, config}

    Enum.reduce_while(chains, {:ok, []}, fn {profile, chain, config}, {:ok, started} ->
      spec = {ChainSupervisor, {profile, chain, config}}

      case start_child(Lasso.ProfileChainSupervisor, spec) do
        {:ok, _} ->
          {:cont, {:ok, [{profile, chain} | started]}}

        {:existing, _pid} ->
          {:cont, {:ok, started}}

        {:error, reason} ->
          stop_chains(started)
          {:halt, {:error, {:profile_chain_start_failed, profile, chain, reason}}}
      end
    end)
  end

  defp chain_running?(profile, chain) do
    case GenServer.whereis(ChainSupervisor.via_name(profile, chain)) do
      nil -> false
      pid -> DynamicSupervisorCall.child_current?(Lasso.ProfileChainSupervisor, pid)
    end
  end

  @spec stop_chains([profile_chain()]) :: :ok
  def stop_chains(chains) do
    Enum.each(chains, fn {profile, chain} ->
      Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
    end)
  end

  @spec ensure(String.t()) :: worker_result()
  def ensure(id) do
    with {:ok, instance} <- Catalog.get_instance(id) do
      case GenServer.whereis(InstanceSupervisor.via_name(id)) do
        nil -> start(id, instance)
        pid -> {:ok, pid}
      end
    end
  end

  # A connection this build starts waits for the build's projection while the preparing
  # Publisher lives and the generation is uncommitted. Its start arguments name only the
  # generation and the Publisher, since a supervisor retains them for every later restart.
  defp mark_prepared(%{ws_url: url} = instance, generation, {_value, _encoded})
       when is_binary(url),
       do: Map.put(instance, :prepared, {generation, self()})

  defp mark_prepared(instance, _generation, _projection), do: instance

  defp hand_projection(id, %{prepared: _}, {_value, encoded}) do
    if pid = GenServer.whereis(Connection.via_instance_name(id)),
      do: send(pid, {:fleet_prepared, encoded})
  end

  defp hand_projection(_id, _instance, _projection), do: :ok

  @spec retire(running(), Catalog.snapshot() | nil) :: :ok | {:error, term()}
  def retire(stops, nil), do: stop(stops)

  def retire(stops, previous) do
    for {id, _pid} <- stops, {:ok, instance} <- [Catalog.get_instance(previous, id)] do
      InstanceEventBus.broadcast(
        Lasso.Topics.instance_sub_manager_restarted(instance.chain_id),
        {:instance_sub_manager_restarted, id}
      )
    end

    stop(stops)
  end

  @spec stop(running()) :: :ok | {:error, term()}
  def stop(instances) do
    instances
    |> Enum.map(fn {id, _pid} -> stop_instance(id) end)
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  defp stop_instance(id) do
    result =
      case GenServer.whereis(InstanceSupervisor.via_name(id)) do
        nil -> :ok
        pid -> DynamicSupervisorCall.terminate_child(@supervisor, pid)
      end

    case {result, GenServer.whereis(InstanceSupervisor.via_name(id))} do
      {_, nil} ->
        InstanceState.clear(id)
        :ok

      {failure, _pid} ->
        {:error, {:instance_retirement_pending, id, failure}}
    end
  end

  defp start(id, instance) do
    case start_child(@supervisor, {InstanceSupervisor, {id, instance}}) do
      {:error, _} = error ->
        InstanceState.clear(id)
        error

      started ->
        started
    end
  end

  defp start_child(supervisor, spec) do
    case DynamicSupervisor.start_child(supervisor, spec) do
      {:ok, _} = started ->
        started

      {:error, {:already_started, pid}} when supervisor == Lasso.ProfileChainSupervisor ->
        if DynamicSupervisorCall.child_current?(supervisor, pid),
          do: {:existing, pid},
          else: {:error, :previous_supervisor_child}

      {:error, {:already_started, pid}} ->
        {:existing, pid}

      failure ->
        {:error, failure}
    end
  catch
    :exit, reason -> {:error, {:supervisor_exit, reason}}
  end
end
