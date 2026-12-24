defmodule Lasso.Core.Streaming.IngressTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Streaming.{ClientSubscriptionRegistry, Ingress}

  setup do
    table = :"stream-ingress-test-#{System.unique_integer([:positive])}"

    Ingress.create_tables!(
      table: table,
      node_bytes: 65_536,
      owner_bytes: 16_384
    )

    %{table: table}
  end

  test "the owner budget must cover at least one floor charge" do
    table = :"stream-ingress-floor-#{System.unique_integer([:positive])}"

    assert_raise ArgumentError, "invalid WebSocket ingress limits", fn ->
      Ingress.create_tables!(table: table, node_bytes: 4_096, owner_bytes: 4_095)
    end

    assert ^table = Ingress.create_tables!(table: table, node_bytes: 4_096, owner_bytes: 4_096)
    assert {:ok, token} = Ingress.reserve(table, self(), 1)
    assert %{used_bytes: 4_096} = snapshot(table)
    Ingress.release(token)
  end

  test "concurrent producers cannot enqueue beyond recipient or node limits", %{table: table} do
    recipient = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(recipient, :kill) end)

    results =
      1..16
      |> Task.async_stream(
        fn _ ->
          Enum.map(1..100, fn _ -> Ingress.send(recipient, {:payload, "x"}, :info, table) end)
        end,
        max_concurrency: 16
      )
      |> Enum.flat_map(fn {:ok, results} -> results end)

    assert Enum.all?(results, &(&1 in [:ok, {:error, :owner_bytes}]))
    assert Enum.count(results, &(&1 == :ok)) == 4
    assert {:message_queue_len, 4} = Process.info(recipient, :message_queue_len)
    assert %{messages: 4, used_bytes: 16_384, rejected: 1_596} = snapshot(table)
  end

  test "senders that meet at one recipient are never refused while it has room" do
    table = :"stream-ingress-meeting-#{System.unique_integer([:positive])}"
    Ingress.create_tables!(table: table)
    recipient = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(recipient, :kill) end)

    # Without an audit nothing is freed, and the node has room for 32,768 of the least charge.
    results =
      1..64
      |> Task.async_stream(
        fn _ ->
          for _ <- 1..500 do
            with {:ok, token} <- Ingress.reserve(table, recipient, 1), do: Ingress.release(token)
          end
        end,
        max_concurrency: 64
      )
      |> Enum.flat_map(fn {:ok, results} -> results end)
      |> Enum.frequencies()

    assert results == %{ok: 32_000}
  end

  test "processing failure and duplicate release free a reservation once", %{table: table} do
    assert :ok = Ingress.send(self(), :payload, :info, table)
    assert_receive {:stream_ingress, token, :payload}
    assert_raise RuntimeError, fn -> Ingress.consume(token, fn -> raise "consumer failed" end) end
    assert %{messages: 0, used_bytes: 0, released: 1} = snapshot(table)
    Ingress.release(token)
    assert %{messages: 0, used_bytes: 0, released: 1} = snapshot(table)
  end

  test "many recipients cannot bypass the aggregate node envelope", %{table: table} do
    assert {:error, :owner_bytes} = Ingress.reserve(table, self(), 1_000_000)
    assert %{used_bytes: 0, messages: 0, owner_count: 0} = snapshot(table)

    recipients = for _ <- 1..32, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(recipients, &Process.exit(&1, :kill)) end)

    results =
      for recipient <- recipients, _ <- 1..10 do
        Ingress.audit(table)
        Ingress.send(recipient, :payload, :info, table)
      end

    accepted = Enum.count(results, &(&1 == :ok))
    stats = snapshot(table)
    assert stats.messages == accepted
    assert stats.used_bytes == accepted * 4_096
    assert stats.used_bytes <= stats.node_bytes
    assert accepted < length(results)
  end

  test "auditing a drained owner's exit preserves a live owner's reservation", %{table: table} do
    live =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(live, :kill) end)
    assert {:ok, held} = Ingress.reserve(table, live, 4_096)

    {drained, monitor} =
      spawn_monitor(fn ->
        receive do
          {:stream_ingress, token, :payload} -> Ingress.consume(token, fn -> :ok end)
        end
      end)

    assert :ok = Ingress.send(drained, :payload, :info, table)
    assert_receive {:DOWN, ^monitor, :process, ^drained, :normal}
    Ingress.audit(table)
    assert %{used_bytes: 4_096, messages: 1, owner_count: 1} = snapshot(table)
    Ingress.release(held)
    assert %{used_bytes: 0, messages: 0} = snapshot(table)
  end

  test "owner-over-limit floods cannot refuse a fitting owner at the node boundary", %{
    table: table
  } do
    parent = self()

    [flooded | others] =
      recipients =
      for _ <- 1..4,
          do:
            spawn(fn ->
              receive do
                :stop -> :ok
              end
            end)

    on_exit(fn -> Enum.each(recipients, &Process.exit(&1, :kill)) end)

    held =
      for {owner, count} <- Enum.zip([flooded | others], [4, 4, 4, 3]), _ <- 1..count do
        assert {:ok, token} = Ingress.reserve(table, owner, 4_096)
        token
      end

    assert %{used_bytes: 61_440} = snapshot(table)

    producers =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, {:flood_ready, self()})

          receive do
            :continue -> :ok
          end

          for _ <- 1..5_000 do
            assert {:error, reason} = Ingress.reserve(table, flooded, 16_384)
            assert reason in [:owner_bytes, :node_capacity]
          end
        end)
      end

    for _ <- producers, do: assert_receive({:flood_ready, _})
    Enum.each(producers, &send(&1.pid, :continue))

    for _ <- 1..20_000 do
      assert {:ok, token} = Ingress.reserve(table, self(), 4_096)
      Ingress.release(token)
      Ingress.audit(table)
    end

    Enum.each(producers, &Task.await/1)
    assert %{used_bytes: 61_440, messages: 15} = snapshot(table)
    Enum.each(held, &Ingress.release/1)
    assert %{used_bytes: 0, messages: 0} = snapshot(table)
  end

  test "node-oversized floods cannot consume a fitting reservation within one interval", %{
    table: table
  } do
    parent = self()

    recipients =
      for _ <- 1..4,
          do:
            spawn(fn ->
              receive do
                :stop -> :ok
              end
            end)

    on_exit(fn -> Enum.each(recipients, &Process.exit(&1, :kill)) end)

    held =
      for {owner, count} <- Enum.zip(recipients, [4, 4, 4, 3]), _ <- 1..count do
        assert {:ok, token} = Ingress.reserve(table, owner, 4_096)
        token
      end

    assert %{used_bytes: 61_440} = snapshot(table)

    producers =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, {:node_flood_ready, self()})

          receive do
            :continue -> :ok
          end

          for _ <- 1..5_000 do
            # Each sender owns an otherwise empty row: this fits its owner limit,
            # but cannot fit in the node's remaining single-message headroom.
            assert {:error, :node_capacity} = Ingress.reserve(table, self(), 16_384)
          end
        end)
      end

    for _ <- producers, do: assert_receive({:node_flood_ready, _})
    Enum.each(producers, &send(&1.pid, :continue))

    # Audit is idle for this interval: failed proposals must not charge since.
    assert {:ok, fitting} = Ingress.reserve(table, self(), 4_096)
    Enum.each(producers, &Task.await/1)
    assert %{admission_bytes: 65_536} = Ingress.stats(table)
    Ingress.release(fitting)
    assert %{used_bytes: 61_440, messages: 15} = snapshot(table)
    Enum.each(held, &Ingress.release/1)
    assert %{used_bytes: 0, messages: 0} = snapshot(table)
  end

  test "owner deaths during concurrent sends and audits delete all rows and refresh the cache", %{
    table: table
  } do
    parent = self()

    recipients =
      for _ <- 1..8,
          do:
            spawn(fn ->
              receive do
                :stop -> :ok
              end
            end)

    monitors = Enum.map(recipients, &Process.monitor/1)
    on_exit(fn -> Enum.each(recipients, &Process.exit(&1, :kill)) end)

    producers =
      for recipient <- recipients do
        Task.async(fn ->
          assert :ok = Ingress.send(recipient, :payload, :info, table)
          send(parent, {:producer_ready, self()})

          receive do
            :continue -> :ok
          end

          for _ <- 1..1_000, do: Ingress.send(recipient, :payload, :info, table)
        end)
      end

    for _ <- producers, do: assert_receive({:producer_ready, _})
    killer = Task.async(fn -> Enum.each(recipients, &Process.exit(&1, :kill)) end)
    Enum.each(producers, &send(&1.pid, :continue))
    for _ <- 1..1_000, do: Ingress.audit(table)
    Task.await(killer)
    Enum.each(producers, &Task.await/1)
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _, :killed})
    Ingress.audit(table)

    assert %{
             messages: 0,
             used_bytes: 0,
             owner_count: 0,
             cached_bytes: 0,
             since_bytes: 0,
             cached_messages: 0,
             since_messages: 0
           } = snapshot(table)
  end

  test "hostile concurrent owners cannot admit beyond 128 MiB from 120 MiB" do
    table = :"stream-ingress-hostile-#{System.unique_integer([:positive])}"
    Ingress.create_tables!(table: table)

    owners =
      for _ <- 1..4,
          do:
            spawn(fn ->
              receive do
                :stop -> :ok
              end
            end)

    on_exit(fn -> Enum.each(owners, &Process.exit(&1, :kill)) end)
    mib = 1_024 * 1_024

    held =
      for owner <- owners do
        assert {:ok, token} = Ingress.reserve(table, owner, 30 * mib)
        token
      end

    assert %{used_bytes: used} = snapshot(table)
    assert used == 120 * mib

    # No auditor runs during this interval. All 128 owners race for 8 MiB.
    results =
      1..128
      |> Task.async_stream(
        fn _ ->
          case Ingress.reserve(table, self(), mib) do
            {:ok, token} -> {:accepted, token, Ingress.stats(table).admission_bytes}
            {:error, :node_capacity} -> :refused
          end
        end,
        max_concurrency: 128
      )
      |> Enum.map(fn {:ok, result} -> result end)

    accepted =
      for {:accepted, token, used} <- results do
        assert used <= 128 * mib
        token
      end

    assert length(accepted) == 8
    assert Enum.count(results, &(&1 == :refused)) == 120
    assert Ingress.stats(table).admission_bytes == 128 * mib
    # Occupancy remains the last audit's live-owner sample, not this tick's budget.
    assert Ingress.stats(table).used_bytes == 120 * mib
    Enum.each(held ++ accepted, &Ingress.release/1)
    assert %{used_bytes: 0, cached_bytes: 0, since_bytes: 0} = snapshot(table)
  end

  test "supervised auditor restart refreshes stale over-limit usage after drain", %{table: table} do
    name = :"stream-ingress-audit-#{System.unique_integer([:positive])}"
    auditor = start_supervised!({Ingress, name: name, table: table})
    owners = for _ <- 1..4, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(owners, &Process.exit(&1, :kill)) end)

    tokens =
      for owner <- owners do
        assert {:ok, token} = Ingress.reserve(table, owner, 16_384)
        token
      end

    Ingress.audit(table)
    assert %{admission_bytes: 65_536} = Ingress.stats(table)
    assert {:error, :node_capacity} = Ingress.reserve(table, self(), 1)
    :ok = :sys.suspend(auditor)
    Enum.each(tokens, &Ingress.release/1)
    # Suspension prevents the old worker's periodic audit from refreshing drain.
    # Release changes only owner rows. The old pressure sample still refuses.
    assert {:error, :node_capacity} = Ingress.reserve(table, self(), 1)

    Process.exit(auditor, :kill)

    # Observe automatic recovery without a manual audit. This does not distinguish
    # the replacement's init audit from its first periodic tick.
    await_recovered(name, auditor, table)
    assert {:ok, token} = Ingress.reserve(table, self(), 1)
    Ingress.release(token)
    assert %{used_bytes: 0} = snapshot(table)
  end

  defp await_recovered(name, old, table, remaining \\ 1_000)
  defp await_recovered(_name, _old, _table, 0), do: flunk("auditor did not recover")

  defp await_recovered(name, old, table, remaining) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        if Ingress.stats(table).admission_bytes >= 65_536 do
          receive do
          after
            1 -> await_recovered(name, old, table, remaining - 1)
          end
        end

      _ ->
        receive do
        after
          1 -> await_recovered(name, old, table, remaining - 1)
        end
    end
  end

  defp snapshot(table) do
    Ingress.audit(table)
    Ingress.stats(table)
  end

  test "the public fanout entrypoint admits before its GenServer mailbox" do
    profile = "ingress-fanout-#{System.unique_integer([:positive])}"
    pid = start_supervised!({ClientSubscriptionRegistry, {profile, 1}})

    :ok = :sys.suspend(pid)

    try do
      payload = %{data: :binary.copy("x", 32_768)}
      charge = :erlang.external_size({:dispatch, {:newHeads}, payload})
      capacity = div(Ingress.stats().owner_bytes, charge)

      results =
        for _ <- 1..2_048,
            do: ClientSubscriptionRegistry.dispatch(profile, 1, {:newHeads}, payload)

      assert Enum.count(results, &(&1 == :ok)) == capacity
      assert Enum.count(results, &match?({:error, _}, &1)) == 2_048 - capacity
      assert {:message_queue_len, ^capacity} = Process.info(pid, :message_queue_len)
      assert {:messages, queued} = Process.info(pid, :messages)
      assert Enum.count(queued, &match?({:"$gen_cast", {:stream_ingress, _, _}}, &1)) == capacity
    after
      :sys.resume(pid)
    end
  end
end
