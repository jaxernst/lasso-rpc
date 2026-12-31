defmodule Lasso.Harness.RoutingSnapshotSwapTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.Source
  alias Lasso.RPC.Providers.CapabilityObservation

  alias Lasso.RPC.{
    RequestContext,
    RequestOptions,
    RequestPipeline,
    Response,
    Selection,
    TransportRegistry
  }

  alias Lasso.Test.Harness.{Fallback, Fleet, Rpc, Tenant, Unique}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @method "eth_gasPrice"
  @chain 31_337

  test "a request captured before a swap still reads from a live provider" do
    with_tenant(["unchanged"], fn tenant, [provider] ->
      Fleet.script(provider, @method, [], {:answer, "0x1"})
      opts = %RequestOptions{profile: tenant.profile, strategy: :priority, timeout_ms: 5_000}
      ctx = RequestContext.new(@chain, @method, [], opts)

      assert {:ok, old, _} =
               capture =
               tenant.profile
               |> Selection.capture(@chain, ConfigStore.profile_admission(tenant.profile))
               |> Selection.route(@method)

      ctx = %{ctx | routing_capture: capture}

      Tenant.replace!(tenant, [provider], [])

      assert {:ok, response, completed} =
               RequestPipeline.execute_via_channels(@chain, @method, [], %{
                 opts
                 | request_context: ctx
               })

      assert {:ok, "0x1"} = Response.Success.decode_result(response)
      assert RequestContext.dispatch_count(completed) == 1
      assert completed.executed_channel.provider_id == provider.name
      assert completed.executed_channel.route_generation > old.generation
      assert [%{channel: %{provider_id: name}}] = RequestContext.attempted_channels(completed)
      assert name == provider.name
    end)
  end

  test "failover across a swap does not send to the first instance again" do
    with_tenant(["first", "second"], fn tenant, [first, second] ->
      token = make_ref()
      Fleet.script(first, @method, [{:hold, token}], {:answer, "0xbad"})
      Fleet.script(second, @method, [], {:answer, "0x2"})
      credentials = %{rpc_url: tenant.rpc_url <> "?include_meta=body"}

      request = Task.async(fn -> Rpc.call(credentials, @method, [], receive_timeout: 10_000) end)

      try do
        assert_receive {:fleet, pid, %{request: %{"method" => @method}, action: {:hold, ^token}}},
                       5_000

        assert pid == first.pid
        Tenant.replace!(tenant, [first, second], [])
        :ok = Fleet.release(first, token, {:status, 503, [], "unavailable"})

        assert %{status: 200, body: %{"result" => "0x2", "lasso_meta" => meta}} =
                 Task.await(request, 5_000)

        assert Enum.map(meta["attempted_channels"], & &1["channel"]["provider_id"]) ==
                 [first.name, second.name]

        assert Enum.count(Fleet.drain(first), &(&1.request["method"] == @method)) == 1
        assert Enum.count(Fleet.drain(second), &(&1.request["method"] == @method)) == 1
      after
        Task.shutdown(request, :brutal_kill)
      end
    end)
  end

  test "a URL rotation cannot send twice to one provider ID" do
    with_tenant(["first", "second"], fn tenant, [first, second] ->
      replacement = Fleet.start!(self(), first.name)

      try do
        for pinned <- [false, true] do
          Tenant.replace!(tenant, [first, second])
          first_before = wire_calls(first, @method)
          second_before = wire_calls(second, @method)
          token = make_ref()
          Fleet.script(first, @method, [{:hold, token}], {:answer, "0x1"})
          Fleet.script(replacement, @method, [], {:answer, "0xbad"})
          Fleet.script(second, @method, [], {:answer, "0x2"})

          opts = %RequestOptions{
            profile: tenant.profile,
            timeout_ms: 5_000,
            strategy: :priority,
            transport: :http,
            provider_override: if(pinned, do: first.name),
            failover_on_override: pinned
          }

          request =
            Task.async(fn -> RequestPipeline.execute_via_channels(@chain, @method, [], opts) end)

          try do
            assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 5_000
            Tenant.replace!(tenant, [replacement, second])
            :ok = Fleet.release(first, token, {:status, 503, [], "unavailable"})

            assert {:ok, response, ctx} = Task.await(request)
            assert {:ok, "0x2"} = Response.Success.decode_result(response)

            assert Enum.map(RequestContext.attempted_channels(ctx), & &1.channel.provider_id) ==
                     [first.name, second.name]

            assert wire_calls(first, @method) == first_before + 1
            assert wire_calls(second, @method) == second_before + 1
            refute Enum.any?(Fleet.drain(replacement), &(&1.request["method"] == @method))
          after
            Task.shutdown(request, :brutal_kill)
          end
        end
      after
        Fleet.stop(replacement)
      end
    end)
  end

  test "an admitted WebSocket request fails closed when recapture follows withdrawal" do
    with_tenant(["withdrawn"], fn tenant, [upstream] ->
      original = ConfigStore.published_fleet().documents
      withdrawn = Enum.reject(original, &(&1.profile_id == tenant.profile))
      source = make_ref()
      owner = self()
      gate = make_ref()
      profile = tenant.profile
      uri = URI.parse(tenant.rpc_url)
      wire = Rpc.wire!(URI.to_string(%{uri | scheme: "ws", path: "/ws" <> uri.path}))
      :ok = :meck.new(Selection, [:passthrough])

      try do
        :ok =
          :meck.expect(Selection, :select_channel_candidates, fn id, chain, method, opts ->
            candidates = :meck.passthrough([id, chain, method, opts])

            if id == profile and method == @method do
              send(owner, {gate, self()})

              receive do
                ^gate -> :ok
              after
                5_000 -> raise "timed out waiting for fleet withdrawal"
              end
            end

            candidates
          end)

        Rpc.send!(wire, @method, [], 1)
        assert_receive {^gate, worker}, 3_000
        monitor = Process.monitor(worker)
        assert :ok = Source.push({source, 1, withdrawn})
        send(worker, gate)
        wire_ref = wire.reference
        assert_receive {:rpc_frame, ^wire_ref, {:text, text}}, 3_000

        assert %{"id" => 1, "error" => %{"code" => -32_000, "message" => message}} =
                 Jason.decode!(text)

        assert message == "Profile '#{profile}' not found"
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 3_000
        assert wire_calls(upstream, @method) == 0
      after
        :meck.unload(Selection)
        Rpc.close!(wire)
        assert :ok = Source.push({source, 2, original})
      end
    end)
  end

  test "a recapture reports the refreshed transport exhaustion" do
    with_ws_route(fn tenant, _first, second ->
      opts = %RequestOptions{
        profile: tenant.profile,
        timeout_ms: 5_000,
        strategy: :priority,
        transport: :ws
      }

      request = captured(tenant, opts)
      Tenant.replace!(tenant, [second])

      assert {:error,
              %{code: -32_000, data: %{reason: :transport_unavailable, upstream_attempts: 0}},
              _ctx} =
               RequestPipeline.execute_via_channels(@chain, @method, [], request)
    end)
  end

  test "a recapture reports a pin that the refreshed route removed" do
    with_ws_route(fn tenant, first, second ->
      opts = %RequestOptions{
        profile: tenant.profile,
        timeout_ms: 5_000,
        strategy: :priority,
        provider_override: first.name,
        failover_on_override: true
      }

      request = captured(tenant, opts)
      Tenant.replace!(tenant, [second])

      provider_id = first.name

      assert {:error, %{code: -32_602, data: %{provider_id: ^provider_id}}, ctx} =
               RequestPipeline.execute_via_channels(@chain, @method, [], request)

      assert RequestContext.dispatch_count(ctx) == 0
      refute Enum.any?(Fleet.drain(second), &(&1.request["method"] == @method))
    end)
  end

  test "a recapture returns the refreshed method declaration refusal" do
    with_ws_route(fn tenant, _first, second ->
      opts = %RequestOptions{profile: tenant.profile, timeout_ms: 5_000, strategy: :priority}
      request = captured(tenant, opts)

      Tenant.replace!(tenant, [second],
        providers: %{second.name => %{"capabilities" => %{"unsupported_methods" => [@method]}}}
      )

      assert {:error, %{code: -32_601}, ctx} =
               RequestPipeline.execute_via_channels(@chain, @method, [], request)

      assert RequestContext.dispatch_count(ctx) == 0
      refute Enum.any?(Fleet.drain(second), &(&1.request["method"] == @method))
    end)
  end

  test "a publication after each capture ends after one recapture without sending" do
    with_tenant(["changing"], fn tenant, [provider] ->
      Fleet.script(provider, @method, [], {:answer, "0x1"})

      with_publications_after_capture(tenant, [provider], [[], [], []], fn ->
        assert_exhaustion_without_sends(tenant, [provider])
      end)
    end)
  end

  test "a recaptured route cannot send to a provider excluded by a second publication" do
    with_tenant(["former", "peer"], fn tenant, [_former, peer] = providers ->
      assert_second_publication_stops(tenant, providers,
        chain: %{"routes" => %{@method => %{"only" => [peer.name]}}}
      )
    end)
  end

  test "a recaptured route cannot send to a provider reserved by a second publication" do
    with_tenant(["former", "peer"], fn tenant, [former, _peer] = providers ->
      assert_second_publication_stops(tenant, providers,
        providers: %{former.name => %{"role" => "reserved"}},
        chain: %{"routes" => %{"eth_getLogs" => %{"only" => [former.name]}}}
      )
    end)
  end

  test "a stale recapture during failover returns the response held from the first provider" do
    with_tenant(["first", "peer"], fn tenant, [first, peer] = providers ->
      token = make_ref()
      Fleet.script(first, @method, [{:hold, token}], {:answer, "0x1"})
      Fleet.script(peer, @method, [], {:answer, "0x2"})
      route = [chain: %{"routes" => %{@method => %{"only" => [first.name]}}}]

      with_publications_after_capture(tenant, providers, [nil, route], fn ->
        request = Task.async(fn -> Rpc.call(tenant, @method) end)

        try do
          assert_receive {:fleet, pid,
                          %{request: %{"method" => @method}, action: {:hold, ^token}}},
                         5_000

          assert pid == first.pid
          Tenant.replace!(tenant, providers)
          :ok = Fleet.release(first, token, {:status, 503, [], "upstream-held-503"})

          assert %{
                   body: %{
                     "error" => %{
                       "code" => -32_002,
                       "data" => data
                     }
                   }
                 } = Task.await(request)

          assert data == %{"status" => 503}
          assert wire_calls(first, @method) == 1
          assert wire_calls(peer, @method) == 0
        after
          Task.shutdown(request, :brutal_kill)
        end
      end)
    end)
  end

  test "a sent read that times out after a swap answers with its own timeout" do
    timeout = {-32_007, "Request timeout", [1]}

    assert timed_out_read(["silent"], fn _tenant, _providers -> :ok end) == {timeout, :current}
    assert timed_out_read(["silent"], &Tenant.replace!/2) == {timeout, :republished}
  end

  # Past its deadline a request can use a channel that is already open but can't open one. An
  # open one is found and refused for time; without one, no provider is left.
  test "a current route past its deadline answers by whether the untried channel is open" do
    names = ["first", "second", "untried"]

    assert timed_out_read(names, &close_last/2) ==
             {{-32_007, "Request timeout", [1, 1, 0]}, :current}

    assert timed_out_read(names, &open_last/2) ==
             {{-32_000, "Request deadline exhausted", [1, 1, 0]}, :current}
  end

  test "a swapped route past its deadline answers with the timeout, open channel or not" do
    for channel <- [&close_last/2, &open_last/2] do
      swap = fn tenant, providers ->
        Tenant.replace!(tenant, providers)
        channel.(tenant, providers)
      end

      assert timed_out_read(["first", "second", "untried"], swap) ==
               {{-32_007, "Request timeout", [1, 1, 0]}, :republished}
    end
  end

  test "range advice from the first provider outlives a swap during the second's timeout" do
    limit_method("eth_getLogs")
    logs = [%{"fromBlock" => "0x1", "toBlock" => "0x2"}]

    with_tenant(["limited", "silent"], fn tenant, [limited, silent] = providers ->
      token = make_ref()
      Fleet.script(limited, "eth_getLogs", [], {:error, -32_000, "block range too large"})
      Fleet.script(silent, "eth_getLogs", [{:hold, token}], {:answer, []})

      try do
        {answer, routes} =
          Fallback.before_read(
            tenant,
            "eth_getLogs",
            3,
            fn cursor ->
              Tenant.replace!(tenant, providers)
              Fallback.pass_deadline(cursor)
            end,
            fn -> Rpc.call(tenant, "eth_getLogs", logs, receive_timeout: 15_000) end
          )

        assert %{body: %{"error" => %{"code" => -32_005, "data" => data}}} = answer
        assert data["reason"] == "log_range_too_large"
        assert routes == :republished
        assert Enum.map(providers, &wire_calls(&1, "eth_getLogs")) == [1, 1]
      after
        Fleet.release(silent, token, {:answer, []})
      end
    end)
  end

  # Every provider but an untried third holds the read. `step` runs before the read looks for
  # another provider, past its deadline.
  defp timed_out_read(names, step) do
    limit_method(@method)

    with_tenant(names, fn tenant, providers ->
      token = make_ref()
      hung = Enum.take(providers, 2)
      Enum.each(hung, &Fleet.script(&1, @method, [{:hold, token}], {:answer, "0x1"}))

      try do
        {%{body: %{"error" => error}}, routes} =
          Fallback.before_read(
            tenant,
            @method,
            length(hung) + 1,
            fn cursor ->
              step.(tenant, providers)
              Fallback.pass_deadline(cursor)
            end,
            fn -> Rpc.call(tenant, @method, [], receive_timeout: 15_000) end
          )

        {{error["code"], error["message"], Enum.map(providers, &wire_calls(&1, @method))}, routes}
      after
        Enum.each(hung, &Fleet.release(&1, token, {:answer, "0x1"}))
      end
    end)
  end

  defp limit_method(method) do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, method, 1_500))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, timeouts) end)
  end

  defp close_last(tenant, providers) do
    name = List.last(providers).name
    :ok = TransportRegistry.close_channel_sync(tenant.profile, @chain, name, :http)
  end

  defp open_last(tenant, providers) do
    name = List.last(providers).name
    {:ok, _} = TransportRegistry.get_channel(tenant.profile, @chain, name, :http)
  end

  defp assert_second_publication_stops(tenant, [former, peer] = providers, update) do
    initial = [chain: %{"routes" => %{@method => %{"only" => [former.name]}}}]
    Tenant.replace!(tenant, providers, initial)
    Fleet.script(former, @method, [], {:answer, "0x1"})
    Fleet.script(peer, @method, [], {:answer, "0x2"})

    with_publications_after_capture(tenant, providers, [initial, update], fn ->
      assert_exhaustion_without_sends(tenant, providers)
    end)
  end

  defp assert_exhaustion_without_sends(tenant, providers) do
    %{body: body} = Rpc.call(tenant, @method)
    assert Enum.map(providers, &wire_calls(&1, @method)) == List.duplicate(0, length(providers))

    assert %{
             "error" => %{
               "code" => -32_000,
               "data" => %{"reason" => "no_eligible_providers", "upstream_attempts" => 0}
             }
           } = body
  end

  defp with_publications_after_capture(tenant, providers, updates, request) do
    topic = Lasso.Topics.config_profile_updated(tenant.profile)
    :ok = Phoenix.PubSub.subscribe(Lasso.PubSub, topic)
    :ok = :meck.new(Selection, [:passthrough])

    try do
      :ok =
        :meck.expect(Selection, :select_channel_candidates, fn profile, chain, method, opts ->
          candidates = :meck.passthrough([profile, chain, method, opts])

          if profile == tenant.profile and method == @method do
            count = Process.get({__MODULE__, :forced_publications}, 0)

            case Enum.fetch(updates, count) do
              {:ok, update} ->
                Process.put({__MODULE__, :forced_publications}, count + 1)
                if update, do: Tenant.replace!(tenant, providers, update)

              :error ->
                :ok
            end
          end

          candidates
        end)

      request.()
      assert published_updates(tenant.profile, 0) == 2
    after
      :meck.unload(Selection)
      Phoenix.PubSub.unsubscribe(Lasso.PubSub, topic)
    end
  end

  defp published_updates(profile, count) do
    receive do
      {:profile_config_updated, ^profile} -> published_updates(profile, count + 1)
    after
      0 -> count
    end
  end

  test "a dispatched HTTP route leaves the same provider's WS route available after a swap" do
    with_tenant(["dual-transport"], fn tenant, [provider] ->
      config = [providers: %{provider.name => %{"ws_url" => provider.ws_url}}]
      Tenant.replace!(tenant, [provider], config)
      :ok = Tenant.connected!(tenant, provider)

      token = make_ref()

      Fleet.script(
        provider,
        @method,
        [],
        {:respond,
         fn
           _request, :http -> {:hold, token}
           _request, :ws -> {:answer, "0x2"}
         end}
      )

      request = Task.async(fn -> Rpc.call(tenant, @method) end)

      try do
        assert_receive {:fleet, _, %{transport: :http, action: {:hold, ^token}}}, 5_000
        Tenant.replace!(tenant, [provider], config)
        :ok = Fleet.release(provider, token, {:status, 503, [], "unavailable"})

        assert %{status: 200, body: %{"result" => "0x2"}} = Task.await(request)

        assert for(
                 call <- Fleet.drain(provider),
                 call.request["method"] == @method,
                 do: call.transport
               ) ==
                 [:http, :ws]
      after
        Task.shutdown(request, :brutal_kill)
      end
    end)
  end

  test "refreshing retains observed span refusals for a single last-resort send" do
    observed_last_resort(%{limits: %{max_block_range: 10}})
  end

  test "refreshing retains a last-resort channel with both observed span and method refusals" do
    observed_last_resort(%{limits: %{max_block_range: 10}, unsupported_methods: ["eth_getLogs"]})
  end

  test "two equivalent publications preserve the observed last-resort channel" do
    with_tenant(["observed"], fn tenant, [provider] = providers ->
      method = "eth_getLogs"
      observation = %{limits: %{max_block_range: 10}}
      observe_capabilities(tenant, provider, observation)
      Fleet.script(provider, method, [], {:answer, []})
      test = self()
      :ok = :meck.new(RequestPipeline, [:passthrough])
      :ok = :meck.new(Selection, [:passthrough])

      try do
        :ok =
          :meck.expect(RequestPipeline, :admit, fn walk, bypass ->
            decision = :meck.passthrough([walk, bypass])

            if walk.ctx.opts.profile == tenant.profile and walk.ctx.method == method and
                 decision == {:rejected, :observed} do
              Tenant.replace!(tenant, providers)
              observe_capabilities(tenant, provider, observation)
              Process.put({__MODULE__, :supersede_recapture}, true)
            end

            decision
          end)

        :ok =
          :meck.expect(Selection, :select_channel_candidates, fn profile, chain, selected, opts ->
            candidates = :meck.passthrough([profile, chain, selected, opts])

            if profile == tenant.profile and selected == method and
                 Process.delete({__MODULE__, :supersede_recapture}) do
              Tenant.replace!(tenant, providers)
              send(test, :recapture_superseded)
            end

            candidates
          end)

        range = [%{"fromBlock" => "0x1", "toBlock" => "0x65"}]
        response = Rpc.call(tenant, method, range)
        assert_receive :recapture_superseded
        assert %{status: 200, body: %{"result" => []}} = response
        assert wire_calls(provider, method) == 1
      after
        :meck.unload(Selection)
        :meck.unload(RequestPipeline)
      end
    end)
  end

  defp observed_last_resort(observation) do
    names = Enum.map(1..8, &"observed-#{&1}")

    with_tenant(names, fn tenant, providers ->
      for provider <- providers do
        observe_capabilities(tenant, provider, observation)
        Fleet.script(provider, "eth_getLogs", [], {:answer, []})
      end

      last = List.last(providers).name
      :ok = :meck.new(RequestPipeline, [:passthrough])

      try do
        :ok =
          :meck.expect(RequestPipeline, :admit, fn walk, bypass ->
            decision = :meck.passthrough([walk, bypass])

            if walk.ctx.method == "eth_getLogs" and walk.channel.provider_id == last and
                 decision == {:rejected, :observed} and
                 Process.get({__MODULE__, :swapped}) != true do
              Process.put({__MODULE__, :swapped}, true)
              Tenant.replace!(tenant, providers)
              Enum.each(providers, &observe_capabilities(tenant, &1, observation))
            end

            decision
          end)

        range = [%{"fromBlock" => "0x1", "toBlock" => "0x65"}]

        assert %{status: 200, body: %{"result" => []}} =
                 Rpc.call(tenant, "eth_getLogs", range)

        assert Enum.sum(
                 Enum.map(providers, fn provider ->
                   Enum.count(Fleet.drain(provider), &(&1.request["method"] == "eth_getLogs"))
                 end)
               ) == 1
      after
        :meck.unload(RequestPipeline)
      end
    end)
  end

  defp observe_capabilities(tenant, provider, observation) do
    assert {:ok, current} = ConfigStore.get_provider(tenant.profile, @chain, provider.name)
    observed = CapabilityObservation.capture(observation)
    replacement = %{current | capabilities: Map.merge(current.capabilities || %{}, observed)}

    assert :ok =
             ConfigStore.update_provider_runtime(
               tenant.profile,
               @chain,
               provider.name,
               current,
               replacement
             )
  end

  defp with_ws_route(test) do
    with_tenant(["previous-ws", "replacement-http"], fn tenant, [first, second] ->
      Tenant.replace!(tenant, [first, second],
        providers: %{first.name => %{"ws_url" => first.ws_url}}
      )

      test.(tenant, first, second)
    end)
  end

  defp captured(tenant, opts) do
    ctx = RequestContext.new(@chain, @method, [], opts)

    capture =
      tenant.profile
      |> Selection.capture(@chain, ConfigStore.profile_admission(tenant.profile))
      |> Selection.route(@method)

    %{opts | request_context: %{ctx | routing_capture: capture}}
  end

  test "the current route is reapplied after a swap" do
    with_tenant(["original-route", "new-route"], fn tenant, [first, second] ->
      Fleet.script(first, @method, [], {:answer, "0x1"})
      Fleet.script(second, @method, [], {:answer, "0x2"})
      opts = %RequestOptions{profile: tenant.profile, timeout_ms: 5_000, strategy: :priority}

      for mode <- ["only", "prefer"] do
        Tenant.replace!(tenant, [first, second],
          chain: %{"routes" => %{@method => %{"only" => [first.name]}}}
        )

        request = captured(tenant, opts)

        Tenant.replace!(tenant, [first, second],
          chain: %{"routes" => %{@method => %{mode => [second.name]}}}
        )

        assert {:ok, response, ctx} =
                 RequestPipeline.execute_via_channels(@chain, @method, [], request)

        assert {:ok, "0x2"} = Response.Success.decode_result(response)
        assert ctx.executed_channel.provider_id == second.name
      end
    end)
  end

  defp wire_calls(fleet, method),
    do: Enum.count(Fleet.drain(fleet), &(&1.request["method"] == method))

  defp with_tenant(names, test) do
    providers = Enum.map(names, &Fleet.start!(self(), "#{&1}-swap-#{Unique.integer()}"))
    tenant = Tenant.open!(providers)

    try do
      test.(tenant, providers)
    after
      Tenant.close!(tenant)
      Enum.each(providers, &Fleet.stop/1)
    end
  end
end
