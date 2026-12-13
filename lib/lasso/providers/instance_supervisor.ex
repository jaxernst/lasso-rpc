defmodule Lasso.Providers.InstanceSupervisor do
  @moduledoc """
  Owns the HTTP circuit breaker of an instance with an HTTP URL.

  The breaker sits under its own supervisor so that its restarts count against this
  instance alone. `Lasso.Providers.InstanceDynamicSupervisor` keeps the default
  restart intensity and also holds every `Lasso.Providers.SocketSupervisor`; breakers
  restarting there directly would let a few crashes across the fleet stop every
  upstream socket.
  """

  use Supervisor

  alias Lasso.Core.Support.CircuitBreaker

  @spec start_link({String.t(), map()}) :: Supervisor.on_start()
  def start_link({id, instance}) do
    Supervisor.start_link(__MODULE__, {id, instance}, name: via_name(id))
  end

  @impl true
  def init({instance_id, %{url: url}}) when is_binary(url) do
    Supervisor.init(
      [
        %{
          id: {:circuit, :http},
          start:
            {CircuitBreaker, :start_link,
             [{{instance_id, :http}, CircuitBreaker.transport_config(:http)}]},
          shutdown: 5_000
        }
      ],
      strategy: :one_for_one
    )
  end

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(instance_id) do
    {:via, Registry, {Lasso.Registry, {:instance_supervisor, instance_id}}}
  end
end
