defmodule Lasso.BlockPublication.ClusterTest do
  use ExUnit.Case, async: false
  use Lasso.Test.PublicationDBCase
  import Ecto.Query
  alias Lasso.Test.BlockPublicationPeer, as: Peer
  alias Lasso.BlockPublication.Operator
  alias Lasso.BlockPublication.Postgres, as: BlockPublicationJournal
  alias Lasso.Test.LocalPeers

  @moduletag :integration
  @moduletag timeout: 120_000

  test "three BEAM instances reconcile PostgreSQL grants through interruption and worker restart" do
    nodes = LocalPeers.start(3, "publication", peer_env())
    key = {"cluster-" <> Ecto.UUID.generate(), 1}
    {profile, _} = key
    members = ["a", "b", "c"]

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = BlockPublicationJournal.ensure(key, members, 60_000)
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile == ^profile))
      end)
    end)

    for {node, member} <- Enum.zip(nodes, members),
        do: assert(:ok == :erpc.call(node, Peer, :configure, [member, members, key]))

    eventually(fn -> reads(nodes, key) == [ok: 100, ok: 100, ok: 100] end)

    for node <- nodes, do: :erpc.call(node, Peer, :journal_available, [false])
    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 101])
    Process.sleep(300)
    assert reads(nodes, key) == [ok: 100, ok: 100, ok: 100]
    for node <- nodes, do: :erpc.call(node, Peer, :journal_available, [true])

    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 101])
    eventually(fn -> Enum.any?(reads(nodes, key), &(&1 == {:ok, 101})) end)

    assert Enum.all?(reads(nodes, key), fn result ->
             result == {:ok, 101} or match?({:error, _}, result)
           end)

    eventually(fn -> reads(nodes, key) == [ok: 101, ok: 101, ok: 101] end)

    [a, b, c] = nodes
    assert :ok == :erpc.call(c, Peer, :suspend, [])
    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 102])
    Process.sleep(400)
    assert reads(nodes, key) == [ok: 101, ok: 101, ok: 101]
    assert true == :erpc.call(a, Peer, :restart_worker, [])
    assert reads(nodes, key) == [ok: 101, ok: 101, ok: 101]
    assert :ok == :erpc.call(c, Peer, :resume, [])
    eventually(fn -> reads(nodes, key) == [ok: 102, ok: 102, ok: 102] end)

    assert :ok == :erpc.call(b, Lasso.BlockPublication.Runtime, :quiesce, [])
    assert {:error, :member_retired} == :erpc.call(b, Peer, :read, [key])
    assert true == :erpc.call(b, Peer, :restart_worker, [])
    assert {:error, :member_retired} == :erpc.call(b, Peer, :read, [key])
    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 103])
    Process.sleep(300)
    assert {:ok, 102} == :erpc.call(a, Peer, :read, [key])

    {old_boot, new_boot} = :erpc.call(b, Peer, :restart_application, [])
    refute old_boot == new_boot
    eventually(fn -> reads(nodes, key) == [ok: 103, ok: 103, ok: 103] end)

    :erpc.call(b, Peer, :journal_available, [false])
    {unfenced_boot, replacement_boot} = :erpc.call(b, Peer, :restart_application, [])
    refute unfenced_boot == replacement_boot
    assert {:error, :publication_bootstrapping} == :erpc.call(b, Peer, :read, [key])
    assert {:error, :publication_bootstrapping} == :erpc.call(b, Peer, :read, [{"public", 1}])
    :erpc.call(b, Peer, :journal_available, [true])
    eventually(fn -> :erpc.call(b, Peer, :read, [key]) == {:error, :member_not_admitted} end)
    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 104])
    Process.sleep(300)
    assert {:ok, 103} == :erpc.call(a, Peer, :read, [key])

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} =
               Operator.record_external_fence(
                 key,
                 "b",
                 unfenced_boot,
                 "Previous application was stopped by this test"
               )
    end)

    eventually(fn -> reads(nodes, key) == [ok: 104, ok: 104, ok: 104] end)
    assert :ok == :erpc.call(b, Lasso.BlockPublication.Runtime, :quiesce, [])

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = Operator.remove_fenced_member(key, "b")
    end)

    for node <- [a, c], do: :erpc.call(node, Peer, :set_height, [key, 105])
    eventually(fn -> reads([a, c], key) == [ok: 105, ok: 105] end)

    previous =
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        previous = BlockPublicationJournal.get(key)
        assert {:ok, _} = Operator.disable(key)
        previous
      end)

    eventually(fn -> reads([a, c], key) == [:unmanaged, :unmanaged] end)

    for node <- [a, c] do
      refute :erpc.call(node, Peer, :tracked?, [key])
      refute :erpc.call(node, Peer, :replay, [key, previous])
      assert :unmanaged == :erpc.call(node, Peer, :read, [key])
      assert true == :erpc.call(node, Peer, :restart_worker, [])
      :erpc.call(node, Peer, :set_height, [key, 106])
    end

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = Operator.enable(key)
    end)

    eventually(fn -> reads([a, c], key) == [ok: 106, ok: 106] end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = Operator.add_member(key, "never-joined")
      assert {:ok, _} = Operator.disable(key)
    end)

    eventually(fn -> reads([a, c], key) == [:unmanaged, :unmanaged] end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert BlockPublicationJournal.get(key)["minimum_height"] == 106

      assert {:ok, %{"phase" => "disabled"}} =
               Operator.remove_fenced_member(key, "never-joined")

      assert {:ok, %{"phase" => "active"}} = Operator.enable(key)
    end)

    for node <- [a, c], do: :erpc.call(node, Peer, :set_height, [key, 107])
    eventually(fn -> reads([a, c], key) == [ok: 107, ok: 107] end)

    {retired_boot, replacement_boot} = :erpc.call(c, Peer, :restart_application, [])
    refute retired_boot == replacement_boot
    eventually(fn -> reads([a, c], key) == [ok: 107, ok: 107] end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      state = BlockPublicationJournal.get(key)
      assert state["fenced_boots"][retired_boot] == "c"
      assert state["members"]["c"] == replacement_boot
      assert state["minimum_height"] == 107
    end)

    retained_keys =
      for _ <- 1..32, do: {"cluster-" <> Ecto.UUID.generate(), 1}

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        profiles = Enum.map(retained_keys, &elem(&1, 0))
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile in ^profiles))
      end)
    end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} =
               Repo.transaction(fn ->
                 for retained_key <- retained_keys do
                   assert {:ok, _} = BlockPublicationJournal.ensure(retained_key, ["c"], 60_000)

                   assert {:ok, _} =
                            BlockPublicationJournal.command(
                              retained_key,
                              {:join, "c", replacement_boot, 90}
                            )

                   assert {:ok, %{"phase" => "disabled"}} =
                            BlockPublicationJournal.command(retained_key, :disable)
                 end
               end)
    end)

    :erpc.call(c, Peer, :block_history, [retained_keys, self()])

    try do
      shutdown =
        Task.async(fn -> :erpc.call(c, Lasso.BlockPublication.Runtime, :quiesce, [1_000]) end)

      assert_receive {:fencing_history, cleanup_worker, _}, 2_000

      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        state = BlockPublicationJournal.get(key)
        assert state["fenced_boots"][replacement_boot] == "c"
        assert state["minimum_height"] == 107
      end)

      assert {:error, :shutdown_timeout} = Task.await(shutdown, 2_000)
      refute :erpc.call(c, Process, :alive?, [cleanup_worker])
      assert {:error, :member_retired} == :erpc.call(c, Peer, :read, [key])
    after
      :erpc.call(c, Peer, :block_history, [[], nil])
    end

    {^replacement_boot, next_boot} = :erpc.call(c, Peer, :restart_application, [])
    refute replacement_boot == next_boot
    eventually(fn -> reads([a, c], key) == [ok: 107, ok: 107] end)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      for retained_key <- retained_keys do
        state = BlockPublicationJournal.get(retained_key)
        assert state["fenced_boots"][replacement_boot] == "c"
        assert state["minimum_height"] == 90
        assert state["phase"] == "disabled"
      end
    end)

    :erpc.call(c, Peer, :journal_available, [false])
    :erpc.call(c, Peer, :notifications_available, [false])

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = Operator.disable(key)
    end)

    eventually(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        state = BlockPublicationJournal.get(key)
        state["closed"]["a"] == state["members"]["a"]
      end)
    end)

    assert {:ok, 107} == :erpc.call(c, Peer, :read, [key])

    assert {:error, :journal_unavailable} ==
             :erpc.call(c, Lasso.BlockPublication.Runtime, :quiesce, [])

    assert {:error, :member_retired} == :erpc.call(c, Peer, :read, [key])

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      state = BlockPublicationJournal.get(key)

      assert {:ok, %{"phase" => "disabled", "minimum_height" => 107}} =
               Operator.record_external_fence(
                 key,
                 "c",
                 state["members"]["c"],
                 "Runtime quiescence permanently closed its serving gate"
               )
    end)

    eventually(fn -> :erpc.call(a, Peer, :read, [key]) == :unmanaged end)
  end

  test "four scopes close concurrently without blocking the runtime or opening before durable acknowledgments" do
    nodes = LocalPeers.start(2, "closure", peer_env())
    keys = for _ <- 1..4, do: {"cluster-" <> Ecto.UUID.generate(), 1}
    profiles = Enum.map(keys, &elem(&1, 0))
    members = ["a", "b"]

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      for key <- keys, do: assert({:ok, _} = BlockPublicationJournal.ensure(key, members, 60_000))
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile in ^profiles))
      end)
    end)

    # The second instance joins under a member name other than its node ID.
    for {node, member, node_id} <- Enum.zip([nodes, members, [nil, "closure-host-b"]]) do
      for key <- keys, do: :erpc.call(node, Peer, :set_height, [key, 100])

      assert :ok ==
               :erpc.call(node, Peer, :configure, [member, members, hd(keys), [node_id: node_id]])
    end

    eventually(fn -> Enum.all?(keys, &(reads(nodes, &1) == [ok: 100, ok: 100])) end)
    for node <- nodes, do: :erpc.call(node, Peer, :block_closures, [self()])

    try do
      for node <- nodes, key <- keys, do: :erpc.call(node, Peer, :set_height, [key, 101])

      workers =
        for _ <- 1..8 do
          assert_receive {:closure_waiting, node, pid, key}, 2_000
          {node, pid, key}
        end

      assert MapSet.new(Enum.map(workers, fn {node, _, key} -> {node, key} end)) ==
               MapSet.new(for node <- nodes, key <- keys, do: {node, key})

      for node <- nodes do
        state = :erpc.call(node, :sys, :get_state, [Lasso.BlockPublication.Runtime, 1_000])
        assert map_size(state.closure_tasks) == 4
        send({Lasso.BlockPublication.Runtime, node}, :publication_changed)
      end

      for key <- keys,
          do:
            assert(
              reads(nodes, key) == [error: :publication_changing, error: :publication_changing]
            )

      refute_receive {:closure_waiting, _, _, _}, 150

      [restarting | _] = nodes
      retired_workers = for {^restarting, pid, _} <- workers, do: pid
      monitors = Enum.map(retired_workers, &Process.monitor/1)
      :erpc.call(restarting, Peer, :crash_worker, [])

      for monitor <- monitors do
        assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000
      end

      replacements =
        for _ <- 1..4 do
          assert_receive {:closure_waiting, ^restarting, pid, key}, 2_000
          refute pid in retired_workers
          {restarting, pid, key}
        end

      assert MapSet.new(Enum.map(replacements, &elem(&1, 2))) == MapSet.new(keys)

      for key <- keys,
          do:
            assert(
              reads(nodes, key) == [error: :publication_changing, error: :publication_changing]
            )

      refute_receive {:closure_waiting, _, _, _}, 150
      workers = Enum.reject(workers, fn {node, _, _} -> node == restarting end) ++ replacements
      for node <- nodes, do: :erpc.call(node, Peer, :block_closures, [nil])
      for {_, pid, _} <- workers, do: send(pid, :continue)
      eventually(fn -> Enum.all?(keys, &(reads(nodes, &1) == [ok: 101, ok: 101])) end)
    after
      for node <- nodes, do: :erpc.call(node, Peer, :block_closures, [nil])
    end
  end

  test "unchanged evidence avoids writes and committed publications survive journal read failure" do
    [a, b] = nodes = LocalPeers.start(2, "idle", peer_env(pool_size: 4))
    key = {"idle-" <> Ecto.UUID.generate(), 1}
    {profile, _} = key

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = BlockPublicationJournal.ensure(key, ["a", "b"], 60_000)
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile == ^profile))
      end)
    end)

    for {node, member} <- Enum.zip(nodes, ["a", "b"]),
        do: assert(:ok == :erpc.call(node, Peer, :configure, [member, ["a", "b"], key]))

    eventually(fn -> reads(nodes, key) == [ok: 100, ok: 100] end)
    for node <- nodes, do: :erpc.call(node, Peer, :observe_commands, [self()])

    for _ <- 1..4 do
      assert_receive {:provider_probe, ^a, ^key, :latest}, 1_000
      assert_receive {:provider_probe, ^b, ^key, :latest}, 1_000
    end

    refute_receive {:journal_command, _, ^key, {:propose, _, _, _}}, 100

    :erpc.call(a, Peer, :set_height, [key, 101])

    eventually(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        state = BlockPublicationJournal.get(key)
        state["phase"] == "preparing" and Map.has_key?(state["ready"], "a")
      end)
    end)

    :erpc.call(a, Peer, :observe_commands, [nil])
    # Flush the single successful preparation recorded before observation resumes.
    flush_commands(key)
    :erpc.call(a, Peer, :observe_commands, [self()])
    for _ <- 1..4, do: assert_receive({:provider_probe, ^b, ^key, :prepare}, 1_000)
    refute_receive {:journal_command, ^a, ^key, {:ready, _, _, _, _}}, 100
    assert_receive {:provider_probe, ^a, ^key, :prepare}, 1_000
    assert reads(nodes, key) == [ok: 100, ok: 100]
    anchor = "0x" <> String.duplicate("1", 64)
    for node <- nodes, do: :erpc.call(node, Peer, :set_anchor, [key, anchor])
    :erpc.call(b, Peer, :set_height, [key, 101])
    eventually(fn -> reads(nodes, key) == [ok: 101, ok: 101] end)

    :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, "block_publications")
    :erpc.call(b, Peer, :changes_available, [false])
    for node <- nodes, do: :erpc.call(node, Peer, :block_closures, [self()])
    for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 102])

    assert_receive {:closure_waiting, ^a, a_worker, ^key}, 2_000
    assert_receive {:closure_waiting, ^b, b_worker, ^key}, 2_000
    :ok = :erpc.call(b, Peer, :delay_reconciliation, [30_000])
    assert_receive {:reconciliation_delayed, ^b}, 1_000
    flush_commands(key)
    send(a_worker, :continue)

    eventually(fn ->
      state = :erpc.call(b, :sys, :get_state, [Lasso.BlockPublication.Runtime])
      is_binary(state.snapshots[key]["closed"]["a"])
    end)

    send(b_worker, :continue)
    assert_receive {:closure_waiting, ^b, retry_worker, ^key}, 2_000
    refute retry_worker == b_worker
    assert reads(nodes, key) == [error: :publication_changing, error: :publication_changing]
    send(retry_worker, :continue)
    eventually(fn -> reads(nodes, key) == [ok: 102, ok: 102] end)
    refute_received {:journal_changes, ^b, [^key]}
    assert_receive :publication_changed, 1_000
    refute_received {:publication_committed, ^key, _}

    for node <- nodes, do: :erpc.call(node, Peer, :block_closures, [nil])
    :erpc.call(b, Peer, :changes_available, [true])
    :erpc.call(b, Peer, :block_changes, [self()])
    :erpc.call(b, :erlang, :send, [Lasso.BlockPublication.Runtime, :reconcile])
    assert_receive {:journal_changes_waiting, ^b, read_worker, {:ok, stale_publications}}, 2_000

    try do
      assert Map.new(stale_publications)[key]["published"]["height"] == 102
      for node <- nodes, do: :erpc.call(node, Peer, :set_height, [key, 103])
      eventually(fn -> reads(nodes, key) == [ok: 103, ok: 103] end, 20)
      refute_received {:journal_changes_waiting, ^b, _, _}
    after
      :erpc.call(b, Peer, :block_changes, [nil])
      send(read_worker, :continue)
    end

    eventually(fn ->
      state = :erpc.call(b, :sys, :get_state, [Lasso.BlockPublication.Runtime])
      is_nil(state.reconciliation) and state.snapshots[key]["published"]["height"] == 103
    end)
  end

  test "fleet pushes wake the runtime and a scope created during an inventory is read once it ends" do
    [a, b] = nodes = LocalPeers.start(2, "wake", peer_env())
    key = {"wake-" <> Ecto.UUID.generate(), 1}
    {profile, _} = key

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile == ^profile))
      end)
    end)

    for {node, member} <- Enum.zip(nodes, ["a", "b"]),
        do: assert(:ok == :erpc.call(node, Peer, :configure, [member, ["a", "b"], key]))

    runtime = :erpc.call(a, Process, :whereis, [Lasso.BlockPublication.Runtime])

    for _ <- 1..5 do
      :erpc.call(a, Phoenix.PubSub, :local_broadcast, [
        Lasso.PubSub,
        Lasso.Topics.config_profile_changes(),
        {:fleet_updated, :erpc.call(a, Lasso.Fleet.SystemView, :current, [])}
      ])
    end

    assert %{} = :erpc.call(a, :sys, :get_state, [Lasso.BlockPublication.Runtime])
    assert :erpc.call(a, Process, :whereis, [Lasso.BlockPublication.Runtime]) == runtime

    # b manages no scope, so only an announcement read at once, not its 60 s idle
    # inventory, can install the scope within the deadline below. A reconcile sent
    # while b's startup inventory runs is dropped, so the read is held only after it.
    eventually(fn ->
      is_nil(:erpc.call(b, :sys, :get_state, [Lasso.BlockPublication.Runtime]).reconciliation)
    end)

    :erpc.call(b, Peer, :block_changes, [self()])
    :erpc.call(b, :erlang, :send, [Lasso.BlockPublication.Runtime, :reconcile])
    assert_receive {:journal_changes_waiting, ^b, read_worker, {:ok, _}}, 2_000

    try do
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, _} = BlockPublicationJournal.ensure(key, ["a", "b"], 60_000)
      end)

      :erpc.call(b, :erlang, :send, [Lasso.BlockPublication.Runtime, :publication_changed])
    after
      :erpc.call(b, Peer, :block_changes, [nil])
      send(read_worker, :continue)
    end

    eventually(
      fn ->
        state = :erpc.call(b, :sys, :get_state, [Lasso.BlockPublication.Runtime])
        Map.has_key?(state.snapshots, key)
      end,
      10
    )
  end

  test "a slow inventory delays a missed commit by at most one tick plus its duration" do
    [_, b] = nodes = LocalPeers.start(2, "slow", peer_env())
    key = {"slow-" <> Ecto.UUID.generate(), 1}
    {profile, _} = key

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = BlockPublicationJournal.ensure(key, ["a", "b"], 60_000)
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile == ^profile))
      end)
    end)

    for {node, member} <- Enum.zip(nodes, ["a", "b"]),
        do: assert(:ok == :erpc.call(node, Peer, :configure, [member, ["a", "b"], key]))

    eventually(fn -> reads(nodes, key) == [ok: 100, ok: 100] end)

    # b reads an unannounced commit only through its inventory, which takes 1.5 s.
    :ok = :erpc.call(b, Peer, :notifications_available, [false])
    :erpc.call(b, Peer, :delay_changes, [1_500])
    :erpc.call(b, Peer, :observe_commands, [self()])
    assert_receive {:journal_changes, ^b, _}, 2_000
    first = System.monotonic_time(:millisecond)
    assert_receive {:journal_changes, ^b, _}, 2_500
    second = System.monotonic_time(:millisecond)
    assert (second - first) in 1_500..1_900

    {:ok, %{"revision" => revision}} =
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        BlockPublicationJournal.command(key, {:max_age, 90_000})
      end)

    committed = System.monotonic_time(:millisecond)
    installed = await_revision(b, key, revision, [])
    assert installed.at - committed <= 1_500 + 100 + 300
    assert Enum.all?(installed.reads, &(&1 == {:ok, 100}))
  end

  test "every node serves again within two ticks of an operator enable" do
    [a, _] = nodes = LocalPeers.start(2, "enable", peer_env())
    key = {"enable-" <> Ecto.UUID.generate(), 1}
    {profile, _} = key

    Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, _} = BlockPublicationJournal.ensure(key, ["a", "b"], 60_000)
    end)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(p in BlockPublicationJournal, where: p.profile == ^profile))
      end)
    end)

    for {node, member} <- Enum.zip(nodes, ["a", "b"]),
        do:
          assert(
            :ok ==
              :erpc.call(node, Peer, :configure, [member, ["a", "b"], key, [interval_ms: 1_000]])
          )

    eventually(fn -> reads(nodes, key) == [ok: 100, ok: 100] end)

    windows =
      for _ <- 1..3 do
        assert {:ok, _} = :erpc.call(a, Operator, :disable, [key])
        eventually(fn -> Enum.all?(reads(nodes, key), &(not match?({:ok, _}, &1))) end)
        started = System.monotonic_time(:millisecond)
        assert {:ok, _} = :erpc.call(a, Operator, :enable, [key])
        eventually(fn -> reads(nodes, key) == [ok: 100, ok: 100] end, 500, 10)
        System.monotonic_time(:millisecond) - started
      end

    assert Enum.max(windows) < 2_500, "enable-to-serve windows #{inspect(windows)} ms"
  end

  defp await_revision(node, key, revision, reads) do
    reads = [:erpc.call(node, Peer, :read, [key]) | reads]

    cond do
      :erpc.call(node, Lasso.BlockPublication.Gate, :revision, [key]) >= revision ->
        %{at: System.monotonic_time(:millisecond), reads: reads}

      length(reads) < 400 ->
        Process.sleep(10)
        await_revision(node, key, revision, reads)
    end
  end

  defp flush_commands(key) do
    receive do
      {:journal_command, _, ^key, _} -> flush_commands(key)
      {:provider_probe, _, ^key, _} -> flush_commands(key)
      {:journal_changes, _, [^key]} -> flush_commands(key)
    after
      0 -> :ok
    end
  end

  defp peer_env(repo_overrides \\ []) do
    repo =
      :lasso
      |> Application.get_env(Repo)
      |> Keyword.merge([pool: DBConnection.ConnectionPool] ++ repo_overrides)

    [{Repo, repo}, {:block_publication, [journal: Lasso.BlockPublication.Postgres]}]
  end

  defp reads(nodes, key), do: Enum.map(nodes, &:erpc.call(&1, Peer, :read, [key]))
  defp eventually(fun, attempts \\ 150, pause_ms \\ 100)
  defp eventually(fun, 0, _pause_ms), do: assert(fun.())

  defp eventually(fun, attempts, pause_ms) do
    unless fun.() do
      Process.sleep(pause_ms)
      eventually(fun, attempts - 1, pause_ms)
    end
  end
end
