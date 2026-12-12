defmodule Lasso.Providers.InstanceSupervisor do
  @moduledoc """
  Per-instance supervisor that owns the instance's shared circuit breakers.

  One InstanceSupervisor per unique `instance_id`. Children:
  - Shared CircuitBreaker for `:http` (if URL configured)
  - Shared CircuitBreaker for `:ws` (if WS URL configured)

  An instance with a WS URL attaches to the physical socket named by its
  `ws_socket_id`, run by `Lasso.Providers.SocketSupervisor`. The registry entry
  carries that socket ID, so WebSocket calls addressed to the instance find it.
  """

  use Supervisor

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog

  @spec start_link(String.t() | {String.t(), map()}) :: Supervisor.on_start()
  def start_link(instance_id) when is_binary(instance_id) do
    case Catalog.get_instance(instance_id) do
      {:ok, instance} -> start_link({instance_id, instance})
      {:error, :not_found} -> :ignore
    end
  end

  def start_link({id, instance}) do
    name = {:via, Registry, {Lasso.Registry, {:instance_supervisor, id}, ws_socket_id(instance)}}
    Supervisor.start_link(__MODULE__, {id, instance}, name: name)
  end

  @doc """
  Resolves the physical socket an instance is attached to. An identifier with no
  running instance resolves to itself, so a socket ID addresses its own socket.
  """
  @spec ws_socket(String.t()) :: String.t()
  def ws_socket(id) do
    case Registry.lookup(Lasso.Registry, {:instance_supervisor, id}) do
      [{_pid, socket}] when is_binary(socket) -> socket
      _ -> id
    end
  end

  defp ws_socket_id(%{ws_socket_id: socket}) when is_binary(socket), do: socket
  defp ws_socket_id(_instance), do: nil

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

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(instance_id) do
    {:via, Registry, {Lasso.Registry, {:instance_supervisor, instance_id}}}
  end
end
