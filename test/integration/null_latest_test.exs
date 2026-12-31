defmodule Lasso.NullLatestTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @hash "0x" <> String.duplicate("ab", 32)
  @head 0x1312D00

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      result =
        case method do
          "eth_chainId" ->
            "0x" <> Integer.to_string(opts[:chain], 16)

          "eth_blockNumber" ->
            "0x" <> Integer.to_string(opts[:head], 16)

          method ->
            send(opts[:observer], {:called, opts[:name], method, request["params"]})
            answer(opts[:answers], method, opts[:name])
        end

      if result == :fail,
        do: send_resp(conn, 500, "unavailable"),
        else: send_resp(conn, 200, reply(request["id"], result))
    end

    def reply(id, result), do: Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})

    def answer(:fail, _method, _name), do: :fail
    def answer(:empty, "eth_getLogs", _name), do: []
    def answer(:empty, _method, _name), do: nil

    def answer(:full, "eth_getBlockByNumber", name),
      do: %{"number" => "0x1312d00", "miner" => name}

    def answer(:full, "eth_getBlockTransactionCountByNumber", _name), do: "0x7"
    def answer(:full, "eth_getLogs", name), do: [%{"address" => name}]
    def answer(:full, _method, name), do: [%{"from" => name}]
  end

  # Accepts a newHeads subscription and never sends a head, so only HTTP polls observe one.
  defmodule QuietWSUpstream do
    def init(req, opts), do: {:cowboy_websocket, req, opts}

    def websocket_handle({:text, raw}, opts) do
      request = Jason.decode!(raw)
      {:reply, {:text, Upstream.reply(request["id"], result(request, opts))}, opts}
    end

    def websocket_handle(_frame, opts), do: {:ok, opts}
    def websocket_info(_message, opts), do: {:ok, opts}

    defp result(%{"method" => "eth_chainId"}, opts),
      do: "0x" <> Integer.to_string(opts[:chain], 16)

    defp result(%{"method" => "eth_subscribe"}, _opts), do: "0x1"

    defp result(%{"method" => method, "params" => params}, opts) do
      send(opts[:observer], {:called, opts[:name] <> ":ws", method, params})
      Upstream.answer(opts[:answers], method, opts[:name])
    end
  end

  setup context do
    chain = 750_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    previous_ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Application.put_env(:lasso, :ws_client_module, previous_ws)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        display_name: "Null latest",
        providers: [],
        retry_null_latest: Map.get(context, :retry_null_latest, false)
      })

    %{chain: chain}
  end

  describe "a provider at the head that answers null" do
    setup %{chain: chain} do
      empty = add_upstream(chain, "empty", 1, :empty)
      full = add_upstream(chain, "full", 2, :full)
      await_heads(chain, 2)
      %{empty: empty, full: full}
    end

    test "is passed on for the latest block by default", ctx do
      assert_null(rpc(ctx.chain, "eth_getBlockByNumber", ["latest", false]))
      assert_asked([ctx.empty], "eth_getBlockByNumber")
    end

    for {method, params} <- [
          {"eth_getBlockByNumber", ["latest", false]},
          {"eth_getBlockReceipts", ["latest"]},
          {"eth_getBlockTransactionCountByNumber", ["latest"]}
        ] do
      @tag retry_null_latest: true
      test "is asked again elsewhere for #{method} on a chain that retries it", ctx do
        response = rpc(ctx.chain, unquote(method), unquote(params))
        assert %{"result" => result} = response
        refute is_nil(result), inspect(response)
        assert_asked([ctx.empty, ctx.full], unquote(method))
      end
    end

    @tag retry_null_latest: true
    test "is passed on with one send when the request is pinned to it", ctx do
      route = "provider/#{ctx.empty}/"
      assert_null(rpc(ctx.chain, "eth_getBlockByNumber", ["latest", false], route))
      assert_asked([ctx.empty], "eth_getBlockByNumber")
    end

    for tag <- ["pending", "safe", "finalized", "earliest"] do
      @tag retry_null_latest: true
      test "is passed on for the #{tag} block on a chain that retries latest", ctx do
        assert_null(rpc(ctx.chain, "eth_getBlockByNumber", [unquote(tag), false]))
        assert_asked([ctx.empty], "eth_getBlockByNumber")
      end
    end

    for method <- ["eth_getTransactionReceipt", "eth_getTransactionByHash"] do
      @tag retry_null_latest: true
      test "is passed on for #{method} on a chain that retries latest", ctx do
        assert_null(rpc(ctx.chain, unquote(method), [@hash]))
        assert_asked([ctx.empty], unquote(method))
      end
    end

    @tag retry_null_latest: true
    test "keeps its empty logs up to latest on a chain that retries latest", ctx do
      filter = %{"fromBlock" => "0x1312cff", "toBlock" => "latest"}
      assert %{"result" => []} = rpc(ctx.chain, "eth_getLogs", [filter])
      assert_asked([ctx.empty], "eth_getLogs")
    end
  end

  @tag retry_null_latest: true
  test "a null every provider gives stays null after one more send", %{chain: chain} do
    first = add_upstream(chain, "first", 1, :empty)
    second = add_upstream(chain, "second", 2, :empty)
    third = add_upstream(chain, "third", 3, :empty)
    await_heads(chain, 3)

    assert_null(rpc(chain, "eth_getBlockByNumber", ["latest", false]))
    assert_receive {:called, ^first, "eth_getBlockByNumber", _}
    assert_receive {:called, other, "eth_getBlockByNumber", _}
    assert other in [second, third]
    refute_receive {:called, _, "eth_getBlockByNumber", _}, 200
  end

  @tag retry_null_latest: true
  test "the null is served when the second provider fails", %{chain: chain} do
    empty = add_upstream(chain, "empty", 1, :empty)
    failing = add_upstream(chain, "failing", 2, :fail)
    await_heads(chain, 2)

    assert_null(rpc(chain, "eth_getBlockByNumber", ["latest", false]))
    assert_asked([empty, failing], "eth_getBlockByNumber")
  end

  @tag retry_null_latest: true
  test "a null from the only provider is passed on with one send", %{chain: chain} do
    only = add_upstream(chain, "only", 1, :empty)
    await_heads(chain, 1)

    assert_null(rpc(chain, "eth_getBlockByNumber", ["latest", false]))
    assert_asked([only], "eth_getBlockByNumber")
  end

  @tag retry_null_latest: true
  test "a request forced to WebSocket retries on a provider with only an HTTP head", %{
    chain: chain
  } do
    empty = add_upstream(chain, "empty", 1, :empty, ws: true)
    full = add_upstream(chain, "full", 2, :full, ws: true)
    await_heads(chain, 2)
    for provider <- [empty, full], do: await_websocket(chain, provider)

    response = rpc(chain, "eth_getBlockByNumber", ["latest", false], "priority/", "?transport=ws")
    assert %{"result" => %{"miner" => ^full}} = response, inspect(response)
    assert_asked([empty <> ":ws", full <> ":ws"], "eth_getBlockByNumber")
  end

  @tag retry_null_latest: true
  test "a higher head on a provider that refuses the method does not stop the retry", %{
    chain: chain
  } do
    empty = add_upstream(chain, "empty", 1, :empty)
    full = add_upstream(chain, "full", 2, :full)

    add_upstream(chain, "refusing", 3, :full,
      head: @head + 100,
      capabilities: %{unsupported_methods: ["eth_getBlockByNumber"]}
    )

    await_heads(chain, 3)

    response = rpc(chain, "eth_getBlockByNumber", ["latest", false])
    assert %{"result" => %{"miner" => ^full}} = response, inspect(response)
    assert_asked([empty, full], "eth_getBlockByNumber")
  end

  defp assert_null(response) do
    assert Map.fetch!(response, "result") == nil
    refute Map.has_key?(response, "error")
  end

  defp assert_asked(providers, method) do
    for provider <- providers, do: assert_receive({:called, ^provider, ^method, _})
    refute_receive {:called, _provider, ^method, _}, 200
  end

  defp await_heads(chain, count) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{voter_count: ^count}},
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 30_000
    )
  end

  defp await_websocket(chain, provider) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        rpc(chain, "net_version", [], "provider/#{provider}/", "?transport=ws")
        |> Map.has_key?("result")
      end,
      timeout: 30_000
    )
  end

  defp add_upstream(chain, name, priority, answers, opts \\ []) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}
    head = Keyword.get(opts, :head, @head)
    upstream = [chain: chain, name: id, answers: answers, head: head, observer: self()]

    routes = [
      _: [{"/ws", QuietWSUpstream, upstream}, {:_, Plug.Cowboy.Handler, {Upstream, upstream}}]
    ]

    {:ok, _} = Plug.Cowboy.http(Upstream, upstream, ref: ref, port: 0, dispatch: routes)

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    address = "127.0.0.1:#{:ranch.get_port(ref)}"
    provider = %{id: id, name: name, priority: priority, url: "http://#{address}"}
    provider = Map.merge(provider, Map.new(Keyword.take(opts, [:capabilities])))
    provider = if opts[:ws], do: Map.put(provider, :ws_url, "ws://#{address}/ws"), else: provider

    assert {:ok, ^id} = Providers.add_provider(chain, provider, validate: false)

    id
  end

  defp rpc(chain, method, params, route \\ "priority/", query \\ "") do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/#{route}#{chain}#{query}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
