defmodule Lasso.Integration.HedgedReadTransportTest do
  @moduledoc """
  Hedged reads against a provider that serves one upstream instance over HTTP and WebSocket,
  through real loopback upstreams. A hedge never races the instance already in flight; a retry
  walks to that instance's other transport as the serial walk would.
  """
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 30_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Config.ConfigStore
  alias Lasso.Test.Harness.Fleet
  alias Lasso.Testing.ChainHelper

  @endpoint LassoWeb.Endpoint
  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @server_error {:error, -32_002, "server error"}

  setup %{chain: chain} do
    http_client = Application.get_env(:lasso, :http_client)
    ws_client = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, http_client)
      Application.put_env(:lasso, :ws_client_module, ws_client)
    end)

    assert :ok = ChainHelper.put_chain("public", chain, %{block_time_ms: 1_000, providers: []})
    assert :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")
    :ok
  end

  test "a hedge waits on the instance in flight and the retry takes its other transport",
       %{chain: chain} do
    dual = upstream(chain, "dual", 1, true)
    other = upstream(chain, "other", 2, false)
    await_socket(chain, "dual")
    Fleet.script(dual, "eth_getBalance", [{:after, 1_200, @server_error}], {:answer, "0x1"})
    Fleet.script(other, "eth_getBalance", [], {:hold, :unanswered})

    {elapsed_ms, response} = timed(fn -> balance(chain) end)

    assert %{"result" => "0x1"} = response
    assert [{"dual", "http", _, nil}, {"dual", "ws", "success", nil}] = attempts(response)
    assert elapsed_ms < 1_500
    other_pid = other.pid
    refute_received {:fleet, ^other_pid, %{request: %{"method" => "eth_getBalance"}}}
  end

  test "a retry beside a hedge takes the other transport of the hedge's instance",
       %{chain: chain} do
    first = upstream(chain, "first", 1, false)
    dual = upstream(chain, "dual", 2, true)
    await_socket(chain, "dual")
    Fleet.script(first, "eth_getBalance", [{:after, 400, @server_error}], {:answer, "0x1"})
    Fleet.script(dual, "eth_getBalance", [{:hold, :hedge}], {:answer, "0x1"})

    {elapsed_ms, response} = timed(fn -> balance(chain) end)

    assert %{"result" => "0x1"} = response
    attempts = attempts(response)
    assert {"dual", "ws", "success", nil} = List.last(attempts)
    assert Enum.any?(attempts, &match?({"dual", "http", _, "hedge"}, &1))
    assert elapsed_ms < 1_500
  end

  defp upstream(chain, id, priority, ws?) do
    fleet = Fleet.start!(self(), "#{id}-#{chain}")

    on_exit(fn ->
      monitor = Process.monitor(fleet.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    Fleet.script(fleet, "eth_chainId", [], {:answer, "0x" <> Integer.to_string(chain, 16)})

    config = %{
      id: id,
      url: fleet.url,
      ws_url: if(ws?, do: fleet.ws_url),
      priority: priority,
      background_observations: false
    }

    assert :ok = ConfigStore.register_provider_runtime("public", chain, config)
    assert :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)
    fleet
  end

  # The provider's socket opens in the background; a read pinned to it over WebSocket answers
  # from it once it is up.
  defp await_socket(chain, id) do
    Lasso.Test.Eventually.assert_eventually(fn ->
      response =
        rpc("provider/#{id}/#{chain}", "&transport=ws", "eth_getTransactionCount", @balance)

      match?(%{"id" => ^id, "protocol" => "ws"}, response["lasso_meta"]["selected_provider"])
    end)
  end

  defp balance(chain), do: rpc("priority/#{chain}", "", "eth_getBalance", @balance)

  defp rpc(route, query, method, params) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      "/rpc/profile/public/#{route}?include_meta=body#{query}",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp attempts(response) do
    Enum.map(
      response["lasso_meta"]["attempted_channels"],
      &{&1["channel"]["provider_id"], &1["channel"]["transport"], &1["outcome"], &1["role"]}
    )
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end
end
