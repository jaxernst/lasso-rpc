defmodule DownstreamHostTest do
  use ExUnit.Case

  alias Lasso.RPC.Transport.WebSocket.Client

  test "the host serves HTTP, batch and WebSocket through its own endpoint" do
    refute Process.whereis(LassoWeb.Endpoint)
    refute Process.whereis(LassoWeb.Dashboard.TrafficCounters)
    refute Process.whereis(LassoWeb.Dashboard.MetricsStore)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    request = fn id -> %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: id} end
    reply = fn id -> %{"jsonrpc" => "2.0", "result" => "0x2a", "id" => id} end

    assert post(port, "/rpc/fixture", request.(1)) == reply.(1)
    assert post(port, "/rpc/fastest/fixture", request.(2)) == reply.(2)

    assert post(port, "/rpc/profile/public/priority/fixture", [request.(3), request.(4)]) ==
             [reply.(3), reply.(4)]

    for path <- [
          "/ws/rpc/fixture",
          "/ws/rpc/fastest/fixture",
          "/ws/rpc/profile/public/priority/fixture"
        ] do
      {:ok, socket} =
        Client.start_link("ws://127.0.0.1:#{port}#{path}", __MODULE__.Capture, self(),
          owner: self()
        )

      assert_receive {:connected, ^socket}, 5_000
      Client.cast(socket, {:send, request.(5)})
      assert_receive {:response, ^socket, response}, 5_000
      assert response == reply.(5)
      GenServer.stop(socket)
    end
  end

  test "the host's HTTP endpoint hands off one Outcome" do
    owner = self()
    previous = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(owner, {:outcome, &1}))

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    {:ok, {_, port}} = DownstreamHost.Endpoint.server_info(:http)
    request = %{jsonrpc: "2.0", method: "eth_blockNumber", params: [], id: "host-outcome"}

    assert post(port, "/rpc/fixture", request) ==
             %{"jsonrpc" => "2.0", "result" => "0x2a", "id" => "host-outcome"}

    assert_receive {:outcome,
                    %{
                      scope: :request,
                      ingress_transport: :http,
                      method: "eth_blockNumber",
                      upstream_kind: :success,
                      billable?: true
                    }}

    refute_receive {:outcome, _}
  end

  defp post(port, path, body) do
    assert {:ok, %Finch.Response{status: 200, body: response}} =
             Finch.build(
               :post,
               "http://127.0.0.1:#{port}#{path}",
               [{"content-type", "application/json"}],
               Jason.encode!(body)
             )
             |> Finch.request(Lasso.Finch)

    Jason.decode!(response)
  end

  defmodule Capture do
    def handle_connect(_, owner) do
      send(owner, {:connected, self()})
      {:ok, owner}
    end

    def handle_frame({:text, message}, owner) do
      send(owner, {:response, self(), Jason.decode!(message)})
      {:ok, owner}
    end

    def handle_disconnect(_, owner), do: {:ok, owner}
    def handle_cast({:send, request}, owner), do: {:reply, {:text, Jason.encode!(request)}, owner}
    def handle_info(_, owner), do: {:ok, owner}
  end
end
