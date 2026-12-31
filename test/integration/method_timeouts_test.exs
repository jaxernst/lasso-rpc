defmodule Lasso.MethodTimeoutsTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Test.Harness.Rpc
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @address "0x0000000000000000000000000000000000000001"

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      delay_ms = opts[:delay_ms]

      result =
        case request["method"] do
          "eth_chainId" ->
            "0x" <> Integer.to_string(opts[:chain], 16)

          "eth_blockNumber" ->
            Process.sleep(opts[:head_delay_ms])
            "0x100"

          "eth_getBalance" when delay_ms == :error ->
            send(opts[:observer], {:called, opts[:name]})
            :error

          "eth_getBalance" ->
            send(opts[:observer], {:called, opts[:name]})
            Process.sleep(opts[:delay_ms])
            "0x" <> Base.encode16(opts[:name], case: :lower)

          _other ->
            "0x0"
        end

      reply =
        if result == :error,
          do: %{error: %{code: 3, message: "execution reverted"}},
          else: %{result: result}

      send_resp(conn, 200, Jason.encode!(Map.merge(reply, %{jsonrpc: "2.0", id: request["id"]})))
    end
  end

  setup do
    chain = 740_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    %{chain: chain}
  end

  test "a chain's timeout lets a read slower than the default answer, and a reload sets it", %{
    chain: chain
  } do
    put_chain(chain, %{})
    slow = add_upstream(chain, "slow", 1, 2_500)

    assert %{"error" => %{"code" => -32_007}} = rpc(chain, "eth_getBalance", [@address, "0x1"])

    put_chain(chain, %{"eth_getBalance" => 4_000})
    expected = "0x" <> Base.encode16(slow, case: :lower)
    assert %{"result" => ^expected} = rpc(chain, "eth_getBalance", [@address, "0x1"])

    assert %{"result" => ^expected} = ws_rpc(chain, "eth_getBalance", [@address, "0x1"])

    batch = [%{jsonrpc: "2.0", id: 8, method: "eth_getBalance", params: [@address, "0x1"]}]
    assert [%{"id" => 8, "result" => ^expected}] = post(batch, chain, 15_000)

    wire = wire(chain)
    Client.cast(wire.pid, {:send, batch})
    assert_receive {:rpc_frame, _, {:text, raw}}, 6_000
    assert [%{"id" => 8, "result" => ^expected}] = Jason.decode!(raw)
  end

  test "a chain's \"*\" timeout covers each method without its own, and a reload sets it", %{
    chain: chain
  } do
    put_chain(chain, %{"default" => 4_000})
    slow = add_upstream(chain, "slow", 1, 2_500)
    expected = "0x" <> Base.encode16(slow, case: :lower)
    timed_out = &match?(%{"error" => %{"code" => -32_007}}, &1)

    # `default` names a method, so it sets no other method's timeout.
    assert timed_out.(rpc(chain, "eth_getBalance", [@address, "0x1"]))

    put_chain(chain, %{"*" => 4_000})
    assert %{"result" => ^expected} = rpc(chain, "eth_getBalance", [@address, "0x1"])
    assert %{"result" => ^expected} = ws_rpc(chain, "eth_getBalance", [@address, "0x1"])

    put_chain(chain, %{"*" => 500, "eth_getBalance" => 4_000})
    assert %{"result" => ^expected} = rpc(chain, "eth_getBalance", [@address, "0x1"])

    put_chain(chain, %{"*" => 4_000, "eth_getBalance" => 500})
    assert timed_out.(rpc(chain, "eth_getBalance", [@address, "0x1"]))
    assert timed_out.(ws_rpc(chain, "eth_getBalance", [@address, "0x1"]))

    put_chain(chain, %{})
    assert timed_out.(rpc(chain, "eth_getBalance", [@address, "0x1"]))
  end

  test "head polls outlast a \"*\" timeout that cuts a client's read of the head", %{
    chain: chain
  } do
    test_pid = self()
    handler = {__MODULE__, chain}

    :ok =
      :telemetry.attach_many(
        handler,
        [[:lasso, :block_sync, :poll, :completed], [:lasso, :rpc, :request, :terminal]],
        fn
          [_, _, :poll, _], _measurements, %{chain_id: ^chain} = meta, _config ->
            send(test_pid, {:polled, meta.outcome, meta[:height]})

          [_, _, :request, _], _measurements, %{chain_id: ^chain} = meta, _config ->
            send(test_pid, {:ended, meta.request_origin, meta.method, meta.dispatch_count})

          _event, _measurements, _meta, _config ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    timeouts = %{"*" => 100, "eth_getBalance" => 10_000}
    put_chain(chain, timeouts, %{monitoring: %{http_heads_interval_ms: 1_000}})
    slow = add_upstream(chain, "slow-head", 1, 0, 400)
    expected = "0x" <> Base.encode16(slow, case: :lower)

    # The first request in a VM can spend 100 ms loading code before it is sent.
    assert %{"result" => ^expected} = rpc(chain, "eth_getBalance", [@address, "0x1"])

    assert %{"error" => %{"code" => -32_007}} = rpc(chain, "eth_blockNumber", [])
    # Polls end as `:system` requests.
    assert_receive {:ended, :client, "eth_blockNumber", 1}, 5_000
    assert_receive {:polled, :success, 0x100}, 5_000
  end

  test "a hung first upstream gets 60% of the timeout, then the next one answers", %{
    chain: chain
  } do
    put_chain(chain, %{"eth_getBalance" => 5_000})
    hung = add_upstream(chain, "hung", 1, 10_000)
    ready = add_upstream(chain, "ready", 2, 0)

    started = System.monotonic_time(:millisecond)
    response = rpc(chain, "eth_getBalance", [@address, "0x1"])
    elapsed = System.monotonic_time(:millisecond) - started

    expected = "0x" <> Base.encode16(ready, case: :lower)
    assert %{"result" => ^expected} = response
    assert_received {:called, ^hung}
    assert elapsed in 2_900..4_500, "answered after #{elapsed} ms"
  end

  @tag :slow
  @tag timeout: 200_000
  test "a timeout over a minute answers before the client connection closes", %{chain: chain} do
    put_chain(chain, %{"eth_getBalance" => 90_000})
    slow = add_upstream(chain, "slow", 1, 65_000)

    expected = "0x" <> Base.encode16(slow, case: :lower)
    assert %{"result" => ^expected} = rpc(chain, "eth_getBalance", [@address, "0x1"], 100_000)

    batch = [
      %{jsonrpc: "2.0", id: 1, method: "eth_blockNumber", params: []},
      %{jsonrpc: "2.0", id: 2, method: "eth_getBalance", params: [@address, "0x1"]}
    ]

    assert [_, %{"id" => 2, "result" => ^expected}] =
             batch |> post(chain, 100_000) |> Enum.sort_by(& &1["id"])
  end

  @tag :slow
  @tag timeout: 300_000
  test "a stalled body is cut at 60 s after a long request ends in an answer, error or timeout",
       %{chain: chain} do
    put_chain(chain, %{"eth_getBalance" => 90_000})
    answers = add_upstream(chain, "answers", 1, 65_000)
    errors = add_upstream(chain, "errors", 2, :error)
    hangs = add_upstream(chain, "hangs", 3, 120_000)

    cuts =
      [nil, {answers, "200"}, {errors, "200"}, {hangs, "200"}]
      |> Task.async_stream(&cut_after(&1, chain), timeout: 280_000)
      |> Enum.map(fn {:ok, {ending, cut}} -> {ending, cut} end)

    for {ending, cut} <- cuts,
        do: assert(cut in 59_000..61_500, "#{inspect(ending)} cut after #{cut} ms")
  end

  # On one kept-alive connection: the pinned long request, if any, then a stalled body.
  defp cut_after(nil, chain), do: {:fresh, stall_mid_body(connect(), chain)}

  defp cut_after({provider, status}, chain) do
    socket = connect()

    body =
      Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "eth_getBalance", params: [@address, "0x1"]})

    path = "/rpc/provider/#{provider}/#{chain}"
    :ok = :gen_tcp.send(socket, request_head(path, byte_size(body)) <> body)
    assert {:ok, "HTTP/1.1 " <> ^status <> _} = :gen_tcp.recv(socket, 0, 100_000)
    {provider, stall_mid_body(socket, chain)}
  end

  defp connect do
    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    socket
  end

  defp request_head(path, length),
    do:
      "POST #{path} HTTP/1.1\r\nHost: localhost\r\n" <>
        "Content-Type: application/json\r\nContent-Length: #{length}\r\n\r\n"

  # Sends half a body and waits; the time until Lasso answers or closes the connection.
  defp stall_mid_body(socket, chain) do
    :ok =
      :gen_tcp.send(
        socket,
        request_head("/rpc/priority/#{chain}", 100) <> String.duplicate(" ", 50)
      )

    started = System.monotonic_time(:millisecond)
    _ = drain(socket)
    System.monotonic_time(:millisecond) - started
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0, 120_000) do
      {:ok, _data} -> drain(socket)
      {:error, reason} -> reason
    end
  end

  defp put_chain(chain, timeouts, attrs \\ %{}) do
    providers =
      case Lasso.Config.ConfigStore.get_chain("public", chain) do
        {:ok, config} -> config.providers
        _missing -> []
      end

    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        Map.merge(attrs, %{display_name: "Timeouts", providers: providers, timeouts: timeouts})
      )
  end

  defp add_upstream(chain, name, priority, delay_ms, head_delay_ms \\ 0) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [
          chain: chain,
          name: id,
          delay_ms: delay_ms,
          head_delay_ms: head_delay_ms,
          observer: self()
        ],
        ref: ref,
        port: 0,
        protocol_options: [idle_timeout: 300_000]
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{
                 id: id,
                 name: name,
                 priority: priority,
                 url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
               },
               validate: false
             )

    id
  end

  defp rpc(chain, method, params, receive_timeout \\ 15_000),
    do: post(%{jsonrpc: "2.0", id: 1, method: method, params: params}, chain, receive_timeout)

  defp ws_rpc(chain, method, params) do
    wire = wire(chain)
    Rpc.send!(wire, method, params, 7)
    assert_receive {:rpc_frame, _, {:text, raw}}, 6_000
    assert %{"id" => 7} = reply = Jason.decode!(raw)
    reply
  end

  defp post(request, chain, receive_timeout) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch, receive_timeout: receive_timeout)

    Jason.decode!(response.body)
  end

  defp wire(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}")
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)
    wire
  end
end
