defmodule Lasso.RPC.Transport.WebSocket.ConnectionUpgradeFramesTest do
  @moduledoc """
  A server that rejects a key often closes the WebSocket in the same write as its 101
  response. The connection must see that close, park, and not dial again. One that refuses the
  upgrade itself is dialled again at a pace set by how it refused.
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
    endpoint = endpoint("early_close_ws")
    disconnected = collect([:lasso, :websocket, :disconnected], endpoint)
    connect(endpoint, fn _dial -> :refuse_key end)
    assert_receive {:dialled, 1}, 5_000

    assert {:ok, _, %{code: 1_008}} =
             TelemetrySync.await_event(disconnected, timeout: 5_000)

    refute_receive {:dialled, _}, 2_000
  end

  test "an upgrade refused with 403 is dialled again only after the refusal delay, until it is accepted" do
    refusal_delay(1_500)
    endpoint = endpoint("refused_ws")
    connected = collect([:lasso, :websocket, :connected], endpoint)
    connect(endpoint, fn dial -> if dial <= 2, do: {:status, 403}, else: :accept end)

    assert_receive {:dialled, 1}, 5_000
    refute_receive {:dialled, _}, 1_300
    assert_receive {:dialled, 2}, 5_000
    refute_receive {:dialled, _}, 1_300
    assert_receive {:dialled, 3}, 5_000
    assert {:ok, _, _} = TelemetrySync.await_event(connected, timeout: 5_000)
  end

  test "publishing a configuration does not shorten the wait after a 403" do
    refusal_delay(1_500)
    endpoint = endpoint("republished_ws")
    scheduled = collect([:lasso, :websocket, :reconnect_scheduled], endpoint)
    pid = connect(endpoint, fn dial -> if dial == 1, do: {:status, 403}, else: :accept end)

    assert {:ok, %{delay_ms: delay}, %{reason: :refused}} =
             TelemetrySync.await_event(scheduled, timeout: 5_000)

    assert delay in 1_500..1_650
    assert_received {:dialled, 1}

    for _ <- 1..10 do
      send(pid, :fleet_published)
      refute_receive {:dialled, _}, 100
    end

    assert_receive {:dialled, 2}, 5_000
  end

  test "an upgrade refused with 401 is not dialled again" do
    refusal_delay(200)
    connect(endpoint("unauthorized_ws"), fn _dial -> {:status, 401} end)
    assert_receive {:dialled, 1}, 5_000
    refute_receive {:dialled, _}, 2_000
  end

  test "an upgrade answered 503 keeps the ordinary backoff" do
    refusal_delay(60_000)
    connect(endpoint("unavailable_ws"), fn _dial -> {:status, 503} end)
    assert_receive {:dialled, 1}, 5_000
    assert_receive {:dialled, 2}, 5_000
  end

  defp refusal_delay(delay_ms) do
    Application.put_env(:lasso, :ws_refusal_retry_ms, delay_ms)
    on_exit(fn -> Application.delete_env(:lasso, :ws_refusal_retry_ms) end)
  end

  defp endpoint(id) do
    %Endpoint{
      profile: "public",
      id: id,
      name: id,
      ws_url: nil,
      chain_name: "test_chain",
      chain_id: 1,
      reconnect_interval: 100,
      max_reconnect_attempts: 5,
      heartbeat_interval: 5_000
    }
  end

  defp collect(event, endpoint) do
    collector = TelemetrySync.start_collector(event, match: %{provider_id: endpoint.id})
    on_exit(fn -> TelemetrySync.stop_collector(collector) end)
    collector
  end

  # Dials a listener that answers each upgrade with `answer.(dial_number)`.
  defp connect(endpoint, answer) do
    {listener, port} = listen()
    test = self()
    acceptor = spawn_link(fn -> accept_loop(listener, test, answer, 1) end)
    endpoint = %{endpoint | ws_url: "ws://127.0.0.1:#{port}/ws"}
    instance_id = "#{endpoint.chain_id}:#{endpoint.id}"

    start_supervised!(
      {CircuitBreaker, {{instance_id, :ws}, %{failure_threshold: 10, recovery_timeout: 200}}}
    )

    {:ok, pid} = Connection.start_link(endpoint)
    Process.unlink(pid)

    on_exit(fn ->
      Process.exit(pid, :kill)
      Process.exit(acceptor, :kill)
      InstanceState.clear(instance_id)
      InstanceState.clear_socket(instance_id)
    end)

    pid
  end

  defp listen do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  defp accept_loop(listener, test, answer, dial) do
    {:ok, socket} = :gen_tcp.accept(listener)
    send(test, {:dialled, dial})
    answer(socket, handshake_key(socket, ""), answer.(dial))
    accept_loop(listener, test, answer, dial + 1)
  end

  # The 101 and a 1008 close in one TCP send, and the TCP close a moment later, as a server that
  # rejects a key does.
  defp answer(socket, key, :refuse_key) do
    close = <<1::1, 0::3, 0x8::4, 0::1, 14::7, 1_008::16, "unauthorized">>
    :ok = :gen_tcp.send(socket, [upgrade_response(key), close])
    Process.sleep(100)
    :gen_tcp.close(socket)
  end

  defp answer(socket, _key, {:status, status}) do
    :ok = :gen_tcp.send(socket, "HTTP/1.1 #{status} Refused\r\ncontent-length: 0\r\n\r\n")
    Process.sleep(100)
    :gen_tcp.close(socket)
  end

  defp answer(socket, key, :accept), do: :ok = :gen_tcp.send(socket, upgrade_response(key))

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
