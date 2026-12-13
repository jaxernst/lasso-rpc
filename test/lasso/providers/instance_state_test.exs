defmodule Lasso.Providers.InstanceStateTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.{ControlRing, Snapshot, Storage}
  alias Lasso.Providers.InstanceState

  @table :lasso_instance_state
  @instance_id "test:inst:000000000001"

  setup do
    on_exit(fn ->
      try do
        :ets.delete(@table, {:health_probe, @instance_id})
        :ets.delete(@table, {:health_block_sync, @instance_id})
        :ets.delete(@table, {:health_routing, @instance_id})
        :ets.delete(@table, {:rate_limit, @instance_id, :http})
        :ets.delete(Storage.snapshot_table(), {@instance_id, :http})
      rescue
        ArgumentError -> :ok
      end
    end)

    :ok
  end

  describe "read_health/1 merge behavior" do
    test "probe unhealthy + routing healthy → merged unhealthy" do
      write_probe(%{status: :unhealthy, http_status: :unhealthy, consecutive_failures: 5})
      write_routing(%{status: :healthy, consecutive_failures: 0, consecutive_successes: 10})

      health = InstanceState.read_health(@instance_id)
      assert health.status == :unhealthy
    end

    test "probe healthy + routing unhealthy → merged unhealthy" do
      write_probe(%{status: :healthy, http_status: :healthy, consecutive_failures: 0})
      write_routing(%{status: :unhealthy, consecutive_failures: 8, consecutive_successes: 0})

      health = InstanceState.read_health(@instance_id)
      assert health.status == :unhealthy
    end

    test "probe misconfigured + routing healthy → merged misconfigured" do
      write_probe(%{status: :misconfigured, http_status: :misconfigured, consecutive_failures: 2})
      write_routing(%{status: :healthy, consecutive_failures: 0, consecutive_successes: 5})

      health = InstanceState.read_health(@instance_id)
      assert health.status == :misconfigured
    end

    test "probe unhealthy + routing nil → merged unhealthy" do
      write_probe(%{status: :unhealthy, http_status: :unhealthy, consecutive_failures: 5})

      health = InstanceState.read_health(@instance_id)
      assert health.status == :unhealthy
    end

    test "both defaults → :connecting (no data yet)" do
      health = InstanceState.read_health(@instance_id)
      assert health.status == :connecting
    end

    test "keeps routing failures and probe failures separate" do
      write_probe(%{status: :degraded, consecutive_failures: 3})
      write_routing(%{status: :healthy, consecutive_failures: 0, consecutive_successes: 10})

      health = InstanceState.read_health(@instance_id)
      assert health.consecutive_failures == 0
      assert health.probe_consecutive_failures == 3
      assert health.consecutive_successes == 10
    end

    test "last_error picks more recent source" do
      now = System.system_time(:millisecond)

      write_probe(%{
        status: :degraded,
        last_health_check: now,
        last_error: :probe_timeout,
        consecutive_failures: 1
      })

      write_routing(%{
        status: :degraded,
        last_health_check: now - 60_000,
        last_error: {:http_status, 500},
        consecutive_failures: 2,
        consecutive_successes: 0
      })

      health = InstanceState.read_health(@instance_id)
      assert health.last_error == :probe_timeout

      # Flip timestamps — routing becomes more recent
      write_routing(%{
        status: :degraded,
        last_health_check: now + 1000,
        last_error: {:http_status, 502},
        consecutive_failures: 2,
        consecutive_successes: 0
      })

      health = InstanceState.read_health(@instance_id)
      assert health.last_error == {:http_status, 502}
    end

    test "last_error returns sole error when only one source has one" do
      write_probe(%{status: :healthy, consecutive_failures: 0, last_error: nil})
      write_routing(%{status: :degraded, consecutive_failures: 2, last_error: :timeout})

      health = InstanceState.read_health(@instance_id)
      assert health.last_error == :timeout
    end

    test "latest_check picks most recent timestamp" do
      now = System.system_time(:millisecond)
      write_probe(%{status: :healthy, last_health_check: now - 5000})
      write_routing(%{status: :healthy, last_health_check: now})

      health = InstanceState.read_health(@instance_id)
      assert health.last_health_check == now
    end
  end

  describe "status_to_availability/1" do
    test "misconfigured maps to :down" do
      assert InstanceState.status_to_availability(:misconfigured) == :down
    end

    test "healthy maps to :up" do
      assert InstanceState.status_to_availability(:healthy) == :up
    end

    test "degraded maps to :limited" do
      assert InstanceState.status_to_availability(:degraded) == :limited
    end
  end

  test "candidate health reuses one probe and block snapshot without changing merge semantics" do
    now = System.system_time(:millisecond)

    write_probe(%{
      status: :healthy,
      http_status: :healthy,
      last_health_check: now,
      consecutive_failures: 1
    })

    :ets.insert(
      @table,
      {{:health_block_sync, @instance_id}, %{http_status: :degraded, last_health_check: now + 1}}
    )

    http_routing = %{
      status: :degraded,
      observed_at_us: (now + 2) * 1_000,
      consecutive_failures: 2,
      consecutive_successes: 0,
      last_error_category: :timeout
    }

    ws_routing = %{
      status: :healthy,
      observed_at_us: (now + 3) * 1_000,
      consecutive_failures: 0,
      consecutive_successes: 4,
      last_error_category: nil
    }

    candidate =
      InstanceState.read_candidate_health(@instance_id, http_routing, ws_routing, true)

    assert candidate.base == InstanceState.read_health(@instance_id, include_learned: false)

    assert candidate.http ==
             InstanceState.read_health(@instance_id,
               include_learned: true,
               routing_states: [http_routing]
             )

    assert candidate.ws ==
             InstanceState.read_health(@instance_id,
               include_learned: true,
               routing_states: [ws_routing]
             )
  end

  describe "read_rate_limit/3 direct routing state" do
    test "a cleared observed cooldown does not block a healthy HTTP candidate" do
      put_circuit_snapshot(:closed)

      routing_state = %{
        rate_limit_expiry_ms: 0,
        rate_limit_observed_at_us: System.monotonic_time(:microsecond)
      }

      assert %{rate_limited: false, expiry_ms: nil} =
               InstanceState.read_rate_limit(@instance_id, :http, routing_state: routing_state)

      assert {:closed, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, routing_state, true)
    end

    test "ignores an expiry without a rate-limit observation" do
      routing_state = %{
        rate_limit_expiry_ms: System.monotonic_time(:millisecond) + 10_000,
        rate_limit_observed_at_us: nil
      }

      assert %{rate_limited: false, expiry_ms: nil} =
               InstanceState.read_rate_limit(@instance_id, :http, routing_state: routing_state)
    end

    test "does not treat the unobserved zero sentinel as a future monotonic expiry" do
      routing_state = %{rate_limit_expiry_ms: 0, rate_limit_observed_at_us: nil}

      assert %{rate_limited: false, expiry_ms: nil} =
               InstanceState.read_rate_limit(@instance_id, :http, routing_state: routing_state)
    end

    test "retains an observed future monotonic expiry regardless of epoch origin" do
      expiry_ms = System.monotonic_time(:millisecond) + 10_000

      routing_state = %{
        rate_limit_expiry_ms: expiry_ms,
        rate_limit_observed_at_us: System.monotonic_time(:microsecond)
      }

      assert %{rate_limited: true, expiry_ms: ^expiry_ms} =
               InstanceState.read_rate_limit(@instance_id, :http, routing_state: routing_state)
    end
  end

  describe "read_candidate_gate/4" do
    test "matches unavailable circuit and inactive rate-limit defaults" do
      routing_state = %{rate_limit_expiry_ms: 0, rate_limit_observed_at_us: nil}

      assert {:unavailable, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, routing_state, true)
    end

    test "matches live circuit state and local rate-limit state" do
      put_circuit_snapshot(:closed)
      expiry_ms = System.monotonic_time(:millisecond) + 10_000

      :ets.insert(
        @table,
        {{:rate_limit, @instance_id, :http}, %{expiry_ms: expiry_ms}}
      )

      routing_state = %{rate_limit_expiry_ms: 0, rate_limit_observed_at_us: nil}

      assert {:closed, true} =
               InstanceState.read_candidate_gate(@instance_id, :http, routing_state, true)

      assert %{state: :closed} = InstanceState.read_circuit(@instance_id, :http)

      assert %{rate_limited: true} =
               InstanceState.read_rate_limit(@instance_id, :http,
                 include_learned: true,
                 routing_state: routing_state
               )
    end

    test "maps degraded circuit control to half-open" do
      put_circuit_snapshot(:closed, :degraded)

      assert {:half_open, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, nil, true)
    end

    test "uses only observed active learned rate limits when enabled" do
      put_circuit_snapshot(:closed)
      expiry_ms = System.monotonic_time(:millisecond) + 10_000

      observed = %{
        rate_limit_expiry_ms: expiry_ms,
        rate_limit_observed_at_us: System.monotonic_time(:microsecond)
      }

      unobserved = %{rate_limit_expiry_ms: expiry_ms, rate_limit_observed_at_us: nil}

      assert {:closed, true} =
               InstanceState.read_candidate_gate(@instance_id, :http, observed, true)

      assert {:closed, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, observed, false)

      assert {:closed, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, unobserved, true)
    end

    test "treats a dead circuit owner as unavailable" do
      owner = spawn(fn -> receive do: (:stop -> :ok) end)
      put_circuit_snapshot(:closed, :healthy, owner)
      Process.exit(owner, :kill)

      refute Process.alive?(owner)

      assert {:unavailable, false} =
               InstanceState.read_candidate_gate(@instance_id, :http, nil, true)
    end
  end

  test "clear_breaker removes every application-owned breaker row" do
    id = {@instance_id, :http}
    {:ok, pid} = CircuitBreaker.start_link({id, %{control_ring_capacity: 4}})
    :ets.insert(Storage.lease_table(), {id, %{token: "stale"}})
    :ok = GenServer.stop(pid)

    assert :ok = InstanceState.clear_breaker(id)
    assert [] = :ets.lookup(Storage.snapshot_table(), id)
    assert [] = :ets.lookup(Storage.lease_table(), id)
    assert {:error, :not_found} = ControlRing.stats(id)
    assert [] = :ets.match_object(Storage.control_table(), {{id, :_}, :_})
  end

  # Helpers

  defp write_probe(fields) do
    data =
      Map.merge(
        %{
          status: nil,
          http_status: nil,
          last_health_check: System.system_time(:millisecond),
          consecutive_failures: 0,
          last_error: nil
        },
        fields
      )

    :ets.insert(@table, {{:health_probe, @instance_id}, data})
  end

  defp write_routing(fields) do
    data =
      Map.merge(
        %{
          status: nil,
          last_health_check: System.system_time(:millisecond),
          consecutive_failures: 0,
          consecutive_successes: 0,
          last_error: nil
        },
        fields
      )

    :ets.insert(@table, {{:health_routing, @instance_id}, data})
  end

  defp put_circuit_snapshot(state, control_health \\ :healthy, owner_pid \\ self()) do
    Snapshot.put(%Snapshot{
      breaker_id: {@instance_id, :http},
      state: state,
      generation: 1,
      epoch: 1,
      owner_pid: owner_pid,
      ready?: true,
      recovery_deadline_us: nil,
      half_open_capacity: 1,
      half_open_inflight: 0,
      control_health: control_health
    })
  end
end
