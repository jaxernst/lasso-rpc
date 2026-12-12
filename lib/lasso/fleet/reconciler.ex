defmodule Lasso.Fleet.Reconciler do
  @moduledoc false

  alias Lasso.Core.Streaming.InstanceEventBus
  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Providers.{Catalog, InstanceState, InstanceSupervisor, SocketSupervisor}
  alias Lasso.RPC.ChainSupervisor

  @supervisor Lasso.Providers.InstanceDynamicSupervisor

  @type key :: {:instance | :ws_socket, String.t()}
  @type running :: %{optional(key()) => pid()}
  @type profile_chain :: {String.t(), pos_integer()}

  @spec plan(map(), running()) :: %{starts: map(), stops: running()}
  def plan(desired, running) do
    %{
      starts: Map.drop(desired, Map.keys(running)),
      stops: Map.drop(running, Map.keys(desired))
    }
  end

  @doc """
  Starts the fleet's missing transport owners and returns those to stop: an
  `InstanceSupervisor` for each instance with an HTTP URL and a `SocketSupervisor`
  for each physical socket.
  """
  @spec prepare(Lasso.Fleet.t()) :: {:ok, running(), running()} | {:error, term()}
  def prepare(fleet) do
    desired =
      for {{:instance, id}, instance} <- fleet.rows,
          owner <- owners(id, instance),
          into: %{},
          do: {owner, owner_config(owner, instance, fleet.rows)}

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
        case start(key, config) do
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

  defp owners(id, instance) do
    http = if is_binary(instance.url), do: [{:instance, id}], else: []

    ws =
      if is_binary(instance[:ws_socket_id]), do: [{:ws_socket, instance.ws_socket_id}], else: []

    http ++ ws
  end

  defp owner_config({:instance, _id}, instance, _rows), do: instance
  defp owner_config({:ws_socket, _id} = key, _instance, rows), do: Map.fetch!(rows, key)

  @doc "Starts whichever of a published instance's transport owners are not running."
  @spec ensure(String.t()) :: :ok | {:error, term()}
  def ensure(id) do
    with {:ok, instance} <- Catalog.get_instance(id) do
      id
      |> owners(instance)
      |> Enum.find_value(:ok, fn owner ->
        with {:ok, config} <- published_config(owner, instance),
             {status, _pid} when status in [:ok, :existing] <- ensure_started(owner, config),
             do: nil
      end)
    end
  end

  @doc "Whether every transport owner of a published instance is running."
  @spec running?(String.t()) :: boolean()
  def running?(id) do
    case Catalog.get_instance(id) do
      {:ok, instance} -> Enum.all?(owners(id, instance), &is_pid(GenServer.whereis(via_name(&1))))
      {:error, :not_found} -> false
    end
  end

  defp published_config({:instance, _id}, instance), do: {:ok, instance}
  defp published_config({:ws_socket, id}, _instance), do: Catalog.get_ws_socket(id)

  defp ensure_started(key, config) do
    case GenServer.whereis(via_name(key)) do
      nil -> start(key, config)
      pid -> {:ok, pid}
    end
  end

  @doc """
  Stops withdrawn transport owners and clears the routing state of every instance
  row the new fleet withdrew from `previous`.
  """
  @spec retire(running(), Catalog.snapshot() | nil, Lasso.Fleet.t()) :: :ok | {:error, term()}
  def retire(stops, %{fleet: previous}, fleet) do
    withdrawn =
      for {{:instance, id} = key, instance} <- previous.rows,
          not Map.has_key?(fleet.rows, key),
          do: {id, instance}

    for {id, instance} <- withdrawn do
      InstanceEventBus.broadcast(
        Lasso.Topics.instance_sub_manager_restarted(instance.chain_id),
        {:instance_sub_manager_restarted, id}
      )
    end

    result = stop(stops)
    Enum.each(withdrawn, fn {id, _instance} -> InstanceState.clear(id) end)
    result
  end

  def retire(stops, _previous, _fleet), do: stop(stops)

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

  defp clear_state({:instance, id}), do: InstanceState.clear_breaker({id, :http})
  defp clear_state({:ws_socket, id}), do: InstanceState.clear_socket(id)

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
