defmodule Lasso.Providers.ProbeCoordinatorTest do
  use ExUnit.Case, async: false

  alias Lasso.Testing.ChainHelper
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.{Snapshot, Storage}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{Catalog, ProbeCoordinator}

  @profile "pc_test"
  @chain 98
  @instance_table :lasso_instance_state
  # The HTTP probe permits five seconds to finish, plus scheduler time.
  @http_probe_wait_attempts 120

  setup do
    register_chain(@profile, @chain, [
      %{id: "pc_p1", name: "P1", url: "https://pc-test-1.example.com", priority: 1},
      %{id: "pc_p2", name: "P2", url: "https://pc-test-2.example.com", priority: 2}
    ])

    Catalog.build_from_config()

    on_exit(fn ->
      ChainHelper.remove_chain(@profile, @chain)
      ChainHelper.remove_chain("pc_test_b", @chain)
      clean_instance_state()
      Catalog.build_from_config()
    end)

    :ok
  end

  describe "start_link/1" do
    test "starts and registers via Registry" do
      {:ok, pid} = start_coordinator(@chain)
      assert Process.alive?(pid)
      assert GenServer.whereis(ProbeCoordinator.via_name(@chain)) == pid
    end

    test "loads instances from catalog on init" do
      {:ok, pid} = start_coordinator(@chain)
      state = :sys.get_state(pid)

      instance_ids = Catalog.list_instances_for_chain(@chain)
      assert map_size(state.instances) == length(instance_ids)
      assert state.chain_id == @chain
    end
  end

  describe "tick cycle and probing" do
    test "writes health state to ETS after probe" do
      {:ok, _pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)

      # Wait for at least one tick cycle to fire probes
      Process.sleep(500)

      # At least one instance should have health data written
      has_health =
        Enum.any?(instance_ids, fn id ->
          case :ets.lookup(@instance_table, {:health_probe, id}) do
            [{_, _}] -> true
            [] -> false
          end
        end)

      assert has_health
    end

    test "real probe task updates coordinator backoff state" do
      chain = 97
      profile = "pc_async_path"

      register_chain(profile, chain, [
        %{id: "pc_async_bad", name: "Async Bad", url: "http://127.0.0.1:1", priority: 1}
      ])

      Catalog.build_from_config()
      {:ok, pid} = start_coordinator(chain)

      on_exit(fn ->
        ChainHelper.remove_chain(profile, chain)
        Catalog.build_from_config()
      end)

      [instance_id] = Catalog.list_instances_for_chain(chain)
      before = :sys.get_state(pid).instances[instance_id]
      assert before.consecutive_failures == 0
      assert before.current_backoff_ms == 0

      send(pid, :tick)

      assert_wait_until(fn ->
        current = :sys.get_state(pid).instances[instance_id]
        current.consecutive_failures > 0 and current.current_backoff_ms > 0
      end)
    end
  end

  defmodule ChainIdEndpoint do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      Process.sleep(Keyword.get(opts, :response_delay_ms, 0))
      if notify = opts[:notify], do: send(notify, :probed)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => opts[:result]})
      )
    end
  end

  describe "chain identity probes" do
    test "rejects a readable wrong chain ID on both transports without restoring HTTP" do
      assert_probe_identity("0x61", :degraded, {:error, :chain_identity_rejected})
    end

    for result <- [nil, 97, false, %{}, [], "62", "0x", "0x+62", "0x062", "0xgg"] do
      @probe_result result
      test "fails the probe on #{inspect(result)} without deciding identity" do
        assert_probe_identity(@probe_result, :degraded, :ok)
      end
    end

    test "waits for a slow identity response before asserting rejection" do
      assert_probe_identity("0x61", :degraded, {:error, :chain_identity_rejected},
        response_delay_ms: 1_500
      )
    end

    test "starts an identity probe with fresh health after prior failures" do
      assert_probe_identity("0x61", :degraded, {:error, :chain_identity_rejected},
        response_delay_ms: 1_500,
        prior_probe_failures: 2
      )
    end

    test "accepts the configured chain and preserves independent circuit admission" do
      assert_probe_identity("0x62", :healthy, :ok)
    end
  end

  describe "local probe refusals" do
    test "an instance whose probe admission refused is probed again" do
      chain = 96
      profile = "pc_refusal"
      test_pid = self()
      ref = {:refusal_endpoint, make_ref()}
      handler = {__MODULE__, ref}

      {:ok, _} =
        Plug.Cowboy.http(ChainIdEndpoint, [result: "0x60", notify: test_pid], ref: ref, port: 0)

      port = :ranch.get_port(ref)

      register_chain(profile, chain, [
        %{id: "pc_refused", name: "Refused", url: "http://127.0.0.1:#{port}", priority: 1}
      ])

      Catalog.build_from_config()
      [instance_id] = Catalog.list_instances_for_chain(chain)

      :ok =
        :telemetry.attach(
          handler,
          [:lasso, :upstream_admission, :rejected],
          fn _event, _measurements, metadata, pid ->
            if metadata.upstream_instance_id == instance_id, do: send(pid, :refused)
          end,
          test_pid
        )

      on_exit(fn ->
        :telemetry.detach(handler)
        Plug.Cowboy.shutdown(ref)

        ChainHelper.remove_chain(profile, chain)
        Catalog.build_from_config()
      end)

      leases = fill_upstream_capacity({:http, "127.0.0.1", port})
      {:ok, _pid} = start_coordinator(chain)

      assert_receive :refused, 2_000
      Enum.each(leases, &UpstreamAdmission.release(&1, :test_finished))
      refute_received :probed
      assert_receive :probed, 6_000
    end
  end

  describe "run_probe_request/1" do
    test "converts Finch pool exits into probe errors" do
      reason = {:shutdown, :idle_timeout}

      assert ProbeCoordinator.run_probe_request(fn -> exit(reason) end) ==
               {:error, {:request_exit, reason}}
    end

    test "preserves normal request results" do
      assert ProbeCoordinator.run_probe_request(fn -> {:error, :timeout} end) ==
               {:error, :timeout}
    end
  end

  describe "reload_instances/1" do
    test "picks up new instances after catalog rebuild" do
      {:ok, pid} = start_coordinator(@chain)
      state_before = :sys.get_state(pid)
      count_before = map_size(state_before.instances)
      assert count_before == 2

      # Add a new instance via a second profile with a unique provider URL
      register_chain("pc_test_b", @chain, [
        %{id: "pc_p3", name: "P3", url: "https://pc-test-reload-new.example.com", priority: 1}
      ])

      Catalog.build_from_config()

      # Verify catalog sees the new instance
      catalog_instances = Catalog.list_instances_for_chain(@chain)
      assert length(catalog_instances) == 3

      ProbeCoordinator.reload_instances(@chain)
      Process.sleep(100)

      state_after = :sys.get_state(pid)
      assert map_size(state_after.instances) == 3
    end

    test "preserves backoff state for existing instances on reload" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      # Simulate failure state in the coordinator
      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      modified = %{inst | consecutive_failures: 3, current_backoff_ms: 8_000}
      new_state = %{state | instances: Map.put(state.instances, first_id, modified)}
      :sys.replace_state(pid, fn _ -> new_state end)

      # Reload should preserve the failure state
      ProbeCoordinator.reload_instances(@chain)
      Process.sleep(50)

      reloaded_state = :sys.get_state(pid)
      reloaded_inst = Map.get(reloaded_state.instances, first_id)
      assert reloaded_inst.consecutive_failures == 3
      assert reloaded_inst.current_backoff_ms == 8_000
    end
  end

  describe "backoff behavior" do
    test "successful probe resets failure count" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      # Simulate receiving a success result
      ref = make_ref()
      send(pid, {ref, {first_id, :success}})
      Process.sleep(50)

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.consecutive_failures == 0
      assert inst.current_backoff_ms == 0
    end

    test "failure increments failure count and sets backoff" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      # Simulate receiving a failure result
      ref = make_ref()
      send(pid, {ref, {first_id, {:failure, :timeout}}})
      Process.sleep(50)

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.consecutive_failures == 1
      assert inst.current_backoff_ms > 0
    end

    test "multiple failures increase backoff exponentially" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      # Send multiple failures
      for _ <- 1..4 do
        ref = make_ref()
        send(pid, {ref, {first_id, {:failure, :timeout}}})
        Process.sleep(10)
      end

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.consecutive_failures == 4
      # Backoff should be significant after 4 failures (2s * 2^3 = 16s, capped at 30s)
      assert inst.current_backoff_ms >= 2_000
    end
  end

  describe "opening the circuit on probe timeouts" do
    setup do
      chain = 95
      profile = "pc_open"

      # Without an HTTP URL the app starts no HTTP breaker for the instance and sends it no
      # probes, so each test owns the breaker and orders the outcomes.
      ws_url = "ws://127.0.0.1:1/#{System.unique_integer([:positive])}"

      register_chain(profile, chain, [%{id: "pc_hung", name: "Hung", ws_url: ws_url, priority: 1}])

      Catalog.build_from_config()
      [instance_id] = Catalog.list_instances_for_chain(chain)
      breaker = {instance_id, :http}
      test_pid = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach_many(
          handler,
          for(
            event <- [:open, :close, :proactive_recovery],
            do: [:lasso, :circuit_breaker, event]
          ),
          fn [_, _, event], _measurements, metadata, _config ->
            if {metadata.instance_id, metadata.transport} == breaker,
              do: send(test_pid, {event, metadata.reason, recovery_deadline(breaker)})
          end,
          nil
        )

      on_exit(fn ->
        :telemetry.detach(handler)
        ChainHelper.remove_chain(profile, chain)
        Catalog.build_from_config()
        forget_breaker(breaker)
      end)

      {:ok, coordinator} = start_coordinator(chain)
      {:ok, breaker: breaker, coordinator: coordinator}
    end

    test "two in a row open an unchanged circuit, and a third keeps its deadline", %{
      breaker: breaker,
      coordinator: coordinator
    } do
      start_breaker(breaker)

      probe_timeout(coordinator, breaker)
      assert %{state: :closed} = CircuitBreaker.get_state(breaker)

      probe_timeout(coordinator, breaker)
      assert %{state: :open} = CircuitBreaker.get_state(breaker)
      assert_received {:open, :manual_open, deadline}

      probe_timeout(coordinator, breaker)
      assert %{state: :open} = CircuitBreaker.get_state(breaker)
      refute_received {:open, _reason, _deadline}
      assert recovery_deadline(breaker) == deadline
    end

    test "open a circuit that has since counted a failure below its threshold",
         %{breaker: breaker, coordinator: coordinator} do
      pid = start_breaker(breaker, category_thresholds: %{server_error: 2})

      :ok = :sys.suspend(pid)
      report_closed(breaker, {:error, server_error()})
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      :ok = :sys.resume(pid)

      # The breaker drops an outcome that arrives after a transition, so the count shows that
      # this one came before the open.
      assert %{state: :open, failure_count: 1} = CircuitBreaker.get_state(breaker)
      assert_received {:open, :manual_open, _deadline}
    end

    test "open a circuit whose failures a success has since cleared",
         %{breaker: breaker, coordinator: coordinator} do
      pid = start_breaker(breaker, category_thresholds: %{server_error: 2})
      report_closed(breaker, {:error, server_error()})
      assert %{state: :closed, failure_count: 1} = CircuitBreaker.get_state(breaker)

      :ok = :sys.suspend(pid)
      report_closed(breaker, {:ok, "0x1"})
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      :ok = :sys.resume(pid)

      assert %{state: :open, failure_count: 0} = CircuitBreaker.get_state(breaker)
      assert_received {:open, :manual_open, _deadline}
    end

    test "leave a circuit that has since recovered closed until the next timeout",
         %{breaker: breaker, coordinator: coordinator} do
      pid = start_breaker(breaker, recovery_timeout: 1)
      :ok = CircuitBreaker.record_failure(breaker, server_error())
      assert_receive {:proactive_recovery, _reason, _deadline}
      assert_received {:open, :failure_threshold_exceeded, _deadline}

      deadline_us = System.monotonic_time(:microsecond) + 60_000_000
      {:ok, %{kind: :half_open} = receipt} = CircuitBreaker.admit(breaker, deadline_us)
      :ok = CircuitBreaker.activate_attempt(receipt, self())

      :ok = :sys.suspend(pid)
      :ok = CircuitBreaker.report_half_open(receipt, {:ok, "0x1"})
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      :ok = :sys.resume(pid)

      assert %{state: :closed} = CircuitBreaker.get_state(breaker)
      assert_received {:close, :recovered, _deadline}
      refute_received {:open, _reason, _deadline}

      probe_timeout(coordinator, breaker)
      assert_receive {:open, :manual_open, _deadline}
    end

    test "leave the recovery deadline of a circuit a request has since opened",
         %{breaker: breaker, coordinator: coordinator} do
      pid = start_breaker(breaker)

      :ok = :sys.suspend(pid)
      :ok = CircuitBreaker.record_failure(breaker, server_error())
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      :ok = :sys.resume(pid)

      assert %{state: :open} = CircuitBreaker.get_state(breaker)
      assert_received {:open, :failure_threshold_exceeded, deadline}
      refute_received {:open, _reason, _deadline}
      assert recovery_deadline(breaker) == deadline
    end

    test "leave a restarted breaker alone until the next timeout",
         %{breaker: breaker, coordinator: coordinator} do
      start_breaker(breaker)
      :ok = stop_supervised(CircuitBreaker)

      # The test process stands in for the starting breaker to hold what it is sent.
      hold_name(breaker)
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      assert_received {:"$gen_cast", _open} = held
      release_name(breaker)

      # Without its stored state the breaker counts generations from the start again, so only the
      # epoch tells the two processes apart.
      forget_breaker(breaker)
      pid = start_breaker(breaker)
      send(pid, held)

      assert %{state: :closed} = CircuitBreaker.get_state(breaker)
      refute_received {:open, _reason, _deadline}

      probe_timeout(coordinator, breaker)
      assert %{state: :open} = CircuitBreaker.get_state(breaker)
    end

    test "ask nothing of a breaker with no published state until the next timeout",
         %{breaker: breaker, coordinator: coordinator} do
      hold_name(breaker)
      probe_timeout(coordinator, breaker)
      probe_timeout(coordinator, breaker)
      refute_received {:"$gen_cast", _open}
      release_name(breaker)

      start_breaker(breaker)
      probe_timeout(coordinator, breaker)
      assert %{state: :open} = CircuitBreaker.get_state(breaker)
    end
  end

  describe "minimum probe interval" do
    test "enforces 10s floor between probes regardless of backoff" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)

      # Set last_probe_monotonic to 5 seconds ago with zero backoff
      now = System.monotonic_time(:millisecond)

      modified = %{
        inst
        | last_probe_monotonic: now - 5_000,
          current_backoff_ms: 0
      }

      new_state = %{state | instances: Map.put(state.instances, first_id, modified)}
      :sys.replace_state(pid, fn _ -> new_state end)

      # Wait for a tick cycle
      Process.sleep(300)

      # The instance should NOT have been probed (5s < 10s minimum)
      after_state = :sys.get_state(pid)
      after_inst = Map.get(after_state.instances, first_id)
      assert after_inst.last_probe_monotonic == now - 5_000
    end

    test "allows probing after minimum interval has elapsed" do
      {:ok, pid} = start_coordinator(@chain)
      instance_ids = Catalog.list_instances_for_chain(@chain)
      [first_id | _] = instance_ids

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)

      # Set last_probe_monotonic to 11 seconds ago with zero backoff
      now = System.monotonic_time(:millisecond)

      modified = %{
        inst
        | last_probe_monotonic: now - 11_000,
          current_backoff_ms: 0
      }

      new_state = %{state | instances: Map.put(state.instances, first_id, modified)}
      :sys.replace_state(pid, fn _ -> new_state end)
      send(pid, :tick)

      # Wait for the explicit tick to dispatch a probe.
      Process.sleep(300)

      # At least one eligible instance should have been probed (11s > 10s minimum).
      after_state = :sys.get_state(pid)

      assert Enum.any?(after_state.instances, fn {_id, instance} ->
               is_integer(instance.last_probe_monotonic) and
                 instance.last_probe_monotonic > now - 11_000
             end)
    end
  end

  describe "via_name/1" do
    test "returns a Registry via tuple" do
      {:via, Registry, {Lasso.Registry, key}} = ProbeCoordinator.via_name(1)
      assert key == {:probe_coordinator, 1}
    end
  end

  describe "probe result for unknown instance" do
    test "ignores results for instance_ids not in state" do
      {:ok, pid} = start_coordinator(@chain)

      ref = make_ref()
      send(pid, {ref, {"unknown:fake:000000000000", :success}})
      Process.sleep(50)

      # Should not crash
      assert Process.alive?(pid)
    end
  end

  describe "DOWN message handling" do
    test "handles DOWN messages without crashing" do
      {:ok, pid} = start_coordinator(@chain)

      send(pid, {:DOWN, make_ref(), :process, self(), :normal})
      Process.sleep(50)

      assert Process.alive?(pid)
    end
  end

  describe "rate_limited result sets backoff floor" do
    test "rate_limited sets backoff to at least 30s" do
      {:ok, pid} = start_coordinator(@chain)
      [first_id | _] = Catalog.list_instances_for_chain(@chain)

      ref = make_ref()
      send(pid, {ref, {first_id, {:rate_limited, 429}}})
      Process.sleep(50)

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.current_backoff_ms >= 30_000
    end

    test "rate_limited does not lower an existing higher backoff" do
      {:ok, pid} = start_coordinator(@chain)
      [first_id | _] = Catalog.list_instances_for_chain(@chain)

      # Simulate high backoff from prior failures
      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      modified = %{inst | current_backoff_ms: 60_000}

      :sys.replace_state(pid, fn s ->
        %{s | instances: Map.put(s.instances, first_id, modified)}
      end)

      ref = make_ref()
      send(pid, {ref, {first_id, {:rate_limited, 429}}})
      Process.sleep(50)

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.current_backoff_ms == 60_000
    end
  end

  describe "auth_failed result sets 120s backoff" do
    test "auth_failed sets fixed 120s backoff" do
      {:ok, pid} = start_coordinator(@chain)
      [first_id | _] = Catalog.list_instances_for_chain(@chain)

      ref = make_ref()
      send(pid, {ref, {first_id, {:auth_failed, 401}}})
      Process.sleep(50)

      state = :sys.get_state(pid)
      inst = Map.get(state.instances, first_id)
      assert inst.current_backoff_ms == 120_000
    end
  end

  describe "ETS probe writes after tick cycle" do
    test "failed probes write degraded/unhealthy to health_probe ETS" do
      {:ok, _pid} = start_coordinator(@chain)
      [first_id | _] = Catalog.list_instances_for_chain(@chain)

      # Wait for probes to fire against unreachable URLs
      Process.sleep(600)

      case :ets.lookup(@instance_table, {:health_probe, first_id}) do
        [{_, data}] ->
          assert data.status in [:degraded, :unhealthy]
          assert data.consecutive_failures >= 1

        [] ->
          :ok
      end
    end
  end

  defp assert_probe_identity(result, expected_status, expected_identity, endpoint_opts \\ []) do
    alias Lasso.Providers.CandidateListing

    ref = {:chain_id_probe, make_ref()}

    {:ok, _} =
      Plug.Cowboy.http(ChainIdEndpoint, [result: result] ++ endpoint_opts, ref: ref, port: 0)

    port = :ranch.get_port(ref)

    ChainHelper.remove_chain(@profile, @chain)

    register_chain(@profile, @chain, [
      %{
        id: "identity",
        name: "Identity",
        url: "http://127.0.0.1:#{port}",
        ws_url: "ws://127.0.0.1:#{port}",
        priority: 1
      }
    ])

    Catalog.build_from_config()
    [instance_id] = Catalog.list_instances_for_chain(@chain)

    if failures = Keyword.get(endpoint_opts, :prior_probe_failures) do
      :ets.insert(
        @instance_table,
        {{:health_probe, instance_id},
         %{
           http_status: :degraded,
           consecutive_failures: failures,
           last_error: {:json_rpc_error, "previous probe"}
         }}
      )
    end

    :ets.delete(@instance_table, {:health_probe, instance_id})
    :ets.delete(@instance_table, {:chain_identity, instance_id, :http})

    for {transport, state} <- [http: :open, ws: :closed] do
      Snapshot.put(%Snapshot{
        breaker_id: {instance_id, transport},
        state: state,
        generation: 1,
        epoch: 1,
        owner_pid: self(),
        ready?: true,
        control_health: :healthy,
        half_open_capacity: 1,
        half_open_inflight: 0,
        recovery_deadline_us: System.monotonic_time(:microsecond) + 60_000_000
      })
    end

    :ets.insert(
      @instance_table,
      {{:ws_status, Lasso.Providers.Catalog.ws_socket_id(instance_id)}, %{status: :connected}}
    )

    on_exit(fn ->
      Plug.Cowboy.shutdown(ref)

      for transport <- [:http, :ws],
          do: :ets.delete(Storage.snapshot_table(), {instance_id, transport})

      :ets.delete(@instance_table, {:health_probe, instance_id})

      :ets.delete(
        @instance_table,
        {:ws_status, Lasso.Providers.Catalog.ws_socket_id(instance_id)}
      )

      :ets.delete(@instance_table, {:chain_identity, instance_id, :http})
    end)

    {:ok, pid} = start_coordinator(@chain)
    send(pid, :tick)

    assert_wait_until(
      fn ->
        case :ets.lookup(@instance_table, {:health_probe, instance_id}) do
          [{_, health}] -> health.http_status == expected_status
          [] -> false
        end
      end,
      @http_probe_wait_attempts
    )

    [{_, health}] = :ets.lookup(@instance_table, {:health_probe, instance_id})

    if expected_status == :healthy do
      assert health.consecutive_failures == 0
      assert health.last_error == nil
    else
      assert health.consecutive_failures >= 1
      assert {:json_rpc_error, _} = health.last_error

      assert_wait_until(fn ->
        :sys.get_state(pid).instances[instance_id].consecutive_failures > 0
      end)
    end

    assert Lasso.Providers.ChainIdentity.check(instance_id, :http) == expected_identity

    assert Lasso.Providers.ChainIdentity.check(instance_id, :ws) == expected_identity

    assert CandidateListing.list_candidates(@profile, @chain, %{protocol: :http}) == []

    # CandidateListing fails closed while a catalog publication is in flight.
    # Wait for a stable snapshot before asserting the transport-specific result.
    assert_wait_until(fn ->
      match?(
        [%{id: "identity"}],
        CandidateListing.list_candidates(@profile, @chain, %{protocol: :ws})
      )
    end)
  end

  # Helpers

  defp start_coordinator(chain_id) do
    pid =
      case ProbeCoordinator.start_link(chain_id) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    send(pid, :load_instances)
    assert_wait_until(fn -> map_size(:sys.get_state(pid).instances) > 0 end)
    {:ok, pid}
  end

  defp start_breaker(breaker, opts \\ []) do
    config =
      Map.merge(
        %{recovery_timeout: 60_000, category_thresholds: %{server_error: 1}},
        Map.new(opts)
      )

    start_supervised!({CircuitBreaker, {breaker, config}}, restart: :temporary)
  end

  # Returns once the coordinator has acted on the outcome.
  defp probe_timeout(coordinator, {instance_id, :http}) do
    failure = {:failure, %Finch.TransportError{reason: :timeout}}
    send(coordinator, {make_ref(), {instance_id, failure}})
    :sys.get_state(coordinator)
    :ok
  end

  # Reports a request's outcome through a closed circuit.
  defp report_closed(breaker, result) do
    deadline_us = System.monotonic_time(:microsecond) + 60_000_000
    {:ok, %{kind: :closed} = receipt} = CircuitBreaker.admit(breaker, deadline_us)
    :ok = CircuitBreaker.report_closed(receipt, result)
  end

  defp server_error do
    JError.new(-32_000, "Upstream failed",
      category: :server_error,
      retriable?: true,
      breaker_penalty?: true
    )
  end

  defp recovery_deadline(breaker) do
    {:ok, snapshot} = Snapshot.lookup(breaker)
    snapshot.recovery_deadline_us
  end

  defp hold_name(breaker) do
    {:via, Registry, {registry, key}} = CircuitBreaker.via_name(breaker)
    {:ok, _owner} = Registry.register(registry, key, nil)
  end

  defp release_name(breaker) do
    {:via, Registry, {registry, key}} = CircuitBreaker.via_name(breaker)
    :ok = Registry.unregister(registry, key)
  end

  defp forget_breaker(breaker) do
    for table <- [
          Storage.snapshot_table(),
          Storage.lease_table(),
          Storage.control_meta_table()
        ],
        do: :ets.delete(table, breaker)
  end

  defp fill_upstream_capacity(capacity_key, leases \\ []) do
    case UpstreamAdmission.acquire(capacity_key, "pc_capacity_fill") do
      {:ok, lease} -> fill_upstream_capacity(capacity_key, [lease | leases])
      {:error, :upstream_capacity} -> leases
    end
  end

  defp register_chain(profile, chain, providers) do
    ChainHelper.put_chain(profile, chain, %{
      chain_id: chain,
      name: "pc_test_chain",
      providers: providers
    })
  end

  defp clean_instance_state do
    instance_ids = Catalog.list_instances_for_chain(@chain)

    Enum.each(instance_ids, fn id ->
      :ets.delete(@instance_table, {:health_probe, id})
      :ets.delete(@instance_table, {:health_block_sync, id})
      :ets.delete(@instance_table, {:health_routing, id})
    end)
  rescue
    ArgumentError -> :ok
  end

  defp assert_wait_until(fun, attempts \\ 25)

  defp assert_wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      assert true
    else
      Process.sleep(50)
      assert_wait_until(fun, attempts - 1)
    end
  end

  defp assert_wait_until(_fun, 0), do: flunk("condition not met in time")
end
