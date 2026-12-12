defmodule Lasso.Harness.FleetProjectionTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Core.Support.GapFiller
  alias Lasso.Fleet.Source
  alias Lasso.Providers.{Catalog, InstanceId, InstanceSupervisor}
  alias Lasso.RPC.Selection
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

  test "timed-out pushes each open sockets under their own projection and the limit holds",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-overlap")
    first = document("overlap-first-protected", upstream, "/first")
    second = document("overlap-second-protected", upstream, "/second")
    third = document("overlap-third", upstream, "/third")
    [first_ws, second_ws, third_ws] = Enum.map([first, second, third], &ws_target/1)

    try do
      assert :ok = Source.push({source, 1, original ++ [first]})
      first_build = built_for(first)
      assert_receive {:capacity, :connection, ^first_ws, ^first_build, {:granted, lease}}, 5_000

      publisher = hold_publication()

      assert {:error, :timeout} = Source.push({source, 2, original ++ [first, second]}, 50)
      second_build = built_for(second)

      assert_receive {:catalog_publication_phase, ^publisher, ref, :after_catalog_populate, _},
                     5_000

      assert_receive {:capacity, :connection, ^second_ws, ^second_build, :denied}, 5_000

      assert {:error, :timeout} =
               Source.push({source, 3, original ++ [first, second, third]}, 50)

      staged = Task.async(fn -> Source.push({source, 4, original ++ [first, third]}) end)

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, :after_catalog_populate})
      assert :ok = Task.await(staged, 10_000)

      third_build = built_for(third)
      assert_receive {:capacity, :connection, ^third_ws, ^third_build}, 5_000
      assert length(Enum.uniq([first_build, second_build, third_build])) == 3
      refute_received {:capacity, :connection, ^second_ws, _, {:granted, _}}
      refute_received {:released, ^lease}
      assert Catalog.snapshot().source_revisions[source] == 4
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
         {source, 3, original ++ [visible]}, :projection_failed}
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

      Settle.await("commit serializer restarted", fn ->
        if Process.whereis(Lasso.Fleet.Tables), do: {:ok, :running}
      end)

      assert Catalog.snapshot().source_revisions[source] == 1
      assert served_under(acknowledged) == acknowledged_build
    after
      Fleet.stop(upstream)
    end
  end

  test "a restarted connection or instance acquires under the committed projection",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-restart")
    document = document("restart-protected", upstream, "/restart")
    instance = instance_id(document)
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
      supervisor = GenServer.whereis(InstanceSupervisor.via_name(instance))

      :ok = Supervisor.terminate_child(supervisor, {:ws_connection, instance})
      assert_receive {:released, ^first}, 5_000
      {:ok, _} = Supervisor.restart_child(supervisor, {:ws_connection, instance})
      assert_receive {:capacity, :connection, ^ws, ^b, {:granted, second}}, 5_000

      Process.exit(supervisor, :kill)
      assert_receive {:released, ^second}, 5_000
      assert_receive {:capacity, :connection, ^ws, ^b, {:granted, _}}, 5_000
    after
      Fleet.stop(upstream)
    end
  end

  test "a build that restarts a retained instance opens it under its own projection",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-prepared-restart")
    document = document("prepared-restart", upstream, "/prepared")
    instance = instance_id(document)
    ws = ws_target(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      assert_receive {:capacity, :connection, ^ws, ^a}, 5_000

      supervisor = GenServer.whereis(InstanceSupervisor.via_name(instance))

      :ok =
        DynamicSupervisor.terminate_child(Lasso.Providers.InstanceDynamicSupervisor, supervisor)

      assert :ok = Source.push({source, 2, original ++ [%{document | name: "Restart B"}]})
      b = built_for(document)
      assert_receive {:capacity, :connection, ^ws, opened}, 5_000
      assert opened == b
    after
      Fleet.stop(upstream)
    end
  end

  test "a connection an abandoned build started restarts under the recovered projection",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-abandoned")
    document = document("abandoned", upstream, "/abandoned")
    instance = instance_id(document)
    ws = ws_target(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      assert_receive {:capacity, :connection, ^ws, ^a}, 5_000

      :ok =
        DynamicSupervisor.terminate_child(
          Lasso.Providers.InstanceDynamicSupervisor,
          GenServer.whereis(InstanceSupervisor.via_name(instance))
        )

      publisher = hold_publication()
      renamed = %{document | name: "Abandoned B"}
      Task.start(fn -> Source.push({source, 2, original ++ [renamed]}) end)
      b = built_for(document)

      assert_receive {:catalog_publication_phase, ^publisher, _, :after_catalog_populate, _},
                     5_000

      assert_receive {:capacity, :connection, ^ws, ^b}, 5_000

      Application.delete_env(:lasso, :catalog_publication_barrier)
      Process.exit(publisher, :kill)

      Settle.await("a successor Publisher recovered the committed build", fn ->
        if Process.whereis(Catalog.Owner) not in [nil, publisher] and
             not Lasso.Fleet.Publisher.recovery_pending?(),
           do: {:ok, :recovered}
      end)

      supervisor = GenServer.whereis(InstanceSupervisor.via_name(instance))
      :ok = Supervisor.terminate_child(supervisor, {:ws_connection, instance})
      {:ok, _} = Supervisor.restart_child(supervisor, {:ws_connection, instance})
      assert_receive {:capacity, :connection, ^ws, restarted}, 5_000
      assert restarted == a
    after
      Fleet.stop(upstream)
    end
  end

  test "each backfill read takes its channel and facts from one current publication",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-backfill")
    document = http_only(document("backfill", upstream, "/backfill"))
    [target] = http_targets(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      plan = backfill_plan(document)
      assert {:ok, 1_000} = GapFiller.fetch_head(plan)
      assert_receive {:capacity, :system_dispatch, ^target, ^a}, 5_000

      assert :ok = Source.push({source, 2, original ++ [%{document | name: "Backfill B"}]})
      b = built_for(document)
      assert {:ok, 1_000} = GapFiller.fetch_head(plan)
      assert_receive {:capacity, :system_dispatch, ^target, ^b}, 5_000

      moved = http_only(document("backfill", upstream, "/moved"))
      assert :ok = Source.push({source, 3, original ++ [moved]})
      built_for(moved)
      assert {:error, :provider_removed} = GapFiller.fetch_head(plan)
      refute_receive {:capacity, :system_dispatch, ^target, _}, 200
    after
      Fleet.stop(upstream)
    end
  end

  # A serves the stream, B replaces it over WebSocket and C, which has no socket, is the
  # backfill's first source until a publication withdraws it mid-read.
  @tag timeout: 60_000
  test "a backfill whose source is withdrawn mid-run fills the gap from a published provider",
       %{original: original, source: source} do
    {:ok, chain} = Agent.start_link(fn -> %{head: 100, dead: nil, hold: nil} end)
    [a, b, c] = for name <- ~w(a b c), do: Fleet.start!(self(), "projection-gap-#{name}")
    Enum.each([a, b, c], &script_chain(&1, chain))
    document = gap_document("gap", [a, b, c])
    assert :ok = Source.push({source, 1, original ++ [document]})
    built_for(document)
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/gap/priority/31337")
    w = %{ref: wire.reference, sub: nil, events: [], subs: %{}, holds: [], c: c.name, late: nil}

    try do
      Rpc.await_upstream_websocket(rpc(document), a)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      w = gap_until(w, &(&1.sub != nil and &1.subs[a.name] != nil), "subscriptions on A")

      w =
        Enum.reduce(101..105, w, fn n, w ->
          Agent.update(chain, &%{&1 | head: n})
          for report <- w.subs[a.name], do: Fleet.notify(report, gap_block(n))
          gap_until(w, &(length(&1.events) == n - 100), "head #{n} from A")
        end)

      Agent.update(chain, &%{&1 | head: 108, dead: a.name, hold: c.name})
      :ok = Fleet.suspend_listener(a)
      for report <- w.subs[a.name], do: send(report.connection, :fixture_disconnect)
      w = gap_until(w, &(&1.holds != []), "a backfill read held on C")

      # C retires once its held read finishes, so the push acknowledges after the release.
      withdrawn = gap_document("gap", [a, b])
      withdrawal = Task.async(fn -> Source.push({source, 2, original ++ [withdrawn]}, 20_000) end)
      current = built_for(withdrawn)

      Settle.await("the withdrawal committed", fn ->
        if Catalog.snapshot().source_revisions[source] == 2, do: {:ok, :committed}
      end)

      Agent.update(chain, &%{&1 | hold: nil})

      for token <- w.holds do
        :ok = Fleet.release(c, token, {:answer, gap_block(105)})
      end

      w =
        gap_until(%{w | holds: [], late: 0}, &(length(&1.events) == 8), "the gap from B", 20_000)

      Agent.update(chain, &%{&1 | head: 109})
      for report <- w.subs[b.name], do: Fleet.notify(report, gap_block(109))
      w = gap_until(w, &(length(&1.events) == 9), "head 109 from B")

      assert Enum.map(w.events, &hex(&1["number"])) == Enum.to_list(101..109)
      assert Enum.map(w.events, & &1["hash"]) == Enum.map(101..109, &gap_block(&1)["hash"])
      assert w.late == 0
      [_a, b_http, c_http] = http_targets(document)
      assert_received {:capacity, :system_dispatch, ^b_http, ^current}
      refute_received {:capacity, :system_dispatch, ^c_http, ^current}
      assert :ok = Task.await(withdrawal, 20_000)
    after
      Rpc.close!(wire)
      Fleet.resume_listener(a)
      Enum.each([a, b, c], &Fleet.stop/1)
      Agent.stop(chain)
    end
  end

  test "a transaction confirmation keeps the send's admitted projection",
       %{original: original, source: source} do
    upstream = Fleet.start!(self(), "projection-confirmation")
    held = make_ref()
    Fleet.script(upstream, "eth_sendRawTransaction", [{:hold, held}], {:answer, "0x0"})
    Fleet.script(upstream, "eth_getTransactionByHash", [], {:answer, nil})
    document = http_only(document("confirmation", upstream, ""))
    [target] = http_targets(document)

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      a = built_for(document)
      send = Task.async(fn -> Rpc.call(rpc(document), "eth_sendRawTransaction", [@raw]) end)
      assert_receive {:capacity, :dispatch, ^target, ^a}, 5_000
      assert_receive {:fleet, _, %{action: {:hold, ^held}}}, 5_000

      assert :ok = Source.push({source, 2, original ++ [%{document | name: "Confirmation B"}]})
      built_for(document)

      rejection = {:status, 500, [], "insufficient funds for gas * price + value"}
      assert :ok = Fleet.release(upstream, held, rejection)
      assert_receive {:capacity, :system_dispatch, ^target, confirmed}, 5_000
      assert confirmed == a
      assert %{body: %{"error" => _}} = Task.await(send)
    after
      Fleet.stop(upstream)
    end
  end

  test "a reader keeps its captured projection until it finishes",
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
      assert_receive {:capacity, :dispatch, ^fallback_target, ^a}, 5_000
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
      ws_url: upstream.ws_url,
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

  defp chain(document), do: document.chains["anvil"]

  defp http_only(document) do
    providers = for provider <- chain(document).providers, do: %{provider | ws_url: nil}
    put_in(document, [:chains, "anvil"], %{chain(document) | providers: providers})
  end

  defp bad_url(document), do: %{hd(chain(document).providers) | url: "ftp://127.0.0.1/bad"}

  defp instance_id(document), do: InstanceId.derive(31_337, hd(chain(document).providers))

  defp ws_target(document), do: {:instance, instance_id(document), :ws}

  defp http_targets(document),
    do: for(p <- chain(document).providers, do: {:instance, InstanceId.derive(31_337, p), :http})

  defp rpc(document) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    %{rpc_url: "http://127.0.0.1:#{port}/rpc/profile/#{document.slug}/priority/31337"}
  end

  defp backfill_plan(document) do
    profile = document.profile_id
    capture = Selection.capture(profile, 31_337, ConfigStore.profile_admission(profile))
    {:ok, channel} = Selection.channel(capture, "node", :http)
    GapFiller.Plan.new(profile, 31_337, channel, self(), 5_000)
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

  # Every upstream serves one chain at `head`; the dead one drops each request, and numbered
  # block reads over HTTP on the held one wait for release.
  defp script_chain(fleet, chain) do
    respond = fn answer ->
      {:respond,
       fn request, transport ->
         state = Agent.get(chain, & &1)

         if state.dead == fleet.name,
           do: {:disconnect, 1011},
           else: answer.(request, transport, state)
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

  defp gap_track(%{c: c} = w, %{fleet: c, transport: :http, action: {:hold, token}}),
    do: %{w | holds: w.holds ++ [token]}

  defp gap_track(%{c: c, late: late} = w, %{
         fleet: c,
         transport: :http,
         request: %{"method" => "eth_getBlockByNumber", "params" => ["0x" <> _ | _]}
       })
       when is_integer(late),
       do: %{w | late: late + 1}

  defp gap_track(w, _report), do: w

  defp hex("0x" <> digits), do: String.to_integer(digits, 16)
  defp hex(n) when is_integer(n), do: "0x" <> Integer.to_string(n, 16)

  defp without_commit_storage(fun) do
    serializer = Process.whereis(Lasso.Fleet.Tables)
    monitor = Process.monitor(serializer)
    :ok = :sys.suspend(Lasso.Supervisor)

    try do
      Process.exit(serializer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^serializer, :killed}, 3_000
      fun.()
    after
      :sys.resume(Lasso.Supervisor)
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

    case Lasso.Fleet.Projection.value(Catalog.snapshot()[:projection]) do
      %{build: build} -> MapSet.put(held, build)
      nil -> held
    end
  end
end
