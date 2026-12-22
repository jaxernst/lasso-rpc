defmodule Lasso.Integration.MethodHangRoutingTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag timeout: 60_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.Testing.ChainHelper

  @endpoint LassoWeb.Endpoint
  @call [%{"to" => "0x0000000000000000000000000000000000000001", "data" => "0x"}, "latest"]

  # The hang lasts 3 s. A warm hedge point is four times the node's measured latency, so a loaded
  # machine can push it past the 200 ms floor.
  @answered_within_ms 1_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    # Each request runs in its own handler, so a hung eth_call leaves the node's other methods
    # answering at once.
    def call(conn, _opts) do
      {:ok, bytes, conn} = read_body(conn)
      request = Jason.decode!(bytes)
      [chain, provider] = conn.path_info

      result =
        case {request["method"], provider} do
          {"eth_chainId", _} ->
            "0x" <> Integer.to_string(String.to_integer(chain), 16)

          {"eth_call", "first"} ->
            if :persistent_term.get({__MODULE__, chain}, false), do: Process.sleep(3_000)
            "0x1"

          {"eth_call", _} ->
            "0x1"

          _ ->
            "0x64"
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  setup do
    ref = {__MODULE__, System.unique_integer([:positive])}

    start_supervised!(
      Plug.Cowboy.child_spec(scheme: :http, plug: Upstream, options: [port: 0, ref: ref])
    )

    old = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, old) end)
    %{chain: chain(:ranch.get_port(ref))}
  end

  test "under /priority a node hanging on eth_call keeps its place and every eth_call is hedged",
       %{chain: chain} do
    for _ <- 1..3, do: assert(%{"result" => "0x1"} = rpc(chain, "priority", "eth_call", @call))
    :persistent_term.put({Upstream, Integer.to_string(chain)}, true)

    for _ <- 1..10 do
      head = rpc(chain, "priority", "eth_blockNumber", [])
      assert %{"result" => "0x64"} = head
      assert attempts(head) == [{"first", "success", nil}]
      assert_hedged_call(chain)
    end
  end

  # With no answered eth_call on record, the hung node's hedge point is the 200 ms floor.
  test "under /priority a node hanging on eth_call from a cold start is hedged at the floor",
       %{chain: chain} do
    :persistent_term.put({Upstream, Integer.to_string(chain)}, true)
    for _ <- 1..5, do: assert_hedged_call(chain)
  end

  test "eth_call reads under default routing outlast a node hanging on eth_call",
       %{chain: chain} do
    for _ <- 1..3,
        do: assert(%{"result" => "0x1"} = rpc(chain, "balanced-fast", "eth_call", @call))

    :persistent_term.put({Upstream, Integer.to_string(chain)}, true)

    for _ <- 1..10 do
      assert %{"result" => "0x64"} = rpc(chain, "balanced-fast", "eth_blockNumber", [])

      {elapsed_ms, response} = timed(fn -> rpc(chain, "balanced-fast", "eth_call", @call) end)
      assert %{"result" => "0x1"} = response
      assert elapsed_ms < @answered_within_ms
    end
  end

  defp chain(port) do
    chain = 8_200_000 + System.unique_integer([:positive])
    url = &"http://127.0.0.1:#{port}/#{chain}/#{&1}"

    :ok =
      ChainHelper.put_chain("public", chain, %{
        chain_id: chain,
        name: "Method hang",
        providers: [
          %{id: "first", name: "First", priority: 1, url: url.("first")},
          %{id: "second", name: "Second", priority: 2, url: url.("second")}
        ]
      })

    instances = Enum.map(Catalog.get_profile_providers("public", chain), & &1.instance_id)
    Enum.each(instances, &CircuitBreaker.close({&1, :http}))

    on_exit(fn ->
      :persistent_term.erase({Upstream, Integer.to_string(chain)})
      ChainHelper.remove_chain("public", chain)
      Catalog.build_from_config()
      Enum.each(instances, &InstanceState.clear/1)
    end)

    chain
  end

  defp rpc(chain, strategy, method, params) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      "/rpc/#{strategy}/#{chain}?include_meta=body",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> json_response(200)
  end

  defp assert_hedged_call(chain) do
    {elapsed_ms, response} = timed(fn -> rpc(chain, "priority", "eth_call", @call) end)
    assert %{"result" => "0x1"} = response
    assert elapsed_ms < @answered_within_ms
    assert attempts(response) == [{"first", "overtaken", nil}, {"second", "success", "hedge"}]
  end

  defp attempts(response) do
    Enum.map(
      response["lasso_meta"]["attempted_channels"],
      &{&1["channel"]["provider_id"], &1["outcome"], &1["role"]}
    )
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end
end
