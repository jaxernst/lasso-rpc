defmodule Lasso.Providers.SocketSupervisor do
  @moduledoc """
  Supervises one physical upstream WebSocket and the subscriptions multiplexed on it.

  Logical instances with the same socket key (`Lasso.Providers.InstanceId.socket_id/3`)
  attach to one socket. The socket's WS circuit breaker judges the physical connection
  for every attached instance and retires with the socket. Each instance keeps its own
  routing identity, HTTP circuit breaker and accounting; the socket fans connection
  state out to every attached instance.
  """

  use Supervisor

  alias Lasso.Core.Streaming.InstanceSubscriptionManager
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Transport.WebSocket.Connection

  @spec start_link({String.t(), map()}) :: Supervisor.on_start()
  def start_link({socket_id, socket}),
    do: Supervisor.start_link(__MODULE__, {socket_id, socket}, name: via_name(socket_id))

  @impl true
  def init({socket_id, socket}) do
    children = [
      %{
        id: {:circuit, :ws},
        start:
          {CircuitBreaker, :start_link,
           [{{socket_id, :ws}, CircuitBreaker.transport_config(:ws)}]},
        shutdown: 5_000
      },
      %{
        id: :subscription_manager,
        start: {InstanceSubscriptionManager, :start_link, [{socket_id, socket}]},
        shutdown: 5_000
      },
      %{
        id: :ws_connection,
        start: {Connection, :start_shared_link, [socket_id, socket]},
        shutdown: 5_000
      }
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Returns a socket's fleet row: the committed publication's, or the prepared row before
  the socket's first publication commits.
  """
  @spec row(String.t(), map()) :: map()
  def row(socket_id, prepared) do
    case Catalog.get_ws_socket(socket_id) do
      {:ok, row} -> row
      {:error, :not_found} -> prepared
    end
  end

  @doc "Returns the logical instances attached to a socket; see `row/2`."
  @spec attached(String.t(), [String.t()]) :: [String.t()]
  def attached(socket_id, prepared), do: row(socket_id, %{instances: prepared}).instances

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(socket_id), do: {:via, Registry, {Lasso.Registry, {:socket_supervisor, socket_id}}}
end
