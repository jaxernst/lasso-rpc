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

  test "a close frame's reason in the log lines and telemetry carries <redacted>", ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    match = %{provider_id: ctx.endpoint.id}
    connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
    closed = TelemetrySync.start_collector([:lasso, :websocket, :disconnected], match: match)
    {:ok, pid} = Connection.start_link(ctx.endpoint)
    {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)
    state = :sys.get_state(pid)

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        send(
          pid,
          {:ws_disconnect_event, state.connection, state.connection_id,
           {:ws_disconnect, :close_frame, 4000, "session closed upstream for #{ctx.header}"}}
        )

        {:ok, _measurements, metadata} = TelemetrySync.await_event(closed, timeout: 2_000)
        assert metadata.reason == "session closed upstream for <redacted>"
        GenServer.stop(pid)
      end)

    assert log =~ "WebSocket closed: code=4000"
    assert log =~ "session closed upstream for <redacted>"
    refute log =~ ctx.header
  end

  test "a WebSocket client error's log lines carry <redacted> for the configured values", ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    match = %{provider_id: ctx.endpoint.id}
    connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
    {:ok, pid} = Connection.start_link(ctx.endpoint)
    {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)

    log =
      capture_log([level: :info, format: "$message $metadata\n", metadata: :all], fn ->
        send(
          pid,
          {:ws_error, {:upstream, "invalid key #{ctx.header} for #{ctx.endpoint.ws_url}"}}
        )

        _ = :sys.get_state(pid)
        GenServer.stop(pid)
      end)

    assert log =~
             ~s(WebSocket error: {:upstream, "invalid key <redacted> for wss://rpc.example/v3/<redacted>?apikey=<redacted>"})

    refute log =~ ctx.key
    refute log =~ ctx.header
  end

  test "a connection's crash report carries no configured value", ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    Process.flag(:trap_exit, true)
    match = %{provider_id: ctx.endpoint.id}
    connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
    {:ok, pid} = Connection.start_link(ctx.endpoint)
    {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)

    log =
      capture_log([level: :error, format: "$message $metadata\n", metadata: :all], fn ->
        send(pid, {:unexpected, "invalid key #{ctx.header} for #{ctx.endpoint.ws_url}"})
        assert_receive {:EXIT, ^pid, _reason}, 2_000
        Process.sleep(50)
      end)

    assert log =~ "terminating"

    assert log =~
             ~s({:unexpected, "invalid key <redacted> for wss://rpc.example/v3/<redacted>?apikey=<redacted>"})

    assert log =~ ctx.endpoint.id
    refute log =~ ctx.key
    refute log =~ ctx.header
  end

  test "a crash report for an improper-list message or an unmatched call carries no value",
       ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    Process.flag(:trap_exit, true)
    match = %{provider_id: ctx.endpoint.id}

    for crash <- [
          fn pid -> send(pid, {:unexpected, ["invalid key " | ctx.header]}) end,
          fn pid -> catch_exit(GenServer.call(pid, {:unexpected, ctx.endpoint.ws_url})) end
        ] do
      connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
      {:ok, pid} = Connection.start_link(ctx.endpoint)
      {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)

      log =
        capture_log([level: :error, format: "$message $metadata\n", metadata: :all], fn ->
          crash.(pid)
          assert_receive {:EXIT, ^pid, _reason}, 2_000
          Process.sleep(50)
        end)

      assert log =~ ~r/unexpected (message|call): /
      assert log =~ "<redacted>"
      assert log =~ ctx.endpoint.id
      refute log =~ "<unprintable>"
      refute log =~ ctx.key
      refute log =~ ctx.header
    end
  end

  test "the connection's state, inspected as a stacktrace argument is, carries no value", ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    match = %{provider_id: ctx.endpoint.id}
    connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
    {:ok, pid} = Connection.start_link(ctx.endpoint)
    {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)

    state = inspect(:sys.get_state(pid), limit: :infinity, printable_limit: :infinity)

    assert state =~ ctx.endpoint.id
    refute state =~ ctx.key
    refute state =~ ctx.header
    GenServer.stop(pid)
  end

  test "an undecodable 10 MB frame's log line carries <redacted> within a bounded cost", ctx do
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    match = %{provider_id: ctx.endpoint.id}
    connected = TelemetrySync.start_collector([:lasso, :websocket, :connected], match: match)
    {:ok, pid} = Connection.start_link(ctx.endpoint)
    {:ok, _measurements, _metadata} = TelemetrySync.await_event(connected, timeout: 2_000)
    state = :sys.get_state(pid)
    frame = "junk " <> ctx.header <> " " <> String.duplicate("x", 10_000_000) <> ctx.header

    log =
      capture_log([level: :error, format: "$message\n"], fn ->
        {:reductions, before} = Process.info(pid, :reductions)
        send(pid, {:ws_message, state.connection, state.connection_id, :legacy, frame, 0, 0})
        _ = :sys.get_state(pid)
        {:reductions, later} = Process.info(pid, :reductions)
        send(self(), {:reductions, later - before})
      end)

    assert_received {:reductions, reductions}
    assert log =~ "Failed to decode WebSocket message"
    assert log =~ "junk <redacted>"
    refute log =~ ctx.header
    assert byte_size(log) < 2_000
    assert reductions < 5_000_000, "decoding the frame's log line took #{reductions} reductions"
    GenServer.stop(pid)
  end
end
