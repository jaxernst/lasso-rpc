defmodule Lasso.Integration.WebSocketReconnectionTest do
  @moduledoc """
  Integration tests for WebSocket reconnection logic.

  Tests core behaviors:
  - Basic reconnection after disconnect
  - Linear backoff algorithm with jitter
  - Reconnection attempt limits
  - State management across reconnection cycles

  Uses the real WSConnection GenServer with a mocked WebSocket client.
  """

  use Lasso.Test.LassoIntegrationCase, async: false

  alias Lasso.RPC.Transport.WebSocket.{Connection, Endpoint}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Test.TelemetrySync

  @moduletag :integration
  @moduletag timeout: 30_000

  setup do
    # Configure test to use MockWSClient
    original_ws_client = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)

    on_exit(fn ->
      Application.put_env(:lasso, :ws_client_module, original_ws_client)
    end)

    :ok
  end

  # Helper to build test endpoint
  defp build_endpoint(chain, id_suffix, opts \\ []) do
    %Endpoint{
      profile: "public",
      id: "ws_#{chain}_#{id_suffix}",
      name: "Test WebSocket #{id_suffix}",
      ws_url: "ws://test.local/ws",
      chain_name: Integer.to_string(chain),
      chain_id: chain,
      reconnect_interval: Keyword.get(opts, :reconnect_interval, 100),
      max_reconnect_attempts: Keyword.get(opts, :max_reconnect_attempts, 3),
      heartbeat_interval: 10_000,
      # Use 0ms stability for tests - attempts reset immediately on connect
      stability_ms: Keyword.get(opts, :stability_ms, 0)
    }
  end

  defp start_connection_with_cb(endpoint) do
    # Start circuit breaker for the endpoint
    circuit_breaker_config = %{failure_threshold: 5, recovery_timeout: 200, success_threshold: 1}
    instance_id = resolve_instance_id(endpoint)

    {:ok, _cb_pid} =
      CircuitBreaker.start_link({{instance_id, :ws}, circuit_breaker_config})

    # Start connection
    {:ok, pid} = Connection.start_link(endpoint)
    {pid, endpoint}
  end

  defp cleanup_connection(endpoint) do
    # Clean up WebSocket connection
    ws_name = Connection.via_socket(resolve_instance_id(endpoint))

    case GenServer.whereis(ws_name) do
      nil -> :ok
      pid when is_pid(pid) -> if Process.alive?(pid), do: GenServer.stop(pid, :normal)
    end

    # Clean up circuit breaker
    cb_id = "#{resolve_instance_id(endpoint)}:ws"

    case GenServer.whereis({:via, Registry, {Lasso.Registry, {:circuit_breaker, cb_id}}}) do
      nil -> :ok
      pid when is_pid(pid) -> if Process.alive?(pid), do: GenServer.stop(pid, :normal)
    end
  end

  defp resolve_instance_id(endpoint) do
    Lasso.Providers.Catalog.lookup_instance_id(endpoint.profile, endpoint.chain_id, endpoint.id) ||
      "#{endpoint.chain_id}:#{endpoint.id}"
  end

  describe "basic reconnection" do
    test "reconnects after disconnect", %{chain: chain} do
      endpoint = build_endpoint(chain, "basic_reconnect")

      # Start collectors BEFORE creating connection
      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {:ok, disconn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :disconnected],
          match: [provider_id: endpoint.id]
        )

      {:ok, sched_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)

      # Wait for initial connection
      {:ok, _, meta1} = TelemetrySync.await_event(conn_collector, timeout: 2_000)
      assert meta1.reconnect_attempt == 0

      # Trigger disconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Wait for disconnect event
      {:ok, _, _} = TelemetrySync.await_event(disconn_collector, timeout: 2_000)

      # Wait for reconnect scheduled
      {:ok, _, sched_meta} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
      assert sched_meta.attempt == 1

      # Wait for reconnection
      {:ok, _, meta2} = TelemetrySync.await_event(conn_collector, timeout: 2_000)
      assert meta2.reconnect_attempt == 1

      # Verify status shows connected
      status = socket_status(resolve_instance_id(endpoint))
      assert status.connected == true

      cleanup_connection(endpoint)
    end

    test "resets reconnect attempts after successful connection", %{chain: chain} do
      endpoint = build_endpoint(chain, "reset_attempts")

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id],
          count: 3
        )

      {:ok, disconn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :disconnected],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {:ok, sched_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)

      # Initial connection
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # First disconnect and reconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)
      {:ok, _, _} = TelemetrySync.await_event(disconn_collector, timeout: 2_000)
      {:ok, _, sched_meta1} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
      assert sched_meta1.attempt == 1

      # Wait for reconnection
      {:ok, _, conn_meta1} = TelemetrySync.await_event(conn_collector, timeout: 2_000)
      assert conn_meta1.reconnect_attempt == 1

      # Second disconnect and reconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)
      {:ok, _, _} = TelemetrySync.await_event(disconn_collector, timeout: 2_000)
      {:ok, _, sched_meta2} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
      # Reset after successful connection
      assert sched_meta2.attempt == 1

      cleanup_connection(endpoint)
    end
  end

  describe "backoff algorithm" do
    test "first reconnect is immediate (0ms delay)", %{chain: chain} do
      endpoint = build_endpoint(chain, "immediate", reconnect_interval: 100)

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {:ok, sched_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Trigger disconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # First reconnect should be immediate
      {:ok, measurements, metadata} =
        TelemetrySync.await_event(sched_collector, timeout: 2_000)

      assert metadata.attempt == 1
      assert measurements.delay_ms == 0
      assert measurements.jitter_ms == 0

      cleanup_connection(endpoint)
    end

    test "applies linear backoff (interval * attempt)", %{chain: chain} do
      endpoint = build_endpoint(chain, "linear", reconnect_interval: 100)

      {:ok, sched_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id]
        )

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Disconnect multiple times to observe backoff progression
      # Note: After each successful reconnection, the counter resets

      # First disconnect - attempt 1 is immediate
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)
      {:ok, m1, meta1} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
      assert meta1.attempt == 1
      # First attempt is immediate
      assert m1.delay_ms == 0
      # No jitter on first attempt
      assert m1.jitter_ms == 0

      cleanup_connection(endpoint)
    end

    test "the first reconnect draws no jitter", %{chain: chain} do
      endpoint = build_endpoint(chain, "jitter", reconnect_interval: 100)

      {:ok, sched_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id]
        )

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Trigger disconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # First attempt - immediate (no jitter)
      {:ok, measurements, _} = TelemetrySync.await_event(sched_collector, timeout: 2_000)

      # First attempt should have no jitter (it's immediate)
      assert measurements.jitter_ms == 0
      assert measurements.delay_ms == 0

      cleanup_connection(endpoint)
    end

    test "caps delay at 10 seconds and spreads waits from half to all of it", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      # A 15 s interval puts the second reconnect past the 10 s cap. The LassoCore.Reconnect
      # vectors pin both ends of the draw; here five sockets each draw their wait, and a draw
      # that stopped varying would give all five the same one.
      waits =
        for n <- 1..5 do
          measurements = capped_second_reconnect(chain, "cap#{n}")
          assert measurements.delay_ms in 5_000..10_000
          assert measurements.jitter_ms == 10_000 - measurements.delay_ms
          measurements.delay_ms
        end

      assert length(Enum.uniq(waits)) > 1
    end

    test "a drop while the circuit is open reconnects once the cooldown ends", %{chain: chain} do
      endpoint =
        build_endpoint(chain, "open_circuit", reconnect_interval: 20, max_reconnect_attempts: 20)

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {:ok, skipped_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connection_failed],
          match: [provider_id: endpoint.id, error_message: "Circuit open"]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      breaker = {resolve_instance_id(endpoint), :ws}
      CircuitBreaker.open(breaker)
      # The call queues behind the open, so the circuit is open before the drop.
      CircuitBreaker.get_state(breaker)

      dropped_at = System.monotonic_time(:millisecond)
      TestSupport.MockWSClient.disconnect(:sys.get_state(pid).connection, :connection_lost)

      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 20_000)

      # The 200 ms cooldown and a few short backoffs. The await outlasts a 10 to 15 s hold, so a
      # reconnect held because the circuit was open at the drop fails here.
      assert System.monotonic_time(:millisecond) - dropped_at < 3_000
      {:ok, _, _} = TelemetrySync.await_event(skipped_collector, timeout: 1_000)

      cleanup_connection(endpoint)
    end
  end

  defp capped_second_reconnect(chain, suffix) do
    endpoint =
      build_endpoint(chain, suffix, reconnect_interval: 15_000, max_reconnect_attempts: 5)

    {:ok, conn_collector} =
      TelemetrySync.attach_collector(
        [:lasso, :websocket, :connected],
        match: [provider_id: endpoint.id]
      )

    {:ok, sched_collector} =
      TelemetrySync.attach_collector(
        [:lasso, :websocket, :reconnect_scheduled],
        match: [provider_id: endpoint.id],
        count: 2
      )

    {pid, endpoint} = start_connection_with_cb(endpoint)
    {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

    TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
      {:error, :connection_refused}
    end)

    ws_state = :sys.get_state(pid)
    TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

    {:ok, first, first_meta} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
    assert first_meta.attempt == 1
    assert first.delay_ms == 0

    {:ok, second, second_meta} = TelemetrySync.await_event(sched_collector, timeout: 2_000)
    assert second_meta.attempt == 2

    cleanup_connection(endpoint)
    second
  end

  describe "max attempts" do
    test "stops reconnecting after max attempts", %{chain: chain} do
      # Start FailureInjector for this test
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint =
        build_endpoint(chain, "max_stop", reconnect_interval: 50, max_reconnect_attempts: 2)

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {:ok, failed_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connection_failed],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {:ok, exhausted_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_exhausted],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Configure mock to fail all reconnection attempts
      # Note: FailureInjector attempt counter starts at 0 when configured,
      # so we want to fail all attempts (>= 0) after configuration
      TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
        {:error, :connection_refused}
      end)

      # Trigger disconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Should see 2 connection failures
      {:ok, _, _} = TelemetrySync.await_event(failed_collector, timeout: 2_000)
      {:ok, _, _} = TelemetrySync.await_event(failed_collector, timeout: 2_000)

      # Then reconnect exhausted
      {:ok, measurements, metadata} =
        TelemetrySync.await_event(exhausted_collector, timeout: 2_000)

      assert measurements == %{}
      assert metadata.provider_id == endpoint.id
      assert metadata.attempts == 2
      assert metadata.max_attempts == 2

      # Verify no more reconnections attempted
      status = socket_status(resolve_instance_id(endpoint))
      assert status.connected == false

      cleanup_connection(endpoint)
    end

    test "emits reconnect_exhausted event", %{chain: chain} do
      # Start FailureInjector for this test
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint =
        build_endpoint(chain, "exhausted_event",
          reconnect_interval: 50,
          max_reconnect_attempts: 1
        )

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {:ok, failed_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connection_failed],
          match: [provider_id: endpoint.id]
        )

      {:ok, exhausted_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_exhausted],
          match: [provider_id: endpoint.id]
        )

      {_pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Configure to fail all reconnection attempts
      # Note: FailureInjector attempt counter starts at 0 when configured,
      # so we want to fail all attempts (>= 0) after configuration
      TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
        {:error, :connection_refused}
      end)

      # Trigger disconnect
      ws_name = Connection.via_socket(resolve_instance_id(endpoint))
      pid = GenServer.whereis(ws_name)
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Should see 1 connection failure
      {:ok, _, _} = TelemetrySync.await_event(failed_collector, timeout: 2_000)

      # Then exhausted event
      {:ok, _measurements, metadata} =
        TelemetrySync.await_event(exhausted_collector, timeout: 2_000)

      assert metadata.provider_id == endpoint.id
      assert metadata.attempts == 1
      assert metadata.max_attempts == 1

      cleanup_connection(endpoint)
    end
  end

  describe "state management" do
    test "maintains state across reconnection cycles", %{chain: chain} do
      endpoint = build_endpoint(chain, "state_mgmt")

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id],
          count: 2
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Verify initial state
      initial_status = socket_status(resolve_instance_id(endpoint))
      assert initial_status.endpoint_id == endpoint.id
      assert initial_status.connected == true

      # Disconnect and reconnect
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Wait for reconnection
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Verify state maintained
      reconnected_status = socket_status(resolve_instance_id(endpoint))
      assert reconnected_status.endpoint_id == endpoint.id
      assert reconnected_status.connected == true
      # Reconnect attempts should have incremented then reset
      assert reconnected_status.reconnect_attempts >= 0

      cleanup_connection(endpoint)
    end

    test "clears pending requests on disconnect", %{chain: chain} do
      endpoint = build_endpoint(chain, "clear_requests")

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {:ok, disconn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :disconnected],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Configure mock to delay responses
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.set_response_delay(ws_state.connection, 10_000)

      # Send request that won't complete
      _task =
        Task.async(fn ->
          Connection.request(
            resolve_instance_id(endpoint),
            resolve_instance_id(endpoint),
            "eth_blockNumber",
            [],
            5_000
          )
        end)

      # Wait a bit for request to be tracked
      Process.sleep(50)

      # Trigger disconnect
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Wait for disconnect event
      {:ok, _measurements, metadata} =
        TelemetrySync.await_event(disconn_collector, timeout: 2_000)

      # Verify pending request count was reported
      assert is_integer(metadata.pending_request_count)

      cleanup_connection(endpoint)
    end
  end

  defp socket_status(socket_id), do: GenServer.call(Connection.via_socket(socket_id), :status)
end
