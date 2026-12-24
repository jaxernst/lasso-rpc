defmodule Lasso.RPC.Transport.WebSocket.ConnectionConfiguredValuesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.InstanceState
  alias Lasso.RPC.Transport.WebSocket.{Connection, Endpoint}
  alias Lasso.Test.TelemetrySync

  # A connect failure whose internal reason holds the endpoint's URL and headers.
  defmodule FailingClient do
    def start_link(url, _handler, _state, opts),
      do: {:error, {:connect_failed, %{url: url, headers: opts[:extra_headers]}}}
  end

  setup do
    original = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, FailingClient)

    key = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    header = "fake-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    endpoint = %Endpoint{
      profile: "public",
      id: "configured_values_ws",
      name: "Configured Values WebSocket",
      ws_url: "wss://rpc.example/v3/#{key}?apikey=#{key}",
      headers: [{"x-api-key", header}],
      chain_name: "test_chain",
      chain_id: 1,
      reconnect_interval: 60_000,
      max_reconnect_attempts: 1
    }

    instance_id = "#{endpoint.chain_id}:#{endpoint.id}"
    start_supervised!({CircuitBreaker, {{instance_id, :ws}, %{failure_threshold: 3}}})

    on_exit(fn ->
      InstanceState.clear(instance_id)
      InstanceState.clear_socket(instance_id)
      Application.put_env(:lasso, :ws_client_module, original)
    end)

    %{endpoint: endpoint, key: key, header: header}
  end

  test "a connect failure's log line and telemetry carry <redacted> for the configured values",
       ctx do
    collector =
      TelemetrySync.start_collector([:lasso, :websocket, :connection_failed],
        match: %{provider_id: ctx.endpoint.id}
      )

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        {:ok, pid} = Connection.start_link(ctx.endpoint)
        {:ok, _measurements, metadata} = TelemetrySync.await_event(collector, timeout: 2_000)
        GenServer.stop(pid)

        assert metadata.error_message =~ "apikey=<redacted>"
        refute metadata.error_message =~ ctx.key
        refute metadata.error_message =~ ctx.header
      end)

    assert log =~ "Failed to connect to Configured Values WebSocket"
    assert log =~ "apikey=<redacted>"
    refute log =~ ctx.key
    refute log =~ ctx.header
  end
end
