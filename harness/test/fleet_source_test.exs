defmodule Lasso.Harness.FleetSourceTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.StreamCoordinator
  alias Lasso.Fleet.Source
  alias Lasso.RPC.{RequestOptions, RequestPipeline, Selection}
  alias Lasso.RPC.Response.Success
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  alias LassoWeb.Plugs.ProfileResolverPlug
  alias LassoWeb.RPCController

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @method "eth_gasPrice"

  test "opaque scopes resolve the same slug independently and isolated profiles open separate sockets" do
    upstream = Fleet.start!(self(), "scoped")
    system = Tenant.open!([upstream])
    original = ConfigStore.published_fleet().documents
    template = Enum.find(original, &(&1.profile_id == system.profile))
    slug = system.profile
    first = slug <> "-first"
    second = slug <> "-second"
    first_scope = "first-host-scope"
    second_scope = :binary.copy(<<255>>, 128)
    source = make_ref()

    [first_document, second_document] =
      for {id, scope} <- [{first, first_scope}, {second, second_scope}] do
        chains =
          Map.new(template.chains, fn {name, %{providers: [provider]} = chain} ->
            isolated = %{provider | ws_url: upstream.ws_url, sharing_mode: :isolated}
            {name, %{chain | providers: [isolated]}}
          end)

        %{template | profile_id: id, scope: scope, chains: chains}
      end

    try do
      documents = original ++ [first_document, second_document]
      assert :ok = Source.push({source, 1, documents})
      assert {:ok, ^first} = ConfigStore.resolve(first_scope, slug)
      assert {:ok, ^second} = ConfigStore.resolve(second_scope, slug)
      assert {:ok, ^slug} = ConfigStore.resolve(:system, slug)
      assert {:error, :not_found} = ConfigStore.resolve("unpublished-scope", slug)

      Fleet.script(upstream, @method, [], {:answer, "0x11"})

      sockets =
        for profile <- [first, second] do
          cursor = length(Fleet.drain(upstream))

          opts = %RequestOptions{
            profile: profile,
            strategy: :priority,
            transport: :ws,
            timeout_ms: 2_000
          }

          Settle.await("scoped profile serves over WebSocket", fn ->
            with {:ok, response, _context} <-
                   RequestPipeline.execute_via_channels(31_337, @method, [], opts),
                 {:ok, "0x11"} <- Success.decode_result(response) do
              {:ok, :served}
            end
          end)

          sockets =
            for %{transport: :ws, request: %{"method" => @method}, connection: socket} <-
                  Enum.drop(Fleet.drain(upstream), cursor),
                uniq: true,
                do: socket

          assert [socket] = sockets
          socket
        end

      assert [first_socket, second_socket] = sockets
      refute first_socket == second_socket

      for scope <- ["", :unknown, :binary.copy("a", 129)] do
        invalid = original ++ [%{first_document | scope: scope}, second_document]
        assert {:error, :invalid_profile_spec} = Source.push({source, 2, invalid})
      end

      assert {:ok, ^first} = ConfigStore.resolve(first_scope, slug)
    after
      assert :ok = Source.push({source, 3, original})
      Tenant.close!(system)
      Fleet.stop(upstream)
    end
  end

  test "standalone HTTP and WebSocket carry the system ID when its slug names a scoped profile" do
    public_upstream = Fleet.start!(self(), "system-id")
    scoped_upstream = Fleet.start!(self(), "scoped-id")
    system = Tenant.open!([public_upstream])
    scoped = Tenant.open!([scoped_upstream])
    scoped_id = scoped.profile <> "-host"
    original = ConfigStore.published_fleet().documents
    source = make_ref()

    try do
      documents =
        Enum.map(original, fn
          %{profile_id: id} = doc when id == system.profile ->
            %{doc | slug: scoped_id}

          %{profile_id: id} = doc when id == scoped.profile ->
            %{doc | scope: "private", profile_id: scoped_id}

          doc ->
            doc
        end)

      assert :ok = Source.push({source, 1, documents})
      Fleet.script(public_upstream, @method, [], {:answer, "0x11"})
      Fleet.script(scoped_upstream, @method, [], {:answer, "0x22"})

      route = %{system | rpc_url: String.replace(system.rpc_url, system.profile, scoped_id)}
      http = Rpc.call(route, @method)
      request = %{"jsonrpc" => "2.0", "id" => 3, "method" => @method, "params" => []}

      connections =
        for params <- [request, %{"_json" => [request]}] do
          conn = Plug.Test.conn(:post, "/rpc/profile/#{scoped_id}/fixture", params)
          conn = %{conn | path_params: %{"profile" => scoped_id}}
          ProfileResolverPlug.call(conn, [])
        end

      wire = wire(route)

      try do
        Rpc.send!(wire, @method, [], 1)
        ref = wire.reference
        assert_receive {:rpc_frame, ^ref, {:text, frame}}, 3_000
        assert {http.body["result"], Jason.decode!(frame)["result"]} == {"0x11", "0x11"}
        assert {"x-lasso-profile", scoped_id} in http.headers

        without_system = Enum.reject(documents, &(&1.profile_id == system.profile))
        private = Enum.find(documents, &(&1.profile_id == scoped_id))
        revived = %{private | profile_id: system.profile, slug: "revived-private"}

        assert :ok = Source.push({source, 2, without_system})
        assert :ok = Source.push({source, 3, [revived | without_system]})

        private_attempts =
          Enum.count(Fleet.drain(scoped_upstream), &(&1.request["method"] == @method))

        Rpc.send!(wire, @method, [], 2)
        assert_receive {:rpc_frame, ^ref, {:text, frame}}, 3_000
        assert %{"id" => 2, "error" => %{"code" => -32_000}} = Jason.decode!(frame)

        for conn <- connections do
          response = RPCController.rpc_base(conn, %{"chain_id" => "31337"})

          assert [%{"id" => 3, "error" => %{"code" => -32_000}}] =
                   List.wrap(Jason.decode!(response.resp_body))
        end

        assert Enum.count(Fleet.drain(scoped_upstream), &(&1.request["method"] == @method)) ==
                 private_attempts
      after
        Rpc.close!(wire)
      end
    after
      unaffected = Enum.reject(original, &(&1.profile_id == system.profile))
      assert :ok = Source.push({source, 4, unaffected})
      assert :ok = Source.push({source, 5, original})
      Tenant.close!(scoped)
      Tenant.close!(system)
      Fleet.stop(scoped_upstream)
      Fleet.stop(public_upstream)
    end
  end

  test "changing a published profile scope leaves the revision available for a new ID" do
    source = make_ref()
    original = ConfigStore.published_fleet().documents
    system = scoped_document("existing-system", :system)
    scoped = scoped_document("new-scoped", "host")
    slug = system.slug

    try do
      assert :ok = Source.push({source, 1, original ++ [system]})

      assert {:error, :profile_scope_changed} =
               Source.push({source, 2, original ++ [%{system | scope: "host"}]})

      assert {:ok, "existing-system"} = ConfigStore.resolve(:system, slug)
      assert {:error, :not_found} = ConfigStore.resolve("host", slug)
      assert :ok = Source.push({source, 2, original ++ [scoped]})
      assert {:ok, "new-scoped"} = ConfigStore.resolve("host", slug)
    after
      assert :ok = Source.push({source, 3, original})
    end
  end

  test "a collision in the scoped slug index leaves the revision available for a corrected push" do
    original = ConfigStore.published_fleet().documents
    source = make_ref()
    first = scoped_document("index-a", "first")
    second = scoped_document("index-b", "second")

    try do
      documents = original ++ [first, second]
      assert :ok = Source.push({source, 1, documents})
      collision = original ++ [first, %{second | scope: first.scope}]
      assert {:error, :duplicate_profile_slug} = Source.push({source, 2, collision})
      assert {:ok, "index-a"} = ConfigStore.resolve(first.scope, first.slug)
      assert {:ok, "index-b"} = ConfigStore.resolve(second.scope, second.slug)
      assert :ok = Source.push({source, 2, documents})
    after
      assert :ok = Source.push({source, 3, original})
    end
  end

  test "standalone system inventory excludes scoped profiles and summaries" do
    original = ConfigStore.published_fleet().documents
    source = make_ref()
    document = scoped_document("private-inventory", "host-scope")

    try do
      assert :ok = Source.push({source, 1, original ++ [document]})
      assert document.profile_id in ConfigStore.list_profiles()
      system_ids = for %{scope: :system, profile_id: id} <- original, do: id
      assert Enum.sort(ConfigStore.list_profile_ids_for_scope(:system)) == Enum.sort(system_ids)

      assert Enum.sort(Enum.map(ConfigStore.list_profile_summaries(:system), & &1.profile_id)) ==
               Enum.sort(system_ids)
    after
      assert :ok = Source.push({source, 2, original})
    end
  end

  test "rejected pushes preserve traffic and a crashing source leaves the fleet serving" do
    provider = Fleet.start!(self(), "source")
    tenant = Tenant.open!([provider])

    try do
      Fleet.script(provider, @method, [], {:answer, "0x11"})
      documents = ConfigStore.published_fleet().documents
      source = make_ref()
      assert :ok = Source.push({source, {:revision, 1}, documents})

      assert {:error, {:stale_revision, {:revision, 1}}} =
               Source.push({source, {:revision, 1}, []})

      assert {:error, {:stale_revision, {:revision, 1}}} =
               Source.push({source, {:revision, 0}, []})

      assert {:error, :invalid_or_duplicate_profile_id} =
               Source.push({source, {:revision, 2}, documents ++ documents})

      malformed =
        Enum.map(documents, fn document ->
          if document.profile_id == tenant.profile,
            do: Map.delete(document, :name),
            else: document
        end)

      publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
      assert {:error, :invalid_profile_spec} = Source.push({source, {:revision, 2}, malformed})
      assert Process.whereis(Lasso.Providers.Catalog.Owner) == publisher
      ready = URI.merge(tenant.rpc_url, "/api/ready") |> URI.to_string()
      assert {:ok, %{status: 200}} = Finch.build(:get, ready) |> Finch.request(Lasso.Finch)
      assert %{status: 200, body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)

      owner = self()

      {source_pid, monitor} =
        spawn_monitor(fn ->
          result = Source.push({source, {:revision, 2}, documents})
          send(owner, {:source_loading, self(), result})

          receive do
            :finish -> exit(:source_failed)
          end
        end)

      assert_receive {:source_loading, ^source_pid, :ok}
      assert %{body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)
      send(source_pid, :finish)
      assert_receive {:DOWN, ^monitor, :process, ^source_pid, :source_failed}
      assert %{body: %{"result" => "0x11"}} = Rpc.call(tenant, @method)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "source restart exhaustion leaves the committed fleet serving" do
    assert_control_restarts(ConfigStore, Lasso.Fleet.Source.Supervisor)
  end

  test "Publisher restart exhaustion leaves the committed fleet serving" do
    assert_control_restarts(Lasso.Providers.Catalog.Owner, Lasso.Fleet.Publisher.Supervisor)
  end

  test "withdrawal acknowledges after a held HTTP send and an upstream socket are retired" do
    provider = Fleet.start!(self(), "withdrawal")

    tenant =
      Tenant.open!([provider], providers: %{provider.name => %{"ws_url" => provider.ws_url}})

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      calls = Fleet.drain(provider)
      ws = Enum.find(calls, &(&1.transport == :ws and &1.request["method"] == @method))
      socket = Process.monitor(ws.connection)

      token = make_ref()
      Fleet.script(provider, @method, [{:hold, token}], {:answer, "0x11"})
      request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 10_000) end)

      assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 3_000

      docs =
        Enum.reject(ConfigStore.published_fleet().documents, &(&1.profile_id == tenant.profile))

      source = make_ref()
      withdrawal = Task.async(fn -> Source.push({source, 1, docs}, 8_000) end)

      assert_receive {:DOWN, ^socket, :process, _, _}, 3_000
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(provider, token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(request)
      assert :ok = Task.await(withdrawal)
      refute match?(%{body: %{"result" => _}}, Rpc.call(tenant, @method))

      assert [%{action: {:hold, ^token}}] =
               Fleet.drain(provider)
               |> Enum.drop(length(calls))
               |> Enum.filter(&(&1.request["method"] == @method))
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "a later revision waits for an earlier drain while replacement channels serve" do
    provider = Fleet.start!(self(), "retirement-timeout")
    replacement = Fleet.start!(self(), "replacement")
    tenant = Tenant.open!([provider])
    token = make_ref()

    try do
      Fleet.script(provider, @method, [{:hold, token}], {:answer, "0x11"})
      Fleet.script(replacement, @method, [], {:answer, "0x22"})
      request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 10_000) end)
      assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 3_000

      docs =
        update_providers(tenant, fn [old] ->
          [%{old | url: replacement.url}]
        end)

      source = make_ref()
      assert {:error, :timeout} = Source.push({source, 1, docs}, 400)

      for _ <- 1..2 do
        assert %{status: 200, body: %{"result" => "0x22"}} = Rpc.call(tenant, @method)
      end

      generation = ConfigStore.route_generation()
      withdrawal = Task.async(fn -> Source.push({source, 2, docs}, 8_000) end)

      Settle.await("second revision committed", fn ->
        if ConfigStore.route_generation() > generation, do: {:ok, :committed}, else: :waiting
      end)

      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(provider, token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(request)
      assert :ok = Task.await(withdrawal)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
      Fleet.stop(replacement)
    end
  end

  test "a later withdrawal does not extend an earlier acknowledgement" do
    a = Fleet.start!(self(), "first-withdrawal")
    b = Fleet.start!(self(), "second-withdrawal")
    first = Tenant.open!([a])
    second = Tenant.open!([b])
    first_token = make_ref()
    second_token = make_ref()

    try do
      Fleet.script(a, @method, [{:hold, first_token}], {:answer, "0x11"})
      Fleet.script(b, @method, [{:hold, second_token}], {:answer, "0x22"})
      first_send = Task.async(fn -> Rpc.call(first, @method, [], receive_timeout: 10_000) end)
      second_send = Task.async(fn -> Rpc.call(second, @method, [], receive_timeout: 10_000) end)
      assert_receive {:fleet, _, %{action: {:hold, ^first_token}}}, 3_000
      assert_receive {:fleet, _, %{action: {:hold, ^second_token}}}, 3_000

      source = make_ref()
      first_docs = without_profile(first)
      first_ack = Task.async(fn -> Source.push({source, 1, first_docs}) end)
      await_withdrawal(first)

      second_docs = Enum.reject(first_docs, &(&1.profile_id == second.profile))
      second_ack = Task.async(fn -> Source.push({source, 2, second_docs}) end)
      await_withdrawal(second)

      :ok = Fleet.release(a, first_token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(first_send)
      assert :ok = Task.await(first_ack, 2_000)
      assert Task.yield(second_ack, 0) == nil

      :ok = Fleet.release(b, second_token, {:answer, "0x22"})
      assert %{body: %{"result" => "0x22"}} = Task.await(second_send)
      assert :ok = Task.await(second_ack)
    after
      Tenant.close!(first)
      Tenant.close!(second)
      Fleet.stop(a)
      Fleet.stop(b)
    end
  end

  test "a crashed source and Publisher leave withdrawal recoverable through a full stream transition" do
    old = Fleet.start!(self(), "shared")
    replacement = Fleet.start!(self(), "stream-replacement")

    options = [
      providers:
        Map.new([old, replacement], fn provider ->
          {provider.name, %{"ws_url" => provider.ws_url, "subscribe_new_heads" => true}}
        end)
    ]

    retiring = Tenant.open!([old, replacement], options)
    survivor = Tenant.open!([old], options)
    target = URI.parse(retiring.rpc_url)
    wire = Rpc.wire!(URI.to_string(%{target | scheme: "ws", path: "/ws" <> target.path}))
    barrier = make_ref()
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)

    try do
      Rpc.await_upstream_websocket(retiring, old)
      Rpc.await_upstream_websocket(retiring, replacement)
      Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
      reference = wire.reference
      old_pid = old.pid
      replacement_pid = replacement.pid

      assert_receive {:fleet, ^old_pid,
                      %{request: %{"method" => "eth_subscribe"}, connection: old_socket}},
                     3_000

      assert_receive {:rpc_frame, ^reference, {:text, reply}}, 3_000
      assert %{"result" => _} = Jason.decode!(reply)

      token = make_ref()
      Fleet.script(old, "eth_unsubscribe", [{:hold, token}])
      docs = update_providers(retiring, fn [_old, new] -> [new] end)
      source = make_ref()

      Application.put_env(:lasso, :runtime_provider_removal_barrier, {self(), barrier})

      {source_pid, source_monitor} =
        spawn_monitor(fn -> Source.push({source, 1, docs}, 15_000) end)

      assert_receive {:runtime_provider_removal_published, ^publisher, ^barrier}, 3_000
      publisher_monitor = Process.monitor(publisher)
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)
      Process.exit(source_pid, :kill)
      Process.exit(publisher, :kill)
      assert_receive {:DOWN, ^source_monitor, :process, ^source_pid, :killed}
      assert_receive {:DOWN, ^publisher_monitor, :process, ^publisher, :killed}
      assert %{status: 200, body: %{"result" => _}} = Rpc.call(survivor, @method)

      assert_receive {:fleet, ^replacement_pid, %{request: %{"method" => "eth_subscribe"}}}, 5_000
      started = System.monotonic_time(:millisecond)
      withdrawal = Task.async(fn -> Source.push({source, 2, docs}, 10_000) end)

      assert_receive {:fleet, ^old_pid,
                      %{request: %{"method" => "eth_unsubscribe"}, action: {:hold, ^token}}},
                     8_000

      assert System.monotonic_time(:millisecond) - started >= 4_500
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(old, token, {:answer, true})
      assert :ok = Task.await(withdrawal, 8_000)

      # The five-second transition straddles Cowboy's keep-alive request timeout.
      start_supervised!({Finch, name: __MODULE__.SurvivorFinch})
      Fleet.script(old, @method, [], {:answer, "0x17"})
      Rpc.await_upstream_websocket(survivor, old, finch: __MODULE__.SurvivorFinch)

      assert_receive {:fleet, ^old_pid, %{connection: ^old_socket, action: {:answer, "0x17"}}},
                     3_000
    after
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)

      send(publisher, {:runtime_provider_removal_continue, barrier})

      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(retiring)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(replacement)
    end
  end

  test "a compatibility edit uses the documents after a queued withdrawal" do
    provider = Fleet.start!(self(), "concurrent-edit")
    withdrawn = Tenant.open!([provider])
    other = Tenant.open!([provider])
    docs = without_profile(withdrawn)
    ref = make_ref()
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})

    try do
      withdrawal = Task.async(fn -> Source.push({make_ref(), 1, docs}) end)
      assert_receive {:catalog_publication_phase, ^publisher, ^ref, phase, _}, 3_000

      edit =
        Task.async(fn ->
          ConfigStore.unregister_provider_runtime(other.profile, 31_337, provider.name)
        end)

      Settle.await("compatibility edit queued behind withdrawal", fn ->
        {:messages, messages} = Process.info(publisher, :messages)
        if Enum.any?(messages, &match?({:"$gen_call", _, {:mutate, _}}, &1)), do: {:ok, :queued}
      end)

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, phase})
      assert :ok = Task.await(withdrawal)
      assert :ok = Task.await(edit)
      assert %{status: 404} = Rpc.call(withdrawn, @method)
      assert {:ok, []} = ConfigStore.get_providers(other.profile, 31_337)
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(publisher, {:catalog_publication_continue, ref, phase})

      Tenant.close!(withdrawn)
      Tenant.close!(other)
      Fleet.stop(provider)
    end
  end

  test "a withdrawal queued during a census leaves its chain retired" do
    provider = Fleet.start!(self(), "census")
    tenant = Tenant.open!([provider])
    documents = ConfigStore.published_fleet().documents
    profile = Enum.find(documents, &(&1.profile_id == tenant.profile))
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    ref = make_ref()
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})

    try do
      census =
        Task.async(fn -> ConfigStore.ensure_profiles([%{profile | name: "Census edit"}]) end)

      assert_receive {:catalog_publication_phase, ^publisher, ^ref, phase, _}, 3_000

      withdrawal =
        Task.async(fn -> Source.push({make_ref(), 1, List.delete(documents, profile)}) end)

      Settle.await("withdrawal queued behind census", fn ->
        {:messages, messages} = Process.info(publisher, :messages)

        if Enum.any?(messages, &match?({:"$gen_call", _, {:push, _, _, _}}, &1)),
          do: {:ok, :queued}
      end)

      Application.delete_env(:lasso, :catalog_publication_barrier)
      send(publisher, {:catalog_publication_continue, ref, phase})
      assert :ok = Task.await(census)
      assert :ok = Task.await(withdrawal)
      assert %{status: 404} = Rpc.call(tenant, @method)
      assert [] == Lasso.Providers.Catalog.list_instances_for_chain(31_337)
      refute GenServer.whereis(Lasso.Providers.ProbeCoordinator.via_name(31_337))
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(publisher, {:catalog_publication_continue, ref, phase})

      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "losing the commit serializer leaves RPC and readiness serving" do
    provider = Fleet.start!(self(), "commit-serializer-exit")
    tenant = Tenant.open!([provider])
    serializer = Process.whereis(Lasso.Fleet.Tables)
    monitor = Process.monitor(serializer)
    source = make_ref()
    documents = ConfigStore.published_fleet().documents
    assert :ok = Source.push({source, 1, documents})

    try do
      :ok = :sys.suspend(Lasso.Supervisor)

      try do
        Process.exit(serializer, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^serializer, :killed}, 3_000
        refute Process.whereis(Lasso.Fleet.Tables)

        for _ <- 1..10 do
          assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(tenant, @method)
          assert {:ok, %{status: 200}} = endpoint(tenant, "/api/ready")
        end
      after
        :sys.resume(Lasso.Supervisor)
      end

      Settle.await("commit serializer restarted", fn ->
        if Process.whereis(Lasso.Fleet.Tables), do: {:ok, :running}
      end)

      assert {:error, {:stale_revision, 1}} = Source.push({source, 1, []})
      assert :ok = Source.push({source, 2, documents})
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "an interrupted commit restores learned provider order" do
    alphabetic = Fleet.start!(self(), "a-slow")
    fastest = Fleet.start!(self(), "z-fast")
    tenant = Tenant.open!([alphabetic, fastest])
    url = String.replace(tenant.rpc_url, "/priority/", "/fastest/")
    credentials = %{rpc_url: url}
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    serializer = Process.whereis(Lasso.Fleet.Tables)
    snapshot = Lasso.Providers.Catalog.snapshot()
    routes = Lasso.Providers.Catalog.routing_control_routes(snapshot)
    next_generation = snapshot.generation + 1
    ref = make_ref()

    try do
      Fleet.pace(alphabetic, 60)
      Fleet.script(alphabetic, @method, [], {:answer, "0x11"})
      Fleet.script(fastest, @method, [], {:answer, "0x22"})

      for {provider, answer} <- [{alphabetic, "0x11"}, {fastest, "0x22"}], _ <- 1..4 do
        pinned = %{rpc_url: url <> "?provider_override=" <> provider.name}
        assert %{status: 200, body: %{"result" => ^answer}} = Rpc.call(pinned, @method)
      end

      assert %{status: 200, body: %{"result" => "0x22"}} = Rpc.call(credentials, @method)

      Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})
      push = Task.async(fn -> Source.push({make_ref(), 1, snapshot.fleet.documents}) end)

      for phase <- [:after_catalog_populate, :after_control_populate] do
        assert_receive {:catalog_publication_phase, ^publisher, ^ref, ^phase, ^next_generation},
                       3_000

        send(publisher, {:catalog_publication_continue, ref, phase})
      end

      assert_receive {:catalog_publication_phase, ^publisher, ^ref, :before_pointer_swap,
                      ^next_generation},
                     3_000

      assert Lasso.RPC.AttemptProjection.routes_ready?(next_generation, routes)
      assert Lasso.Providers.Catalog.publication() == snapshot.publication

      :ok = :sys.suspend(Lasso.Supervisor)

      try do
        monitor = Process.monitor(serializer)
        Process.exit(serializer, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^serializer, :killed}
        Application.delete_env(:lasso, :catalog_publication_barrier)
        send(publisher, {:catalog_publication_continue, ref, :before_pointer_swap})
        assert {:error, :fleet_tables_unavailable} = Task.await(push)
      after
        :sys.resume(Lasso.Supervisor)
      end

      Settle.await("Publisher recovery finishes without publishing a new fleet", fn ->
        if not Lasso.Fleet.Publisher.recovery_pending?(), do: {:ok, :recovered}
      end)

      assert Lasso.Providers.Catalog.publication() == snapshot.publication
      assert %{status: 200, body: %{"result" => "0x22"}} = Rpc.call(credentials, @method)
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(publisher, {:catalog_publication_continue, ref, phase})

      Tenant.close!(tenant)
      Fleet.stop(alphabetic)
      Fleet.stop(fastest)
    end
  end

  test "control recovery retains the committed view and restores lost profile chains" do
    provider = Fleet.start!(self(), "snapshot-recovery")
    tenant = Tenant.open!([provider])
    publication = Lasso.Providers.Catalog.publication()
    storage = Process.whereis(Lasso.Fleet.Tables)
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    chains = Process.whereis(Lasso.ProfileChainSupervisor)

    try do
      assert :ok = :sys.suspend(publisher)
      Process.exit(chains, :kill)

      Settle.await("profile-chain supervisor restarted", fn ->
        if Process.whereis(Lasso.ProfileChainSupervisor) not in [nil, chains],
          do: {:ok, :restarted}
      end)

      Process.exit(publisher, :kill)

      Settle.await("new Publisher restored committed profile chains", fn ->
        if Process.whereis(Lasso.Providers.Catalog.Owner) not in [nil, publisher] do
          case Rpc.call(tenant, @method) do
            %{status: 200, body: %{"result" => "0x10"}} -> {:ok, :serving}
            response -> response
          end
        end
      end)

      source = Process.whereis(ConfigStore)
      Process.exit(source, :kill)

      Settle.await("new source", fn ->
        if Process.whereis(ConfigStore) not in [nil, source], do: {:ok, :restarted}
      end)

      assert Lasso.Providers.Catalog.publication() == publication
      assert Process.whereis(Lasso.Fleet.Tables) == storage
      assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(tenant, @method)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "withdrawal leaves a previously released subscription in shared instance grace" do
    provider = Fleet.start!(self(), "idle-shared")
    options = ws_options([provider])
    tenant = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    wire = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      id = subscribe(wire, ["logs", %{}])
      Rpc.send!(wire, "eth_unsubscribe", [id], 2)
      ref = wire.reference
      assert_receive {:rpc_frame, ^ref, {:text, reply}}, 3_000
      assert %{"result" => true} = Jason.decode!(reply)

      assert :ok = Source.push({make_ref(), 1, without_profile(tenant)})
      refute Enum.any?(Fleet.drain(provider), &(&1.request["method"] == "eth_unsubscribe"))
      Rpc.await_upstream_websocket(survivor, provider)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(provider)
    end
  end

  test "withdrawal completes when cleanup reaps a dead pool sharing an upstream subscription" do
    old = Fleet.start!(self(), "dead-pool-shared")
    replacement = Fleet.start!(self(), "dead-pool-next")
    tenant = Tenant.open!([old, replacement], ws_options([old, replacement]))
    survivor = Tenant.open!([old], ws_options([old]))
    wire = wire(tenant)
    surviving_wire = wire(survivor)
    token = make_ref()

    try do
      Rpc.await_upstream_websocket(tenant, old)
      Rpc.await_upstream_websocket(tenant, replacement)
      subscribe(wire, ["logs", %{}])
      surviving_id = subscribe(surviving_wire, ["logs", %{}])
      Fleet.script(replacement, "eth_subscribe", [{:hold, token}])

      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, old.name)
      manager = GenServer.whereis(Lasso.Core.Streaming.InstanceSubscriptionManager.via(instance))

      pool =
        GenServer.whereis(
          Lasso.Core.Streaming.UpstreamSubscriptionPool.via(tenant.profile, 31_337)
        )

      docs = update_providers(tenant, fn [_, next] -> [next] end)
      source = make_ref()
      withdrawal = Task.async(fn -> Source.push({source, 1, docs}, 3_000) end)

      attachment = {tenant.profile, 31_337, old.name, instance}

      Settle.await("retirement waiter registered before the pool dies", fn ->
        if Enum.any?(Map.keys(:sys.get_state(manager).retirement_waiters), fn {key, _} ->
             key == attachment
           end),
           do: {:ok, :registered}
      end)

      pool_ref = Process.monitor(pool)
      Process.exit(pool, :kill)
      assert_receive {:DOWN, ^pool_ref, :process, ^pool, :killed}
      send(manager, :cleanup_check)
      assert :ok = Task.await(withdrawal, 4_000)

      upstream = assert_same_upstream(old)

      log = %{
        "address" => "0x" <> String.duplicate("aa", 20),
        "topics" => [],
        "data" => "0x1234",
        "blockNumber" => "0x100",
        "blockHash" => "0x" <> String.duplicate("bb", 32),
        "transactionHash" => "0x" <> String.duplicate("cc", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }

      Fleet.notify(upstream, log)
      surviving_ref = surviving_wire.reference
      assert_receive {:rpc_frame, ^surviving_ref, {:text, event}}, 3_000

      assert %{"params" => %{"subscription" => ^surviving_id, "result" => ^log}} =
               Jason.decode!(event)
    after
      Fleet.release(replacement, token, {:answer, "harness-sub"})
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      if Process.alive?(surviving_wire.pid), do: Rpc.close!(surviving_wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(replacement)
    end
  end

  test "re-add joins an unsubscribe from a logs transition while its HTTP send is held" do
    old = Fleet.start!(self(), "logs-old")
    new = Fleet.start!(self(), "logs-new")
    tenant = Tenant.open!([old, new], ws_options([old, new]))
    survivor = Tenant.open!([old], ws_options([old]))
    wire = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, old)
      Rpc.await_upstream_websocket(tenant, new)
      subscribe(wire, ["logs", %{}])
      old_pid = old.pid
      assert_receive {:fleet, ^old_pid, %{request: %{"method" => "eth_subscribe"}}}, 3_000

      token = make_ref()
      Fleet.script(old, @method, [{:hold, token}], {:answer, "0x11"})
      send_request = Task.async(fn -> Rpc.call(tenant, @method, [], receive_timeout: 12_000) end)
      assert_receive {:fleet, ^old_pid, %{action: {:hold, ^token}}}, 3_000
      Fleet.script(old, "eth_unsubscribe", [], {:answer, false})

      original = ConfigStore.published_fleet().documents
      source = make_ref()
      docs = update_providers(tenant, fn [_, replacement] -> [replacement] end)
      withdrawal = Task.async(fn -> Source.push({source, 1, docs}, 7_000) end)
      assert_receive {:fleet, ^old_pid, %{request: %{"method" => "eth_unsubscribe"}}}, 6_800
      assert Task.yield(send_request, 0) == nil
      :ok = Fleet.release(old, token, {:answer, "0x11"})
      assert %{body: %{"result" => "0x11"}} = Task.await(send_request)
      assert {:error, :timeout} = Task.await(withdrawal, 8_000)

      readd = Task.async(fn -> Source.push({source, 2, original}) end)
      assert Task.yield(readd, 200) == nil
      Fleet.script(old, "eth_unsubscribe", [], {:answer, true})
      assert :ok = Task.await(readd, 10_000)
      Rpc.await_upstream_websocket(survivor, old)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(new)
    end
  end

  test "unsubscribe error wording leaves the withdrawal pending on an open socket" do
    provider = Fleet.start!(self(), "unsubscribe-rejected")
    options = ws_options([provider])
    tenant = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    wire = wire(tenant)
    token = make_ref()

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      subscribe(wire, ["logs", %{}])

      Fleet.script(
        provider,
        "eth_unsubscribe",
        [{:error, -32_000, "backing node not connected"}, {:hold, token}],
        {:answer, true}
      )

      withdrawal = Task.async(fn -> Source.push({make_ref(), 1, without_profile(tenant)}) end)
      pid = provider.pid

      assert_receive {:fleet, ^pid, %{action: {:error, -32_000, "backing node not connected"}}},
                     3_000

      publication = Lasso.Providers.Catalog.publication()

      assert_receive {:fleet, ^pid, %{action: {:hold, ^token}, connection: socket}}, 8_000
      assert Process.alive?(socket)
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(provider, token, {:answer, true})
      assert :ok = Task.await(withdrawal)
      assert Process.alive?(socket)
      assert Lasso.Providers.Catalog.publication() == publication
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(provider)
    end
  end

  test "last client release marks a withdrawn transitioning attachment before detachment" do
    old = Fleet.start!(self(), "transitioning-out")
    replacement = Fleet.start!(self(), "transitioning-in")
    tenant = Tenant.open!([old, replacement], ws_options([old, replacement]))
    survivor = Tenant.open!([old], ws_options([old]))
    wire = wire(tenant)
    token = make_ref()
    ref = make_ref()
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    Application.put_env(:lasso, :runtime_provider_removal_barrier, {self(), ref})

    try do
      Rpc.await_upstream_websocket(tenant, old)
      Rpc.await_upstream_websocket(tenant, replacement)
      id = subscribe(wire, ["logs", %{}])
      old_pid = old.pid
      assert_receive {:fleet, ^old_pid, %{request: %{"method" => "eth_subscribe"}}}, 3_000
      Fleet.script(old, "eth_unsubscribe", [{:hold, token}], {:answer, true})

      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.provider_event(tenant.profile, 31_337),
        %Lasso.Events.Provider.Unhealthy{
          ts: System.monotonic_time(:millisecond),
          chain_id: 31_337,
          provider_id: old.name
        }
      )

      replacement_pid = replacement.pid

      assert_receive {:fleet, ^replacement_pid,
                      %{transport: :ws, request: %{"method" => "eth_blockNumber"}}},
                     3_000

      documents = update_providers(tenant, fn [_, next] -> [next] end)
      withdrawal = Task.async(fn -> Source.push({make_ref(), 1, documents}) end)
      assert_receive {:runtime_provider_removal_published, ^publisher, ^ref}, 3_000

      wire_ref = wire.reference
      Rpc.send!(wire, "eth_unsubscribe", [id], 2)
      assert_receive {:rpc_frame, ^wire_ref, {:text, reply}}, 3_000
      assert %{"result" => true} = Jason.decode!(reply)

      Application.delete_env(:lasso, :runtime_provider_removal_barrier)
      send(publisher, {:runtime_provider_removal_continue, ref})
      assert_receive {:fleet, ^old_pid, %{action: {:hold, ^token}}}, 3_000
      assert Task.yield(withdrawal, 0) == nil
      assert :ok = Fleet.release(old, token, {:answer, true})
      assert :ok = Task.await(withdrawal)
    after
      Application.delete_env(:lasso, :runtime_provider_removal_barrier)
      send(publisher, {:runtime_provider_removal_continue, ref})
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(replacement)
    end
  end

  test "Publisher takeover reconciles a commit already queued at Tables" do
    original = Fleet.start!(self(), "queued-commit")
    replacement = Fleet.start!(self(), "queued-new")
    withdrawn = Tenant.open!([original])
    survivor = Tenant.open!([original])
    Fleet.script(replacement, @method, [], {:answer, "0x33"})

    documents =
      survivor
      |> update_providers(fn [old] ->
        [%{old | id: replacement.name, name: replacement.name, url: replacement.url}]
      end)
      |> Enum.reject(&(&1.profile_id == withdrawn.profile))

    storage = Process.whereis(Lasso.Fleet.Tables)
    publisher = Process.whereis(Lasso.Providers.Catalog.Owner)
    ref = make_ref()
    Application.put_env(:lasso, :catalog_publication_barrier, {self(), ref})

    try do
      push = Task.async(fn -> Source.push({make_ref(), 1, documents}) end)

      for phase <- [:after_catalog_populate, :after_control_populate] do
        assert_receive {:catalog_publication_phase, ^publisher, ^ref, ^phase, _}, 3_000
        send(publisher, {:catalog_publication_continue, ref, phase})
      end

      assert_receive {:catalog_publication_phase, ^publisher, ^ref, :before_pointer_swap, _},
                     3_000

      :ok = :sys.suspend(storage)

      try do
        Application.delete_env(:lasso, :catalog_publication_barrier)
        send(publisher, {:catalog_publication_continue, ref, :before_pointer_swap})
        await_message(storage, &match?({:"$gen_call", _, {:commit, _}}, &1))
        Process.exit(publisher, :kill)

        successor =
          Settle.await("Publisher restarted", fn ->
            pid = Process.whereis(Lasso.Providers.Catalog.Owner)
            if is_pid(pid) and pid != publisher, do: {:ok, pid}
          end)

        takeover = Task.async(fn -> :sys.get_state(successor) end)

        Settle.await("successor reaches its recovery boundary", fn ->
          case Task.yield(takeover, 0) do
            {:ok, _state} ->
              {:ok, :recovered}

            nil ->
              if queued_message?(storage, &match?({:"$gen_call", _, :snapshot}, &1)),
                do: {:ok, :queued}
          end
        end)

        assert {:error, _} = Task.await(push)
      after
        :sys.resume(storage)
      end

      Settle.await("the queued fleet serves and drains its withdrawals", fn ->
        with %{status: 200, body: %{"result" => "0x33"}} <- Rpc.call(survivor, @method),
             %{status: 404} <- Rpc.call(withdrawn, @method),
             [] <- Lasso.Fleet.Runtime.pending_cleanups() do
          {:ok, :serving}
        end
      end)
    after
      Application.delete_env(:lasso, :catalog_publication_barrier)

      for phase <- [:after_catalog_populate, :after_control_populate, :before_pointer_swap],
          do: send(publisher, {:catalog_publication_continue, ref, phase})

      Tenant.close!(withdrawn)
      Tenant.close!(survivor)
      Fleet.stop(replacement)
      Fleet.stop(original)
    end
  end

  test "established subscription failover refuses the previous ID under a new scope" do
    old = Fleet.start!(self(), "previous-scope")
    scoped = Fleet.start!(self(), "new-scope")
    tenant = Tenant.open!([old], ws_options([old]))
    alternate = Tenant.open!([scoped], ws_options([scoped]))
    original = ConfigStore.published_fleet().documents
    private = Enum.find(original, &(&1.profile_id == alternate.profile))
    without_system = Enum.reject(original, &(&1.profile_id == tenant.profile))
    restored = %{private | profile_id: tenant.profile, scope: "host-scope"}
    source = make_ref()
    socket = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, old)
      subscribe(socket, ["newHeads"])

      coordinator = StreamCoordinator.via(tenant.profile, 31_337, {:newHeads})
      # Hold the established coordinator's work across retirement. The original
      # chain owner can retire while an already-captured callback is pending.
      old_state =
        Settle.await("the system subscription is established", fn ->
          case GenServer.whereis(coordinator) do
            nil ->
              nil

            pid ->
              state = :sys.get_state(pid)
              if state.primary_provider_id == old.name, do: {:ok, state}
          end
        end)

      assert :ok = Source.push({source, 1, without_system})
      assert :ok = Source.push({source, 2, [restored | without_system]})
      Rpc.await_upstream_websocket(alternate, scoped)

      assert {:ok, replacement} =
               Selection.select_provider(tenant.profile, 31_337, "eth_subscribe",
                 profile_admission: {tenant.profile, "host-scope"},
                 strategy: :priority,
                 protocol: :ws,
                 requires_subscribe_new_heads: true
               )

      assert replacement == scoped.name

      subscriptions = Enum.count(Fleet.drain(scoped), &(&1.request["method"] == "eth_subscribe"))

      assert {:noreply, %{failover_status: :degraded}} =
               StreamCoordinator.handle_cast({:provider_unhealthy, old.name, nil}, old_state)

      assert Enum.count(Fleet.drain(scoped), &(&1.request["method"] == "eth_subscribe")) ==
               subscriptions
    after
      assert :ok = Source.push({source, 3, without_system})
      assert :ok = Source.push({source, 4, original})
      if Process.alive?(socket.pid), do: Rpc.close!(socket)
      Tenant.close!(alternate)
      Tenant.close!(tenant)
      Fleet.stop(scoped)
      Fleet.stop(old)
    end
  end

  test "withdrawal of an alias after same-instance handoff keeps the live upstream" do
    provider = Fleet.start!(self(), "handed-off")
    sibling = %{provider | name: provider.name <> "-alias"}
    tenant = Tenant.open!([provider, sibling], ws_options([provider, sibling]))
    wire = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      subscribe(wire, ["logs", %{}])
      {pool, slot, _manager} = alias_slot(tenant, provider, sibling)

      GenServer.cast(
        pool,
        {:resubscribe, slot, sibling.name, self(), ConfigStore.profile_admission(tenant.profile)}
      )

      assert_receive {:subscription_confirmed, name, _}, 3_000
      assert name == sibling.name

      documents = update_providers(tenant, fn [_, next] -> [next] end)
      assert :ok = Source.push({make_ref(), 1, documents}, 1_500)
      assert_same_upstream(provider)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "withdrawal cancels a completed alias acquisition queued behind detachment" do
    provider = Fleet.start!(self(), "cancelled-alias")
    sibling = %{provider | name: provider.name <> "-alias"}
    tenant = Tenant.open!([provider, sibling], ws_options([provider, sibling]))
    wire = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      subscribe(wire, ["logs", %{}])
      {pool, slot, manager} = alias_slot(tenant, provider, sibling)
      documents = update_providers(tenant, fn [first, _] -> [first] end)

      :ok = :sys.suspend(manager)

      try do
        GenServer.cast(
          pool,
          {:resubscribe, slot, sibling.name, self(),
           ConfigStore.profile_admission(tenant.profile)}
        )

        await_message(manager, &match?({:"$gen_call", _, {:acquire, _, _, _, _}}, &1))

        :ok = :sys.suspend(pool)

        try do
          push = Task.async(fn -> Source.push({make_ref(), 1, documents}, 2_500) end)
          await_message(pool, &match?({:"$gen_call", _, {:retire_attachment, _, _}}, &1))
          :ok = :sys.resume(manager)
          await_message(pool, &match?({:resubscribe_result, _, _, _, _, _, _, {:ok, _}}, &1))
          :ok = :sys.resume(pool)
          assert :ok = Task.await(push)
        after
          :sys.resume(pool)
        end
      after
        :sys.resume(manager)
      end

      assert_same_upstream(provider)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "ordinary releases across revisions retain only live membership on a shared upstream" do
    provider = Fleet.start!(self(), "shared-retention")
    options = ws_options([provider])
    tenant = Tenant.open!([provider], options)
    survivor = Tenant.open!([provider], options)
    wire = wire(tenant)
    surviving_wire = wire(survivor)

    try do
      Rpc.await_upstream_websocket(tenant, provider)
      subscribe(surviving_wire, ["logs", %{}])
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, provider.name)
      manager = Lasso.Core.Streaming.InstanceSubscriptionManager.via(instance)
      baseline = map_size(:sys.get_state(manager).members)
      documents = ConfigStore.published_fleet().documents
      source = make_ref()
      wire_ref = wire.reference

      for revision <- 1..30 do
        assert :ok = Source.push({source, revision, documents})
        id = subscribe(wire, ["logs", %{}])
        Rpc.send!(wire, "eth_unsubscribe", [id], 2)
        assert_receive {:rpc_frame, ^wire_ref, {:text, reply}}, 3_000
        assert %{"result" => true} = Jason.decode!(reply)
      end

      Settle.await("membership returns to the live baseline", fn ->
        count = map_size(:sys.get_state(manager).members)
        if count <= baseline, do: {:ok, count}, else: count
      end)

      assert_same_upstream(provider)
    after
      for socket <- [wire, surviving_wire], Process.alive?(socket.pid), do: Rpc.close!(socket)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(provider)
    end
  end

  test "BlockSync reacquires newHeads when only its manager crashes" do
    provider = Fleet.start!(self(), "restart-heads")

    options =
      put_in(ws_options([provider]), [:providers, provider.name, "background_observations"], true)

    tenant = Tenant.open!([provider], options)

    try do
      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, provider.name)

      :ok =
        Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.block_sync(tenant.profile, 31_337))

      provider_pid = provider.pid

      assert_receive {:fleet, ^provider_pid,
                      %{request: %{"method" => "eth_subscribe", "params" => ["newHeads"]}} =
                        upstream},
                     15_000

      deliver_head(upstream, tenant.profile, instance, 710)

      socket = Process.monitor(upstream.connection)
      manager = GenServer.whereis(Lasso.Core.Streaming.InstanceSubscriptionManager.via(instance))
      circuit = GenServer.whereis(Lasso.Core.Support.CircuitBreaker.via_name({instance, :ws}))
      Process.exit(manager, :kill)

      assert_receive {:DOWN, ^socket, :process, _, _}, 3_000

      assert_receive {:fleet, ^provider_pid,
                      %{request: %{"method" => "eth_subscribe", "params" => ["newHeads"]}} =
                        replacement},
                     15_000

      refute replacement.connection == upstream.connection

      assert GenServer.whereis(Lasso.Core.Support.CircuitBreaker.via_name({instance, :ws})) ==
               circuit

      deliver_head(replacement, tenant.profile, instance, 711)
    after
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  test "a manager crash ends the socket before a re-add can acknowledge a rejected unsubscribe" do
    old = Fleet.start!(self(), "restart-obligation")
    replacement = Fleet.start!(self(), "restart-next")
    tenant = Tenant.open!([old, replacement], ws_options([old, replacement]))
    survivor = Tenant.open!([old], ws_options([old]))
    wire = wire(tenant)

    try do
      Rpc.await_upstream_websocket(tenant, old)
      Rpc.await_upstream_websocket(tenant, replacement)
      subscribe(wire, ["logs", %{}])
      old_pid = old.pid
      Fleet.script(old, "eth_unsubscribe", [], {:answer, false})

      original = ConfigStore.published_fleet().documents
      docs = update_providers(tenant, fn [_, next] -> [next] end)
      source = make_ref()
      withdrawal = Task.async(fn -> Source.push({source, 1, docs}, 7_000) end)

      assert_receive {:fleet, ^old_pid,
                      %{request: %{"method" => "eth_unsubscribe"}, connection: socket}},
                     6_800

      assert {:error, :timeout} = Task.await(withdrawal, 8_000)

      readd = Task.async(fn -> Source.push({source, 2, original}) end)
      assert Task.yield(readd, 200) == nil

      instance = Lasso.Providers.Catalog.lookup_instance_id(survivor.profile, 31_337, old.name)
      supervisor = Lasso.Providers.InstanceSupervisor.via_name(instance)
      manager = GenServer.whereis(Lasso.Core.Streaming.InstanceSubscriptionManager.via(instance))
      manager_ref = Process.monitor(manager)
      socket_ref = Process.monitor(socket)
      :ok = :sys.suspend(supervisor)

      try do
        Process.exit(manager, :kill)
        assert_receive {:DOWN, ^manager_ref, :process, ^manager, :killed}
        assert Process.alive?(socket)
        assert Task.yield(readd, 1_200) == nil
      after
        :sys.resume(supervisor)
      end

      assert_receive {:DOWN, ^socket_ref, :process, ^socket, _}, 3_000
      assert :ok = Task.await(readd, 5_000)
      Rpc.await_upstream_websocket(survivor, old)
    after
      if Process.alive?(wire.pid), do: Rpc.close!(wire)
      Tenant.close!(tenant)
      Tenant.close!(survivor)
      Fleet.stop(old)
      Fleet.stop(replacement)
    end
  end

  defp deliver_head(upstream, profile, instance, height) do
    head = %{
      "number" => "0x" <> Integer.to_string(height, 16),
      "timestamp" => Fleet.block_timestamp()
    }

    Settle.await("BlockSync emits the observed WebSocket head", fn ->
      Fleet.notify(upstream, head)

      receive do
        %Lasso.Events.HeadObserved{
          profile: ^profile,
          observation: %{instance_id: ^instance, height: ^height, transport: :ws}
        } ->
          {:ok, height}
      after
        50 -> nil
      end
    end)
  end

  defp alias_slot(tenant, provider, sibling) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, provider.name)

    assert instance ==
             Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, sibling.name)

    pool =
      GenServer.whereis(Lasso.Core.Streaming.UpstreamSubscriptionPool.via(tenant.profile, 31_337))

    [{slot, entry}] = Map.to_list(:sys.get_state(pool).keys)
    assert entry.primary_provider_id == provider.name
    manager = GenServer.whereis(Lasso.Core.Streaming.InstanceSubscriptionManager.via(instance))
    {pool, slot, manager}
  end

  defp assert_same_upstream(provider) do
    calls = Fleet.drain(provider)

    assert [upstream] =
             Enum.filter(
               calls,
               &match?(%{"method" => "eth_subscribe", "params" => ["logs", _]}, &1.request)
             )

    refute Enum.any?(calls, &(&1.request["method"] == "eth_unsubscribe"))
    upstream
  end

  defp await_message(process, predicate) do
    Settle.await("controlled message queued", fn ->
      if queued_message?(process, predicate), do: {:ok, :queued}
    end)
  end

  defp queued_message?(process, predicate) do
    {:messages, messages} = Process.info(process, :messages)
    Enum.any?(messages, predicate)
  end

  defp await_withdrawal(tenant) do
    Settle.await("withdrawn profile stops accepting requests", fn ->
      if Rpc.call(tenant, @method).status == 404, do: {:ok, :withdrawn}
    end)
  end

  defp assert_control_restarts(owner, supervisor) do
    provider = Fleet.start!(self(), "restart-exhaustion")
    tenant = Tenant.open!([provider])
    root = Process.whereis(Lasso.Supervisor)
    root_monitor = Process.monitor(root)
    signal = Settle.listen([:lasso, :fleet, :configuration_unavailable])
    previous_subtree = Process.whereis(supervisor)

    try do
      result =
        Enum.reduce_while(1..4, :running, fn _, _ ->
          pid = Process.whereis(owner)
          monitor = Process.monitor(pid)
          Process.exit(pid, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000

          case Settle.await(
                 "control worker or subtree exit",
                 fn ->
                   case {Process.whereis(supervisor), Process.whereis(owner)} do
                     {^previous_subtree, new} when is_pid(new) and new != pid ->
                       {:ok, :worker_restarted}

                     {subtree, _} when subtree != previous_subtree ->
                       {:ok, :subtree_exhausted}

                     _ ->
                       :restarting
                   end
                 end,
                 1_000
               ) do
            :worker_restarted ->
              assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(tenant, @method)
              {:cont, :running}

            :subtree_exhausted ->
              {:halt, :exhausted}
          end
        end)

      assert result == :exhausted
      Settle.event(signal, &(&1.subtree == supervisor))
      assert %{"configuration_changes_available" => false} = health(tenant)
      assert {:ok, %{status: 200}} = endpoint(tenant, "/api/ready")
      assert %{status: 200, body: %{"result" => "0x10"}} = Rpc.call(tenant, @method)
      refute_received {:DOWN, ^root_monitor, :process, ^root, _}
      assert Process.whereis(Lasso.Supervisor) == root

      Settle.await("control subtree restarted automatically", fn ->
        if health(tenant)["configuration_changes_available"] and
             Process.whereis(supervisor) != previous_subtree,
           do: {:ok, :restored}
      end)

      assert %{status: 200} = Rpc.call(tenant, @method)
    after
      Process.demonitor(root_monitor, [:flush])
      Tenant.close!(tenant)
      Fleet.stop(provider)
    end
  end

  defp health(tenant) do
    {:ok, %{status: 200, body: body}} = endpoint(tenant, "/api/health")
    Jason.decode!(body)
  end

  defp endpoint(tenant, path) do
    url = URI.merge(tenant.rpc_url, path) |> URI.to_string()
    Finch.build(:get, url) |> Finch.request(Lasso.Finch)
  end

  defp scoped_document(id, scope) do
    %{profile_id: id, scope: scope, slug: "shared-slug", name: "Scoped profile", chains: %{}}
  end

  defp without_profile(tenant),
    do: Enum.reject(ConfigStore.published_fleet().documents, &(&1.profile_id == tenant.profile))

  defp ws_options(providers) do
    [
      providers:
        Map.new(providers, &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}})
    ]
  end

  defp wire(tenant) do
    url = URI.parse(tenant.rpc_url)
    Rpc.wire!(URI.to_string(%{url | scheme: "ws", path: "/ws" <> url.path}))
  end

  defp subscribe(wire, params) do
    Rpc.send!(wire, "eth_subscribe", params, 1)
    ref = wire.reference
    assert_receive {:rpc_frame, ^ref, {:text, reply}}, 3_000
    assert %{"result" => id} = Jason.decode!(reply)
    id
  end

  defp update_providers(tenant, update) do
    Enum.map(ConfigStore.published_fleet().documents, fn document ->
      if document.profile_id == tenant.profile do
        chains =
          Map.new(document.chains, fn {name, chain} ->
            {name, %{chain | providers: update.(chain.providers)}}
          end)

        %{document | chains: chains}
      else
        document
      end
    end)
  end
end
