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

    defp reply(id, result), do: Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})

    defp answer(:fail, _method, _name), do: :fail
    defp answer(:empty, "eth_getLogs", _name), do: []
    defp answer(:empty, _method, _name), do: nil

    defp answer(:full, "eth_getBlockByNumber", name),
      do: %{"number" => "0x1312d00", "miner" => name}

    defp answer(:full, "eth_getBlockTransactionCountByNumber", _name), do: "0x7"
    defp answer(:full, "eth_getLogs", name), do: [%{"address" => name}]
    defp answer(:full, _method, name), do: [%{"from" => name}]
  end

  setup context do
    chain = 750_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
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

  defp add_upstream(chain, name, priority, answers) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [chain: chain, name: id, answers: answers, head: @head, observer: self()],
        ref: ref,
        port: 0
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

  defp rpc(chain, method, params, route \\ "priority/") do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/#{route}#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
