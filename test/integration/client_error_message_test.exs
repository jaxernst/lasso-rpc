defmodule Lasso.ClientErrorMessageTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 30_000

  alias Lasso.Test.Harness.Rpc

  @key "made-up-key-7d41c9e2b0"
  @path "/v3/#{@key}"
  @upstream "https://upstream.invalid#{@path}?apikey=#{@key}"
  @method "eth_getBalance"
  @params ["0x0000000000000000000000000000000000000001", "latest"]

  defmodule FailingClient do
    @moduledoc false
    alias Lasso.Core.Transport.AttemptProtocol
    alias Lasso.Testing.BehaviorHttpClient

    def request(_provider, "eth_getBalance", _params, opts) do
      dispatch = Keyword.get(opts, :attempt_dispatch)
      :ok = AttemptProtocol.send_confirmed(dispatch)

      :ok =
        AttemptProtocol.terminal(dispatch, :transport_failure, %{
          reason: :connection,
          certainty: :dispatched
        })

      {:error, :persistent_term.get({__MODULE__, :reason})}
    end

    def request(provider, method, params, opts),
      do: BehaviorHttpClient.request(provider, method, params, opts)

    def batch_request(provider, requests, opts),
      do: BehaviorHttpClient.batch_request(provider, requests, opts)
  end

  @failures [
    transport_failure:
      {{:network_error, {:connect_failed, %{url: @upstream, headers: [{"x-api-key", @key}]}}},
       -32_004},
    unclassified_failure: {{:upstream_crashed, %{endpoint: @upstream}}, -32_000}
  ]

  setup do
    client = Application.fetch_env!(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, FailingClient)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, client)
      :persistent_term.erase({FailingClient, :reason})
    end)

    :ok
  end

  for {name, {reason, code}} <- @failures do
    test "an HTTP client gets a fixed message and code #{code} for a #{name}", %{chain: chain} do
      :persistent_term.put({FailingClient, :reason}, unquote(Macro.escape(reason)))
      setup_providers([%{id: "failing", behavior: :healthy}], chain: chain)

      port = LassoWeb.Endpoint.config(:http)[:port]
      response = Rpc.call(%{rpc_url: "http://127.0.0.1:#{port}/rpc/#{chain}"}, @method, @params)

      assert %{"error" => %{"code" => unquote(code)}} = response.body
      refute_internal_detail(response.body)
    end

    test "a WebSocket client gets a fixed message and code #{code} for a #{name}", %{
      chain: chain
    } do
      :persistent_term.put({FailingClient, :reason}, unquote(Macro.escape(reason)))
      setup_providers([%{id: "failing", behavior: :healthy}], chain: chain)

      port = LassoWeb.Endpoint.config(:http)[:port]
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/#{chain}")
      on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)

      Rpc.send!(wire, @method, @params, 7)
      assert_receive {:rpc_frame, _, {:text, raw}}, 10_000

      reply = Jason.decode!(raw)
      assert %{"id" => 7, "error" => %{"code" => unquote(code)}} = reply
      refute_internal_detail(reply)
    end
  end

  defp refute_internal_detail(reply) do
    encoded = Jason.encode!(reply)
    refute encoded =~ @key
    refute encoded =~ "upstream.invalid"
    refute encoded =~ @path
  end
end
