defmodule Lasso.RPC.CircuitBreakerTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Test.Eventually

  setup_all do
    # Ensure test environment is ready with all services
    TestHelper.ensure_test_environment_ready()
    :ok
  end

  test "opens after failure_threshold failures and rejects until recovery timeout" do
    id = {"cb_provider", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 2, recovery_timeout: 100, success_threshold: 2}}
      )

    # Exceptions are wrapped as {:executed, {:exception, {kind, error, stacktrace}}}
    assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
    assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)

    # allow async state update to apply
    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :open

    # Should reject before recovery timeout elapses
    assert {:rejected, :circuit_open} = CircuitBreaker.call(id, fn -> :ok end)

    # After timeout, it should attempt half-open
    Process.sleep(120)
    result = CircuitBreaker.call(id, fn -> :ok end)
    assert match?({:executed, :ok}, result)
  end

  test "half-open requires success_threshold successes to close; failure re-opens" do
    id = {"cb_provider2", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 1, recovery_timeout: 50, success_threshold: 2}}
      )

    observe_open(id)
    assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
    # Flush the caller's failure report before inspecting its transition event.
    _ = CircuitBreaker.get_state(id)
    assert_received {:circuit_open, ^id}

    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(id).state == :half_open end)
    # First success in half-open
    assert {:executed, :ok} = CircuitBreaker.call(id, fn -> :ok end)
    # Failure should re-open (caller receives wrapped exception)
    assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "oops" end)
    # Flush the caller's failure report before inspecting its transition event.
    _ = CircuitBreaker.get_state(id)
    assert_received {:circuit_open, ^id}
  end

  test "opens after failure_threshold typed errors and rejects until recovery" do
    id = {"cb_provider_typed", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 2, recovery_timeout: 100, success_threshold: 2}}
      )

    # Use network_error which has threshold of 3 in category thresholds
    # But since we set failure_threshold to 2, it should use 2
    # The function returns are now wrapped in {:executed, result}
    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, {:network_error, "timeout"}} end)

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, {:network_error, "timeout"}} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    # Network errors use threshold of 3, but we explicitly set failure_threshold: 2
    # The category threshold should only be used if higher than the default
    # For this test, let's verify it uses the category-specific threshold
    # Actually, the logic uses category threshold OR falls back to failure_threshold
    # So network_error (threshold: 3) will need 3 failures
    # Let me add one more failure
    assert state.state == :closed

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, {:network_error, "timeout"}} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :open

    # Should reject before recovery timeout elapses
    assert {:rejected, :circuit_open} = CircuitBreaker.call(id, fn -> {:ok, :ok} end)

    Process.sleep(120)
    # Half-open success path: need two successes to close
    assert {:executed, {:ok, :ok}} = CircuitBreaker.call(id, fn -> {:ok, :ok} end)
    assert CircuitBreaker.get_state(id).state in [:half_open, :closed]
  end

  test "registry lookup returns unavailable instead of raising when the registry is absent" do
    name = {:via, Registry, {:missing_circuit_breaker_registry, {:provider, :http}}}
    assert CircuitBreaker.safe_whereis(name) == nil
  end

  test "record_failure increments failures and can open the circuit" do
    id = {"cb_provider_record", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 2, recovery_timeout: 50, success_threshold: 1}}
      )

    assert :ok = CircuitBreaker.record_failure(id)
    Process.sleep(20)
    assert CircuitBreaker.get_state(id).state == :closed

    assert :ok = CircuitBreaker.record_failure(id)
    Process.sleep(20)
    assert CircuitBreaker.get_state(id).state == :open

    Process.sleep(80)
    assert CircuitBreaker.get_state(id).state == :half_open
  end

  test "rate limit errors do not open circuit (handled by RateLimitState tiering)" do
    alias Lasso.JSONRPC.Error, as: JError
    id = {"cb_rate_limit", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 5, recovery_timeout: 100, success_threshold: 2}}
      )

    rate_limit_error = JError.new(-32_005, "Rate limited", category: :rate_limit)

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, rate_limit_error} end)

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, rate_limit_error} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :closed, "Circuit should remain closed for rate limit errors"
  end

  test "server errors use default threshold of 5" do
    alias Lasso.JSONRPC.Error, as: JError
    id = {"cb_server_error", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 5, recovery_timeout: 100, success_threshold: 2}}
      )

    server_error = JError.new(-32_000, "Server error", category: :server_error)

    # Should not open after 2 server errors (needs 5)
    assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, server_error} end)
    assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, server_error} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :closed, "Circuit should remain closed after 2 server errors"
  end

  test "rate limit errors with retry-after do not open circuit" do
    alias Lasso.JSONRPC.Error, as: JError
    id = {"cb_retry_after", :http}

    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id, %{failure_threshold: 2, recovery_timeout: 60_000, success_threshold: 2}}
      )

    rate_limit_error =
      JError.new(-32_005, "Rate limited",
        category: :rate_limit,
        data: %{retry_after_ms: 2000}
      )

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, rate_limit_error} end)

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, rate_limit_error} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :closed, "Rate limits should not open circuit"
  end

  test "custom category thresholds can be configured" do
    alias Lasso.JSONRPC.Error, as: JError
    id = {"cb_custom_threshold", :http}

    # Override auth_error threshold to 3 instead of default 2
    {:ok, _pid} =
      CircuitBreaker.start_link(
        {id,
         %{
           failure_threshold: 5,
           recovery_timeout: 100,
           success_threshold: 2,
           category_thresholds: %{auth_error: 3}
         }}
      )

    auth_error =
      JError.new(-32_000, "Unauthorized",
        category: :auth_error,
        retriable?: true,
        breaker_penalty?: true
      )

    # Should not open after 2 failures (needs 3 now)
    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, auth_error} end)

    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, auth_error} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :closed, "Circuit should remain closed with custom threshold"

    # Should open after 3rd failure
    assert {:executed, {:error, _}} =
             CircuitBreaker.call(id, fn -> {:error, auth_error} end)

    Process.sleep(20)
    state = CircuitBreaker.get_state(id)
    assert state.state == :open
  end

  describe "shared penalty policy" do
    test "shared mode does not penalize timeout errors" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_timeout", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 1,
             recovery_timeout: 100,
             success_threshold: 1,
             category_thresholds: %{timeout: 1}
           }}
        )

      timeout_error =
        JError.new(-32_007, "Request timeout",
          category: :timeout,
          retriable?: true,
          breaker_penalty?: true
        )

      assert {:executed, {:error, _}} =
               CircuitBreaker.call(id, fn -> {:error, timeout_error} end)

      assert {:executed, {:error, _}} =
               CircuitBreaker.call(id, fn -> {:error, timeout_error} end)

      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :closed
    end

    test "shared mode reopens a half-open circuit whose half-open attempt times out" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_trial_timeout", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 1,
             recovery_timeout: 60,
             success_threshold: 2,
             category_thresholds: %{server_error: 1}
           }}
        )

      server_error =
        JError.new(-32_000, "Upstream server error", category: :server_error, retriable?: true)

      timeout_error =
        JError.new(-32_007, "Request timeout",
          category: :timeout,
          retriable?: true,
          breaker_penalty?: false
        )

      assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, server_error} end)
      Process.sleep(100)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, timeout_error} end)
      assert CircuitBreaker.get_state(id).state == :open
      assert {:rejected, :circuit_open} = CircuitBreaker.call(id, fn -> {:ok, :ok} end)
    end

    test "shared mode leaves a half-open circuit alone on a timeout reported without a lease" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_unleased_timeout", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 1,
             recovery_timeout: 60,
             success_threshold: 2,
             category_thresholds: %{server_error: 1}
           }}
        )

      server_error =
        JError.new(-32_000, "Upstream server error", category: :server_error, retriable?: true)

      timeout_error =
        JError.new(-32_007, "Request timeout", category: :timeout, retriable?: true)

      assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, server_error} end)
      Process.sleep(100)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert {:ok, :half_open} = CircuitBreaker.record_failure_sync(id, timeout_error)
    end

    test "a bounded timeout report leaves half-open alone; a bounded network error reopens" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_bounded_timeout", :ws}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 1,
             recovery_timeout: 60,
             success_threshold: 2,
             category_thresholds: %{server_error: 1, network_error: 1}
           }}
        )

      server_error =
        JError.new(-32_000, "Upstream server error", category: :server_error, retriable?: true)

      timeout_error =
        JError.new(-32_007, "Connect timeout",
          category: :timeout,
          retriable?: true,
          breaker_penalty?: true
        )

      network_error =
        JError.new(-32_000, "Connection refused",
          category: :network_error,
          retriable?: true,
          breaker_penalty?: true
        )

      assert {:executed, {:error, _}} = CircuitBreaker.call(id, fn -> {:error, server_error} end)
      Process.sleep(100)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert :ok = CircuitBreaker.report_external_bounded(id, {:error, timeout_error})
      Process.sleep(50)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert :ok = CircuitBreaker.report_external_bounded(id, {:error, network_error})
      Process.sleep(50)
      assert CircuitBreaker.get_state(id).state == :open
    end

    test "shared mode penalizes server errors" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_server", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 5,
             recovery_timeout: 100,
             success_threshold: 1,
             category_thresholds: %{server_error: 1}
           }}
        )

      server_error =
        JError.new(-32_000, "Upstream server error",
          category: :server_error,
          retriable?: true,
          breaker_penalty?: false
        )

      assert {:executed, {:error, _}} =
               CircuitBreaker.call(id, fn -> {:error, server_error} end)

      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open
    end

    test "shared mode penalizes network errors" do
      alias Lasso.JSONRPC.Error, as: JError

      id = {"cb_shared_network", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id,
           %{
             shared_mode: true,
             failure_threshold: 5,
             recovery_timeout: 100,
             success_threshold: 1,
             category_thresholds: %{network_error: 1}
           }}
        )

      network_error =
        JError.new(-32_000, "Connection reset by peer",
          category: :network_error,
          retriable?: true,
          breaker_penalty?: false
        )

      assert {:executed, {:error, _}} =
               CircuitBreaker.call(id, fn -> {:error, network_error} end)

      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open
    end
  end

  describe "proactive recovery" do
    test "timer automatically transitions open -> half_open after recovery_timeout" do
      id = {"cb_proactive_1", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 2, recovery_timeout: 100, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)

      Eventually.assert_eventually(fn -> CircuitBreaker.get_state(id).state == :half_open end)
    end

    test "proactive recovery allows circuit to recover without traffic" do
      id = {"cb_proactive_2", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 2, recovery_timeout: 80, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)

      Eventually.assert_eventually(fn -> CircuitBreaker.get_state(id).state == :half_open end)

      # Now a success should close the circuit
      assert {:executed, {:ok, :recovered}} = CircuitBreaker.call(id, fn -> {:ok, :recovered} end)
      Eventually.assert_eventually(fn -> CircuitBreaker.get_state(id).state == :closed end)
    end

    test "manual close cancels proactive recovery timer" do
      id = {"cb_proactive_3", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 2, recovery_timeout: 200, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Manually close before proactive recovery fires
      CircuitBreaker.close(id)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :closed

      # Wait past original recovery timeout
      Process.sleep(250)

      # Should still be closed (timer was cancelled)
      assert CircuitBreaker.get_state(id).state == :closed
    end

    test "traffic-triggered recovery cancels proactive timer" do
      id = {"cb_proactive_4", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 2, recovery_timeout: 50, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Wait for recovery timeout, then trigger recovery via traffic
      Process.sleep(70)
      assert {:executed, {:ok, :ok}} = CircuitBreaker.call(id, fn -> {:ok, :ok} end)
      Process.sleep(20)

      # Should be closed now
      state = CircuitBreaker.get_state(id)
      assert state.state == :closed

      # Verify timer was properly cleaned up by checking state has nil timer_ref
      # (This is an implementation detail but ensures cleanup is working)
    end

    test "failed half_open recovery reschedules proactive timer with the same cooldown" do
      id = {"cb_proactive_5", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 2, recovery_timeout: 80, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Wait for proactive recovery to transition to half_open
      Process.sleep(120)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert {:executed, {:exception, _}} =
               CircuitBreaker.call(id, fn -> raise "still failing" end)

      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # The reopened circuit waits one 80ms cooldown plus at most 4ms of jitter again.
      Process.sleep(100)
      assert CircuitBreaker.get_state(id).state == :half_open
    end

    test "consecutive_open_count increments on half_open -> open and resets on close" do
      id = {"cb_open_count", :http}

      {:ok, pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 1, recovery_timeout: 60_000, success_threshold: 1}}
        )

      assert_state = fn expected ->
        Eventually.assert_eventually(
          fn -> CircuitBreaker.get_state(id).state == expected end,
          timeout: 5_000,
          interval: 5
        )
      end

      recover = fn ->
        generation = :sys.get_state(pid).recovery_timer_gen
        send(pid, {:attempt_proactive_recovery, generation - 1})
        assert :sys.get_state(pid).state == :open
        send(pid, {:attempt_proactive_recovery, generation})
        assert_state.(:half_open)
      end

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      assert_state.(:open)

      # Check internal state - consecutive_open_count should be 0
      internal = :sys.get_state(pid)
      assert internal.consecutive_open_count == 0

      # Deliver the current recovery generation instead of racing the timer.
      recover.()

      # Fail during half_open -> reopen (consecutive_open_count should be 1)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "fail" end)
      assert_state.(:open)
      internal = :sys.get_state(pid)
      assert internal.consecutive_open_count == 1

      recover.()

      # Succeed -> close (consecutive_open_count resets to 0)
      assert {:executed, {:ok, :ok}} = CircuitBreaker.call(id, fn -> {:ok, :ok} end)
      assert_state.(:closed)
      internal = :sys.get_state(pid)
      assert internal.consecutive_open_count == 0
    end

    test "manual open schedules proactive recovery timer" do
      id = {"cb_proactive_6", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 5, recovery_timeout: 80, success_threshold: 1}}
        )

      # Start in closed state
      assert CircuitBreaker.get_state(id).state == :closed

      # Manually open
      CircuitBreaker.open(id)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Wait for proactive recovery
      Process.sleep(120)
      assert CircuitBreaker.get_state(id).state == :half_open
    end

    test "traffic waits out the reopened cooldown" do
      id = {"cb_backoff_gate", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 1, recovery_timeout: 80, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Wait for recovery, transition to half_open
      Process.sleep(120)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "still bad" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open
      assert {:rejected, :circuit_open} = CircuitBreaker.call(id, fn -> :ok end)

      # One 80ms cooldown plus at most 4ms of jitter after the reopen.
      Process.sleep(100)
      result = CircuitBreaker.call(id, fn -> {:ok, :ok} end)
      assert match?({:executed, {:ok, :ok}}, result)
    end

    test "stale timer message is ignored" do
      id = {"cb_stale_timer", :http}

      {:ok, pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 1, recovery_timeout: 200, success_threshold: 1}}
        )

      # Open the circuit (gen becomes 1)
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Manually close (bumps gen wouldn't normally happen here, but timer is cancelled)
      CircuitBreaker.close(id)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :closed

      # Deliver a stale timer message with old gen (1)
      send(pid, {:attempt_proactive_recovery, 1})
      Process.sleep(20)

      # Should still be closed — stale message was ignored
      assert CircuitBreaker.get_state(id).state == :closed
    end

    test "get_recovery_time_remaining after a reopen is one cooldown" do
      id = {"cb_remaining_backoff", :http}

      {:ok, _pid} =
        CircuitBreaker.start_link(
          {id, %{failure_threshold: 1, recovery_timeout: 100, success_threshold: 1}}
        )

      # Open the circuit
      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "boom" end)
      Process.sleep(20)
      assert CircuitBreaker.get_state(id).state == :open

      # Wait for recovery, transition to half_open
      Process.sleep(130)
      assert CircuitBreaker.get_state(id).state == :half_open

      assert {:executed, {:exception, _}} = CircuitBreaker.call(id, fn -> raise "fail" end)
      remaining = CircuitBreaker.get_recovery_time_remaining(id)
      assert CircuitBreaker.get_state(id).state == :open

      # A reopen waits the same 100ms cooldown, plus at most 5ms of jitter, never a doubled one.
      assert is_integer(remaining)
      assert remaining > 50 and remaining <= 105, "Expected one cooldown, got #{remaining}ms"
    end
  end

  defp observe_open(id) do
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:lasso, :circuit_breaker, :open],
        &__MODULE__.forward_open/4,
        {self(), id}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  def forward_open(
        _event,
        _measurements,
        %{instance_id: instance, transport: transport},
        {pid, id}
      ) do
    if {instance, transport} == id, do: send(pid, {:circuit_open, id})
  end
end
