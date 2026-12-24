defmodule Lasso.RawUpstreamAnswerTest do
  use Lasso.Test.LassoIntegrationCase

  import ExUnit.CaptureLog

  @moduletag timeout: 30_000

  alias Lasso.Config.ConfigStore
  alias Lasso.Testing.ChainHelper

  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @logs [%{"fromBlock" => "0x1", "toBlock" => "0x2710"}]

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case {request["method"], :persistent_term.get({__MODULE__, opts[:name]}, :healthy)} do
        {"eth_chainId", _} -> result(conn, request, opts[:chain])
        {"eth_getLogs", :healthy} -> result(conn, request, [])
        {_method, :healthy} -> result(conn, request, "0x64")
        {_method, {status, content_type, text}} -> raw(conn, status, content_type, text)
        {_method, {status, body}} -> send_resp(conn, status, body)
      end
    end

    defp result(conn, request, result) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end

    defp raw(conn, status, content_type, text) do
      url = "http://#{conn.host}:#{conn.port}#{conn.request_path}?#{conn.query_string}"
      echo = "#{text} url=#{url} path=#{conn.request_path} query=#{conn.query_string}"

      conn
      |> put_resp_header("content-type", content_type)
      |> send_resp(status, echo)
    end
  end

  setup %{chain: chain} do
    client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    key = "made-up-key-#{System.unique_integer([:positive])}"
    chain_hex = "0x" <> String.downcase(Integer.to_string(chain, 16))

    ports =
      for name <- [:raw, :healthy], into: %{} do
        ref = {__MODULE__, name, chain}
        opts = [name: {name, chain}, chain: chain_hex]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        {name, {ref, :ranch.get_port(ref)}}
      end

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client)

      for {name, {ref, _port}} <- ports do
        Plug.Cowboy.shutdown(ref)
        :persistent_term.erase({Upstream, {name, chain}})
      end
    end)

    :ok = ChainHelper.put_chain("public", chain, %{providers: []})
    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    %{raw: {_, raw_port}, healthy: {_, healthy_port}} = ports

    %{
      key: key,
      chain: chain,
      raw_url: "http://127.0.0.1:#{raw_port}/v3/#{key}?apikey=#{key}",
      healthy_url: "http://127.0.0.1:#{healthy_port}/rpc"
    }
  end

  @answers [
    {"eth_getBalance", @balance, 502, "text/html", "<html>Bad gateway</html>", -32_002,
     "Server error"},
    {"eth_getBalance", @balance, 400, "text/plain",
     "rate limit exceeded, try again in 30 seconds", -32_002,
     "Provider infrastructure error (HTTP 400)"},
    {"eth_getLogs", @logs, 503, "text/plain", "block range too large", -32_002, "Server error"}
  ]

  for {method, params, status, content_type, text, code, message} <- @answers do
    test "a raw HTTP #{status} answer to #{method} keeps its code, message and status only",
         ctx do
      answer(ctx, {unquote(status), unquote(content_type), unquote(text)})
      register(ctx, [{"raw", ctx.raw_url, 1}])

      log =
        capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
          reply = rpc(ctx.chain, unquote(method), unquote(Macro.escape(params)))

          assert %{"code" => unquote(code), "message" => unquote(message)} = reply["error"]
          assert reply["error"]["data"] == %{"status" => unquote(status)}
          refute Jason.encode!(reply) =~ ctx.key
        end)

      assert log =~ "status=#{unquote(status)}"
      assert log =~ "body_bytes="
      assert log =~ "content_type=#{unquote(content_type)}"
      refute log =~ ctx.key
      refute log =~ unquote(text)
      refute log =~ "/v3/"
    end

    test "a raw HTTP #{status} answer to #{method} still fails over to the next upstream",
         ctx do
      answer(ctx, {unquote(status), unquote(content_type), unquote(text)})
      register(ctx, [{"raw", ctx.raw_url, 1}, {"healthy", ctx.healthy_url, 2}])

      reply = rpc(ctx.chain, unquote(method), unquote(Macro.escape(params)))

      assert Map.has_key?(reply, "result"), inspect(reply)
    end
  end

  for {status, message} <- [{401, "Upstream rejected request"}, {503, "Upstream server error"}] do
    test "a raw HTTP #{status} answer to eth_sendRawTransaction keeps its code, message and status only",
         ctx do
      answer(ctx, {unquote(status), "text/plain", "nonce too low"})
      register(ctx, [{"raw", ctx.raw_url, 1}])

      reply = rpc(ctx.chain, "eth_sendRawTransaction", ["0x02"])

      assert %{"code" => -32_000, "message" => unquote(message), "data" => data} = reply["error"]
      assert_send_data(data, unquote(status))
      refute Jason.encode!(reply) =~ ctx.key
    end

    test "a gateway error over HTTP #{status} to eth_sendRawTransaction keeps its message and status only",
         ctx do
      body =
        Jason.encode!(%{
          error: %{
            code: -32_000,
            message: "invalid key #{ctx.key} at /v3/#{ctx.key}",
            data: %{url: "https://h/v3/#{ctx.key}"}
          }
        })

      answer(ctx, {unquote(status), body})
      register(ctx, [{"raw", ctx.raw_url, 1}])

      reply = rpc(ctx.chain, "eth_sendRawTransaction", ["0x02"])

      assert %{"code" => -32_000, "message" => message, "data" => data} = reply["error"]
      assert message == "invalid key <redacted> at /v3/<redacted>"
      assert_send_data(data, unquote(status))

      rest = Jason.encode!(put_in(reply, ["error", "message"], nil))
      refute rest =~ ctx.key
      refute rest =~ "/v3/"
    end
  end

  test "a gateway error's retry_after_ms without Retry-After still rests the provider on eth_sendRawTransaction",
       ctx do
    body =
      Jason.encode!(%{
        error: %{
          code: -32_005,
          message: "rate limit exceeded",
          data: %{retry_after_ms: 120_000}
        }
      })

    answer(ctx, {503, body})
    register(ctx, [{"raw", ctx.raw_url, 1}])

    reply = rpc(ctx.chain, "eth_sendRawTransaction", ["0x02"])

    assert %{"status" => 503, "retry_after_ms" => 120_000} = reply["error"]["data"]

    rest =
      "public"
      |> Lasso.Providers.Catalog.lookup_instance_id(ctx.chain, "raw-#{ctx.chain}")
      |> Lasso.Providers.InstanceState.read_rate_limit(:http)

    assert rest.remaining_ms > 115_000 and rest.remaining_ms <= 120_000
  end

  test "a raw HTTP 429 answer is still a rate limit", ctx do
    answer(ctx, {429, "text/plain", "rate limit exceeded"})
    register(ctx, [{"raw", ctx.raw_url, 1}])

    reply = rpc(ctx.chain, "eth_getBalance", @balance)

    assert %{"code" => -32_005} = reply["error"]
    refute Jason.encode!(reply) =~ ctx.key
  end

  defp assert_send_data(data, status) do
    assert %{
             "status" => ^status,
             "code" => "provider_error",
             "error_type" => "transaction_rejection",
             "retryable" => retryable,
             "next_action" => next_action,
             "request_id" => request_id
           } = data

    assert map_size(data) == 6
    assert is_boolean(retryable) and is_binary(next_action) and is_binary(request_id)
  end

  defp answer(ctx, answer), do: :persistent_term.put({Upstream, {:raw, ctx.chain}}, answer)

  defp register(ctx, providers) do
    for {id, url, priority} <- providers do
      :ok =
        ConfigStore.register_provider_runtime("public", ctx.chain, %{
          id: "#{id}-#{ctx.chain}",
          priority: priority,
          url: url,
          background_observations: false
        })
    end

    await_routable(ctx.chain, length(providers))
  end

  defp await_routable(chain, count) do
    Lasso.Test.Eventually.assert_eventually(fn ->
      case Lasso.Providers.Catalog.get_routing_plan(
             Lasso.Providers.Catalog.snapshot(),
             "public",
             chain
           ) do
        {:ok, plan} ->
          length(Lasso.Providers.CandidateListing.list_routing_candidates_from_plan(plan, %{})) ==
            count

        _ ->
          false
      end
    end)
  end

  defp rpc(chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}?transport=http"

    Lasso.Test.Harness.Rpc.call(%{rpc_url: url}, method, params).body
  end
end
