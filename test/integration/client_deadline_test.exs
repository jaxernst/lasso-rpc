defmodule Lasso.ClientDeadlineTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.RPC.AttemptProjection
  alias Lasso.Test.Harness.Rpc
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @address "0x0000000000000000000000000000000000000001"

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_chainId" ->
            "0x" <> Integer.to_string(opts[:chain], 16)

          "eth_blockNumber" ->
            "0x100"

          "eth_getBalance" ->
            Process.sleep(opts[:delay_ms])
            "0xba1"

          _other ->
            "0x0"
        end

      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  setup do
    chain = 840_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok =
      ChainHelper.put_chain("public", chain, %{display_name: "Client deadline", providers: []})

    %{chain: chain}
  end

  test "the header or the query parameter ends a read early, and the header yields to the query",
       %{chain: chain} do
    add_upstream(chain, 1_200)

    assert %{"result" => "0xba1"} = post(chain, balance(1))

    for {query, headers} <- [
          {"?timeout_ms=200", []},
          {"", [{"x-lasso-timeout-ms", "200"}]},
          {"?timeout_ms=200", [{"x-lasso-timeout-ms", "1900"}]}
        ] do
      {elapsed, response} = timed(fn -> post(chain, balance(1), query, headers) end)
      assert %{"id" => 1, "error" => %{"code" => -32_007}} = response
      assert elapsed in 150..1_000, "answered after #{elapsed} ms"
    end
  end

  test "each item of a batch has the client's deadline", %{chain: chain} do
    add_upstream(chain, 1_200)

    batch = [balance(1), %{jsonrpc: "2.0", id: 2, method: "eth_gasPrice", params: []}]

    assert [%{"id" => 1, "error" => %{"code" => -32_007}}, %{"id" => 2, "result" => "0x0"}] =
             chain |> post(batch, "?timeout_ms=400") |> Enum.sort_by(& &1["id"])
  end

  test "a WebSocket URL's timeout covers every request on the connection", %{chain: chain} do
    add_upstream(chain, 1_200)

    plain = wire(chain, "")
    Rpc.send!(plain, "eth_getBalance", [@address, "0x1"], 1)
    assert %{"id" => 1, "result" => "0xba1"} = reply(plain)

    short = wire(chain, "?timeout_ms=200")

    for id <- 2..3 do
      Rpc.send!(short, "eth_getBalance", [@address, "0x1"], id)
      assert %{"id" => ^id, "error" => %{"code" => -32_007}} = reply(short)
    end
  end

  test "an unreadable timeout, or one in the body, changes nothing", %{chain: chain} do
    add_upstream(chain, 400)

    for value <- ["0", "-5", "1.5", "200ms", ""] do
      assert %{"result" => "0xba1"} = post(chain, balance(1), "?timeout_ms=#{value}")
      headers = [{"x-lasso-timeout-ms", value}]
      assert %{"result" => "0xba1"} = post(chain, balance(1), "", headers)
    end

    assert %{"result" => "0xba1"} = post(chain, balance(1), "?timeout_ms[]=200")
    assert %{"result" => "0xba1"} = post(chain, Map.put(balance(1), :timeout_ms, "200"))
  end

  test "a client can't extend the method's timeout, and only that timeout counts against the upstream",
       %{chain: chain} do
    provider = add_upstream(chain, 4_000)

    for _ <- 1..3, do: assert(%{"error" => _} = post(chain, balance(1), "?timeout_ms=200"))
    assert failures(chain, provider) == 0

    {elapsed, response} = timed(fn -> post(chain, balance(1), "?timeout_ms=10000") end)
    assert %{"error" => %{"code" => -32_007}} = response
    assert elapsed in 1_800..3_500, "answered after #{elapsed} ms"
    assert failures(chain, provider) == 1
  end

  defp failures(chain, provider) do
    instance = Providers.Catalog.lookup_instance_id("public", chain, provider)
    scope = AttemptProjection.scope_state("public", chain)

    case AttemptProjection.route_state(scope, instance, :http, "client_state") do
      nil -> 0
      row -> row.total_failures
    end
  end

  defp balance(id),
    do: %{jsonrpc: "2.0", id: id, method: "eth_getBalance", params: [@address, "0x1"]}

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp wire(chain, query) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}#{query}")
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)
    wire
  end

  defp reply(%{reference: reference}) do
    assert_receive {:rpc_frame, ^reference, {:text, raw}}, 5_000
    Jason.decode!(raw)
  end

  defp add_upstream(chain, delay_ms) do
    id = "slow-#{chain}"
    ref = {__MODULE__, chain}

    {:ok, _} = Plug.Cowboy.http(Upstream, [chain: chain, delay_ms: delay_ms], ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               %{id: id, name: "slow", url: "http://127.0.0.1:#{:ranch.get_port(ref)}"},
               validate: false
             )

    id
  end

  defp post(chain, request, query \\ "", headers \\ []) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}#{query}",
        [{"content-type", "application/json"} | headers],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch, receive_timeout: 15_000)

    Jason.decode!(response.body)
  end
end
