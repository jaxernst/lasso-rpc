defmodule Lasso.Providers.InstanceSupervisor do
  @moduledoc """
  Per-instance supervisor that owns the instance's HTTP circuit breaker, when the
  instance has an HTTP URL.

  An instance with a WS URL attaches to the physical socket named by its
  `ws_socket_id`; `Lasso.Providers.SocketSupervisor` runs that socket and its WS
  circuit breaker.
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
    Supervisor.start_link(__MODULE__, {id, instance}, name: via_name(id))
  end

  @impl true
  def init({instance_id, instance}) do
    children =
      if is_binary(instance.url) do
        [
          %{
            id: {:circuit, :http},
            start:
              {CircuitBreaker, :start_link,
               [{{instance_id, :http}, CircuitBreaker.transport_config(:http)}]},
            shutdown: 5_000
          }
        ]
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(instance_id) do
    {:via, Registry, {Lasso.Registry, {:instance_supervisor, instance_id}}}
  end
end
