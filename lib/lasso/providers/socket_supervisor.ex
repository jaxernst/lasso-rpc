defmodule Lasso.Providers.SocketSupervisor do
  @moduledoc """
  Supervises one physical upstream WebSocket and the subscriptions multiplexed on it.

  Logical instances with the same socket key (`Lasso.Providers.InstanceId.socket_id/3`)
  attach to one socket. Each instance keeps its own routing identity, circuit breakers
  and accounting; the socket fans connection state out to every attached instance.
  """

  use Supervisor

  alias Lasso.Core.Streaming.InstanceSubscriptionManager
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Transport.WebSocket.Connection

  @spec start_link({String.t(), map()}) :: Supervisor.on_start()
  def start_link({socket_id, socket}),
    do: Supervisor.start_link(__MODULE__, {socket_id, socket}, name: via_name(socket_id))

  @impl true
  def init({socket_id, socket}) do
    children = [
      %{
        id: :subscription_manager,
        start: {__MODULE__, :start_subscription_manager, [socket_id, socket]},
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

  # A restart after the socket is published uses the active policy, including retained edits.
  @doc false
  @spec start_subscription_manager(String.t(), map()) :: GenServer.on_start()
  def start_subscription_manager(socket_id, socket) do
    timeout = Map.get(socket, :prepared_new_heads_timeout_ms)

    if timeout && Catalog.get_ws_socket(socket_id) == {:error, :not_found},
      do: InstanceSubscriptionManager.start_link({socket.chain_id, socket_id, timeout}),
      else: InstanceSubscriptionManager.start_link({socket.chain_id, socket_id})
  end

  @doc """
  Returns the logical instances attached to a socket: the committed publication's set,
  or the prepared set before the socket's first publication commits.
  """
  @spec attached(String.t(), [String.t()]) :: [String.t()]
  def attached(socket_id, prepared) do
    case Catalog.get_ws_socket(socket_id) do
      {:ok, %{instances: instances}} -> instances
      {:error, :not_found} -> prepared
    end
  end

  @spec via_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_name(socket_id), do: {:via, Registry, {Lasso.Registry, {:socket_supervisor, socket_id}}}
end
