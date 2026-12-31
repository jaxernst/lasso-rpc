defmodule Lasso.CorsOriginsTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @origins [{"https", "app.example.com", 443}, {"https", "*.example.org", 443}]
  @single ~s({"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]})
  @batch "[#{@single}]"

  setup do
    previous = Application.get_env(:lasso, :cors_origins)
    chain = 780_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Origins", providers: []})

    {:ok, _} =
      Providers.add_provider(
        chain,
        %{id: "only-#{chain}", name: "only", url: "http://127.0.0.1:1"},
        validate: false
      )

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()

      if previous,
        do: Application.put_env(:lasso, :cors_origins, previous),
        else: Application.delete_env(:lasso, :cors_origins)
    end)

    Application.delete_env(:lasso, :cors_origins)
    %{chain: chain}
  end

  test "without a list, any site gets a CORS answer", %{chain: chain} do
    preflight = preflight(chain, "https://evil.example")
    assert allow_origin(preflight) == "*"
    assert header(preflight, "access-control-allow-methods") == "GET,POST,OPTIONS"
    assert header(preflight, "vary") == nil
    assert allow_origin(post(chain, "https://evil.example", @single)) == "*"
    assert allow_origin(post(chain, "https://evil.example", @batch)) == "*"
  end

  test "with a list, only the sites it names pass a preflight", %{chain: chain} do
    Application.put_env(:lasso, :cors_origins, @origins)

    for origin <- ["https://app.example.com", "https://x.example.org", "https://a.b.example.org"] do
      preflight = preflight(chain, origin)
      assert allow_origin(preflight) == origin, origin
      assert header(preflight, "access-control-allow-methods") == "GET,POST,OPTIONS"
      assert header(preflight, "vary") == "Origin"
    end

    for origin <- [
          "https://evil.example",
          "http://app.example.com",
          "https://app.example.com:8443",
          "https://example.org",
          "https://evilexample.org",
          "https://app.example.com.evil.example",
          "null",
          "https://["
        ] do
      preflight = preflight(chain, origin)
      assert preflight.status == 204, origin
      assert for({"access-control-" <> _ = key, _} <- preflight.headers, do: key) == [], origin
      assert header(preflight, "vary") == "Origin", origin
    end
  end

  test "with a list, every answer varies by origin", %{chain: chain} do
    Application.put_env(:lasso, :cors_origins, @origins)

    for origin <- ["https://app.example.com", "https://evil.example", nil],
        body <- [@single, @batch] do
      assert header(post(chain, origin, body), "vary") == "Origin", inspect(origin)
    end
  end

  test "a request from an unlisted site is served without a CORS answer", %{chain: chain} do
    Application.put_env(:lasso, :cors_origins, @origins)
    chain_id = "0x" <> String.downcase(Integer.to_string(chain, 16))

    listed = post(chain, "https://app.example.com", @single)
    assert allow_origin(listed) == "https://app.example.com"
    assert %{"result" => ^chain_id} = Jason.decode!(listed.body)

    unlisted = post(chain, "https://evil.example", @single)
    assert allow_origin(unlisted) == nil
    assert %{"result" => ^chain_id} = Jason.decode!(unlisted.body)

    batch = post(chain, "https://app.example.com", @batch)
    assert allow_origin(batch) == "https://app.example.com"
    assert [%{"result" => ^chain_id}] = Jason.decode!(batch.body)

    unlisted_batch = post(chain, "https://evil.example", @batch)
    assert allow_origin(unlisted_batch) == nil
    assert [%{"result" => ^chain_id}] = Jason.decode!(unlisted_batch.body)
  end

  test "a list leaves the WebSocket origin check as it was", %{chain: chain} do
    host = LassoWeb.Endpoint.config(:url)[:host]

    for origins <- [nil, @origins] do
      if origins, do: Application.put_env(:lasso, :cors_origins, origins)

      assert upgrade(chain, "http://#{host}") == 101
      assert upgrade(chain, "https://app.example.com") == 403
      assert upgrade(chain, nil) == 101
    end
  end

  defp preflight(chain, origin) do
    request(chain, :options, [
      {"origin", origin},
      {"access-control-request-method", "POST"},
      {"access-control-request-headers", "content-type"}
    ])
  end

  defp post(chain, origin, body) do
    origin = if origin, do: [{"origin", origin}], else: []
    request(chain, :post, origin ++ [{"content-type", "application/json"}], body)
  end

  defp request(chain, method, headers, body \\ nil) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(method, "http://127.0.0.1:#{port}/rpc/#{chain}", headers, body)
      |> Finch.request(Lasso.Finch)

    response
  end

  defp allow_origin(response), do: header(response, "access-control-allow-origin")

  defp header(response, name) do
    Enum.find_value(response.headers, fn {key, value} -> if key == name, do: value end)
  end

  # The status of a WebSocket upgrade sent with this Origin, or none.
  defp upgrade(chain, origin) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    lines =
      [
        "GET /ws/rpc/#{chain} HTTP/1.1",
        "Host: 127.0.0.1:#{port}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
        "Sec-WebSocket-Version: 13"
      ] ++ if(origin, do: ["Origin: #{origin}"], else: [])

    :ok = :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n")
    {:ok, "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    String.to_integer(status)
  end
end
