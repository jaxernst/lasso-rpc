defmodule Lasso.Harness.FleetProjectionTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Config.ChainConfig.Routing
  alias Lasso.Core.Streaming.{InstanceSubscriptionManager, UpstreamSubscriptionPool}
  alias Lasso.Fleet.Source
  alias Lasso.Providers.{Catalog, InstanceId, InstanceState, InstanceSupervisor, SocketSupervisor}
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle}

  @moduletag :harness
  @moduletag feature: ["core-config-4"]
  @method "eth_gasPrice"
  @raw "0x02f86c0180843b9aca0082520894111111111111111111111111111111111111111180c0"
  @marker_base 1_048_576
  @marker_step 4_096

  defmodule Builder do
    @behaviour Lasso.Fleet.Projection
    def build(input), do: Application.fetch_env!(:lasso, :projection_fixture).(input)
  end

  defmodule Adapter do
    @behaviour Lasso.RPC.ProviderCapacity
    def acquire(kind, facts),
      do: Application.fetch_env!(:lasso, :projection_capacity).(kind, facts)

    def release({owner, ref, on_release}) do
      on_release.()
      send(owner, {:released, ref})
      :ok
    end
  end

  setup do
    owner = self()
    builds = :atomics.new(1, [])

    Application.put_env(:lasso, :projection_fixture, fn input ->
      build = :atomics.add_get(builds, 1, 1)
      send(owner, {:projection_built, build, input.profiles})

      protected =
        for {_id, %{targets: targets, profiles: profiles}} <- input.instances,
            Enum.any?(profiles, &String.ends_with?(&1, "-protected")),
            {:instance, _, :ws} = target <- targets,
            do: target

      {:ok, %{build: build, marker: marker(build), protected: protected}}
    end)

    slot = :atomics.new(1, [])

    Application.put_env(:lasso, :projection_capacity, fn
      :dispatch, %{origin: :client, target: target, projection: projection} ->
        send(owner, {:capacity, :dispatch, target, build(projection)})
        {:ok, nil}

      :dispatch, %{origin: :system, target: target, projection: projection} ->
        send(owner, {:capacity, :system_dispatch, target, build(projection)})
        {:ok, nil}

      :connection, %{target: target, projection: projection} ->
        protected? = projection != nil and target in projection.protected

        cond do
          not protected? ->
            send(owner, {:capacity, :connection, target, build(projection)})
            {:ok, nil}

          :atomics.compare_exchange(slot, 1, 0, 1) == :ok ->
            ref = make_ref()
            send(owner, {:capacity, :connection, target, build(projection), {:granted, ref}})
            {:ok, {owner, ref, fn -> :atomics.put(slot, 1, 0) end}}

          true ->
            send(owner, {:capacity, :connection, target, build(projection), :denied})
            {:deny, 100, :protected_socket}
        end

      :subscription, %{target: target, projection: projection} ->
        send(owner, {:capacity, :subscription, target, build(projection)})
        {:ok, nil}

      _kind, _facts ->
        {:ok, nil}
    end)

    Application.put_env(:lasso, :fleet_projection, Builder)
    Application.put_env(:lasso, :provider_capacity, Adapter)
    original = ConfigStore.published_fleet().documents
    source = make_ref()

    on_exit(fn ->
      for key <- [
            :fleet_projection,
            :provider_capacity,
            :projection_fixture,
            :projection_capacity,
            :catalog_publication_barrier
          ],
          do: Application.delete_env(:lasso, key)

      :ok = Source.push({source, :restore, original})
    end)

    %{original: original, source: source}
  end

  test "a socket opens once its publication commits, under that projection, within the limit",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-overlap")
    first = document("overlap-first-protected", upstream, "/first")
    second = document("overlap-second-protected", upstream, "/second")
    [first_ws, second_ws] = Enum.map([first, second], &ws_target/1)

    try do
      assert :ok = Source.push({source, 1, original ++ [first]})
      first_build = built_for(first)
      assert_receive {:capacity, :connection, ^first_ws, ^first_build, {:granted, lease}}, 5_000

      publisher = hold_publication()
      assert {:error, :timeout} = Source.push({source, 2, original ++ [first, second]}, 50)
      second_build = built_for(second)

      assert_receive {:catalog_publication_phase, ^publisher, ref, :after_catalog_populate, _},
                     5_000

      refute_receive {:capacity, :connection, ^second_ws, _, _}, 200

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, :after_catalog_populate})
      assert_receive {:capacity, :connection, ^second_ws, ^second_build, :denied}, 5_000
      refute_received {:capacity, :connection, ^second_ws, _, {:granted, _}}
      refute_received {:released, ^lease}
    after
      Fleet.stop(upstream)
    end
  end

  test "a late commit keeps driving capacity while newer builds are rejected",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-late")
    Fleet.script(upstream, @method, [], {:answer, "0x1"})
    previous = document("late-previous", upstream, "/previous")
    visible = document("late-visible", upstream, "/visible")

    try do
      assert :ok = Source.push({source, 1, original ++ [previous]})
      built_for(previous)
      publisher = hold_publication()
      assert {:error, :timeout} = Source.push({source, 2, original ++ [visible]}, 50)
      visible_build = built_for(visible)

      assert_receive {:catalog_publication_phase, ^publisher, ref, :after_catalog_populate, _},
                     5_000

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, :after_catalog_populate})
      :sys.get_state(publisher)
      assert {:ok, _} = ConfigStore.get_profile(visible.profile_id)
      assert served_under(visible) == visible_build

      invalid =
        put_in(visible, [:chains, "anvil"], %{chain(visible) | providers: [bad_url(visible)]})

      fixture = Application.fetch_env!(:lasso, :projection_fixture)

      rejections = [
        {fn -> :ok end, {source, 1, original ++ [visible]}, {:stale_revision, 2}},
        {fn -> :ok end, {source, 3, original ++ [invalid]}, :invalid_provider_url},
        {fn -> refuse_projection(fn _ -> {:error, :over_quota} end) end,
         {source, 3, original ++ [visible]}, {:projection_rejected, :over_quota}},
        {fn -> refuse_projection(fn _ -> raise "projection failed" end) end,
         {source, 3, original ++ [visible]}, :projection_failed},
        {fn -> refuse_projection(fn _ -> {:ok, nil} end) end, {source, 3, original ++ [visible]},
         :projection_failed}
      ]

      for {arrange, snapshot, reason} <- rejections do
        arrange.()
        assert {:error, error} = Source.push(snapshot)
        assert error == reason or (is_tuple(error) and elem(error, 0) == reason)
        Application.put_env(:lasso, :projection_fixture, fixture)
        refute_received {:projection_built, _, _}
        assert served_under(visible) == visible_build
        assert Catalog.snapshot().source_revisions[source] == 2
      end

      Settle.await("only the visible projection is live", fn ->
        if live_builds() == MapSet.new([visible_build]), do: {:ok, :settled}
      end)
    after
      Fleet.stop(upstream)
    end
  end

  test "failed publications leave no projection behind", %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-outage")
    acknowledged = document("outage-acknowledged", upstream, "/acknowledged")

    try do
      assert :ok = Source.push({source, 1, original ++ [acknowledged]})
      acknowledged_build = built_for(acknowledged)

      without_commit_storage(fn ->
        for n <- 1..12 do
          attempt = document("outage-attempt-#{n}", upstream, "/outage-#{n}")

          assert {:error, :fleet_tables_unavailable} =
                   Source.push({source, 2, original ++ [acknowledged, attempt]})

          built_for(attempt)
          assert GenServer.whereis(InstanceSupervisor.via_name(instance_id(attempt))) == nil

          Settle.await("attempt #{n} projection is reclaimed", fn ->
            if live_builds() == MapSet.new([acknowledged_build]), do: {:ok, :settled}
          end)
        end
      end)

      assert Catalog.snapshot().source_revisions[source] == 1
      assert served_under(acknowledged) == acknowledged_build
    after
      Fleet.stop(upstream)
    end
  end

  test "a restarted socket acquires under the committed projection",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-restart")
    document = document("restart-protected", upstream, "/restart")
    ws = ws_target(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      assert_receive {:capacity, :connection, ^ws, ^a, {:granted, first}}, 5_000

      assert :ok = Lasso.Fleet.Publisher.rebuild()
      refute_receive {:projection_built, _, _}, 200
      assert served_under(document) == a

      assert :ok = Source.push({source, 2, original ++ [%{document | name: "Restart B"}]})
      b = built_for(document)
      supervisor = socket_supervisor(document)

      :ok = Supervisor.terminate_child(supervisor, :ws_connection)
      assert_receive {:released, ^first}, 5_000
      {:ok, _} = Supervisor.restart_child(supervisor, :ws_connection)
      assert_receive {:capacity, :connection, ^ws, ^b, {:granted, second}}, 5_000

      Process.exit(supervisor, :kill)
      assert_receive {:released, ^second}, 5_000
      assert_receive {:capacity, :connection, ^ws, ^b, {:granted, _}}, 5_000
    after
      Fleet.stop(upstream)
    end
  end

  test "a socket an abandoned build started never opens",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-abandoned")
    kept = document("abandoned-kept", upstream, "/kept")
    added = document("abandoned-added-protected", upstream, "/added")
    added_ws = ws_target(added)

    try do
      assert :ok = Source.push({source, 1, original ++ [kept]})
      built_for(kept)
      publisher = hold_publication()
      Task.start(fn -> Source.push({source, 2, original ++ [kept, added]}) end)
      built_for(added)

      assert_receive {:catalog_publication_phase, ^publisher, _, :after_catalog_populate, _},
                     5_000

      supervisor = socket_supervisor(added)
      :ok = Supervisor.terminate_child(supervisor, :ws_connection)
      {:ok, _} = Supervisor.restart_child(supervisor, :ws_connection)
      refute_receive {:capacity, :connection, ^added_ws, _, _}, 300
      refute_received {:capacity, :connection, ^added_ws, _}

      Application.delete_env(:lasso, :catalog_publication_barrier)
      Process.exit(publisher, :kill)

      Settle.await("a successor retired the abandoned socket", fn ->
        if Process.whereis(Catalog.Owner) not in [nil, publisher] and
             not Lasso.Fleet.Publisher.recovery_pending?() and socket_supervisor(added) == nil,
           do: {:ok, :retired}
      end)

      refute_received {:capacity, :connection, ^added_ws, _, _}
      refute_received {:capacity, :connection, ^added_ws, _}
      assert Catalog.snapshot().source_revisions[source] == 1
    after
      Fleet.stop(upstream)
    end
  end

  test "a live subscription keeps every event across a publication that retains its socket",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: []} end)
    upstream = Fleet.start!(self(), "projection-retained")
    script_chain(upstream, chain)
    document = gap_document("retained", [upstream])
    [provider] = chain(document).providers
    shared = %{provider | url: upstream.url <> "/shared"}

    attached =
      put_in(gap_document("retained-attached", [upstream]), [:chains, "anvil"], %{
        chain(document)
        | providers: [shared]
      })

    ws = ws_target(document)
    port = LassoWeb.Endpoint.config(:http)[:port]

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      assert_receive {:capacity, :connection, ^ws, ^a}, 5_000
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/retained/priority/31337")
      w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], held: nil, late: nil}
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      w = gap_until(w, &(&1.sub != nil and &1.subs[upstream.name] != nil), "the subscription")
      w = emit(w, chain, w.subs[upstream.name], 101..103)

      renamed = %{document | name: "Retained B"}
      assert :ok = Source.push({source, 2, original ++ [renamed, attached]})
      built_for(attached)
      w = emit(w, chain, w.subs[upstream.name], 104..106)

      assert Enum.map(w.events, &hex(&1["number"])) == Enum.to_list(101..106)
      assert [_] = w.subs[upstream.name]
      refute_received {:capacity, :connection, _, _}
      Rpc.close!(wire)
    after
      Fleet.stop(upstream)
      Agent.stop(chain)
    end
  end

  # The stream's pool is held too, so the manager answers the queued acquisition before the
  # pool learns of the withdrawal.
  test "a queued subscription for an instance a commit withdrew subscribes on the current one",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: []} end)
    upstream = Fleet.start!(self(), "projection-queued")
    script_chain(upstream, chain)
    document = gap_document("queued", [upstream])
    [provider] = chain(document).providers
    moved = %{provider | url: upstream.url <> "/moved"}
    replaced = put_in(document, [:chains, "anvil"], %{chain(document) | providers: [moved]})
    withdrawn = {:instance, InstanceId.derive(31_337, provider), :ws}
    current = {:instance, InstanceId.derive(31_337, moved), :ws}
    manager = InstanceSubscriptionManager.via_socket(InstanceId.socket_id(31_337, provider))
    pool = UpstreamSubscriptionPool.via("queued", 31_337)
    port = LassoWeb.Endpoint.config(:http)[:port]

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      built_for(document)
      Rpc.await_upstream_websocket(rpc(document), upstream)
      :ok = :sys.suspend(manager)
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/queued/priority/31337")
      w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], held: nil, late: nil}
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

      Settle.await("an acquisition queued on the socket's manager", fn ->
        {:messages, messages} = Process.info(GenServer.whereis(manager), :messages)

        if Enum.any?(messages, &match?({:"$gen_call", _, {:acquire, _, _, _, _, _}}, &1)),
          do: {:ok, :queued}
      end)

      :ok = :sys.suspend(pool)

      publication =
        Task.async(fn -> Source.push({source, 2, original ++ [replaced]}, 20_000) end)

      b = built_for(replaced)

      Settle.await("the replacement committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      :ok = :sys.resume(manager)
      :sys.get_state(manager)
      :ok = :sys.resume(pool)
      w = gap_until(w, &(&1.sub != nil and &1.subs[upstream.name] != nil), "the subscription")
      assert_receive {:capacity, :subscription, ^current, ^b}, 5_000
      refute_received {:capacity, :subscription, ^withdrawn, _}
      w = emit(w, chain, w.subs[upstream.name], 101..102)
      assert [_] = w.subs[upstream.name]
      assert :ok = Task.await(publication, 20_000)
      Rpc.close!(wire)
    after
      for server <- [manager, pool], pid <- [GenServer.whereis(server)], pid, do: :sys.resume(pid)
      Fleet.stop(upstream)
      Agent.stop(chain)
    end
  end

  # Retirement is held at the instance supervisor from just before the commit, so the old
  # socket's manager answers the queued acquisition from a committed fleet without its row,
  # then stops with its socket.
  test "a queued subscription on a socket a commit removed subscribes on the current one",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: []} end)
    upstream = Fleet.start!(self(), "projection-removed")
    script_chain(upstream, chain)
    document = gap_document("removed", [upstream])
    [provider] = chain(document).providers
    moved = %{provider | url: upstream.url <> "/moved", ws_url: upstream.ws_url <> "/moved"}
    replaced = put_in(document, [:chains, "anvil"], %{chain(document) | providers: [moved]})
    withdrawn = {:instance, InstanceId.derive(31_337, provider), :ws}
    current = {:instance, InstanceId.derive(31_337, moved), :ws}
    manager = InstanceSubscriptionManager.via_socket(InstanceId.socket_id(31_337, provider))
    pool = UpstreamSubscriptionPool.via("removed", 31_337)
    port = LassoWeb.Endpoint.config(:http)[:port]

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      built_for(document)
      Rpc.await_upstream_websocket(rpc(document), upstream)
      manager_pid = GenServer.whereis(manager)
      monitor = Process.monitor(manager_pid)
      :ok = :sys.suspend(manager_pid)
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/removed/priority/31337")
      w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], held: nil, late: nil}
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

      Settle.await("an acquisition queued on the socket's manager", fn ->
        {:messages, messages} = Process.info(manager_pid, :messages)

        if Enum.any?(messages, &match?({:"$gen_call", _, {:acquire, _, _, _, _, _}}, &1)),
          do: {:ok, :queued}
      end)

      :ok = :sys.suspend(pool)
      publisher = hold_publication()

      publication =
        Task.async(fn -> Source.push({source, 2, original ++ [replaced]}, 20_000) end)

      b = built_for(replaced)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap] do
        assert_receive {:catalog_publication_phase, ^publisher, ref, ^phase, _}, 5_000

        if phase == :before_pointer_swap do
          Application.delete_env(:lasso, :catalog_publication_barrier)
          :ok = :sys.suspend(Lasso.Providers.InstanceDynamicSupervisor)
        end

        send(publisher, {:catalog_publication_continue, ref, phase})
      end

      Settle.await("the replacement committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      refute Map.has_key?(
               Catalog.snapshot().fleet.rows,
               {:ws_socket, InstanceId.socket_id(31_337, provider)}
             )

      :ok = :sys.resume(manager_pid)
      :sys.get_state(manager_pid)
      :ok = :sys.resume(Lasso.Providers.InstanceDynamicSupervisor)
      refute_received {:capacity, :subscription, ^withdrawn, _}
      assert_receive {:DOWN, ^monitor, :process, ^manager_pid, _}, 10_000
      :ok = :sys.resume(pool)
      w = gap_until(w, &(&1.sub != nil and &1.subs[upstream.name] != nil), "the subscription")
      assert_receive {:capacity, :subscription, ^current, ^b}, 5_000
      refute_received {:capacity, :subscription, ^withdrawn, _}
      w = emit(w, chain, w.subs[upstream.name], 101..102)
      assert [_] = w.subs[upstream.name]
      assert :ok = Task.await(publication, 20_000)
      Rpc.close!(wire)
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for server <- [manager, pool, Lasso.Providers.InstanceDynamicSupervisor],
          pid <- [GenServer.whereis(server)],
          pid,
          do: :sys.resume(pid)

      Fleet.stop(upstream)
      Agent.stop(chain)
    end
  end

  # Two profiles share one instance. The commit moves the first profile's provider to a new
  # instance on the same socket while the second profile keeps the old one attached.
  test "a queued subscription whose provider a commit moved subscribes on the current instance",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: []} end)
    upstream = Fleet.start!(self(), "projection-remapped")
    script_chain(upstream, chain)
    document = gap_document("remapped", [upstream])
    keeper = gap_document("remapped-keeper", [upstream])
    [provider] = chain(document).providers
    moved = %{provider | url: upstream.url <> "/moved"}
    replaced = put_in(document, [:chains, "anvil"], %{chain(document) | providers: [moved]})
    withdrawn = {:instance, InstanceId.derive(31_337, provider), :ws}
    current = {:instance, InstanceId.derive(31_337, moved), :ws}
    manager = InstanceSubscriptionManager.via_socket(InstanceId.socket_id(31_337, provider))
    pool = UpstreamSubscriptionPool.via("remapped", 31_337)
    port = LassoWeb.Endpoint.config(:http)[:port]

    try do
      assert :ok = Source.push({source, 1, original ++ [document, keeper]})
      built_for(document)
      Rpc.await_upstream_websocket(rpc(document), upstream)
      :ok = :sys.suspend(manager)
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/remapped/priority/31337")
      w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], held: nil, late: nil}
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

      Settle.await("an acquisition queued on the socket's manager", fn ->
        {:messages, messages} = Process.info(GenServer.whereis(manager), :messages)

        if Enum.any?(messages, &match?({:"$gen_call", _, {:acquire, _, _, _, _, _}}, &1)),
          do: {:ok, :queued}
      end)

      :ok = :sys.suspend(pool)

      publication =
        Task.async(fn -> Source.push({source, 2, original ++ [replaced, keeper]}, 20_000) end)

      b = built_for(replaced)

      Settle.await("the replacement committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      {_, withdrawn_id, _} = withdrawn

      assert withdrawn_id in Catalog.snapshot().fleet.rows[
               {:ws_socket, InstanceId.socket_id(31_337, provider)}
             ].instances

      :ok = :sys.resume(manager)
      :sys.get_state(manager)
      :ok = :sys.resume(pool)
      w = gap_until(w, &(&1.sub != nil and &1.subs[upstream.name] != nil), "the subscription")
      assert_receive {:capacity, :subscription, ^current, ^b}, 5_000
      refute_received {:capacity, :subscription, ^withdrawn, _}
      w = emit(w, chain, w.subs[upstream.name], 101..102)
      assert [_] = w.subs[upstream.name]
      assert :ok = Task.await(publication, 20_000)
      Rpc.close!(wire)
    after
      for server <- [manager, pool], pid <- [GenServer.whereis(server)], pid, do: :sys.resume(pid)
      Fleet.stop(upstream)
      Agent.stop(chain)
    end
  end

  # A serves the stream and B replaces it over WebSocket. C, which has no socket, is the
  # backfill's first source until a publication replaces it with D under C's provider ID
  # while B's block reads fail.
  @tag timeout: 60_000
  test "a backfill whose source is replaced mid-run fills the gap from the replacement",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: []} end)
    [a, b, c, d] = for name <- ~w(a b c d), do: Fleet.start!(self(), "projection-gap-#{name}")
    Enum.each([a, b, c, d], &script_chain(&1, chain))
    document = gap_document("gap", [a, b, c])
    assert :ok = Source.push({source, 1, original ++ [document]})
    built_for(document)
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/gap/priority/31337")

    w = %{
      ref: wire.reference,
      sub: nil,
      events: [],
      subs: %{},
      holds: [],
      held: c.name,
      late: nil
    }

    try do
      Rpc.await_upstream_websocket(rpc(document), a)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      w = gap_until(w, &(&1.sub != nil and &1.subs[a.name] != nil), "subscriptions on A")
      w = emit(w, chain, w.subs[a.name], 101..105)

      Agent.update(chain, &%{&1 | head: 108, dead: a.name, hold: c.name})
      :ok = Fleet.suspend_listener(a)
      for report <- w.subs[a.name], do: send(report.connection, :fixture_disconnect)
      w = gap_until(w, &(&1.holds != []), "a backfill read held on C")

      [_, _, provider] = chain(document).providers
      providers = List.replace_at(chain(document).providers, 2, %{provider | url: d.url})
      replaced = put_in(document, [:chains, "anvil"], %{chain(document) | providers: providers})
      Agent.update(chain, &%{&1 | failing: [b.name]})

      # C retires once its held read finishes, so the push acknowledges after the release.
      replacement =
        Task.async(fn -> Source.push({source, 2, original ++ [replaced]}, 20_000) end)

      current = built_for(replaced)

      Settle.await("the replacement committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      Agent.update(chain, &%{&1 | hold: nil})

      for token <- w.holds do
        :ok = Fleet.release(c, token, {:answer, gap_block(105)})
      end

      w =
        gap_until(%{w | holds: [], late: 0}, &(length(&1.events) == 8), "the gap from D", 20_000)

      Agent.update(chain, &%{&1 | head: 109})
      for report <- w.subs[b.name], do: Fleet.notify(report, gap_block(109))
      w = gap_until(w, &(length(&1.events) == 9), "head 109 from B")

      assert Enum.map(w.events, &hex(&1["number"])) == Enum.to_list(101..109)
      assert Enum.map(w.events, & &1["hash"]) == Enum.map(101..109, &gap_block(&1)["hash"])
      assert w.late == 0
      [_a, _b, c_http] = http_targets(document)
      [_a, _b, d_http] = http_targets(replaced)
      assert_received {:capacity, :system_dispatch, ^d_http, ^current}
      refute_received {:capacity, :system_dispatch, ^c_http, ^current}
      assert :ok = Task.await(replacement, 20_000)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Fleet.resume_listener(a)
      Enum.each([a, b, c, d], &Fleet.stop/1)
      Agent.stop(chain)
    end
  end

  # A serves the stream and B replaces it over WebSocket while B's block reads fail. Of C and
  # D, which have no socket, the backfill's first choice fails and the second holds its read
  # until a publication replaces the failed one under its provider ID and withdraws the other.
  @tag timeout: 60_000
  test "a backfill source that failed is selectable again once replaced under its ID",
       %{original: original, source: source} do
    {:ok, chain} =
      Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil, failing: [], racing: []} end)

    fleets = for name <- ~w(a b c d e), do: Fleet.start!(self(), "projection-exclusion-#{name}")
    [a, b, c, d, e] = fleets
    Enum.each(fleets, &script_chain(&1, chain))
    document = gap_document("exclusion", [a, b, c, d])
    assert :ok = Source.push({source, 1, original ++ [document]})
    built_for(document)
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/exclusion/priority/31337")
    w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], held: nil, late: nil}

    try do
      Rpc.await_upstream_websocket(rpc(document), a)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      w = gap_until(w, &(&1.sub != nil and &1.subs[a.name] != nil), "subscriptions on A")
      w = emit(w, chain, w.subs[a.name], 101..105)

      Agent.update(
        chain,
        &%{&1 | head: 108, dead: a.name, failing: [b.name], racing: [c.name, d.name]}
      )

      :ok = Fleet.suspend_listener(a)
      for report <- w.subs[a.name], do: send(report.connection, :fixture_disconnect)
      w = gap_until(w, &(&1.holds != []), "a backfill read held after another source failed")
      %{hold: held, failing: [failed | _]} = Agent.get(chain, & &1)

      providers =
        for provider <- chain(document).providers, provider.id != held do
          if provider.id == failed, do: %{provider | url: e.url}, else: provider
        end

      replaced = put_in(document, [:chains, "anvil"], %{chain(document) | providers: providers})
      replacement_http = {:instance, InstanceId.derive(31_337, List.last(providers)), :http}

      # The held source retires once its read finishes, so the push acknowledges after the
      # release.
      replacement =
        Task.async(fn -> Source.push({source, 2, original ++ [replaced]}, 20_000) end)

      current = built_for(replaced)

      Settle.await("the replacement committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      Agent.update(chain, &%{&1 | hold: nil})
      held_fleet = Enum.find(fleets, &(&1.name == held))

      for token <- w.holds do
        :ok = Fleet.release(held_fleet, token, {:answer, gap_block(105)})
      end

      w =
        gap_until(
          %{w | holds: []},
          &(length(&1.events) == 8),
          "the gap from the replacement",
          20_000
        )

      Agent.update(chain, &%{&1 | head: 109})
      for report <- w.subs[b.name], do: Fleet.notify(report, gap_block(109))
      w = gap_until(w, &(length(&1.events) == 9), "head 109 from B")

      assert Enum.map(w.events, &hex(&1["number"])) == Enum.to_list(101..109)
      assert Enum.map(w.events, & &1["hash"]) == Enum.map(101..109, &gap_block(&1)["hash"])
      assert_received {:capacity, :system_dispatch, ^replacement_http, ^current}
      assert :ok = Task.await(replacement, 20_000)
      assert {c.name, d.name} in [{failed, held}, {held, failed}]
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Fleet.resume_listener(a)
      Enum.each(fleets, &Fleet.stop/1)
      Agent.stop(chain)
    end
  end

  test "a transaction confirmation asks its reserved relay under the publication current when it runs",
       %{original: original, source: source} do
    relay = Fleet.start!(self(), "projection-confirmation-relay")
    reader = Fleet.start!(self(), "projection-confirmation-reader")
    held = make_ref()
    Fleet.script(relay, "eth_sendRawTransaction", [{:hold, held}], {:answer, "0x0"})
    Fleet.script(relay, "eth_getTransactionByHash", [], {:answer, nil})
    Fleet.script(reader, "eth_getTransactionByHash", [], {:answer, nil})
    document = relay_document("confirmation", relay, reader)
    [target, reader_target] = http_targets(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      send = Task.async(fn -> Rpc.call(rpc(document), "eth_sendRawTransaction", [@raw]) end)
      assert_receive {:capacity, :dispatch, ^target, ^a}, 5_000
      assert_receive {:fleet, _, %{action: {:hold, ^held}}}, 5_000

      assert :ok = Source.push({source, 2, original ++ [%{document | name: "Confirmation B"}]})
      b = built_for(document)

      rejection = {:status, 500, [], "insufficient funds for gas * price + value"}
      assert :ok = Fleet.release(relay, held, rejection)
      assert_receive {:capacity, :system_dispatch, ^target, confirmed}, 5_000
      assert confirmed == b

      assert_receive {:fleet, _,
                      %{fleet: relay_name, request: %{"method" => "eth_getTransactionByHash"}}},
                     5_000

      assert relay_name == relay.name
      assert %{body: %{"error" => _}} = Task.await(send)
      refute_received {:capacity, _, ^reader_target, _}
    after
      Fleet.stop(relay)
      Fleet.stop(reader)
    end
  end

  # A second profile keeps the relay's instance alive after the sender's profile drops the chain.
  # The Publisher is held after the commit, before it stops the dropped chain's workers, so the
  # lookup still finds the relay's channel while the profile's capture is unavailable.
  test "a transaction confirmation whose profile dropped the chain asks no upstream",
       %{original: original, source: source} do
    relay = Fleet.start!(self(), "projection-dropped-relay")
    reader = Fleet.start!(self(), "projection-dropped-reader")
    held = make_ref()
    Fleet.script(relay, "eth_sendRawTransaction", [{:hold, held}], {:answer, "0x0"})
    Fleet.script(relay, "eth_getTransactionByHash", [], {:answer, nil})
    Fleet.script(reader, "eth_getTransactionByHash", [], {:answer, nil})
    document = relay_document("dropped", relay, reader)
    [node | _] = chain(document).providers
    base = document("dropped-keeper", relay, "")
    keeper = put_in(base, [:chains, "anvil"], %{chain(base) | providers: [node]})
    [target, reader_target] = http_targets(document)
    observer = self()
    handler = {__MODULE__, make_ref()}
    barrier = make_ref()

    :telemetry.attach(
      handler,
      [:lasso, :routing, :selection_exhausted],
      fn _, _, %{method: method} = evidence, _ ->
        if method == "eth_getTransactionByHash", do: send(observer, {:exhausted, evidence})
      end,
      nil
    )

    try do
      assert :ok = Source.push({source, 1, original ++ [document, keeper]})
      a = built_for(document)
      send = Task.async(fn -> Rpc.call(rpc(document), "eth_sendRawTransaction", [@raw]) end)
      assert_receive {:capacity, :dispatch, ^target, ^a}, 5_000
      assert_receive {:fleet, _, %{action: {:hold, ^held}}}, 5_000

      Application.put_env(:lasso, :runtime_provider_removal_barrier, {self(), barrier})
      dropped = %{document | chains: %{}}

      publication =
        Task.async(fn -> Source.push({source, 2, original ++ [dropped, keeper]}, 20_000) end)

      assert_receive {:runtime_provider_removal_published, publisher, ^barrier}, 5_000
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)

      rejection = {:status, 500, [], "insufficient funds for gas * price + value"}
      assert :ok = Fleet.release(relay, held, rejection)
      assert %{body: %{"error" => _}} = Task.await(send)

      assert_receive {:exhausted,
                      %{profile: "dropped", capture_failure: %{catalog_status: :plan_unavailable}}},
                     5_000

      refute_received {:capacity, :system_dispatch, ^target, _}
      refute_received {:capacity, :system_dispatch, ^reader_target, _}
      refute_received {:fleet, _, %{request: %{"method" => "eth_getTransactionByHash"}}}
      send(publisher, {:runtime_provider_removal_continue, barrier})
      assert :ok = Task.await(publication, 20_000)
    after
      :telemetry.detach(handler)
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)

      if pid = Process.whereis(Catalog.Owner),
        do: send(pid, {:runtime_provider_removal_continue, barrier})

      Fleet.stop(relay)
      Fleet.stop(reader)
    end
  end

  test "a failover attempt acquires under the publication current at failover",
       %{original: original, source: source} do
    primary = Fleet.start!(self(), "projection-reader-primary")
    fallback = Fleet.start!(self(), "projection-reader-fallback")
    held = make_ref()
    Fleet.script(primary, @method, [{:hold, held}], {:answer, "0x1"})
    Fleet.script(fallback, @method, [], {:answer, "0x2"})
    reader = reader_document("reader", primary, fallback)
    [primary_target, fallback_target] = http_targets(reader)

    try do
      assert :ok = Source.push({source, 1, original ++ [reader]})
      built_for(reader)
      assert :ok = Source.push({source, 2, original ++ [%{reader | name: "Reader A"}]})
      a = built_for(reader)

      request = Task.async(fn -> Rpc.call(rpc(reader), @method) end)
      assert_receive {:capacity, :dispatch, ^primary_target, ^a}, 5_000
      assert_receive {:fleet, _, %{action: {:hold, ^held}}}, 5_000

      assert :ok = Source.push({source, 3, original ++ [%{reader | name: "Reader B"}]})
      b = built_for(reader)

      Settle.await("the reader holds the preceding projection", fn ->
        if MapSet.member?(live_builds(), a), do: {:ok, :held}
      end)

      publisher = hold_publication()

      preparing =
        Task.async(fn -> Source.push({source, 4, original ++ [%{reader | name: "Reader C"}]}) end)

      c = built_for(reader)

      assert_receive {:catalog_publication_phase, ^publisher, ref, :after_catalog_populate, _},
                     5_000

      assert :ok = Fleet.release(primary, held, {:status, 503, [], "unavailable"})
      assert_receive {:capacity, :dispatch, ^fallback_target, ^b}, 5_000
      assert %{body: %{"result" => "0x2"}} = Task.await(request)

      Settle.await("the finished reader releases its projection", fn ->
        if live_builds() == MapSet.new([b, c]), do: {:ok, :released}
      end)

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, :after_catalog_populate})
      assert :ok = Task.await(preparing, 10_000)
      assert served_under(reader) == c
    after
      Fleet.stop(primary)
      Fleet.stop(fallback)
    end
  end

  test "WebSocket work right after commit waits for the new socket's first connect",
       %{original: original, source: source} do
    capacity = Application.fetch_env!(:lasso, :projection_capacity)

    Application.put_env(:lasso, :projection_capacity, fn
      :connection, facts ->
        Process.sleep(300)
        capacity.(:connection, facts)

      kind, facts ->
        capacity.(kind, facts)
    end)

    upstream = Fleet.start!(self(), "projection-activation")
    base = document("activation", upstream, "/activation")
    [provider] = chain(base).providers
    providers = [%{provider | subscribe_new_heads: true}]
    document = put_in(base, [:chains, "anvil"], %{chain(base) | providers: providers})
    query = URI.encode_query(transport: "ws", provider_override: "node")
    pinned = %{rpc_url: rpc(document).rpc_url <> "?" <> query}
    port = LassoWeb.Endpoint.config(:http)[:port]

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/activation/priority/31337")
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(pinned, @method)
      assert_receive {:fleet, _, %{transport: :ws, request: %{"method" => @method}}}
      assert_receive {:rpc_frame, _, {:text, reply}}, 5_000
      assert %{"id" => 1, "result" => subscription} = Jason.decode!(reply)
      assert is_binary(subscription)
      assert_received {:fleet, _, %{transport: :ws, request: %{"method" => "eth_subscribe"}}}
      Rpc.close!(wire)
    after
      Fleet.stop(upstream)
    end
  end

  test "a pinned request free to use HTTP answers over HTTP while its socket first connects",
       %{original: original, source: source} do
    capacity = Application.fetch_env!(:lasso, :projection_capacity)

    owner = self()

    Application.put_env(:lasso, :projection_capacity, fn
      :connection, facts ->
        send(owner, {:connecting, self()})

        receive do
          :open -> :ok
        after
          5_000 -> :ok
        end

        capacity.(:connection, facts)

      kind, facts ->
        capacity.(kind, facts)
    end)

    upstream = Fleet.start!(self(), "projection-either")
    document = document("either", upstream, "/either")
    query = URI.encode_query(provider_override: "node")
    pinned = %{rpc_url: rpc(document).rpc_url <> "?" <> query}

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      started = System.monotonic_time(:millisecond)
      assert %{status: 200, body: %{"result" => _}} = Rpc.call(pinned, @method)
      assert System.monotonic_time(:millisecond) - started < 1_000
      assert_receive {:fleet, _, %{transport: :http, request: %{"method" => @method}}}
      assert %{status: :connecting} = InstanceState.read_ws_status(instance_id(document))
      assert_receive {:connecting, connection}, 5_000
      send(connection, :open)
    after
      Fleet.stop(upstream)
    end
  end

  test "preflight keys document results by profile ID and keeps whole-fleet checks",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-preflight")
    healthy = document("preflight-healthy", upstream, "/healthy")
    malformed = Map.delete(document("preflight-malformed", upstream, "/malformed"), :name)
    broken = document("preflight-provider", upstream, "/provider")
    broken = put_in(broken, [:chains, "anvil"], %{chain(broken) | providers: [bad_url(broken)]})

    try do
      assert {:ok, results} = Source.preflight(original ++ [healthy, malformed, broken])
      assert results[healthy.profile_id] == :ok
      assert results[malformed.profile_id] == {:error, :invalid_profile_spec}
      assert {:error, {:invalid_provider_url, "anvil", _, _}} = results[broken.profile_id]
      assert Enum.all?(original, &(results[&1.profile_id] == :ok))
      refute_received {:projection_built, _, _}

      assert {:error, :invalid_or_duplicate_profile_id} =
               Source.preflight(original ++ [healthy, healthy])

      collision = %{healthy | profile_id: "preflight-collision"}

      assert {:error, :duplicate_profile_slug} =
               Source.preflight(original ++ [healthy, collision])

      assert {:error, :duplicate_profile_slug} =
               Source.push({source, 1, original ++ [healthy, collision]})

      assert :ok = Source.push({source, 1, original ++ [healthy]})
      moved = %{healthy | scope: "another-scope"}
      assert {:ok, results} = Source.preflight([moved])
      assert results[healthy.profile_id] == {:error, :profile_scope_changed}
    after
      Fleet.stop(upstream)
    end
  end

  defp document(id, upstream, path) do
    provider = %ChainConfig.Provider{
      id: "node",
      name: "Node",
      url: upstream.url <> path,
      ws_url: upstream.ws_url <> path,
      priority: 1,
      background_observations: false,
      subscribe_new_heads: false
    }

    %{
      profile_id: id,
      slug: id,
      name: id,
      scope: :system,
      chains: %{
        "anvil" => %ChainConfig{
          chain_id: 31_337,
          name: "anvil",
          providers: [provider],
          monitoring: %ChainConfig.Monitoring{},
          websocket: %ChainConfig.Websocket{}
        }
      }
    }
  end

  defp reader_document(id, primary, fallback) do
    doc = document(id, primary, "")
    [provider] = chain(doc).providers

    providers = [
      %{provider | ws_url: nil},
      %{provider | id: "fallback", name: "Fallback", url: fallback.url, ws_url: nil, priority: 2}
    ]

    put_in(doc, [:chains, "anvil"], %{chain(doc) | providers: providers})
  end

  # Sends go only to the reserved relay; every other request uses the reader.
  defp relay_document(id, relay, reader) do
    doc = reader_document(id, relay, reader)
    [relay_provider, reader_provider] = chain(doc).providers
    providers = [relay_provider, %{reader_provider | id: "reader", name: "Reader", priority: 1}]
    routing = %Routing{reserved: ["node"], routes: %{"sends" => {:only, ["node"]}}}
    put_in(doc, [:chains, "anvil"], %{chain(doc) | providers: providers, routing: routing})
  end

  defp chain(document), do: document.chains["anvil"]

  defp bad_url(document), do: %{hd(chain(document).providers) | url: "ftp://127.0.0.1/bad"}

  defp instance_id(document), do: InstanceId.derive(31_337, hd(chain(document).providers))

  defp ws_target(document), do: {:instance, instance_id(document), :ws}

  defp socket_supervisor(document) do
    socket = InstanceId.socket_id(31_337, hd(chain(document).providers))
    GenServer.whereis(SocketSupervisor.via_name(socket))
  end

  defp http_targets(document),
    do: for(p <- chain(document).providers, do: {:instance, InstanceId.derive(31_337, p), :http})

  defp rpc(document) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    %{rpc_url: "http://127.0.0.1:#{port}/rpc/profile/#{document.slug}/priority/31337"}
  end

  defp gap_document(id, fleets) do
    providers =
      for {fleet, priority} <- Enum.with_index(fleets, 1) do
        %ChainConfig.Provider{
          id: fleet.name,
          name: fleet.name,
          url: fleet.url,
          ws_url: if(priority < 3, do: fleet.ws_url),
          priority: priority,
          background_observations: false,
          subscribe_new_heads: priority < 3
        }
      end

    doc = document(id, hd(fleets), "")
    put_in(doc, [:chains, "anvil"], %{chain(doc) | providers: providers})
  end

  # Every upstream serves one chain at `head`. The dead one drops each request, the failing
  # ones refuse HTTP, and numbered block reads over HTTP on the held one wait for release.
  # Of the racing upstreams, the first asked over HTTP fails from then on and the other holds.
  defp script_chain(fleet, chain) do
    respond = fn answer ->
      {:respond,
       fn request, transport ->
         state = Agent.get(chain, & &1)

         cond do
           state.dead == fleet.name -> {:disconnect, 1011}
           transport == :http and failing?(chain, fleet.name) -> {:status, 503, [], "down"}
           true -> answer.(request, transport, Agent.get(chain, & &1))
         end
       end}
    end

    Fleet.script(fleet, "eth_blockNumber", [], respond.(fn _, _, s -> {:answer, hex(s.head)} end))

    Fleet.script(
      fleet,
      "eth_getBlockByNumber",
      [],
      respond.(fn %{"params" => [tag | _]}, transport, s ->
        numbered? = String.starts_with?(tag, "0x")
        n = if numbered?, do: hex(tag), else: s.head

        cond do
          numbered? and transport == :http and s.hold == fleet.name -> {:hold, make_ref()}
          n <= s.head -> {:answer, gap_block(n)}
          true -> {:answer, nil}
        end
      end)
    )

    Fleet.script(
      fleet,
      "eth_subscribe",
      [],
      respond.(fn _, _, _ -> {:answer, hex(System.unique_integer([:positive]))} end)
    )
  end

  defp failing?(chain, name) do
    Agent.get_and_update(chain, fn
      %{racing: [_ | _] = racing} = s ->
        if name in racing,
          do: {true, %{s | racing: [], failing: [name | s.failing], hold: hd(racing -- [name])}},
          else: {name in s.failing, s}

      s ->
        {name in s.failing, s}
    end)
  end

  defp gap_block(n) do
    %{
      "number" => hex(n),
      "hash" => gap_hash(n),
      "parentHash" => gap_hash(n - 1),
      "timestamp" => hex(1_700_000_000 + n),
      "miner" => "0x" <> String.duplicate("0", 40),
      "gasLimit" => "0x1c9c380",
      "gasUsed" => "0x0"
    }
  end

  defp gap_hash(n), do: "0x" <> Base.encode16(:crypto.hash(:sha256, "gap-#{n}"), case: :lower)

  defp emit(w, chain, reports, range) do
    Enum.reduce(range, w, fn n, w ->
      Agent.update(chain, &%{&1 | head: n})
      for report <- reports, do: Fleet.notify(report, gap_block(n))
      gap_until(w, &(length(&1.events) == n - 100), "head #{n}")
    end)
  end

  defp gap_until(w, done?, name, timeout \\ 10_000),
    do: gap_until(w, done?, name, timeout, System.monotonic_time(:millisecond) + timeout)

  defp gap_until(w, done?, name, timeout, deadline) do
    ref = w.ref

    if done?.(w) do
      w
    else
      receive do
        {:rpc_frame, ^ref, {:text, bytes}} ->
          w |> gap_frame(Jason.decode!(bytes)) |> gap_until(done?, name, timeout, deadline)

        {:rpc_disconnect, ^ref, reason} ->
          flunk("#{name}: client closed #{inspect(reason)}")

        {:fleet, _pid, report} ->
          w |> gap_track(report) |> gap_until(done?, name, timeout, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("#{name}: #{inspect(Map.take(w, [:events, :holds, :late]))}")
      end
    end
  end

  defp gap_frame(w, %{"id" => 1, "result" => sub}), do: %{w | sub: sub}

  defp gap_frame(%{sub: sub} = w, %{"params" => %{"subscription" => sub, "result" => head}}),
    do: %{w | events: w.events ++ [head]}

  defp gap_frame(w, _frame), do: w

  defp gap_track(w, %{transport: :ws, request: %{"method" => "eth_subscribe"}} = report),
    do: update_in(w.subs, &Map.update(&1, report.fleet, [report], fn r -> r ++ [report] end))

  defp gap_track(w, %{transport: :http, action: {:hold, token}}),
    do: %{w | holds: w.holds ++ [token]}

  defp gap_track(%{held: held, late: late} = w, %{
         fleet: held,
         transport: :http,
         request: %{"method" => "eth_getBlockByNumber", "params" => ["0x" <> _ | _]}
       })
       when is_integer(late),
       do: %{w | late: late + 1}

  defp gap_track(w, _report), do: w

  defp hex("0x" <> digits), do: String.to_integer(digits, 16)
  defp hex(n) when is_integer(n), do: "0x" <> Integer.to_string(n, 16)

  defp without_commit_storage(fun) do
    :ok = Supervisor.terminate_child(Lasso.Supervisor, Lasso.Fleet.Tables)

    try do
      fun.()
    after
      {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, Lasso.Fleet.Tables)
    end
  end

  defp served_under(document) do
    target = {:instance, instance_id(document), :http}
    assert %{body: %{"result" => _}} = Rpc.call(rpc(document), @method)
    assert_receive {:capacity, :dispatch, ^target, build}, 5_000
    build
  end

  defp built_for(document) do
    id = document.profile_id
    assert_receive {:projection_built, build, profiles} when is_map_key(profiles, id), 5_000
    build
  end

  defp hold_publication do
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), make_ref()})
    Process.whereis(Catalog.Owner)
  end

  defp refuse_projection(build), do: Application.put_env(:lasso, :projection_fixture, build)

  defp build(nil), do: nil
  defp build(%{build: build}), do: build

  defp marker(build), do: :binary.copy(<<rem(build, 256)>>, @marker_base + build * @marker_step)

  # A projection is live while any process or the visible publication refers to its marker.
  defp live_builds do
    processes = Process.list()
    Enum.each(processes, &:erlang.garbage_collect/1)

    held =
      for pid <- processes,
          {:binary, binaries} <- [Process.info(pid, :binary)],
          {_address, size, _refs} <- binaries,
          size >= @marker_base + @marker_step,
          into: MapSet.new(),
          do: div(size - @marker_base, @marker_step)

    case Catalog.snapshot()[:projection] do
      %{build: build} -> MapSet.put(held, build)
      nil -> held
    end
  end
end
