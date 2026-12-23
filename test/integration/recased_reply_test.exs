defmodule Lasso.Integration.RecasedReplyTest do
  @moduledoc """
  A reply that spells an envelope member in another case reads one way to clients that match
  member names exactly and another way to clients that fold case, so it is never served: the
  request fails over to the next provider, over HTTP and over WebSocket, for every method.
  """
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.Transport.WebSocket.Client
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @block %{"number" => "0x1f4", "hash" => "0x" <> String.duplicate("02", 32)}

  # One method of each result shape, with the honest answer and the one the recased reply hides.
  @families [
    {"eth_gasPrice", [], "0x2", "0x1"},
    {"eth_getBalance", ["0x" <> String.duplicate("0", 40), "latest"], "0x10", "0x0"},
    {"eth_getBlockByNumber", ["0x1f4", false], @block, nil},
    {"eth_getLogs", [%{"fromBlock" => "0x1f4", "toBlock" => "0x1f4"}], [], [%{}]}
  ]

  # Each way of spelling a member that clients read differently.
  @spellings [
    {"a second result spelled Result", :beside},
    {"a second result spelled with a long s", :long_s},
    {"a second id spelled ID", :id},
    {"an error spelled ERROR beside the result", :error}
  ]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      case List.keyfind(opts[:families], method, 0) do
        {^method, _params, honest, hidden} ->
          send(opts[:observer], {:called, opts[:name], method})
          send_resp(conn, 200, envelope(opts[:spelling], request["id"], honest, hidden))

        nil when method == "eth_chainId" ->
          send_resp(conn, 200, envelope(nil, request["id"], hex(opts[:chain]), nil))

        nil ->
          send_resp(conn, 200, envelope(nil, request["id"], "0x1f4", nil))
      end
    end

    defp envelope(nil, id, result, _hidden),
      do: Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})

    defp envelope(spelling, id, result, hidden) do
      head = ~s({"jsonrpc":"2.0","id":#{Jason.encode!(id)})

      tail =
        case spelling do
          :beside -> ~s("result":#{Jason.encode!(result)},"Result":#{Jason.encode!(hidden)})
          :long_s -> ~s("result":#{Jason.encode!(result)},"reſult":#{Jason.encode!(hidden)})
          :id -> ~s("ID":"other","result":#{Jason.encode!(result)})
          :error -> ~s("result":#{Jason.encode!(result)},"ERROR":{"code":-32000,"message":"x"})
        end

      head <> "," <> tail <> "}"
    end

    defp hex(n), do: "0x" <> Integer.to_string(n, 16)
  end

  defmodule Socket do
    def handle_connect(_connection, owner), do: {:ok, owner}
    def handle_cast({:send, payload}, owner), do: {:reply, {:text, Jason.encode!(payload)}, owner}
    def handle_info(_message, owner), do: {:ok, owner}
    def handle_disconnect(_reason, owner), do: {:ok, owner}

    def handle_frame({:text, body}, owner) do
      send(owner, {:frame, Jason.decode!(body)})
      {:ok, owner}
    end

    def handle_frame(_frame, owner), do: {:ok, owner}
  end

  setup do
    chain = 720_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Recased", providers: []})
    %{chain: chain}
  end

  # Each method family is asked once over each transport, every spelling twice in all.
  for {{method, params, honest, _hidden}, family} <- Enum.with_index(@families),
      {transport, offset} <- [{:http, 0}, {:websocket, 1}] do
    {label, spelling} = Enum.at(@spellings, rem(2 * family + offset, length(@spellings)))

    test "#{method} over #{transport} with #{label} fails over to the honest provider", %{
      chain: chain
    } do
      add_upstreams(chain, [{"a", 1, unquote(spelling)}, {"b", 2, nil}])
      method = unquote(method)
      honest = unquote(Macro.escape(honest))
      request = %{jsonrpc: "2.0", id: 7, method: method, params: unquote(Macro.escape(params))}

      assert %{"result" => ^honest} = ask(unquote(transport), chain, request)
      assert_receive {:called, "a", ^method}
      assert_receive {:called, "b", ^method}
    end
  end

  test "exactly spelled replies are served after one send", %{chain: chain} do
    add_upstreams(chain, [{"a", 1, nil}, {"b", 2, nil}])

    for {{method, params, honest, _hidden}, id} <- Enum.with_index(@families, 1) do
      request = %{jsonrpc: "2.0", id: id, method: method, params: params}
      assert %{"result" => ^honest} = post(chain, request)
      assert_receive {:called, "a", ^method}
      refute_received {:called, "b", ^method}
    end
  end

  defp add_upstreams(chain, upstreams) do
    for {name, priority, spelling} <- upstreams do
      ref = {__MODULE__, chain, name}
      opts = [chain: chain, name: name, spelling: spelling, families: @families, observer: self()]
      {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 chain,
                 %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
                 },
                 validate: false
               )
    end
  end

  defp ask(:http, chain, request), do: post(chain, request)

  defp ask(:websocket, chain, request) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}"
    assert {:ok, socket} = Client.start_link(url, Socket, self())
    Client.cast(socket, {:send, request})
    assert_receive {:frame, %{"id" => 7} = response}, 5_000
    GenServer.stop(socket)
    response
  end

  defp post(chain, request) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
