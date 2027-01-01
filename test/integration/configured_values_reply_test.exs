defmodule Lasso.ConfiguredValuesReplyTest do
  use Lasso.Test.LassoIntegrationCase

  import ExUnit.CaptureLog

  @moduletag timeout: 30_000

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.Catalog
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

  test "an error detail log line carries no part of a configured value at its length limit",
       ctx do
    Application.put_env(:lasso, :http_client, FailingClient)
    base = "http://127.0.0.1:#{ctx.ports.first}/"
    # A plain word segment puts the key across the 1,000th byte of the URL.
    padding = String.duplicate("a", 990 - byte_size(base))
    register(ctx, [{:first, "/#{padding}/#{ctx.first.key}", 1}])

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        assert %{"error" => %{"code" => -32_004}} = http(ctx.chain, "eth_getBalance", @balance)
      end)

    assert log =~ "Error detail kept out of the client reply"
    refute log =~ String.slice(ctx.first.key, 0, 8)
  end

  test "the transport registry's status names its providers without their configured values",
       ctx do
    path = "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}"
    register(ctx, [{:first, path, 1}])
    provider = "first-#{ctx.chain}"
    pid = GenServer.whereis(Lasso.RPC.TransportRegistry.via_name("public", ctx.chain))

    config = %{
      id: provider,
      url: "http://127.0.0.1:#{ctx.ports.first}#{path}",
      auth_headers: %{"x-api-key" => ctx.first.header}
    }

    Lasso.Test.Eventually.assert_eventually(fn ->
      Lasso.RPC.TransportRegistry.initialize_provider_channels(
        "public",
        ctx.chain,
        provider,
        config
      )

      map_size(Map.get(:sys.get_state(pid).channels, provider, %{})) > 0
    end)

    texts = binaries(:sys.get_status(pid))

    assert provider in texts
    refute Enum.any?(texts, &(&1 =~ ctx.first.key or &1 =~ ctx.first.header))
  end

  test "a circuit event carries <redacted> for the configured values", ctx do
    key = ctx.first.key
    message = open_circuit(ctx, "internal error path=/v3/#{key} query=apikey=#{key}")

    assert message == "internal error path=/v3/<redacted> query=apikey=<redacted>"
  end

  test "a circuit event carries no part of a configured value across its 100 character cut",
       ctx do
    # The key spans characters 80 to 111 of the upstream message.
    message =
      open_circuit(ctx, String.duplicate("x", 80) <> ctx.first.key <> String.duplicate("y", 40))

    assert String.length(message) == 100
    refute message =~ String.slice(ctx.first.key, 0, 8)
  end

  for {name, userinfo} <- [{"with an empty password", ":@"}, {"without a password", "@"}] do
    test "an HTTP error reply carries <redacted> for a URL user #{name} and its Basic credential",
         ctx do
      key = ctx.first.key
      basic = Base.encode64(key <> ":")
      register(ctx, [{:first, "/v3", 1}], key <> unquote(userinfo))
      answer(ctx, :first, {-32_000, "invalid key #{key} in Basic #{basic}", nil})

      reply = http(ctx.chain, "eth_getBalance", @balance)

      assert reply["error"]["message"] =~ "invalid key <redacted> in <redacted>"
      refute_configured(reply, ctx.first)
      refute Jason.encode!(reply) =~ basic
    end
  end

  for userinfo <- [":@", "@"] do
    test "a provider whose URL has an empty user, #{userinfo}, is published and serves", ctx do
      register(ctx, [{:first, "/v3", 1}], unquote(userinfo))

      assert http(ctx.chain, "eth_getBalance", @balance)["result"] == "0x64"
    end
  end

  test "an HTTP error reply carries <redacted> for the Basic credential of a URL password", ctx do
    basic = Base.encode64("lasso:" <> ctx.first.key)
    register(ctx, [{:first, "/v3", 1}], "lasso:#{ctx.first.key}@")
    answer(ctx, :first, {-32_000, "invalid Basic #{basic}", nil})

    reply = http(ctx.chain, "eth_getBalance", @balance)

    assert reply["error"]["message"] =~ "invalid <redacted>"
    refute Jason.encode!(reply) =~ basic
  end

  test "an HTTP error reply carries <redacted> for a value the upstream percent-encodes", ctx do
    ctx = put_in(ctx.first.header, "fake key/#{ctx.first.key}")
    register(ctx, [{:first, "/v3", 1}])
    answer(ctx, :first, {-32_000, "invalid key #{URI.encode_www_form(ctx.first.header)}", nil})

    reply = http(ctx.chain, "eth_getBalance", @balance)

    assert reply["error"]["message"] =~ "invalid key <redacted>"
    refute_configured(reply, ctx.first)
  end

  test "an HTTP error reply carries <redacted> for a value in an escaped JSON body", ctx do
    ctx = put_in(ctx.first.header, "fake/#{ctx.first.key}")
    register(ctx, [{:first, "/v3", 1}])
    body = Jason.encode!(%{"error" => "bad header #{ctx.first.header}"}, escape: :html_safe)
    answer(ctx, :first, {-32_000, "upstream error", %{"body" => body}})

    reply = http(ctx.chain, "eth_getBalance", @balance)

    assert reply["error"]["data"]["body"] =~ ~s("bad header <redacted>")
    refute_configured(reply, ctx.first)
  end

  test "an error detail log line carries <redacted> for a value that inspect escapes", ctx do
    Application.put_env(:lasso, :http_client, FailingClient)
    ctx = put_in(ctx.first.header, ~s(fake"#{ctx.first.key}))
    register(ctx, [{:first, "/v3", 1}])

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        assert %{"error" => %{"code" => -32_004}} = http(ctx.chain, "eth_getBalance", @balance)
      end)

    assert log =~ ~s({"x-api-key", "<redacted>"})
    refute log =~ ctx.first.key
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
    revert = revert("ERC20: transfer amount exceeds balance")
    answer(ctx, :first, {3, "execution reverted", revert})

    reply = http(ctx.chain, "eth_call", @call)

    assert %{"code" => 3, "data" => ^revert, "message" => message} = reply["error"]
    assert message =~ "path=/v3/<redacted>"
    refute message =~ ctx.first.key
  end

  test "a revert that echoes configured values stays hex of the same length without them", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    %{key: key, header: header} = ctx.first
    stars = &String.duplicate("*", byte_size(&1))

    for {sent, returned} <- [
          {revert("bad key #{key} #{header}"),
           revert("bad key #{stars.(key)} #{stars.(header)}")},
          {"0xdeadbeef" <> key, "0xdeadbeef" <> String.duplicate("2a", 16)}
        ] do
      answer(ctx, :first, {3, "execution reverted", sent})

      assert %{"code" => 3, "data" => ^returned} = http(ctx.chain, "eth_call", @call)["error"]
    end
  end

  test "a revert under another error code stays decodable without the configured value", ctx do
    register(ctx, [{:first, "/v3/#{ctx.first.key}", 1}])
    header = ctx.first.header
    sent = revert("bad credential " <> header)
    returned = revert("bad credential " <> :binary.copy("*", byte_size(header)))
    answer(ctx, :first, {-32_000, "upstream error", sent})

    reply = http(ctx.chain, "eth_call", @call)
    assert %{"code" => -32_000, "data" => ^returned} = reply["error"]
  end

  test "a revert that echoes a plain word auth header is covered", ctx do
    ctx = put_in(ctx.first.header, "dummy-auth-word")
    register(ctx, [{:first, "/v3", 1}])
    answer(ctx, :first, {3, "execution reverted", revert("bad key dummy-auth-word")})
    returned = revert("bad key ***************")

    assert %{"code" => 3, "data" => ^returned} = http(ctx.chain, "eth_call", @call)["error"]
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

  # Reports an upstream error the way a host does until the provider's breaker opens, and returns
  # the error message of the circuit event the dashboard reads.
  defp open_circuit(ctx, message) do
    register(ctx, [{:first, "/v3/#{ctx.first.key}?apikey=#{ctx.first.key}", 1}])
    instance_id = Catalog.lookup_instance_id("public", ctx.chain, "first-#{ctx.chain}")
    error = JError.new(-32_000, message, category: :server_error, retriable?: true)
    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.circuit_event("public", ctx.chain))

    Enum.find_value(1..10, fn _ ->
      {:ok, _state} = CircuitBreaker.record_failure_sync({instance_id, :http}, error)

      receive do
        {:circuit_breaker_event, %{to: :open, error: %{error_message: message}}} -> message
      after
        200 -> nil
      end
    end) || flunk("the circuit did not open")
  end

  # Every binary in a term, map keys and struct fields included, whatever its Inspect shows.
  defp binaries(term) when is_binary(term), do: [term]
  defp binaries(term) when is_map(term), do: term |> Map.to_list() |> binaries()
  defp binaries([head | tail]), do: binaries(head) ++ binaries(tail)
  defp binaries(term) when is_tuple(term), do: term |> Tuple.to_list() |> binaries()
  defp binaries(_term), do: []

  # The ABI encoding of a Solidity `Error(string)` revert.
  defp revert(reason) do
    size = byte_size(reason)
    word = &(&1 |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(64, "0"))
    text = Base.encode16(reason, case: :lower)

    "0x08c379a0" <>
      word.(32) <> word.(size) <> String.pad_trailing(text, 64 * ceil(size / 32), "0")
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

  defp register(ctx, providers, userinfo \\ "") do
    for {name, path, priority} <- providers do
      :ok =
        ConfigStore.register_provider_runtime("public", ctx.chain, %{
          id: "#{name}-#{ctx.chain}",
          priority: priority,
          url: "http://#{userinfo}127.0.0.1:#{ctx.ports[name]}#{path}",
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
