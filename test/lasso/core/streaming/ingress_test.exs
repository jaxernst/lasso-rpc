defmodule Lasso.Core.Streaming.IngressTest do
  use ExUnit.Case, async: false

  import Lasso.Test.Eventually

  alias Lasso.Core.Streaming.{ClientSubscriptionRegistry, Ingress}

  @mib 1_024 * 1_024

  setup do
    %{ingress: start_ingress(node_bytes: 65_536, owner_bytes: 16_384)}
  end

  test "the owner budget must cover at least one floor charge" do
    table = Ingress.create_table!(:"stream-ingress-floor-#{System.unique_integer([:positive])}")
    opts = [name: table, table: table, node_bytes: 4_096]

    assert {:error, {{%ArgumentError{message: "invalid WebSocket ingress limits"}, _}, _}} =
             start_supervised({Ingress, [owner_bytes: 4_095] ++ opts})

    start_supervised!({Ingress, [owner_bytes: 4_096] ++ opts}, id: table)
    assert {:ok, token} = Ingress.reserve(table, self(), 1)
    assert %{used_bytes: 4_096} = Ingress.stats(table)
    Ingress.release(token)
  end

  test "concurrent producers cannot enqueue beyond recipient or node limits", %{ingress: ingress} do
    recipient = idle()

    results =
      1..16
      |> Task.async_stream(
        fn _ ->
          Enum.map(1..100, fn _ -> Ingress.send(recipient, {:payload, "x"}, :info, ingress) end)
        end,
        max_concurrency: 16
      )
      |> Enum.flat_map(fn {:ok, results} -> results end)

    assert Enum.frequencies(results) == %{:ok => 4, {:error, :owner_bytes} => 1_596}
    assert {:message_queue_len, 4} = Process.info(recipient, :message_queue_len)
    assert %{messages: 4, used_bytes: 16_384, rejected: 1_596} = Ingress.stats(ingress)
  end

  test "senders that meet at one recipient are never refused while it has room" do
    ingress = start_ingress([])
    recipient = idle()

    results =
      1..64
      |> Task.async_stream(
        fn _ ->
          for _ <- 1..500 do
            with {:ok, token} <- Ingress.reserve(ingress, recipient, 1),
                 do: Ingress.release(token)
          end
        end,
        max_concurrency: 64
      )
      |> Enum.flat_map(fn {:ok, results} -> results end)
      |> Enum.frequencies()

    assert results == %{ok: 32_000}
    assert %{used_bytes: 0, messages: 0} = Ingress.stats(ingress)
  end

  test "processing failure and duplicate release free a reservation once", %{ingress: ingress} do
    assert :ok = Ingress.send(self(), :payload, :info, ingress)
    assert :ok = Ingress.send(self(), :held, :info, ingress)
    assert_receive {:stream_ingress, token, :payload}
    assert_raise RuntimeError, fn -> Ingress.consume(token, fn -> raise "consumer failed" end) end
    assert %{messages: 1, used_bytes: 4_096, released: 1} = Ingress.stats(ingress)
    Ingress.release(token)
    assert %{messages: 1, used_bytes: 4_096, released: 1} = Ingress.stats(ingress)
  end

  test "many recipients cannot bypass the aggregate node envelope", %{ingress: ingress} do
    results =
      for recipient <- idle(32), _ <- 1..10, do: Ingress.send(recipient, :payload, :info, ingress)

    assert Enum.count(results, &(&1 == :ok)) == 16
    assert %{used_bytes: 65_536, messages: 16} = Ingress.stats(ingress)
  end

  test "refused charges never take the room of one that fits", %{ingress: ingress} do
    [full | _] = owners = idle(4)

    held =
      for {owner, count} <- Enum.zip(owners, [4, 4, 4, 3]), _ <- 1..count do
        assert {:ok, token} = Ingress.reserve(ingress, owner, 4_096)
        token
      end

    # Each needs four times the room that is left, half of them at a recipient that is full too.
    floods =
      for n <- 1..8 do
        loop(fn ->
          owner = if rem(n, 2) == 0, do: full, else: self()
          assert {:error, _} = Ingress.reserve(ingress, owner, 16_384)
        end)
      end

    for _ <- 1..20_000 do
      assert {:ok, token} = Ingress.reserve(ingress, self(), 4_096)
      Ingress.release(token)
    end

    Enum.each(floods, &stop/1)
    assert %{used_bytes: 61_440, messages: 15} = Ingress.stats(ingress)
    Enum.each(held, &Ingress.release/1)
    assert %{used_bytes: 0, messages: 0} = Ingress.stats(ingress)
  end

  test "a processed message frees its room on the node at once" do
    ingress = start_ingress([])
    payload = :binary.copy("x", @mib - 512)
    test = self()

    [first | _] =
      recipients =
      for _ <- 1..128 do
        spawn_link(fn ->
          receive do: (:continue -> :ok)

          receive do
            {:stream_ingress, token, ^payload} -> Ingress.consume(token, fn -> :ok end)
          end

          send(test, :processed)
          Process.sleep(:infinity)
        end)
      end

    for recipient <- recipients, do: assert(:ok = Ingress.send(recipient, payload, :info, ingress))
    late = idle()
    assert {:error, :node_capacity} = Ingress.send(late, payload, :info, ingress)

    send(first, :continue)
    assert_receive :processed
    assert :ok = Ingress.send(late, payload, :info, ingress)
    assert {:error, :node_capacity} = Ingress.send(late, payload, :info, ingress)
  end

  test "hostile concurrent owners cannot admit beyond 128 MiB from 120 MiB" do
    ingress = start_ingress([])
    for owner <- idle(4), do: assert({:ok, _} = Ingress.reserve(ingress, owner, 30 * @mib))

    results =
      idle(128)
      |> Task.async_stream(&Ingress.reserve(ingress, &1, @mib), max_concurrency: 128)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 8
    assert Enum.count(results, &(&1 == {:error, :node_capacity})) == 120
    assert %{used_bytes: used} = Ingress.stats(ingress)
    assert used == 128 * @mib
  end

  test "processes killed at any point give back exactly what they held, under constant traffic" do
    ingress = start_ingress([])
    held = idle()
    assert {:ok, _} = Ingress.reserve(ingress, held, 10 * @mib)

    churn = fn owner ->
      with {:ok, token} <- Ingress.reserve(ingress, owner, @mib), do: Ingress.release(token)
    end

    # These never pause while the others die.
    steady = for _ <- 1..4, do: loop(fn -> churn.(self()) end)

    for _ <- 1..50 do
      # Each is killed while it reserves and releases for itself, and two others do so for it.
      victims = for _ <- 1..4, do: spawn(fn -> forever(fn -> churn.(self()) end) end)
      others = for victim <- victims, _ <- 1..2, do: loop(fn -> churn.(victim) end)
      Process.sleep(2)
      Enum.each(victims, &Process.exit(&1, :kill))
      Enum.each(others, &stop/1)
    end

    # The held charge, and at most one for each steady process.
    assert_eventually(fn -> Ingress.stats(ingress).used_bytes in (10 * @mib)..(14 * @mib) end,
      timeout: 1_000
    )

    Enum.each(steady, &stop/1)
    assert %{used_bytes: used, messages: 1, reclaimed: reclaimed} = Ingress.stats(ingress)
    assert used == 10 * @mib
    assert reclaimed > 0
  end

  test "a sender killed while it waits for an answer is not charged", %{ingress: ingress} do
    pid = Process.whereis(ingress)
    :ok = :sys.suspend(pid)
    test = self()
    sender = spawn(fn -> Ingress.send(test, :payload, :info, ingress) end)
    monitor = Process.monitor(sender)
    assert_eventually(fn -> Process.info(pid, :message_queue_len) == {:message_queue_len, 1} end)
    Process.exit(sender, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^sender, :killed}
    :ok = :sys.resume(pid)
    assert %{used_bytes: 0, messages: 0} = Ingress.stats(ingress)
  end

  test "a restart keeps what is queued and counts what was released meanwhile", %{
    ingress: ingress
  } do
    tokens =
      for owner <- idle(4) do
        assert {:ok, token} = Ingress.reserve(ingress, owner, 16_384)
        token
      end

    old = Process.whereis(ingress)
    :ok = :sys.suspend(old)
    # The old process never reads this release.
    Ingress.release(hd(tokens))
    Process.exit(old, :kill)
    assert_eventually(fn -> Process.whereis(ingress) not in [nil, old] end)

    assert %{used_bytes: 49_152, messages: 3} = Ingress.stats(ingress)
    assert {:ok, _} = Ingress.reserve(ingress, self(), 16_384)
    assert {:error, :node_capacity} = Ingress.reserve(ingress, idle(), 1)
    Enum.each(tokens, &Ingress.release/1)
    assert %{used_bytes: 16_384, messages: 1} = Ingress.stats(ingress)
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

  defp start_ingress(opts) do
    name = Ingress.create_table!(:"stream-ingress-test-#{System.unique_integer([:positive])}")
    start_supervised!({Ingress, [name: name, table: name] ++ opts}, id: name)
    name
  end

  defp idle, do: hd(idle(1))

  defp idle(count) do
    pids = for _ <- 1..count, do: spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)
    pids
  end

  # Repeats `fun` until stopped, always at the end of a turn.
  defp loop(fun) do
    Task.async(fn -> until_stopped(fun) end)
  end

  defp until_stopped(fun) do
    fun.()

    receive do
      :stop -> :ok
    after
      0 -> until_stopped(fun)
    end
  end

  defp stop(task) do
    send(task.pid, :stop)
    Task.await(task)
  end

  defp forever(fun) do
    fun.()
    forever(fun)
  end
end
