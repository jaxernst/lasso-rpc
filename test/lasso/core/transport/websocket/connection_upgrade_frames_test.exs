defmodule Lasso.RPC.Transport.WebSocket.ConnectionUpgradeFramesTest do
  @moduledoc """
  A server that rejects a key often closes the WebSocket in the same write as its 101
  response. The connection must see that close, park, and not dial again.
  """
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.InstanceState
  alias Lasso.RPC.Transport.WebSocket.{Connection, Endpoint}
  alias Lasso.Test.TelemetrySync

  setup do
    original = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, original) end)
    :ok
  end

  test "a 1008 close in the same write as the 101 parks the socket, which doesn't dial again" do
    {listener, port} = listen()
    test = self()
    acceptor = spawn_link(fn -> accept_loop(listener, test) end)

    endpoint = %Endpoint{
      profile: "public",
      id: "early_close_ws",
      name: "Early close",
      ws_url: "ws://127.0.0.1:#{port}/ws",
      chain_name: "test_chain",
      chain_id: 1,
      reconnect_interval: 100,
      max_reconnect_attempts: 5,
      heartbeat_interval: 5_000
    }

    instance_id = "#{endpoint.chain_id}:#{endpoint.id}"

    start_supervised!(
      {CircuitBreaker, {{instance_id, :ws}, %{failure_threshold: 10, recovery_timeout: 200}}}
    )

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      InstanceState.clear(instance_id)
      InstanceState.clear_socket(instance_id)
    end)

    disconnected =
      TelemetrySync.start_collector([:lasso, :websocket, :disconnected],
        match: %{provider_id: endpoint.id}
      )

    on_exit(fn -> TelemetrySync.stop_collector(disconnected) end)

    {:ok, pid} = Connection.start_link(endpoint)
    assert_receive {:dialled, 1}, 5_000

    assert {:ok, _, %{code: 1_008}} =
             TelemetrySync.await_event(disconnected, timeout: 5_000)

    refute_receive {:dialled, _}, 2_000
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  defp listen do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  # Each connection: read the handshake, then send the 101 and a 1008 close in one TCP send,
  # and close the TCP connection a moment later, as a server that rejects a key does.
  defp accept_loop(listener, test, n \\ 1) do
    {:ok, socket} = :gen_tcp.accept(listener)
    send(test, {:dialled, n})
    key = handshake_key(socket, "")
    close = <<1::1, 0::3, 0x8::4, 0::1, 14::7, 1_008::16, "unauthorized">>
    :ok = :gen_tcp.send(socket, [upgrade_response(key), close])
    Process.sleep(100)
    :gen_tcp.close(socket)
    accept_loop(listener, test, n + 1)
  end

  defp handshake_key(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      [_, key] = Regex.run(~r/sec-websocket-key:\s*(\S+)/i, buffer)
      key
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 2_000)
      handshake_key(socket, buffer <> chunk)
    end
  end

  defp upgrade_response(key) do
    accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
      "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
  end
end
