defmodule Lasso.Providers.InstanceSupervisor do
  @moduledoc """
  Per-instance supervisor that owns shared circuit breakers and WS runtime.

  One InstanceSupervisor per unique `instance_id`. Children:
  - Shared CircuitBreaker for `:http` (if URL configured)
  - Shared CircuitBreaker for `:ws` (if WS URL configured)
  - Shared WSConnection (if WS URL configured)
  """

  use Supervisor

  alias Lasso.Core.Streaming.InstanceSubscriptionManager
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Transport.WebSocket.Connection

  @spec start_link(String.t() | {String.t(), map()}) :: Supervisor.on_start()
  def start_link(instance_id) when is_binary(instance_id) do
    case Catalog.get_instance(instance_id) do
      {:ok, instance} -> start_link({instance_id, instance})
      {:error, :not_found} -> :ignore
    end
  end

  def start_link({id, instance}) do
    Supervisor.start_link(__MODULE__, {id, instance}, name: via_name(id))
  end

  @impl true
  def init({instance_id, instance}) do
    configured_circuit = Map.new(Application.get_env(:lasso, :circuit_breaker, []))

    circuit_config = %{
      failure_threshold: 5,
      recovery_timeout: 60_000,
      success_threshold: 2,
      shared_mode: true
    }

    http_circuit_config =
      circuit_config |> Map.merge(configured_circuit) |> Map.put(:shared_mode, true)

    ws_circuit_config =
      circuit_config
      |> Map.put(:success_threshold, 1)
      |> Map.merge(configured_circuit)
      |> Map.put(:shared_mode, true)

    children =
      []
      |> maybe_add_circuit(:http, instance_id, instance.url, http_circuit_config)
      |> maybe_add_circuit(:ws, instance_id, instance.ws_url, ws_circuit_config)
      |> maybe_add_subscription_manager(instance_id, instance)
      |> maybe_add_ws_connection(instance_id, instance)
      |> Enum.reverse()

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp maybe_add_circuit(children, transport, instance_id, url, config) when is_binary(url) do
    child = %{
      id: {:circuit, transport},
      start: {CircuitBreaker, :start_link, [{{instance_id, transport}, config}]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }

    [child | children]
  end

  defp maybe_add_circuit(children, _transport, _instance_id, _url, _config) do
    children
  end

  defp maybe_add_ws_connection(children, instance_id, %{ws_url: ws_url} = instance)
       when is_binary(ws_url) do
    child = %{
      id: {:ws_connection, instance_id},
      start: {Connection, :start_shared_link, [instance_id, instance]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }

    [child | children]
  end

  defp maybe_add_ws_connection(children, _instance_id, _ws_url) do
    children
  end

  defp maybe_add_subscription_manager(children, instance_id, %{ws_url: ws_url} = instance)
       when is_binary(ws_url) do
    args = {instance.chain_id, instance_id}
    timeout = Map.get(instance, :prepared_new_heads_timeout_ms)

    child = %{
      id: {:subscription_manager, instance_id},
      start: {__MODULE__, :start_subscription_manager, [args, timeout]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }

    [child | children]
  end

  defp maybe_add_subscription_manager(children, _instance_id, _instance), do: children

  # A restart of a published manager uses the active policy, including retained profile edits.
  @doc false
  @spec start_subscription_manager({pos_integer(), String.t()}, pos_integer() | nil) ::
          GenServer.on_start()
  def start_subscription_manager({chain_id, instance_id} = args, prepared_timeout) do
    if prepared_timeout && Catalog.get_instance_refs(instance_id) == [] do
      InstanceSubscriptionManager.start_link({chain_id, instance_id, prepared_timeout})
    else
      InstanceSubscriptionManager.start_link(args)
    end
  end

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(instance_id) do
    {:via, Registry, {Lasso.Registry, {:instance_supervisor, instance_id}}}
  end
end
