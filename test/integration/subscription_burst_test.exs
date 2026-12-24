defmodule Lasso.SubscriptionBurstTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.{Ingress, InstanceSubscriptionManager}
  alias Lasso.Providers.Catalog
  alias Lasso.Test.{Eventually, TelemetrySync}
  alias Lasso.Test.Harness.{Fleet, Rpc}
  alias Lasso.Testing.ChainHelper

  @address "0x" <> String.duplicate("1", 40)

  setup %{chain: chain} do
    http = Application.get_env(:lasso, :http_client)
    ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, http)
      Application.put_env(:lasso, :ws_client_module, ws)
    end)

    {:ok, upstream: upstream(chain)}
  end

  test "filters that match one block all get their logs", %{chain: chain, upstream: upstream} do
    wires = [connect(chain), connect(chain)]

    feeds =
      for n <- 1..60 do
        wire = Enum.at(wires, rem(n, 2))
        topic = "0x" <> String.pad_leading(Integer.to_string(n), 64, "0")
        {wire, subscribe(wire, upstream, topic), topic}
      end

    for block <- 100..109 do
      for {_wire, {_id, source}, topic} <- feeds,
          do: Fleet.notify(source, log(topic, block, 0, 32))

      for {%{reference: ref}, {id, _source}, _topic} <- feeds do
        assert_receive {:rpc_frame, ^ref, {:text, raw}} when is_binary(raw), 5_000
        assert %{"params" => %{"result" => %{"blockNumber" => number}}} = Jason.decode!(raw)
        assert number == hex(block)
        assert is_binary(id)
      end
    end

    for wire <- wires, do: Rpc.close!(wire)
  end

  test "a large log arrives whatever the order of its message's keys", %{
    chain: chain,
    upstream: upstream
  } do
    topic = "0x" <> String.duplicate("a", 64)
    wire = connect(chain)
    {_id, %{connection: connection, action: {:answer, id}}} = subscribe(wire, upstream, topic)
    method = ~s("method":"eth_subscription")

    for {order, block} <- Enum.with_index([:method_first, :params_first], 100) do
      event = Jason.encode!(%{subscription: id, result: log(topic, block, block, 4_096)})
      params = ~s("params":#{event})
      keys = if order == :method_first, do: [method, params], else: [params, method]
      send(connection, {:fixture_frame, ~s({"jsonrpc":"2.0",#{Enum.join(keys, ",")}})})

      assert %{"params" => %{"result" => %{"blockNumber" => number}}} = frame(wire)
      assert number == hex(block)
    end

    Rpc.close!(wire)
  end

  @tag timeout: 60_000
  test "a client that stops reading is closed by its own limit, beside one that reads", %{
    chain: chain,
    upstream: upstream
  } do
    topic = "0x" <> String.duplicate("a", 64)
    fast = connect(chain)
    {_id, source} = subscribe(fast, upstream, topic)
    slow = unread(chain, topic)

    {:ok, collector} =
      TelemetrySync.attach_collector([:lasso, :stream, :slow_consumer], match: [chain_id: chain])

    on_exit(fn -> TelemetrySync.stop_collector(collector) end)
    refused = Ingress.stats().rejected

    # Enough to fill the sockets' buffers and then the client's own queue.
    for index <- 0..599 do
      Fleet.notify(source, log(topic, 100 + index, index, 16 * 1_024))
      assert %{"params" => %{"result" => %{"blockNumber" => number}}} = frame(fast)
      assert number == hex(100 + index)
    end

    assert {:ok, %{count: 1}, %{reason: reason}} =
             TelemetrySync.await_event(collector, timeout: 2_000)

    assert reason in [:client_message_limit, :mailbox_limit]
    assert Ingress.stats().rejected == refused
    assert close_code(slow) == 1013

    Fleet.notify(source, log(topic, 1_000, 1_000, 32))
    assert %{"params" => %{"result" => %{"blockNumber" => "0x3e8"}}} = frame(fast)
    Rpc.close!(fast)
  end

  # A client that subscribes and then reads nothing until `close_code/1`.
  defp unread(chain, topic) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, recbuf: 4_096])

    :ok =
      :gen_tcp.send(socket, [
        "GET /ws/rpc/profile/public/priority/#{chain} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n",
        "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n",
        "Sec-WebSocket-Key: ",
        Base.encode64(:crypto.strong_rand_bytes(16)),
        "\r\n\r\n"
      ])

    assert read_until(socket, "\r\n\r\n") =~ "101"
    params = ["logs", %{"address" => @address, "topics" => [topic]}]

    body =
      Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "eth_subscribe", params: params})

    # A text frame with a mask of zeros, which leaves the body as it is.
    :ok = :gen_tcp.send(socket, [<<0x81, 1::1, 126::7, byte_size(body)::16, 0::32>>, body])
    assert read_until(socket, "}") =~ "result"
    socket
  end

  defp read_until(socket, ending, read \\ "") do
    if String.ends_with?(read, ending) do
      read
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
      read_until(socket, ending, read <> more)
    end
  end

  # Skips the server's frames up to its close frame.
  defp close_code(socket, buffer \\ "") do
    case buffer do
      <<0x88, size, rest::binary>> when byte_size(rest) >= size ->
        <<code::16, _reason::binary>> = rest
        code

      <<_op, 126, size::16, _frame::binary-size(size), rest::binary>> ->
        close_code(socket, rest)

      <<_op, size, _frame::binary-size(size), rest::binary>> when size < 126 ->
        close_code(socket, rest)

      _partial ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 10_000)
        close_code(socket, buffer <> more)
    end
  end

  defp upstream(chain) do
    fleet = Fleet.start!(self(), "burst-#{chain}")
    Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain)})
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, "0x64"})
    new_id = fn _request -> {:answer, hex(System.unique_integer([:positive]))} end
    Fleet.script(fleet, "eth_subscribe", [], {:respond, new_id})

    :ok =
      ChainHelper.put_chain("public", chain, %{
        block_time_ms: 1_000,
        websocket: %{subscribe_new_heads: false, new_heads_timeout_ms: 30_000},
        providers: []
      })

    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    config = %{
      id: fleet.name,
      url: fleet.url,
      ws_url: fleet.ws_url,
      priority: 1,
      background_observations: false
    }

    :ok = ConfigStore.register_provider_runtime("public", chain, config)
    :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)

    Eventually.assert_eventually(fn ->
      status =
        "public"
        |> Catalog.lookup_instance_id(chain, fleet.name)
        |> InstanceSubscriptionManager.get_status()

      match?(%{connection_state: %{status: :connected}}, status)
    end)

    fleet
  end

  defp connect(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")
  end

  # The client's subscription and the upstream one that feeds it.
  defp subscribe(wire, %{pid: pid}, topic) do
    Rpc.send!(wire, "eth_subscribe", ["logs", %{"address" => @address, "topics" => [topic]}])
    assert %{"result" => id} = frame(wire)

    assert_receive {:fleet, ^pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = source},
                   5_000

    {id, source}
  end

  defp log(topic, block, index, bytes) do
    %{
      "address" => @address,
      "topics" => [topic],
      "data" => "0x" <> String.duplicate("00", bytes),
      "blockNumber" => hex(block),
      "blockHash" => "0x" <> String.pad_leading(Integer.to_string(block), 64, "0"),
      "transactionHash" => "0x" <> String.pad_leading(Integer.to_string(index), 64, "0"),
      "transactionIndex" => "0x0",
      "logIndex" => "0x0",
      "removed" => false
    }
  end

  defp frame(%{reference: ref}) do
    receive do
      {:rpc_frame, ^ref, {:text, raw}} -> Jason.decode!(raw)
      {:rpc_disconnect, ^ref, reason} -> flunk("closed: #{inspect(reason)}")
    after
      5_000 -> flunk("no frame")
    end
  end

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
