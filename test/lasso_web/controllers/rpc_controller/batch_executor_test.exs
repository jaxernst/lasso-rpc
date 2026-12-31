defmodule LassoWeb.RPCController.BatchExecutorTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Request.ExecutionScope
  alias LassoWeb.RPCController.BatchExecutor

  test "admits at most four in-horizon owners and restores input order" do
    test_pid = self()
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000
    items = Enum.map(0..7, &%{index: &1, request_id: "duplicate", deadline_us: deadline_us})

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
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000
    items = Enum.map(0..1, &%{index: &1, deadline_us: deadline_us})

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
    expired_us = System.monotonic_time(:microsecond) - 1
    items = Enum.map(0..7, &%{index: &1, deadline_us: expired_us})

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

  test "queued work that expires says whether the client's deadline or the method's ended it" do
    test_pid = self()
    deadline_us = System.monotonic_time(:microsecond) + 100_000

    items =
      for index <- 0..2,
          do: %{index: index, deadline_us: deadline_us, client_deadline?: index == 1}

    result =
      BatchExecutor.run(
        items,
        fn item, _scope ->
          send(test_pid, {:batch_item_started, item.index, self()})
          Process.sleep(200)
          :done
        end,
        max_active: 1
      )

    assert [
             {%{index: 0}, :done},
             {%{index: 1}, {:error, :client_deadline_expired}},
             {%{index: 2}, {:error, :deadline_expired}}
           ] = result.items

    assert result.counters.started == 1
    assert result.counters.deadline == 2
  end

  test "the admission high-water mark excludes owners past their horizons" do
    test_pid = self()
    now_us = System.monotonic_time(:microsecond)

    items = [
      %{index: 0, deadline_us: now_us + 250_000},
      %{index: 1, deadline_us: now_us + 2_000_000}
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
    deadline_us = System.monotonic_time(:microsecond) + 100_000

    result =
      BatchExecutor.run([%{index: 0, deadline_us: deadline_us}], fn _item, _scope ->
        wait_until(deadline_us + 200_000)
        :committed_result
      end)

    assert %BatchExecutor.Result{
             items: [{%{index: 0}, :committed_result}],
             counters: %{completed: 1}
           } = result
  end

  test "supervisor failure produces bounded results without running item code" do
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000
    items = Enum.map(0..2, &%{index: &1, deadline_us: deadline_us})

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
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000
    items = Enum.map(0..4, &%{index: &1, deadline_us: deadline_us})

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
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000

    run =
      Task.async(fn ->
        BatchExecutor.run([%{index: 0, deadline_us: deadline_us}], fn _item, _scope ->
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
    deadline_us = System.monotonic_time(:microsecond) + 5_000_000

    item = %{
      index: 0,
      request_id: "client",
      respond?: true,
      deadline_us: deadline_us,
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
