defmodule LassoWeb.RPCController.BatchExecutorTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias LassoWeb.RPCController.BatchExecutor

  test "admits at most four in-horizon owners and restores input order" do
    test_pid = self()
    arrived_us = System.monotonic_time(:microsecond)

    items =
      Enum.map(
        0..7,
        &%{index: &1, request_id: "duplicate", arrived_us: arrived_us, timeout_ms: 5_000}
      )

    run =
      Task.async(fn ->
        BatchExecutor.run(items, fn item, _scope ->
          send(test_pid, {:batch_item_started, item.index, self()})

          receive do
            {:release_batch_item, index} when index == item.index -> {:ok, item.index}
          end
        end)
      end)

    first_wave = receive_started(4)
    refute_receive {:batch_item_started, _index, _pid}, 0

    first_wave
    |> Enum.reverse()
    |> Enum.each(fn {index, pid} -> send(pid, {:release_batch_item, index}) end)

    second_wave = receive_started(4)

    second_wave
    |> Enum.reverse()
    |> Enum.each(fn {index, pid} -> send(pid, {:release_batch_item, index}) end)

    assert %BatchExecutor.Result{max_active: 4, counters: %{started: 8, completed: 8}} =
             result = Task.await(run)

    assert Enum.map(result.items, fn {item, {:ok, value}} -> {item.index, value} end) ==
             Enum.map(0..7, &{&1, &1})
  end

  test "an owner DOWN produces one bounded result and frees its slot" do
    arrived_us = System.monotonic_time(:microsecond)
    items = Enum.map(0..1, &%{index: &1, arrived_us: arrived_us, timeout_ms: 5_000})

    result =
      BatchExecutor.run(items, fn
        %{index: 0}, _scope -> exit(:boom)
        %{index: 1}, _scope -> :second
      end)

    assert [
             {%{index: 0}, {:error, {:owner_down, owner_reason}}},
             {%{index: 1}, :second}
           ] = result.items

    assert owner_reason in [:unexpected_exit, :noproc]

    assert result.counters.owner_down == 1
    assert result.counters.completed == 1
    assert result.max_active == 2
  end

  test "expired queued work is not started" do
    test_pid = self()
    arrived_us = System.monotonic_time(:microsecond) - 8_000_000
    items = Enum.map(0..7, &%{index: &1, arrived_us: arrived_us, timeout_ms: 2_000})

    result =
      BatchExecutor.run(items, fn item, _scope ->
        send(test_pid, {:expired_item_started, item.index})
        :unexpected_start
      end)

    assert result.max_active == 0
    assert result.counters.started == 0
    assert result.counters.deadline == 8
    assert Enum.all?(result.items, fn {_item, value} -> value == {:error, :deadline_expired} end)

    started = drain_started([])
    assert started == []
  end

  test "an item's deadline starts with the item, up to the batch's cap or its own timeout" do
    now_us = System.monotonic_time(:microsecond)
    trace_ms = MethodPolicy.timeout_for("debug_traceBlock")
    assert trace_ms > 10_000

    items = [
      %{index: 0, arrived_us: now_us - 3_000_000, timeout_ms: 2_000},
      %{index: 1, arrived_us: now_us - 7_000_000, timeout_ms: 2_000},
      %{index: 2, arrived_us: now_us - 9_000_000, timeout_ms: trace_ms}
    ]

    result =
      BatchExecutor.run(items, fn _item, scope -> ExecutionScope.deadline_us(scope) - now_us end)

    assert [{_, from_start}, {_, 1_000_000}, {_, trace_left}] = result.items
    assert trace_left == trace_ms * 1_000 - 9_000_000
    assert from_start in 2_000_000..2_500_000
  end

  test "a client's timeout counts from the batch's arrival and no item passes it" do
    now_us = System.monotonic_time(:microsecond)

    items = [
      # 700 ms queued under 800 ms leaves 100 ms, whatever the method allows.
      %{index: 0, arrived_us: now_us - 700_000, timeout_ms: 2_000, client_timeout_ms: 800},
      # A client's timeout above the method's still ends an item that starts late.
      %{index: 1, arrived_us: now_us - 2_000_000, timeout_ms: 2_000, client_timeout_ms: 3_000},
      %{index: 2, arrived_us: now_us, timeout_ms: 2_000, client_timeout_ms: 7_000},
      %{index: 3, arrived_us: now_us - 7_000_000, timeout_ms: 2_000, client_timeout_ms: 60_000}
    ]

    result =
      BatchExecutor.run(items, fn item, scope ->
        assert item.short_deadline? == item.client_deadline? or item.index == 3
        {ExecutionScope.deadline_us(scope) - now_us, item.client_deadline?}
      end)

    assert [{_, {100_000, true}}, {_, {1_000_000, true}}, {_, own}, {_, capped}] = result.items
    assert {from_start, false} = own
    assert from_start in 2_000_000..2_500_000
    assert capped == {1_000_000, false}
  end

  test "a deadline is short when the client asked for less or under 90% of the timeout is left" do
    now_us = 100_000_000

    # {timeout_ms, time since the batch arrived, client_timeout_ms, short?, client's?}
    for {timeout_ms, waited_us, client_ms, short?, client?} <- [
          {2_000, 7_900_000, nil, true, false},
          {2_000, 5_000_000, nil, false, false},
          {10_000, 5_000, nil, false, false},
          {10_000, 3_000_000, nil, true, false},
          # 20 ms left of 100 ms.
          {100, 7_980_000, nil, true, false},
          # Exactly 90% left, then a microsecond less.
          {2_000, 6_200_000, nil, false, false},
          {2_000, 6_200_001, nil, true, false},
          {10_000, 1_000_000, nil, false, false},
          {10_000, 1_000_001, nil, true, false},
          # A client's timeout below the method's is short however much it leaves.
          {2_000, 0, 1_999, true, true},
          # One no shorter than the method's follows the same 90% as the cap.
          {2_000, 5, 2_000, false, true},
          {2_000, 200_000, 2_000, false, true},
          {2_000, 200_001, 2_000, true, true}
        ] do
      item = %{
        index: 0,
        arrived_us: now_us - waited_us,
        timeout_ms: timeout_ms,
        client_timeout_ms: client_ms
      }

      marked = BatchExecutor.with_deadline(item, now_us)

      assert {marked.short_deadline?, marked.client_deadline?} == {short?, client?},
             "#{timeout_ms} ms after waiting #{waited_us} us"
    end
  end

  test "items queued past the client's timeout don't start, and earlier results survive" do
    test_pid = self()
    arrived_us = System.monotonic_time(:microsecond)

    items =
      for index <- 0..3,
          do: %{index: index, arrived_us: arrived_us, timeout_ms: 2_000, client_timeout_ms: 300}

    result =
      BatchExecutor.run(
        items,
        fn item, scope ->
          send(test_pid, {:batch_item_started, item.index, self()})
          if item.index == 1, do: wait_until(ExecutionScope.deadline_us(scope) + 50_000)
          {:ok, item.index}
        end,
        max_active: 1
      )

    assert [{_, {:ok, 0}}, {_, {:ok, 1}}, {_, expired}, {_, expired}] = result.items
    assert expired == {:error, :client_deadline_expired}
    assert %{started: 2, completed: 2, deadline: 2} = result.counters
    refute_received {:batch_item_started, 2, _pid}
    refute_received {:batch_item_started, 3, _pid}
  end

  test "the admission high-water mark excludes owners past their horizons" do
    test_pid = self()
    now_us = System.monotonic_time(:microsecond)

    items = [
      %{index: 0, arrived_us: now_us, timeout_ms: 250},
      %{index: 1, arrived_us: now_us, timeout_ms: 2_000}
    ]

    run =
      Task.async(fn ->
        BatchExecutor.run(
          items,
          fn item, _scope ->
            send(test_pid, {:batch_item_started, item.index, self()})

            receive do
              :release -> {:ok, item.index}
            end
          end,
          max_active: 1
        )
      end)

    assert_receive {:batch_item_started, 0, first}
    assert_receive {:batch_item_started, 1, second}, 1_000

    try do
      assert Process.alive?(first)
      send(second, :release)
      refute Task.yield(run, 0)
      send(first, :release)

      assert %BatchExecutor.Result{
               items: [{%{index: 0}, {:ok, 0}}, {%{index: 1}, {:ok, 1}}],
               counters: %{started: 2, completed: 2},
               max_active: 1
             } = Task.await(run)
    after
      Enum.each([first, second], &send(&1, :release))
      Task.shutdown(run, :brutal_kill)
    end
  end

  test "the batch takes an owner result that arrives after the item deadline" do
    item = %{index: 0, arrived_us: System.monotonic_time(:microsecond), timeout_ms: 100}

    result =
      BatchExecutor.run([item], fn _item, scope ->
        wait_until(ExecutionScope.deadline_us(scope) + 200_000)
        :committed_result
      end)

    assert %BatchExecutor.Result{
             items: [{%{index: 0}, :committed_result}],
             counters: %{completed: 1}
           } = result
  end

  test "supervisor failure produces bounded results without running item code" do
    arrived_us = System.monotonic_time(:microsecond)
    items = Enum.map(0..2, &%{index: &1, arrived_us: arrived_us, timeout_ms: 5_000})

    result =
      BatchExecutor.run(items, fn _item, _scope -> flunk("item code must not run") end,
        task_supervisor: Lasso.Test.MissingBatchSupervisor
      )

    assert result.counters.spawn_failed == 3
    assert result.counters.started == 0
    assert result.max_active == 0

    assert Enum.all?(result.items, fn {_item, value} ->
             value == {:error, :owner_spawn_failed}
           end)
  end

  test "batch-parent death is visible to an active item owner" do
    test_pid = self()
    arrived_us = System.monotonic_time(:microsecond)
    items = Enum.map(0..4, &%{index: &1, arrived_us: arrived_us, timeout_ms: 5_000})

    parent =
      spawn(fn ->
        BatchExecutor.run(items, fn item, scope ->
          guard = ExecutionScope.open(scope)
          monitor = ExecutionScope.caller_monitor(guard)
          send(test_pid, {:batch_owner_ready, item.index, self()})

          receive do
            {:DOWN, ^monitor, :process, _parent, _reason} ->
              send(test_pid, {:batch_owner_cancelled, item.index, self()})
          end

          ExecutionScope.close(guard)
          :cancelled
        end)
      end)

    owners =
      Enum.map(1..4, fn _ ->
        assert_receive {:batch_owner_ready, index, owner}
        {index, owner}
      end)

    refute_receive {:batch_owner_ready, 4, _owner}, 0
    parent_monitor = Process.monitor(parent)
    Process.exit(parent, :kill)
    assert_receive {:DOWN, ^parent_monitor, :process, ^parent, :killed}

    Enum.each(owners, fn {index, owner} ->
      assert_receive {:batch_owner_cancelled, ^index, ^owner}
    end)

    refute_receive {:batch_owner_ready, 4, _owner}, 0
  end

  test "stale results and monitor messages cannot complete an active item" do
    test_pid = self()
    arrived_us = System.monotonic_time(:microsecond)

    run =
      Task.async(fn ->
        BatchExecutor.run([%{index: 0, arrived_us: arrived_us, timeout_ms: 5_000}], fn _item,
                                                                                       _scope ->
          send(test_pid, {:stale_test_owner, self()})

          receive do
            :release_stale_test_owner -> :real_result
          end
        end)
      end)

    assert_receive {:stale_test_owner, owner}
    send(run.pid, {:batch_item_result, make_ref(), self(), :stale_result})
    send(run.pid, {:DOWN, make_ref(), :process, self(), :stale_down})
    send(owner, :release_stale_test_owner)

    assert %BatchExecutor.Result{
             items: [{%{index: 0}, :real_result}],
             counters: %{stale_result: 1, stale_down: 1, completed: 1}
           } = Task.await(run)
  end

  test "completed results retain only bounded response identity" do
    marker = :binary.copy(<<7>>, 1_000_000)
    arrived_us = System.monotonic_time(:microsecond)

    item = %{
      index: 0,
      request_id: "client",
      respond?: true,
      arrived_us: arrived_us,
      timeout_ms: 5_000,
      params: [marker],
      opts: %{request_context: marker}
    }

    assert %BatchExecutor.Result{
             items: [
               {%{index: 0, request_id: "client", respond?: true}, :done}
             ]
           } = BatchExecutor.run([item], fn _item, _scope -> :done end)
  end

  defp receive_started(count) do
    Enum.map(1..count, fn _ ->
      assert_receive {:batch_item_started, index, pid}
      {index, pid}
    end)
  end

  defp drain_started(items) do
    receive do
      {:expired_item_started, index} -> drain_started([index | items])
    after
      0 -> items
    end
  end

  defp wait_until(deadline_us) do
    if System.monotonic_time(:microsecond) < deadline_us do
      Process.sleep(1)
      wait_until(deadline_us)
    else
      :ok
    end
  end
end
