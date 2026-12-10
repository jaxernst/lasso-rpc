defmodule Lasso.Harness.RoutingSnapshotSwapTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Providers.CapabilityObservation
  alias Lasso.RPC.{RequestContext, RequestOptions, RequestPipeline, Response, Selection}
  alias Lasso.Test.Harness.{Fleet, Rpc, Tenant, Unique}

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
               capture = tenant.profile |> Selection.capture(@chain) |> Selection.route(@method)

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

  test "the first pop dispatches even if every currency check sees a swap" do
    with_tenant(["changing"], fn tenant, [provider] ->
      Fleet.script(provider, @method, [], {:answer, "0x1"})
      path = "lib/lasso/core/selection/candidate_cursor.ex"
      original = File.read!(path)
      snapshot = Catalog.snapshot()

      patched =
        String.replace(
          original,
          "defp current?(cursor) do",
          "defp current?(cursor) do\n  #{inspect(__MODULE__)}.swap_on_check()"
        )

      assert patched != original
      Code.compile_string(patched, path)
      Process.put({__MODULE__, :checks}, 0)

      try do
        opts = %RequestOptions{profile: tenant.profile, timeout_ms: 250, strategy: :priority}

        assert {:ok, response, ctx} =
                 RequestPipeline.execute_via_channels(@chain, @method, [], opts)

        assert {:ok, "0x1"} = Response.Success.decode_result(response)
        assert RequestContext.dispatch_count(ctx) == 1
        assert Process.get({__MODULE__, :checks}) == 1
      after
        Process.delete({__MODULE__, :checks})
        :persistent_term.put(Catalog.persistent_term_key(), snapshot)
        Code.compile_string(original, path)
      end
    end)
  end

  @doc false
  def swap_on_check do
    case Process.get({__MODULE__, :checks}) do
      nil ->
        :ok

      count ->
        Process.put({__MODULE__, :checks}, count + 1)
        snapshot = Map.put(Catalog.snapshot(), :fixture_revision, count + 1)
        :persistent_term.put(Catalog.persistent_term_key(), snapshot)
    end
  end

  test "refreshing the cursor retains observed-limit candidates for a single last-resort send" do
    names = Enum.map(1..8, &"observed-#{&1}")

    with_tenant(names, fn tenant, providers ->
      for provider <- providers do
        observe_span(tenant, provider)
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
              Enum.each(providers, &observe_span(tenant, &1))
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

  defp observe_span(tenant, provider) do
    assert {:ok, current} = ConfigStore.get_provider(tenant.profile, @chain, provider.name)
    observed = CapabilityObservation.capture(%{limits: %{max_block_range: 10}})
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
    capture = tenant.profile |> Selection.capture(@chain) |> Selection.route(@method)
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
