defmodule Lasso.HttpCompressionTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Test.Harness.Rpc
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  # About 40 KB of logs, as a wide eth_getLogs read returns.
  @logs for i <- 1..80,
            do: %{
              "address" => "0x" <> String.duplicate("a1", 20),
              "blockNumber" => "0x" <> Integer.to_string(1000 + i, 16),
              "data" => "0x" <> String.duplicate(Integer.to_string(rem(i, 10)), 256),
              "logIndex" => "0x" <> Integer.to_string(i, 16),
              "topics" => [
                "0x" <> String.duplicate("dd", 32),
                "0x" <> String.pad_leading(Integer.to_string(i), 64, "0")
              ],
              "transactionHash" => "0x" <> String.pad_leading(Integer.to_string(i, 16), 64, "0")
            }

  @request %{
    jsonrpc: "2.0",
    id: 1,
    method: "eth_getLogs",
    params: [%{fromBlock: "0x3e9", toBlock: "0x438"}]
  }

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_getLogs" -> opts[:logs]
          _other -> "0x100"
        end

      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  setup do
    chain = 770_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    ref = {__MODULE__, chain}

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [chain: chain, logs: @logs], ref: ref, port: 0)

    # The endpoint again, on a listener with what LASSO_HTTP_COMPRESSION=true sets.
    gzip_ref = {__MODULE__, :gzip, chain}
    {:ok, _} = Plug.Cowboy.http(LassoWeb.Endpoint, [], ref: gzip_ref, port: 0, compress: true)

    on_exit(fn ->
      Plug.Cowboy.shutdown(gzip_ref)
      Plug.Cowboy.shutdown(ref)
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Compression", providers: []})

    {:ok, _} =
      Providers.add_provider(
        chain,
        %{id: "only-#{chain}", name: "only", url: "http://127.0.0.1:#{:ranch.get_port(ref)}"},
        validate: false
      )

    default_port = LassoWeb.Endpoint.config(:http)[:port]
    %{chain: chain, default_port: default_port, gzip_port: :ranch.get_port(gzip_ref)}
  end

  test "by default an answer is plain even for a client that asks for gzip", context do
    response = post(context.default_port, context.chain, @request, [{"accept-encoding", "gzip"}])
    assert header(response, "content-encoding") == nil
    assert header(response, "vary") == nil
    assert Jason.decode!(response.body)["result"] == @logs
  end

  test "with compression, a large answer is gzipped only for a client that asks", context do
    for request <- [@request, [@request, %{@request | id: 2}]] do
      plain = post(context.gzip_port, context.chain, request, [])
      refused = post(context.gzip_port, context.chain, request, [{"accept-encoding", "gzip;q=0"}])

      for response <- [plain, refused] do
        assert header(response, "content-encoding") == nil
        assert header(response, "vary") == "accept-encoding"
      end

      assert Jason.decode!(refused.body) == Jason.decode!(plain.body)

      gzipped = post(context.gzip_port, context.chain, request, [{"accept-encoding", "gzip"}])
      assert header(gzipped, "content-encoding") == "gzip"
      assert header(gzipped, "vary") == "accept-encoding"
      assert byte_size(gzipped.body) * 2 < byte_size(plain.body)
      assert Jason.decode!(:zlib.gunzip(gzipped.body)) == Jason.decode!(plain.body)
    end
  end

  test "with compression, a WebSocket answer is still a plain text frame", context do
    wire = Rpc.wire!("ws://127.0.0.1:#{context.gzip_port}/ws/rpc/#{context.chain}")
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)

    Rpc.send!(wire, @request.method, @request.params, 3)
    assert_receive {:rpc_frame, _, {:text, raw}}, 10_000
    assert %{"id" => 3, "result" => logs} = Jason.decode!(raw)
    assert logs == @logs
  end

  defp post(port, chain, request, headers) do
    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/#{chain}",
        [{"content-type", "application/json"} | headers],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    response
  end

  defp header(response, name) do
    Enum.find_value(response.headers, fn {key, value} -> if key == name, do: value end)
  end
end
