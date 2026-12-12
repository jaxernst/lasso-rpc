defmodule Lasso.Fleet.Reconciler do
  @moduledoc false

  alias Lasso.Core.Streaming.{InstanceEventBus, InstanceSubscriptionManager}
  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Providers.{Catalog, InstanceState, InstanceSupervisor, SocketSupervisor}
  alias Lasso.RPC.ChainSupervisor

  @supervisor Lasso.Providers.InstanceDynamicSupervisor

  @type key :: {:instance | :ws_socket, String.t()}
  @type running :: %{optional(key()) => pid()}
  @type profile_chain :: {String.t(), pos_integer()}
  @type worker_result :: {:ok, pid()} | {:existing, pid()} | {:error, term()}

  @spec plan(map(), running()) :: %{starts: map(), stops: running()}
  def plan(desired, running) do
    %{
      starts: Map.drop(desired, Map.keys(running)),
      stops: Map.drop(running, Map.keys(desired))
    }
  end

  @doc """
  Starts the fleet's missing instances and physical sockets and returns those to stop.
  Instances start before sockets, so a socket finds the circuits of the instances
  attached to it.
  """
  @spec prepare(Lasso.Fleet.t()) :: {:ok, running(), running()} | {:error, term()}
  def prepare(fleet) do
    desired =
      for {{kind, _id} = key, config} <- fleet.rows,
          kind in [:instance, :ws_socket],
          into: %{},
          do: {key, config}

    with {:ok, children} <- DynamicSupervisorCall.children(@supervisor) do
      running =
        for {_, pid, _, _} <- children,
            is_pid(pid),
            registered <- Registry.keys(Lasso.Registry, pid),
            key = runtime_key(registered),
            key != nil,
            into: %{},
            do: {key, pid}

      %{starts: starts, stops: stops} = plan(desired, running)

      starts
      |> Enum.sort()
      |> Enum.reduce_while({:ok, %{}, stops}, fn {key, config}, {:ok, started, stops} ->
        case start(key, prepared_config(fleet, key, config)) do
          {:ok, pid} ->
            {:cont, {:ok, Map.put(started, key, pid), stops}}

          {:existing, _pid} ->
            {:cont, {:ok, started, stops}}

          {:error, reason} ->
            stop(started)
            {:halt, {:error, {:provider_start_failed, elem(key, 1), reason}}}
        end
      end)
    end
  end

  defp runtime_key({:instance_supervisor, id}), do: {:instance, id}
  defp runtime_key({:socket_supervisor, id}), do: {:ws_socket, id}
  defp runtime_key(_registered), do: nil

  defp prepared_config(fleet, {:ws_socket, _id}, %{instances: [instance | _]} = socket) do
    [profile | _] = Map.fetch!(fleet.rows, {:instance_refs, instance})
    chain = fleet.profiles[profile][socket.chain_id]
    Map.put(socket, :prepared_new_heads_timeout_ms, chain.websocket.new_heads_timeout_ms)
  end

  defp prepared_config(_fleet, {:instance, _id}, instance), do: instance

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
    with {:ok, instance} <- Catalog.get_instance(id),
         {status, _socket} when status in [:ok, :existing] <- ensure_socket(instance) do
      ensure_started({:instance, id}, instance)
    end
  end

  defp ensure_socket(%{ws_socket_id: socket_id}) when is_binary(socket_id) do
    with {:ok, socket} <- Catalog.get_ws_socket(socket_id),
         do: ensure_started({:ws_socket, socket_id}, socket)
  end

  defp ensure_socket(_instance), do: {:ok, nil}

  defp ensure_started(key, config) do
    case GenServer.whereis(via_name(key)) do
      nil -> start(key, config)
      pid -> {:ok, pid}
    end
  end

  @doc """
  Stops retired instances and sockets. An instance withdrawn from a socket that stays
  attached to others is detached, so the socket releases that instance's
  subscriptions and keeps serving the rest.
  """
  @spec retire(running(), Catalog.snapshot() | nil) :: :ok | {:error, term()}
  def retire(stops, nil), do: stop(stops)

  def retire(stops, previous) do
    for {{:instance, id}, _pid} <- stops,
        {:ok, instance} <- [Catalog.get_instance(previous, id)] do
      InstanceEventBus.broadcast(
        Lasso.Topics.instance_sub_manager_restarted(instance.chain_id),
        {:instance_sub_manager_restarted, id}
      )

      with socket when is_binary(socket) <- Map.get(instance, :ws_socket_id),
           false <- Map.has_key?(stops, {:ws_socket, socket}),
           do: InstanceSubscriptionManager.detach(socket, id)
    end

    stop(stops)
  end

  @spec stop(running()) :: :ok | {:error, term()}
  def stop(children) do
    children
    |> Enum.map(fn {key, _pid} -> stop_child(key) end)
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  defp stop_child(key) do
    result =
      case GenServer.whereis(via_name(key)) do
        nil -> :ok
        pid -> DynamicSupervisorCall.terminate_child(@supervisor, pid)
      end

    case {result, GenServer.whereis(via_name(key))} do
      {_, nil} ->
        clear_state(key)
        :ok

      {failure, _pid} ->
        {:error, {:instance_retirement_pending, elem(key, 1), failure}}
    end
  end

  defp clear_state({:instance, id}), do: InstanceState.clear(id)
  defp clear_state({:ws_socket, _id}), do: :ok

  defp start(key, config) do
    case start_child(@supervisor, child_spec(key, config)) do
      {:error, _} = error ->
        clear_state(key)
        error

      started ->
        started
    end
  end

  defp child_spec({:instance, id}, instance), do: {InstanceSupervisor, {id, instance}}
  defp child_spec({:ws_socket, id}, socket), do: {SocketSupervisor, {id, socket}}

  defp via_name({:instance, id}), do: InstanceSupervisor.via_name(id)
  defp via_name({:ws_socket, id}), do: SocketSupervisor.via_name(id)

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
