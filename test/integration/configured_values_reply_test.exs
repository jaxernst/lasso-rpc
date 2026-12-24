defmodule Lasso.ConfiguredValuesReplyTest do
  use Lasso.Test.LassoIntegrationCase

  import ExUnit.CaptureLog

  @moduletag timeout: 30_000

  alias Lasso.Config.ConfigStore
  alias Lasso.Test.Harness.Rpc
  alias Lasso.Testing.ChainHelper

  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @call [%{"to" => "0x0000000000000000000000000000000000000001", "data" => "0x"}, "latest"]

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case {request["method"], :persistent_term.get({__MODULE__, opts[:name]}, :healthy)} do
        {"eth_chainId", _} -> reply(conn, request, %{result: opts[:chain]})
        {_method, :healthy} -> reply(conn, request, %{result: "0x64"})
        {_method, answer} -> answer(conn, request, opts, answer)
      end
    end

    # A gateway answer is a bare error envelope, without jsonrpc or id, under an HTTP status.
    defp answer(conn, _request, opts, {:gateway, status, {code, prefix, data}}) do
      send(opts[:test_pid], {:upstream_hit, opts[:name]})
      send_json(conn, status, %{error: error(conn, code, prefix, data)})
    end

    defp answer(conn, request, opts, {code, prefix, data}) do
      send(opts[:test_pid], {:upstream_hit, opts[:name]})
      reply(conn, request, %{error: error(conn, code, prefix, data)})
    end

    defp error(conn, code, prefix, data) do
      [header] = get_req_header(conn, "x-api-key")
      echo = "#{prefix} path=#{conn.request_path} query=#{conn.query_string} header=#{header}"
      %{code: code, message: echo, data: data || %{"detail" => echo, "items" => [echo]}}
    end

    defp reply(conn, request, body),
      do: send_json(conn, 200, Map.merge(%{jsonrpc: "2.0", id: request["id"]}, body))

    defp send_json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  # A connect failure whose internal reason holds the provider's URL and headers.
  defmodule FailingClient do
    alias Lasso.Core.Transport.AttemptProtocol
    alias Lasso.Providers.ProviderHeaders
    alias Lasso.RPC.Transport.HTTP.Client.Finch, as: FinchClient

    def request(provider, "eth_getBalance", _params, opts) do
      dispatch = Keyword.get(opts, :attempt_dispatch)
      :ok = AttemptProtocol.send_confirmed(dispatch)

      :ok =
        AttemptProtocol.terminal(dispatch, :transport_failure, %{
          reason: :connection,
          certainty: :dispatched
        })

      {:error,
       {:network_error,
        {:connect_failed, %{url: provider.url, headers: ProviderHeaders.build(provider)}}}}
    end

    def request(provider, method, params, opts),
      do: FinchClient.request(provider, method, params, opts)
  end

  setup %{chain: chain} do
    client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    chain_hex = "0x" <> String.downcase(Integer.to_string(chain, 16))

    ports =
      for name <- [:first, :second], into: %{} do
        ref = {__MODULE__, name, chain}
        opts = [name: {name, chain}, chain: chain_hex, test_pid: self()]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        {name, :ranch.get_port(ref)}
      end

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client)

      for name <- [:first, :second] do
        Plug.Cowboy.shutdown({__MODULE__, name, chain})
        :persistent_term.erase({Upstream, {name, chain}})
      end
    end)

    :ok = ChainHelper.put_chain("public", chain, %{providers: []})
    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    %{chain: chain, ports: ports, first: made_up(), second: made_up()}
  end

  test "an HTTP error reply carries <redacted> for the configured key, path and header", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    answer(ctx, :first, {-32_000, "invalid API key", nil})

    log =
      capture_log([level: :debug, format: "$message $metadata\n", metadata: :all], fn ->
        reply = http(ctx.chain, "eth_getBalance", @balance)
        assert reply["error"]["message"] =~ "path=/v3/<redacted> query=apikey=<redacted>"
        assert reply["error"]["data"]["items"] == [reply["error"]["message"]]
        refute_configured(reply, ctx.first)
      end)

    refute_configured(log, ctx.first)
  end

  test "an error detail log line carries <redacted> for the configured values", ctx do
    Application.put_env(:lasso, :http_client, FailingClient)
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        assert %{"error" => %{"code" => -32_004}} = http(ctx.chain, "eth_getBalance", @balance)
      end)

    assert log =~ "Error detail kept out of the client reply"
    assert log =~ "apikey=<redacted>"
    refute_configured(log, ctx.first)
  end

  test "a batch item, an include_meta body and the meta headers carry <redacted>", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    answer(ctx, :first, {-32_000, "invalid API key", nil})
    batch = [request("eth_getBalance", @balance, 1), request("eth_getBalance", @balance, 2)]

    for {meta, body} <- [{"body", request("eth_getBalance", @balance, 1)}, {"headers", batch}] do
      response = post(ctx.chain, "?include_meta=#{meta}", body)
      assert response.body =~ "<redacted>"
      refute_configured(response.body, ctx.first)
      refute_configured(inspect(response.headers), ctx.first)
    end
  end

  test "a WebSocket error reply carries <redacted> for the configured values", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    answer(ctx, :first, {-32_000, "invalid API key", nil})

    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{ctx.chain}")
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)

    Rpc.send!(wire, "eth_getBalance", @balance, 7)
    assert_receive {:rpc_frame, _, {:text, raw}}, 10_000

    assert %{"id" => 7, "error" => %{"message" => message}} = Jason.decode!(raw)
    assert message =~ "<redacted>"
    refute_configured(raw, ctx.first)
  end

  test "a network name and a path segment under 16 characters stay in the message", ctx do
    path = "/arbitrum-one-mainnet/a1b2c3d4e5f6g7h/#{ctx.first.key}?apikey=#{ctx.first.key}"
    register(ctx, [{:first, path, 1}])
    answer(ctx, :first, {-32_000, "invalid API key", nil})

    reply = http(ctx.chain, "eth_getBalance", @balance)

    assert reply["error"]["message"] =~ "path=/arbitrum-one-mainnet/a1b2c3d4e5f6g7h/<redacted>"
    refute_configured(reply, ctx.first)
  end

  test "an eth_sendRawTransaction gateway error carries <redacted> for the configured values",
       ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    answer(ctx, :first, {:gateway, 403, {-32_000, "invalid API key", nil}})

    reply = http(ctx.chain, "eth_sendRawTransaction", ["0x02"])

    assert %{"error" => _} = reply
    assert Jason.encode!(reply) =~ "path=/v3/<redacted>"
    refute_configured(reply, ctx.first)
  end

  test "a revert keeps its code 3 data byte for byte", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    revert = "0x08c379a0" <> ctx.first.key
    answer(ctx, :first, {3, "execution reverted", revert})

    reply = http(ctx.chain, "eth_call", @call)

    assert %{"code" => 3, "data" => ^revert, "message" => message} = reply["error"]
    assert message =~ "path=/v3/<redacted>"
    refute message =~ ctx.first.key
  end

  test "a rate limit still rests the provider and fails over to the next one", ctx do
    register(ctx, [
      {:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1},
      {:second, "/v3/#{ctx.second.key}?apikey=#{ctx.second.key}", 2}
    ])

    answer(ctx, :first, {-32_000, "rate limit exceeded", nil})
    answer(ctx, :second, {-32_602, "invalid params", nil})

    reply = http(ctx.chain, "eth_getBalance", @balance)
    assert reply["error"]["message"] =~ "invalid params path=/v3/<redacted>"
    refute_configured(reply, ctx.first)
    refute_configured(reply, ctx.second)
    assert_received {:upstream_hit, {:first, _}}
    assert_received {:upstream_hit, {:second, _}}

    http(ctx.chain, "eth_getBalance", @balance)
    refute_received {:upstream_hit, {:first, _}}
    assert_received {:upstream_hit, {:second, _}}
  end

  defp made_up do
    %{
      key: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      header: "fake-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    }
  end

  defp refute_configured(reply, made_up) do
    text = if is_binary(reply), do: reply, else: Jason.encode!(reply)
    refute text =~ made_up.key
    refute text =~ made_up.header
  end

  defp answer(ctx, name, answer),
    do: :persistent_term.put({Upstream, {name, ctx.chain}}, answer)

  defp register(ctx, providers) do
    for {name, path, priority} <- providers do
      :ok =
        ConfigStore.register_provider_runtime("public", ctx.chain, %{
          id: "#{name}-#{ctx.chain}",
          priority: priority,
          url: "http://127.0.0.1:#{ctx.ports[name]}#{path}",
          auth_headers: %{"x-api-key" => Map.fetch!(ctx, name).header},
          background_observations: false
        })
    end

    Lasso.Test.Eventually.assert_eventually(fn ->
      case Lasso.Providers.Catalog.get_routing_plan(
             Lasso.Providers.Catalog.snapshot(),
             "public",
             ctx.chain
           ) do
        {:ok, plan} ->
          length(Lasso.Providers.CandidateListing.list_routing_candidates_from_plan(plan, %{})) ==
            length(providers)

        _ ->
          false
      end
    end)
  end

  defp request(method, params, id), do: %{jsonrpc: "2.0", method: method, params: params, id: id}

  defp http(chain, method, params),
    do: chain |> post("", request(method, params, 1)) |> Map.fetch!(:body) |> Jason.decode!()

  defp post(chain, query, body) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}#{query}"

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], Jason.encode!(body))
      |> Finch.request(Lasso.Finch)

    response
  end
end
