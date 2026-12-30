defmodule Lasso.RPC.Transport.WebSocket.ClientTest do
  use ExUnit.Case, async: false

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Transport.WebSocket.Client

  defmodule Handler do
    def handle_connect(_connection, state) do
      send(state.owner, :connected)
      {:ok, state}
    end

    def handle_cast({:send, payload}, state) do
      send(self(), {:written, payload})
      {:reply, {:text, payload}, state}
    end

    def handle_info({:written, payload}, state) do
      send(state.owner, {:write_acknowledged, payload})
      {:ok, state}
    end

    def handle_info(_message, state), do: {:ok, state}

    def handle_frame(frame, state) do
      send(state.owner, {:frame, frame})
      {:ok, state}
    end

    def handle_disconnect(reason, state) do
      send(state.owner, {:disconnected, reason})
      {:ok, state}
    end
  end

  test "connects only to validated tuples and preserves path, authority, and safe headers" do
    server = start_server(self())
    port = server.port
    owner = self()

    resolver = fn "authority.example.test" ->
      send(owner, :resolved_once)
      {:ok, [{127, 0, 0, 2}, {127, 0, 0, 1}]}
    end

    assert {:ok, client} =
             Client.start_link(
               "ws://authority.example.test:#{port}/rpc/path?network=mainnet",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: resolver,
               address_orderer: &Enum.reverse/1,
               connect_timeout: 2_000,
               connect_attempt_timeout: 100,
               extra_headers: [
                 {"host", "attacker.invalid"},
                 {"authorization", "Bearer test-token"}
               ]
             )

    assert_receive :resolved_once, 1_000
    refute_receive :resolved_once
    assert_receive :connected, 1_000

    assert_receive {:handshake, request}, 1_000
    assert request.request_line == "GET /rpc/path?network=mainnet HTTP/1.1"
    assert request.headers["host"] == "authority.example.test:#{port}"
    assert request.headers["authorization"] == "Bearer test-token"

    Client.cast(client, {:send, "hello"})
    assert_receive {:write_acknowledged, "hello"}, 1_000
    assert_receive {:client_frame, {:text, "hello"}}, 1_000

    send(server.pid, {:send_ping, "probe"})
    assert_receive {:client_frame, {:pong, "probe"}}, 1_000

    monitor = Process.monitor(client)
    send(server.pid, {:send_close, 1_012, "restart"})

    assert_receive {:client_frame, {:close, 1_012, "restart"}}, 1_000
    assert_receive {:disconnected, %{reason: {:remote, 1_012, "restart"}}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 1_000

    stop_server(server)
  end

  test "a connected client's status carries no URL key or header value" do
    server = start_server(self())
    key = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    header = "fake-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    assert {:ok, client} =
             Client.start_link(
               "ws://status.example.test:#{server.port}/v3/#{key}?apikey=#{key}",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end,
               extra_headers: [{"x-api-key", header}]
             )

    assert_receive :connected, 1_000
    assert_receive {:handshake, request}, 1_000
    assert request.headers["x-api-key"] == header

    status = inspect(:sys.get_status(client), limit: :infinity, printable_limit: :infinity)

    refute status =~ key
    refute status =~ header
    stop_server(server)
  end

  test "a crash while connecting reports the connect without its URL or headers" do
    Process.flag(:trap_exit, true)
    key = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    header = "fake-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    log =
      ExUnit.CaptureLog.capture_log([level: :error], fn ->
        assert {:ok, client} =
                 Client.start_link(
                   "ws://status.example.test:1/v3/#{key}?apikey=#{key}",
                   Handler,
                   %{owner: self()},
                   owner: self(),
                   async_connect: true,
                   resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end,
                   address_orderer: fn _addresses -> raise "orderer failed" end,
                   extra_headers: [{"x-api-key", header}]
                 )

        assert_receive {:EXIT, ^client, _reason}, 1_000
        Process.sleep(50)
      end)

    assert log =~ "orderer failed"
    assert log =~ "{:continue, :connect}"
    refute log =~ key
    refute log =~ header
  end

  test "preserves a close frame received in the same batch as a ping" do
    server = start_server(self())

    assert {:ok, client} =
             Client.start_link(
               "ws://closing.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
             )

    assert_receive :connected
    assert_receive {:handshake, _request}
    monitor = Process.monitor(client)
    :ok = :sys.suspend(client)
    send(server.pid, {:send_ping_close, 1_011, "continuity exhausted"})
    assert_receive :server_closed
    Process.sleep(20)
    :ok = :sys.resume(client)

    assert_receive {:disconnected, %{reason: {:remote, 1_011, "continuity exhausted"}}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 1_000
    stop_server(server)
  end

  test "a JSON-RPC message sent in the same write as the 101 is delivered after the connect" do
    message = ~s({"jsonrpc":"2.0","id":1,"result":"0x10"})
    server = start_server(self(), server_frame(0x1, message))

    assert {:ok, _client} =
             Client.start_link(
               "ws://early.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
             )

    events = receive_until({:frame, {:text, message}}, 1_000)
    assert {:frame, {:text, message}} in events

    assert Enum.find_index(events, &(&1 == :connected)) <
             Enum.find_index(events, &(&1 == {:frame, {:text, message}}))

    stop_server(server)
  end

  test "a close sent in the same write as the 101 arrives as that close" do
    server = start_server(self(), server_frame(0x8, <<1_008::16, "unauthorized">>))

    assert {:ok, client} =
             Client.start_link(
               "ws://early-close.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
             )

    monitor = Process.monitor(client)
    assert_receive :connected
    assert_receive {:disconnected, %{reason: {:remote, 1_008, "unauthorized"}}}, 1_000
    # The client may have stopped before the monitor was set.
    assert_receive {:DOWN, ^monitor, :process, ^client, reason} when reason in [:normal, :noproc],
                   1_000

    stop_server(server)
  end

  test "an early close never crashes the caller of the sync start_link" do
    for _ <- 1..50 do
      server = start_server(self(), server_frame(0x8, <<1_008::16, "unauthorized">>))

      assert {:ok, _client} =
               Client.start_link(
                 "ws://early-close.example.test:#{server.port}/rpc",
                 Handler,
                 %{owner: self()},
                 owner: self(),
                 resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
               )

      assert_receive {:disconnected, %{reason: {:remote, 1_008, "unauthorized"}}}, 1_000
      stop_server(server)
      flush_messages()
    end
  end

  test "fails closed when the resolver rejects any answer set" do
    server = start_server(self())

    assert {:error, {:local_capacity_rejection, :dial_refused}} =
             Client.start_link(
               "ws://blocked.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:error, :ssrf_blocked, "blocked answer"} end,
               connect_timeout: 100
             )

    refute_receive {:handshake, _request}, 150
    stop_server(server)
  end

  test "a hostname ordinary DNS can't resolve counts against the upstream" do
    assert {:error, {:network_error, :dns_resolution_failed} = error} =
             Client.start_link("ws://missing.invalid/rpc", Handler, %{owner: self()},
               owner: self(),
               resolver: nil
             )

    assert %JError{category: :network_error, breaker_penalty?: true} =
             JError.from(error, provider_id: "missing", transport: :ws)
  end

  test "rejects URL fragments before DNS resolution" do
    resolver = fn _host ->
      flunk("fragment-bearing URL reached DNS resolution")
    end

    assert {:error, {:network_error, :invalid_websocket_url}} =
             Client.start_link(
               "wss://provider.example.test/rpc#ignored",
               Handler,
               %{owner: self()},
               resolver: resolver
             )
  end

  test "disconnects before decoding a frame whose declared payload exceeds the message limit" do
    previous = Application.get_env(:lasso, :upstream_response_byte_limit)
    Application.put_env(:lasso, :upstream_response_byte_limit, 32)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:lasso, :upstream_response_byte_limit),
        else: Application.put_env(:lasso, :upstream_response_byte_limit, previous)
    end)

    server = start_server(self())

    assert {:ok, client} =
             Client.start_link(
               "ws://bounded.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
             )

    assert_receive :connected
    assert_receive {:handshake, _request}
    monitor = Process.monitor(client)

    send(server.pid, {:send_text, String.duplicate("x", 33)})

    assert_receive {:disconnected, %{reason: {:error, :message_too_large}}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 1_000
    refute_receive {:frame, _frame}
    stop_server(server)
  end

  test "bounds fragmented messages across separately delivered frames" do
    previous = Application.get_env(:lasso, :upstream_response_byte_limit)
    Application.put_env(:lasso, :upstream_response_byte_limit, 32)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:lasso, :upstream_response_byte_limit),
        else: Application.put_env(:lasso, :upstream_response_byte_limit, previous)
    end)

    server = start_server(self())

    assert {:ok, client} =
             Client.start_link(
               "ws://bounded.example.test:#{server.port}/rpc",
               Handler,
               %{owner: self()},
               owner: self(),
               resolver: fn _host -> {:ok, [{127, 0, 0, 1}]} end
             )

    assert_receive :connected
    assert_receive {:handshake, _request}
    monitor = Process.monitor(client)

    send(server.pid, {
      :send_chunks,
      [
        server_frame(0x1, String.duplicate("a", 20), false),
        server_frame(0x0, String.duplicate("b", 13), true)
      ]
    })

    assert_receive {:disconnected, %{reason: {:error, :message_too_large}}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 1_000
    refute_receive {:frame, _frame}
    stop_server(server)
  end

  # Sent with `early`: the 101 and those bytes go out in one TCP send, so they arrive together.
  defp start_server(owner, early \\ []) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    pid =
      spawn_link(fn ->
        case :gen_tcp.accept(listener, 2_000) do
          {:ok, socket} ->
            :ok = :gen_tcp.close(listener)
            request = receive_handshake(socket, "")
            send(owner, {:handshake, request})

            :ok =
              :gen_tcp.send(socket, [
                upgrade_response(request.headers["sec-websocket-key"]),
                early
              ])

            server_loop(socket, owner)

          {:error, :closed} ->
            :ok

          {:error, :timeout} ->
            :gen_tcp.close(listener)
        end
      end)

    %{pid: pid, listener: listener, port: port}
  end

  defp flush_messages do
    receive do
      _ -> flush_messages()
    after
      0 -> :ok
    end
  end

  # Every message the test process gets, in order, until `target` or the time runs out.
  defp receive_until(target, timeout, seen \\ []) do
    receive do
      ^target -> Enum.reverse([target | seen])
      message -> receive_until(target, timeout, [message | seen])
    after
      timeout -> Enum.reverse(seen)
    end
  end

  defp stop_server(server) do
    :gen_tcp.close(server.listener)
    send(server.pid, :stop)
    :ok
  end

  defp receive_handshake(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      parse_request(buffer)
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 1_000)
      receive_handshake(socket, buffer <> chunk)
    end
  end

  defp parse_request(raw) do
    [request_line | header_lines] = String.split(raw, "\r\n", trim: true)

    headers =
      Map.new(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    %{request_line: request_line, headers: headers}
  end

  defp upgrade_response(key) do
    accept =
      :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      |> Base.encode64()

    [
      "HTTP/1.1 101 Switching Protocols\r\n",
      "Upgrade: websocket\r\n",
      "Connection: Upgrade\r\n",
      "Sec-WebSocket-Accept: ",
      accept,
      "\r\n\r\n"
    ]
  end

  defp server_loop(socket, owner) do
    receive do
      {:send_ping, payload} ->
        :ok = :gen_tcp.send(socket, server_frame(0x9, payload))
        send(owner, {:client_frame, receive_client_frame(socket)})
        server_loop(socket, owner)

      {:send_close, code, reason} ->
        :ok = :gen_tcp.send(socket, server_frame(0x8, <<code::16, reason::binary>>))
        send(owner, {:client_frame, receive_client_frame(socket)})
        server_loop(socket, owner)

      {:send_ping_close, code, reason} ->
        :ok =
          :gen_tcp.send(socket, [
            server_frame(0x9, ""),
            server_frame(0x8, <<code::16, reason::binary>>)
          ])

        :gen_tcp.close(socket)
        send(owner, :server_closed)

      {:send_text, payload} ->
        :ok = :gen_tcp.send(socket, server_frame(0x1, payload))
        server_loop(socket, owner)

      {:send_chunks, chunks} ->
        Enum.each(chunks, fn chunk ->
          :ok = :gen_tcp.send(socket, chunk)
          Process.sleep(10)
        end)

        server_loop(socket, owner)

      :stop ->
        :gen_tcp.close(socket)
    after
      0 ->
        case :gen_tcp.recv(socket, 0, 50) do
          {:ok, data} ->
            send(owner, {:client_frame, decode_client_frame(data)})
            server_loop(socket, owner)

          {:error, :timeout} ->
            server_loop(socket, owner)

          {:error, :closed} ->
            :ok
        end
    end
  end

  defp receive_client_frame(socket) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 1_000)
    decode_client_frame(data)
  end

  defp decode_client_frame(<<_fin::1, _rsv::3, opcode::4, 1::1, length::7, rest::binary>>)
       when length < 126 do
    <<mask::binary-size(4), payload::binary-size(length), _remaining::binary>> = rest
    decoded = unmask(payload, mask)

    case opcode do
      0x1 -> {:text, decoded}
      0xA -> {:pong, decoded}
      0x8 -> decode_close(decoded)
    end
  end

  defp decode_close(<<code::16, reason::binary>>), do: {:close, code, reason}
  defp decode_close(<<>>), do: {:close, nil, nil}

  defp unmask(payload, mask) do
    mask
    |> :binary.bin_to_list()
    |> Stream.cycle()
    |> Enum.zip(:binary.bin_to_list(payload))
    |> Enum.map(fn {mask_byte, byte} -> Bitwise.bxor(mask_byte, byte) end)
    |> :binary.list_to_bin()
  end

  defp server_frame(opcode, payload, final? \\ true) do
    final = if final?, do: 1, else: 0

    case byte_size(payload) do
      length when length < 126 ->
        <<final::1, 0::3, opcode::4, 0::1, length::7, payload::binary>>

      length when length <= 65_535 ->
        <<final::1, 0::3, opcode::4, 0::1, 126::7, length::16, payload::binary>>
    end
  end
end
