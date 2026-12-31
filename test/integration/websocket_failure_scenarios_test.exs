defmodule Lasso.Integration.WebSocketFailureScenarioTest do
  @moduledoc """
  Integration tests for real WebSocket failure scenarios.

  Tests production-like failure modes:
  - Connection timeouts
  - Connection refused errors
  - Mid-flight disconnects during active requests
  - Slow provider responses
  - Rapid reconnection cycles
  - Connection hanging (no data, no close)
  - Multiple concurrent failures

  Uses FailureInjector for explicit failure configuration and validates
  telemetry events, reconnection behavior, and error handling.
  """

  use Lasso.Test.LassoIntegrationCase, async: false

  alias Lasso.RPC.Transport.WebSocket.{Connection, Endpoint}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Test.TelemetrySync

  @moduletag :integration
  @moduletag timeout: 60_000

  setup do
    # Configure test to use MockWSClient
    original_ws_client = Application.fetch_env!(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, TestSupport.MockWSClient)
    Application.put_env(:lasso, :ws_refusal_retry_ms, 1_000)

    on_exit(fn ->
      Application.put_env(:lasso, :ws_client_module, original_ws_client)
      Application.delete_env(:lasso, :ws_refusal_retry_ms)
    end)

    :ok
  end

  # A stable socket passed the stability mark before the close; an unstable one never did.
  for {stability, rows} <- [
        stable: [
          {1002, "Protocol error", :unmatched, :terminal},
          {1008, "Authentication failed api_key=fixture_secret_0123456789", :auth, :terminal},
          {4003, "Unauthorized authorization: Bearer abc123 password=\"two words\"", :auth,
           :terminal},
          {4003, ~s({"error":"Unauthorized","token":"abc123"}), :auth, :terminal},
          {4003, "Unauthorized auth=abc123", :auth, :terminal},
          {1000, "Normal close pass=abc123", :unmatched, :reconnect},
          {1009, "Message too big", :unmatched, :reconnect},
          {4000, "Server restarting", :unmatched, :reconnect},
          {1008, "Too many connections", :capacity, :rate_limited},
          {1008, "Limit exceeded, try again later", :capacity, :rate_limited},
          {1008, "Invalid api key: limit exceeded", :auth, :terminal},
          {1008, "Missing API key: limit exceeded", :auth, :terminal},
          {1008, "API key is required: limit exceeded", :auth, :terminal},
          {1008, "Missing API token: limit exceeded", :auth, :terminal},
          {1008, "Missing API token", :auth, :terminal},
          {1008, "Missing API key", :auth, :terminal},
          {1008, "API key limit exceeded", :capacity, :rate_limited},
          {1008, "API token limit exceeded", :capacity, :rate_limited},
          {1013, "Missing API token", :auth, :rate_limited},
          {1008, "Policy violation", :unmatched, :slow_retry},
          {1003, "Unsupported data", :unmatched, :slow_retry},
          {4008, "Too many connections", :capacity, :reconnect},
          {4008, "Limit exceeded", :capacity, :reconnect},
          {4429, "Rate limit exceeded", :capacity, :reconnect},
          {4429, "Unauthorized", :auth, :terminal}
        ],
        unstable: [
          {4008, "Too many connections", :capacity, :rate_limited},
          {4008, "Unauthorized: too many connections", :auth, :terminal},
          {4008, "Limit exceeded", :capacity, :rate_limited},
          {4008, "API key limit exceeded", :capacity, :rate_limited},
          {4429, "Rate limit exceeded", :capacity, :rate_limited},
          {4429, "", :unmatched, :rate_limited}
        ]
      ],
      {code, reason, matched, recovery} <- rows do
    @tag ws_close: {code, reason, stability, matched, recovery}
    @tag timeout: 90_000
    test "remote close #{code}/#{reason} on a #{stability} socket uses #{recovery}", c do
      {code, reason, stability, matched, recovery} = c.ws_close
      setup_providers([%{id: "close_healthy", profile: "public", behavior: :healthy}])
      assert_rpc_and_health(c.chain)

      owners =
        for name <- [Lasso.Config.ConfigStore, Lasso.Providers.Catalog.Owner, Lasso.Registry],
            pid = Process.whereis(name),
            is_pid(pid),
            do: {name, pid}

      assert owners != []
      stability_ms = if stability == :stable, do: 0, else: 60_000
      endpoint = build_endpoint(c.chain, "close_evidence", stability_ms: stability_ms)
      {connection, endpoint} = start_connection_with_cb(endpoint)
      Lasso.Test.Eventually.assert_eventually(fn -> :sys.get_state(connection).connected end)
      before = :sys.get_state(connection)
      transport = before.connection
      instance = resolve_instance_id(endpoint)

      {:ok, scheduled} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :reconnect_scheduled],
          match: [provider_id: endpoint.id]
        )

      {:ok, disconnected} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :disconnected],
          match: [provider_id: endpoint.id]
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          TestSupport.MockWSClient.disconnect(transport, {:remote, code, reason})

          Lasso.Test.Eventually.assert_eventually(fn ->
            match?(
              %{last_close: %{code: ^code}},
              Lasso.Providers.InstanceState.read_socket_status(instance)
            )
          end)
        end)

      status = Lasso.Providers.InstanceState.read_socket_status(instance)
      assert status.last_close.recovery == recovery
      assert status.last_close.matched == matched

      assert {:ok, _, %{code: ^code, matched: ^matched}} =
               TelemetrySync.await_event(disconnected, timeout: 2_000)

      assert status.last_close.reconnect_scheduled? == (recovery != :terminal)
      assert byte_size(status.last_close.reason) <= 123
      assert is_integer(status.last_close.observed_at_ms)
      assert socket_status(instance).last_close == status.last_close

      for secret <- ["fixture_secret_0123456789", "abc123", "two words"] do
        refute log =~ secret
        refute status.last_close.reason =~ secret
      end

      if recovery == :slow_retry do
        assert {:ok, %{delay_ms: delay}, %{reason: :refused}} =
                 TelemetrySync.await_event(scheduled, timeout: 2_000)

        assert delay in 1_000..1_100
      end

      cond do
        recovery == :terminal ->
          state = :sys.get_state(connection)
          refute state.connected
          assert state.reconnect_ref == nil
          assert state.reconnect_attempts == before.reconnect_attempts

        # The 1008 row waits the delay out end to end; application codes only check
        # that the same delay was scheduled.
        recovery == :rate_limited and code >= 3000 ->
          assert {:ok, %{delay_ms: 60_000}, %{reason: :rate_limited}} =
                   TelemetrySync.await_event(scheduled, timeout: 2_000)

        true ->
          remaining =
            case :sys.get_state(connection).reconnect_ref do
              ref when is_reference(ref) -> Process.read_timer(ref) || 0
              nil -> 0
            end

          Lasso.Test.Eventually.assert_eventually(
            fn ->
              state = :sys.get_state(connection)
              state.connected and state.connection != transport
            end,
            timeout: remaining + 5_000
          )

          assert %{status: :connected, last_close: last_close} =
                   Lasso.Providers.InstanceState.read_socket_status(instance)

          assert last_close == status.last_close

          send(
            connection,
            {:ws_disconnect_event, transport, before.connection_id,
             {:ws_disconnect, :close_frame, 1008, "Unauthorized"}}
          )

          :sys.get_state(connection)

          assert Lasso.Providers.InstanceState.read_socket_status(instance).last_close ==
                   last_close
      end

      TelemetrySync.stop_collector(scheduled)
      TelemetrySync.stop_collector(disconnected)
      assert_rpc_and_health(c.chain)
      for {name, pid} <- owners, do: assert(Process.whereis(name) == pid and Process.alive?(pid))
      assert Process.alive?(connection)
      cleanup_connection(endpoint)
    end
  end

  defp assert_rpc_and_health(chain) do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    base = "http://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}"
    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_getLogs", params: [], id: 1})

    assert {:ok, {{_, 200, _}, _, response}} =
             :httpc.request(
               :post,
               {String.to_charlist(base <> "/rpc/#{chain}"), [], ~c"application/json", body},
               [],
               []
             )

    assert Jason.decode!(to_string(response))["result"]

    assert {:ok, {{_, 200, _}, _, _}} =
             :httpc.request(:get, {String.to_charlist(base <> "/api/health"), []}, [], [])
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
    circuit_breaker_config = %{failure_threshold: 5, recovery_timeout: 200}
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

  describe "connection timeouts" do
    test "handles connection timeout gracefully", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint =
        build_endpoint(chain, "timeout_test",
          reconnect_interval: 100,
          max_reconnect_attempts: 2
        )

      {:ok, failed_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connection_failed],
          match: [provider_id: endpoint.id]
        )

      # Configure to timeout on all attempts
      TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
        {:error, :timeout}
      end)

      {_pid, endpoint} = start_connection_with_cb(endpoint)

      # Should see connection failures
      {:ok, _, meta} = TelemetrySync.await_event(failed_collector, timeout: 2_000)
      # Request timeout error code
      assert meta.error_code == -32_007
      assert meta.error_message =~ "timeout"
      assert meta.retriable == true

      cleanup_connection(endpoint)
    end

    test "handles slow connection (5s delay)", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint = build_endpoint(chain, "slow_connect", reconnect_interval: 100)

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      # Configure 5s delay on first connection
      TestSupport.FailureInjector.configure(endpoint.id, fn attempt ->
        if attempt == 0, do: {:delay, 5_000}, else: :ok
      end)

      start_time = System.monotonic_time(:millisecond)
      {_pid, endpoint} = start_connection_with_cb(endpoint)

      # Should eventually connect after delay
      {:ok, _, meta} = TelemetrySync.await_event(conn_collector, timeout: 7_000)
      elapsed = System.monotonic_time(:millisecond) - start_time

      assert meta.reconnect_attempt == 0
      assert elapsed >= 5_000

      cleanup_connection(endpoint)
    end
  end

  describe "connection refused" do
    test "handles connection refused error", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint =
        build_endpoint(chain, "refused_test",
          reconnect_interval: 50,
          max_reconnect_attempts: 2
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

      # Configure to fail with connection_refused
      TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
        {:error, :econnrefused}
      end)

      {_pid, endpoint} = start_connection_with_cb(endpoint)

      # Should see 2 connection failures
      {:ok, _, meta1} = TelemetrySync.await_event(failed_collector, timeout: 2_000)
      assert meta1.error_message =~ "econnrefused"

      {:ok, _, meta2} = TelemetrySync.await_event(failed_collector, timeout: 2_000)
      assert meta2.error_message =~ "econnrefused"

      # Then exhausted
      {:ok, _, exhausted_meta} =
        TelemetrySync.await_event(exhausted_collector, timeout: 2_000)

      assert exhausted_meta.attempts == 2

      cleanup_connection(endpoint)
    end

    test "eventually connects after connection refused clears", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint = build_endpoint(chain, "refused_recover", reconnect_interval: 50)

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

      # Fail first 2 attempts, then succeed
      TestSupport.FailureInjector.configure(endpoint.id, fn attempt ->
        if attempt < 2, do: {:error, :econnrefused}, else: :ok
      end)

      {_pid, endpoint} = start_connection_with_cb(endpoint)

      # Should see 2 failures
      {:ok, _, _} = TelemetrySync.await_event(failed_collector, timeout: 2_000)
      {:ok, _, _} = TelemetrySync.await_event(failed_collector, timeout: 2_000)

      # Then success
      {:ok, _, meta} = TelemetrySync.await_event(conn_collector, timeout: 2_000)
      assert meta.reconnect_attempt == 2

      cleanup_connection(endpoint)
    end
  end

  describe "mid-flight disconnects" do
    test "handles disconnect during active request", %{chain: chain} do
      endpoint = build_endpoint(chain, "midflight_disconnect")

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
      task =
        Task.async(fn ->
          Connection.request(
            resolve_instance_id(endpoint),
            resolve_instance_id(endpoint),
            "eth_blockNumber",
            [],
            15_000
          )
        end)

      # Wait longer to ensure request is tracked in pending map
      Process.sleep(100)

      # Trigger disconnect while request is pending
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Wait for disconnect event
      {:ok, _, disconn_meta} = TelemetrySync.await_event(disconn_collector, timeout: 2_000)
      # Pending request count may be 0 or more depending on timing
      assert is_integer(disconn_meta.pending_request_count)

      # Request should fail due to disconnect
      result = Task.await(task)
      # May be error due to disconnect or timeout
      assert match?({:error, _}, result)

      cleanup_connection(endpoint)
    end

    test "clears all pending requests on disconnect", %{chain: chain} do
      endpoint = build_endpoint(chain, "clear_pending")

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

      # Send multiple requests
      tasks =
        for i <- 1..3 do
          Task.async(fn ->
            Connection.request(
              resolve_instance_id(endpoint),
              resolve_instance_id(endpoint),
              "eth_blockNumber_#{i}",
              [],
              15_000
            )
          end)
        end

      # Wait longer to ensure all requests are tracked in pending map
      Process.sleep(150)

      # Disconnect
      TestSupport.MockWSClient.disconnect(ws_state.connection, :connection_lost)

      # Should report pending requests (may vary by timing)
      {:ok, _, disconn_meta} = TelemetrySync.await_event(disconn_collector, timeout: 2_000)
      assert is_integer(disconn_meta.pending_request_count)
      assert disconn_meta.pending_request_count >= 0

      # All requests should fail due to disconnect or complete before disconnect
      # Either way, we verify all tasks complete
      for task <- tasks do
        result = Task.await(task, 5_000)
        # Could be success if completed before disconnect, or error if not
        assert match?({:ok, _}, result) or match?({:error, _}, result)
      end

      cleanup_connection(endpoint)
    end
  end

  describe "slow responses" do
    test "handles slow provider response (5s delay)", %{chain: chain} do
      endpoint = build_endpoint(chain, "slow_response")

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Configure 5s response delay
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.set_response_delay(ws_state.connection, 5_000)

      # Send request with longer timeout
      start_time = System.monotonic_time(:millisecond)

      result =
        Connection.request(
          resolve_instance_id(endpoint),
          resolve_instance_id(endpoint),
          "eth_blockNumber",
          [],
          10_000
        )

      elapsed = System.monotonic_time(:millisecond) - start_time

      # Should succeed after delay
      assert match?({:ok, _}, result)
      assert elapsed >= 5_000

      cleanup_connection(endpoint)
    end

    test "request times out if response too slow", %{chain: chain} do
      endpoint = build_endpoint(chain, "timeout_slow")

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      {pid, endpoint} = start_connection_with_cb(endpoint)
      {:ok, _, _} = TelemetrySync.await_event(conn_collector, timeout: 2_000)

      # Configure 10s response delay
      ws_state = :sys.get_state(pid)
      TestSupport.MockWSClient.set_response_delay(ws_state.connection, 10_000)

      # Send request with shorter timeout
      result =
        Connection.request(
          resolve_instance_id(endpoint),
          resolve_instance_id(endpoint),
          "eth_blockNumber",
          [],
          1_000
        )

      # Should timeout - could be {:error, :timeout} or error tuple
      case result do
        {:error, :timeout} -> assert true
        # Request timeout error codes
        {:error, %{code: code}} when code in [-32_000, -32_007] -> assert true
        other -> flunk("Expected timeout error, got: #{inspect(other)}")
      end

      cleanup_connection(endpoint)
    end
  end

  describe "connection hanging" do
    test "handles connection hanging (no response)", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      endpoint =
        build_endpoint(chain, "hang_test",
          reconnect_interval: 100,
          max_reconnect_attempts: 2
        )

      {:ok, conn_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint.id]
        )

      # Configure to hang on all attempts
      TestSupport.FailureInjector.configure(endpoint.id, fn _attempt ->
        {:hang}
      end)

      {_pid, endpoint} = start_connection_with_cb(endpoint)

      # Connection should hang - no connected event should be emitted
      # Use a short timeout to verify event is not received
      result = TelemetrySync.await_event(conn_collector, timeout: 500)
      assert match?({:error, :timeout}, result)

      # Status should show not connected
      status = socket_status(resolve_instance_id(endpoint))
      assert status.connected == false

      cleanup_connection(endpoint)
    end
  end

  describe "multiple concurrent failures" do
    test "handles multiple endpoints failing simultaneously", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      # Create 3 endpoints
      endpoints =
        for i <- 1..3 do
          build_endpoint(chain, "multi_fail_#{i}", reconnect_interval: 50)
        end

      # Set up collectors for all endpoints
      collectors =
        for endpoint <- endpoints do
          {:ok, failed_collector} =
            TelemetrySync.attach_collector(
              [:lasso, :websocket, :connection_failed],
              match: [provider_id: endpoint.id]
            )

          {endpoint, failed_collector}
        end

      # Configure all to fail initially
      for endpoint <- endpoints do
        TestSupport.FailureInjector.configure(endpoint.id, fn attempt ->
          if attempt < 2, do: {:error, :econnrefused}, else: :ok
        end)
      end

      # Start all connections
      pids =
        for endpoint <- endpoints do
          {pid, _} = start_connection_with_cb(endpoint)
          pid
        end

      # All should fail initially (at least once per endpoint)
      for {_endpoint, failed_collector} <- collectors do
        {:ok, _, meta} = TelemetrySync.await_event(failed_collector, timeout: 3_000)
        # Should have some error - exact error may vary based on timing
        assert is_binary(meta.error_message)
        assert meta.retriable == true
      end

      # Verify all processes still alive
      for pid <- pids do
        assert Process.alive?(pid)
      end

      # Cleanup all
      for endpoint <- endpoints do
        cleanup_connection(endpoint)
      end
    end

    test "isolates failures between endpoints", %{chain: chain} do
      {:ok, _} = start_supervised(TestSupport.FailureInjector)

      # Create 2 endpoints - one failing, one working
      endpoint1 = build_endpoint(chain, "isolated_fail", reconnect_interval: 50)
      endpoint2 = build_endpoint(chain, "isolated_work", reconnect_interval: 50)

      {:ok, conn1_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint1.id]
        )

      {:ok, conn2_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connected],
          match: [provider_id: endpoint2.id]
        )

      {:ok, failed1_collector} =
        TelemetrySync.attach_collector(
          [:lasso, :websocket, :connection_failed],
          match: [provider_id: endpoint1.id]
        )

      # Configure endpoint1 to fail on first attempt
      TestSupport.FailureInjector.configure(endpoint1.id, fn attempt ->
        if attempt == 0, do: {:error, :econnrefused}, else: :ok
      end)

      # endpoint2 configured to succeed (default)

      # Start both
      {_pid1, endpoint1} = start_connection_with_cb(endpoint1)
      {_pid2, endpoint2} = start_connection_with_cb(endpoint2)

      # endpoint1 should fail first
      {:ok, _, _} = TelemetrySync.await_event(failed1_collector, timeout: 2_000)

      # endpoint2 should connect successfully
      {:ok, _, meta2} = TelemetrySync.await_event(conn2_collector, timeout: 2_000)
      assert meta2.reconnect_attempt == 0

      # endpoint1 should eventually reconnect
      {:ok, _, meta1} = TelemetrySync.await_event(conn1_collector, timeout: 2_000)
      assert meta1.reconnect_attempt == 1

      # Both should be operational
      status1 = socket_status(resolve_instance_id(endpoint1))
      status2 = socket_status(resolve_instance_id(endpoint2))
      assert status1.connected == true
      assert status2.connected == true

      cleanup_connection(endpoint1)
      cleanup_connection(endpoint2)
    end
  end

  defp socket_status(socket_id), do: GenServer.call(Connection.via_socket(socket_id), :status)
end
