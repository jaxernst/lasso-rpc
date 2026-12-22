defmodule Lasso.LogsPrunedRefusalTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @old_logs [%{fromBlock: "0x7b", toBlock: "0x7c"}]

  @pruned {200, %{code: -32_000, message: "history pruned for the requested block"}}

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        "eth_chainId" ->
          reply(conn, 200, request, %{result: "0x" <> Integer.to_string(opts[:chain], 16)})

        "eth_getLogs" ->
          send(opts[:observer], {:called, opts[:name]})
          answer(conn, request, opts[:reply])

        _other ->
          reply(conn, 200, request, %{result: "0x1312d00"})
      end
    end

    defp answer(conn, request, :serve), do: reply(conn, 200, request, %{result: []})

    defp answer(conn, request, {:sleep, ms}) do
      Process.sleep(ms)
      reply(conn, 200, request, %{result: []})
    end

    defp answer(conn, request, {status, error}), do: reply(conn, status, request, %{error: error})

    defp reply(conn, status, request, payload) do
      send_resp(
        conn,
        status,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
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

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Pruned logs", providers: []})
    %{chain: chain}
  end

  test "an old logs read passes three pruned refusals to reach the archive", %{chain: chain} do
    refusers =
      for priority <- 1..3 do
        add_upstream(chain, "full-#{priority}", priority, @pruned)
      end

    archive = add_upstream(chain, "archive", 4, :serve)
    await_reference_head(chain)

    response = rpc(chain, "eth_getLogs", @old_logs)
    assert %{"result" => []} = response, inspect(response)

    for refusing <- refusers, do: assert_receive({:called, ^refusing})
    assert_receive {:called, ^archive}

    attempts = response["lasso_meta"]["attempted_channels"]
    assert length(attempts) == 4, inspect(response["lasso_meta"])
    assert Jason.encode!(List.last(attempts)) =~ archive
  end

  defp await_reference_head(chain) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{qualification: :qualified, reference_height: height}}
          when is_integer(height) and height > 0x7C,
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 30_000
    )
  end

  defp add_upstream(chain, name, priority, reply) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [chain: chain, name: id, reply: reply, observer: self()],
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

  defp rpc(chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}?include_meta=body",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
