defmodule Lasso.Fleet.Reconciler do
  @moduledoc false

  alias Lasso.Core.Streaming.InstanceEventBus
  alias Lasso.Core.Support.DynamicSupervisorCall
  alias Lasso.Providers.{Catalog, InstanceState, InstanceSupervisor}
  alias Lasso.RPC.{ChainSupervisor, TransportRegistry}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @supervisor Lasso.Providers.InstanceDynamicSupervisor
  @startup_timeout_ms 5_000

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

  @spec prepare(Lasso.Fleet.t()) :: {:ok, running(), running()} | {:error, term()}
  def prepare(fleet) do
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
        wait_for_ws =
          Enum.any?(stops, fn {old, _pid} ->
            case Catalog.get_instance(old) do
              {:ok, %{chain_id: chain}} when chain == instance.chain_id ->
                InstanceState.read_ws_status(old).status == :connected

              _ ->
                false
            end
          end)

        case start(id, instance, wait_for_ws) do
          {:ok, pid} ->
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

  @spec prepare_chains(Lasso.Fleet.t(), :all | :instances) ::
          {:ok, [profile_chain()]} | {:error, term()}
  def prepare_chains(_fleet, :instances), do: {:ok, []}

  def prepare_chains(fleet, :all) do
    chains =
      for {profile, chains} <- fleet.profiles,
          Lasso.Config.ProfileValidator.resolve_alias(profile) == profile,
          {chain, config} <- chains,
          not is_pid(GenServer.whereis(TransportRegistry.via_name(profile, chain))),
          do: {profile, chain, config}

    Enum.reduce_while(chains, {:ok, []}, fn {profile, chain, config}, {:ok, started} ->
      supervisor = Lasso.ProfileChainSupervisor
      spec = {ChainSupervisor, {profile, chain, config}}
      name = ChainSupervisor.via_name(profile, chain)

      case start_child(supervisor, spec, name) do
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
        nil -> start(id, instance, false)
        pid -> {:ok, pid}
      end
    end
  end

  @spec retire(running(), Catalog.snapshot() | nil) :: :ok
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

  @spec stop(running()) :: :ok
  def stop(instances) do
    Enum.each(instances, fn {id, _pid} ->
      result =
        case GenServer.whereis(InstanceSupervisor.via_name(id)) do
          nil -> :ok
          pid -> DynamicSupervisorCall.terminate_child(@supervisor, pid)
        end

      case result do
        :ok ->
          InstanceState.clear(id)

        {:error, :not_found} ->
          if GenServer.whereis(InstanceSupervisor.via_name(id)),
            do: schedule_retirement(),
            else: InstanceState.clear(id)

        {:error, _} ->
          schedule_retirement()
      end
    end)

    :ok
  end

  defp schedule_retirement do
    if store = Process.whereis(Lasso.Config.ConfigStore),
      do: send(store, {:runtime_reconcile_needed, :instance_stop})
  end

  defp start(id, instance, wait_for_ws) do
    with :ok <- validate_endpoints(instance) do
      result =
        start_child(
          @supervisor,
          {InstanceSupervisor, {id, instance}},
          InstanceSupervisor.via_name(id)
        )

      case result do
        {:ok, pid} ->
          await_transport(id, instance, pid, wait_for_ws)

        {:existing, _pid} = existing ->
          existing

        {:error, _} = error ->
          InstanceState.clear(id)
          error
      end
    end
  end

  defp validate_endpoints(instance) do
    Enum.reduce_while([instance.url, instance.ws_url], :ok, fn
      nil, :ok ->
        {:cont, :ok}

      url, :ok ->
        case Lasso.Config.ConfigValidator.validate_provider_url(url) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
    end)
  end

  defp start_child(supervisor, child, name) do
    ticket = :atomics.new(1, [])
    spec = Supervisor.child_spec(child, [])
    spec = %{spec | start: {__MODULE__, :start_with_ticket, [spec.start, ticket]}}

    case DynamicSupervisorCall.start_child(supervisor, spec) do
      {:ok, _} = started ->
        started

      {:error, {:already_started, pid}} ->
        {:existing, pid}

      failure ->
        :atomics.put(ticket, 1, -1)

        if pid = GenServer.whereis(name),
          do: DynamicSupervisorCall.terminate_child(supervisor, pid)

        {:error, failure}
    end
  end

  # A call may reach a suspended supervisor after its caller has timed out.
  # Cancel the queued start while keeping the permanent child's restart valid.
  @doc false
  @spec start_with_ticket({module(), atom(), [term()]}, reference()) :: Supervisor.on_start()
  def start_with_ticket({module, function, args}, ticket) do
    case :atomics.get(ticket, 1) do
      -1 ->
        :ignore

      1 ->
        apply(module, function, args)

      0 ->
        case apply(module, function, args) do
          {:ok, pid} = started ->
            case :atomics.compare_exchange(ticket, 1, 0, 1) do
              :ok ->
                started

              -1 ->
                Supervisor.stop(pid)
                :ignore
            end

          other ->
            other
        end
    end
  end

  defp await_transport(id, %{url: url, ws_url: ws}, pid, wait_for_ws)
       when is_binary(ws) and (is_nil(url) or wait_for_ws) do
    case await_websocket(id, System.monotonic_time(:millisecond) + @startup_timeout_ms) do
      :ok ->
        {:ok, pid}

      {:error, _} = error ->
        stop(%{id => pid})
        error
    end
  end

  defp await_transport(_id, _instance, pid, _wait_for_ws), do: {:ok, pid}

  defp await_websocket(id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      remaining <= 0 ->
        {:error, :transport_not_ready}

      match?({:ok, _}, Connection.transport_snapshot(id, remaining)) ->
        :ok

      true ->
        Process.sleep(min(remaining, 25))
        await_websocket(id, deadline)
    end
  catch
    :exit, _ -> {:error, :transport_not_ready}
  end
end
