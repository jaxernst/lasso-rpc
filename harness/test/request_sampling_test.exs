defmodule Lasso.Test.Harness.RequestSamplingTest do
  @moduledoc """
  When a request reads claim audit mode, its deadline and its parameter refusals relative to
  the observation writes that follow each attempt.
  """
  use ExUnit.Case, async: false
  alias Lasso.Core.Support.ClaimAudit
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  alias Lasso.RPC.{RequestContext, RequestOptions, RequestPipeline, RequestProjection}
  alias Lasso.RPC.Response.{Capacity, Success}

  @moduletag :harness
  @moduletag feature: ["core-failover-3"]
  @method "eth_getBalance"
  @params ["0x1111111111111111111111111111111111111111", "latest"]
  @unavailable "vendor_method_unavailable"
  @census [:lasso, :rpc, :claim_audit, :census]
  @block "eth_getBlockByNumber"
  @latest ["latest", false]

  test "a census writer that turns claim audit off stops the claim before its peer is sent" do
    {names, report} = claim_with_census_writer(:mode_off)

    assert names == ["sampling-first"]
    assert get_in(report, ["error", "code"]) == -32_602
  end

  # The deadline bounds the wait for an upstream, so an accepted answer is served however long
  # the writes after it take.
  test "a claim peer's answer is served though the writes after it cross the deadline" do
    {names, report} = claim_with_census_writer(:cross_deadline)

    assert names == ["sampling-first", "sampling-second"]
    assert report == %{"result" => "0x42"}
  end

  test "a head-policy answer is served though the writes after it cross the deadline" do
    head_policy_read(fn fleets, tenant, terminals ->
      {response, sends} =
        Settle.closed(
          fn -> Rpc.call(Tenant.credentials(tenant), @block, @latest) end,
          fleets,
          %{method: @block, params: @latest}
        )

      assert_receive {:census_writer, :slow_success}, 200
      assert Enum.map(sends, & &1.fleet) == ["sampling-head"]
      assert get_in(response.body, ["result", "number"]) == "0x2710"
      assert {_, _, %{result: :success}} = terminal(terminals, tenant)
    end)
  end

  test "a caller gone while the writes after a head-policy answer run abandons the request" do
    head_policy_read(fn [fleet], tenant, terminals ->
      wire =
        tenant.rpc_url
        |> String.replace("http://", "ws://")
        |> String.replace("/rpc/", "/ws/rpc/")
        |> Rpc.wire!()

      Rpc.send!(wire, @block, @latest)
      assert_receive {:census_writer, :slow_success}, 2_000
      Rpc.close!(wire)

      assert {_, _, %{result: :error}} = terminal(terminals, tenant)
      assert [_read] = Enum.filter(Fleet.drain(fleet), &(&1.request["method"] == @block))
    end)
  end

  test "a guarded method rejection checks whether its caller closed during the census" do
    put_env(:claim_audit_mode, :on)

    with_upstreams(["sampling-census-guard"], [], fn [fleet], tenant ->
      Fleet.script(fleet, @unavailable, [], {:error, -32_601, "method not found"})
      terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
      handler = make_ref()

      :ok =
        :telemetry.attach(handler, @census, &__MODULE__.pause_census/4, {self(), tenant.profile})

      try do
        wire =
          tenant.rpc_url
          |> String.replace("http://", "ws://")
          |> String.replace("/rpc/", "/ws/rpc/")
          |> Rpc.wire!()

        Rpc.send!(wire, @unavailable)
        assert_receive {:census_paused, request}, 2_000
        Rpc.close!(wire)
        Process.sleep(100)
        send(request, :resume_census)

        {_, _, terminal} =
          Settle.event(terminals, &(&1.profile == tenant.profile and &1.method == @unavailable))

        assert terminal.diagnostic == :caller_abandoned
      after
        :telemetry.detach(handler)
      end
    end)
  end

  @doc false
  def pause_census(_, _, %{profile: profile, method: @unavailable}, {observer, profile}) do
    send(observer, {:census_paused, self()})

    receive do
      :resume_census -> :ok
    after
      2_000 -> :ok
    end
  end

  def pause_census(_, _, _, _), do: :ok

  test "exhaustion adopts the complete upstream method rejection and its provenance" do
    put_env(:claim_audit_mode, :on)

    with_upstreams(["sampling-adopt-first", "sampling-adopt-second"], [], fn [first, second],
                                                                             tenant ->
      expected = %{
        "code" => -32_601,
        "message" => "method not found on the first route",
        "data" => %{"provider_detail" => "retained"}
      }

      Fleet.script(
        first,
        @method,
        [],
        {:error, -32_601, expected["message"], expected["data"]}
      )

      instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, second.name)
      breaker = Lasso.Core.Support.CircuitBreaker
      :ok = :meck.new(breaker, [:passthrough, :no_link])

      :ok =
        :meck.expect(breaker, :admit, fn id, deadline ->
          if id == {instance, :http},
            do: {:error, :circuit_open},
            else: :meck.passthrough([id, deadline])
        end)

      try do
        assert {:error, error, ctx} =
                 RequestPipeline.execute_via_channels(31_337, @method, @params, options(tenant))

        assert Jason.decode!(error.raw_response)["error"] == expected
        assert %Lasso.RPC.AttemptTerminal.Response{} = ctx.public_response_attempt
        assert ctx.public_response_attempt == ctx.terminal_attempt_fact
        assert ctx.executed_channel.provider_id == first.name
        assert ctx.effective_profile == tenant.profile
        assert ctx.selected_provider == %{id: first.name, protocol: :http}
        Capacity.release(error, :test_complete)
      after
        :meck.unload(breaker)
      end
    end)
  end

  test "an owner failure checks the deadline after failed-attempt accounting" do
    put_env(:claim_audit_mode, :on)
    timeouts = Application.fetch_env!(:lasso, :method_timeouts)
    put_env(:method_timeouts, Map.put(timeouts, @unavailable, 600))

    with_upstreams(["sampling-owner-guard"], [], fn [fleet], tenant ->
      Fleet.script(fleet, @unavailable, [], {:error, -32_601, "method not found"})
      reply = with_delayed_accounting(tenant, fn -> Rpc.call(tenant, @unavailable, []) end)
      assert_received :accounting_writer_entered
      assert %{"error" => %{"data" => %{"reason" => "deadline_exhausted"}}} = reply.body
    end)
  end

  defp with_delayed_accounting(tenant, fun) do
    profile = tenant.profile
    observer = self()
    :ok = :meck.new(RequestContext, [:passthrough, :no_link])

    :ok =
      :meck.expect(RequestContext, :set_executed_channel, fn ctx, channel ->
        if ctx.method == @unavailable and channel.profile == profile do
          send(observer, :accounting_writer_entered)
          Process.sleep(750)
        end

        :meck.passthrough([ctx, channel])
      end)

    try do
      fun.()
    after
      :meck.unload(RequestContext)
    end
  end

  test "a settled claim audit drops the original error from the returned context" do
    put_env(:claim_audit_mode, :on)

    with_upstreams(["sampling-first", "sampling-second"], [], fn [first, second], tenant ->
      Fleet.script(first, @method, [], {:error, -32_602, "invalid params"})
      Fleet.script(second, @method, [], {:answer, "0x42"})

      {result, calls} =
        traced_calls(fn ->
          RequestPipeline.execute_via_channels(31_337, @method, @params, options(tenant))
        end)

      assert {:ok, %Success{} = response, ctx} = result
      assert {:ok, "0x42"} = Success.decode_result(response)
      Capacity.release(response, :test_complete)

      assert [{:release, _, :claim_audit_succeeded}, :terminal_projection] =
               Enum.filter(calls, &match_completion_call/1)

      assert ctx.claim_audit.status == :done
      assert is_nil(ctx.claim_audit.original_error)
    end)
  end

  test "the adapter hands off the terminal error with its live lease" do
    put_env(:claim_audit_mode, :off)

    with_upstreams(["sampling-error-lease"], [], fn [fleet], tenant ->
      Fleet.script(fleet, @method, [], {:error, -32_602, "invalid params"})

      {result, calls} =
        traced_calls(fn ->
          RequestPipeline.execute_via_channels(31_337, @method, @params, options(tenant))
        end)

      assert {:error, %{code: -32_602} = error, _ctx} = result
      assert %UpstreamAdmission.Lease{} = token = Capacity.lease(error)

      released = for {:release, lease, _reason} <- calls, do: lease
      assert released == Enum.uniq(released)
      refute token in released
      Capacity.release(error, :test_complete)
    end)
  end

  test "the adapter releases a deadline-replaced upstream error once" do
    put_env(:claim_audit_mode, :on)

    with_upstreams(["sampling-replaced-error"], [], fn [fleet], tenant ->
      Fleet.script(fleet, @unavailable, [], {:error, -32_601, "method not found"})
      opts = %{options(tenant) | timeout_ms: 600}

      {result, calls} =
        with_delayed_accounting(tenant, fn ->
          traced_calls(fn ->
            RequestPipeline.execute_via_channels(31_337, @unavailable, [], opts)
          end)
        end)

      assert_received :accounting_writer_entered
      assert {:error, %{data: %{reason: :deadline_exhausted}} = error, _ctx} = result
      assert is_nil(Capacity.lease(error))
      assert Enum.count(calls, &(&1 == :completion_guard)) == 1

      assert [{:release, %UpstreamAdmission.Lease{}, :translated_or_replaced}] =
               Enum.filter(calls, &match?({:release, _, _}, &1))
    end)
  end

  defp match_completion_call({:release, _, _}), do: true
  defp match_completion_call(:terminal_projection), do: true
  defp match_completion_call(_), do: false

  # Ordering a failed attempt's siblings reads live gate and connection state, so it comes
  # before the claim audit mode is read, on a terminal failure as on a fallback.
  test "a terminal failure orders its siblings before it reads claim audit mode" do
    assert_orders_siblings_first(:terminal, nil)
  end

  test "a fallback failure orders its siblings before it reads claim audit mode" do
    assert_orders_siblings_first(:fallback, {:answer, "0x42"})
  end

  defp assert_orders_siblings_first(label, second_action) do
    names = ["sampling-order-first", "sampling-order-second"]

    with_upstreams(names, [], fn [first, second], tenant ->
      Fleet.script(first, @method, [], failure(label))
      if second_action, do: Fleet.script(second, @method, [], second_action)

      {result, calls} =
        traced_calls(fn ->
          RequestPipeline.execute_via_channels(31_337, @method, @params, options(tenant))
        end)

      with {:ok, response, _ctx} <- result, do: Capacity.release(response, :test_complete)

      assert [:effect, :order_siblings, :mode | _] =
               Enum.drop_while(calls, &(&1 != :effect))
    end)
  end

  test "a budget refusal keeps declared limits from refusing the request" do
    names = ["sampling-span-first", "sampling-no-send", "sampling-span-last"]
    span_limit = %{"limits" => %{"logs_span" => 1}}
    budget = %{"request_budget" => %{"requests_per_second" => 0.0833, "burst" => 1}}
    providers = Map.new(names, &{&1, if(&1 == "sampling-no-send", do: budget, else: span_limit)})

    with_upstreams(names, [providers: providers], fn [first, unsent, last] = fleets, tenant ->
      method = "eth_getLogs"
      params = [%{"fromBlock" => "0x1", "toBlock" => "0x10"}]
      Fleet.script(first, method, [], {:answer, []})
      Fleet.script(last, method, [], {:answer, []})
      Fleet.script(unsent, @method, [], {:answer, "0x42"})
      opts = options(tenant)

      assert {:ok, response, _ctx} =
               RequestPipeline.execute_via_channels(31_337, @method, @params, %{
                 opts
                 | provider_override: unsent.name
               })

      Capacity.release(response, :test_complete)

      {result, traffic} =
        Settle.closed(
          fn ->
            RequestPipeline.execute_via_channels(31_337, method, params, %{
              opts
              | provider_override: first.name,
                failover_on_override: true
            })
          end,
          fleets,
          %{method: method, params: params}
        )

      assert {:error, error, ctx} = result
      assert error.data.reason == :upstream_request_budget_exhausted
      assert traffic == []
      assert dispatch_count(ctx) == 0
    end)
  end

  defp failure(:terminal), do: {:error, -32_602, "invalid params"}
  defp failure(:fallback), do: {:error, -32_000, "internal error"}

  # Trace request calls through the returned answer, before the test releases it.
  defp traced_calls(fun) do
    collector = spawn_link(&collect_calls/0)
    session = :trace.session_create(:request_calls, collector, [])

    try do
      Code.ensure_loaded!(RequestPipeline)
      Code.ensure_loaded!(ClaimAudit)
      Code.ensure_loaded!(UpstreamAdmission)
      Code.ensure_loaded!(RequestProjection)
      1 = :trace.function(session, {RequestProjection, :record_and_enqueue, 7}, true, [])
      1 = :trace.function(session, {UpstreamAdmission, :release, 2}, true, [])
      1 = :trace.function(session, {RequestPipeline, :order_siblings, 2}, true, [:local])
      1 = :trace.function(session, {ClaimAudit, :mode, 1}, true, [])
      1 = :trace.function(session, {RequestPipeline, :completion_guard, 2}, true, [:local])

      1 =
        :trace.function(session, {RequestPipeline, :effect, 2}, [{[:order_rest, :_], [], []}], [
          :local
        ])

      1 = :trace.process(session, self(), true, [:call])
      result = fun.()
      :trace.process(session, self(), false, [:call])
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}, 1_000
      send(collector, {:report, self()})
      assert_receive {:calls, calls}, 1_000
      {result, calls}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect_calls(calls \\ []) do
    receive do
      {:trace, _pid, :call, {UpstreamAdmission, :release, [lease, reason]}} ->
        collect_calls([{:release, lease, reason} | calls])

      {:trace, _pid, :call, {RequestProjection, :record_and_enqueue, _args}} ->
        collect_calls([:terminal_projection | calls])

      {:trace, _pid, :call, {_module, name, _args}} ->
        collect_calls([name | calls])

      {:report, observer} ->
        send(observer, {:calls, Enum.reverse(calls)})
    end
  end

  # The budget sits in the context's own field in base and in its decision state in the branch,
  # and this file runs against both.
  defp dispatch_count(%{request: %{budget: budget}}), do: budget.dispatch_count

  defp head_policy_read(fun) do
    put_env(:claim_audit_mode, :on)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    put_env(:method_timeouts, Map.put(timeouts, @block, 600))

    with_upstreams(["sampling-head"], [chain: %{"head_policy" => "local"}], fn [fleet] = fleets,
                                                                               tenant ->
      header = %{
        "number" => "0x2710",
        "hash" => "0x" <> String.duplicate("a", 64),
        "timestamp" => Fleet.block_timestamp()
      }

      Fleet.script(fleet, @block, [], {:answer, header})
      Fleet.drain(fleet)
      terminals = Settle.listen([:lasso, :rpc, :request, :terminal])
      handler = make_ref()
      config = {self(), tenant.profile, :slow_success}
      :ok = :telemetry.attach(handler, @census, &__MODULE__.census/4, config)

      try do
        fun.(fleets, tenant, terminals)
      after
        :telemetry.detach(handler)
      end
    end)
  end

  defp terminal(terminals, tenant),
    do: Settle.event(terminals, &(&1.profile == tenant.profile and &1.method == @block))

  defp claim_with_census_writer(writer) do
    put_env(:claim_audit_mode, :on)
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    put_env(:method_timeouts, Map.put(timeouts, @method, 600))

    with_upstreams(["sampling-first", "sampling-second"], [], fn [first, second] = fleets,
                                                                 tenant ->
      Fleet.script(first, @method, [], {:error, -32_602, "invalid params"})
      Fleet.script(second, @method, [], {:answer, "0x42"})

      handler = make_ref()
      config = {self(), tenant.profile, writer}
      :ok = :telemetry.attach(handler, @census, &__MODULE__.census/4, config)

      try do
        {response, sends} =
          Settle.closed(
            fn -> Rpc.call(Tenant.credentials(tenant), @method, @params) end,
            fleets,
            %{method: @method, params: @params}
          )

        assert_receive {:census_writer, ^writer}, 200
        {Enum.map(sends, & &1.fleet), Map.take(response.body, ["result", "error"])}
      after
        :telemetry.detach(handler)
      end
    end)
  end

  @doc false
  def census(
        _event,
        _measurements,
        %{profile: profile, method: @method, eligibility: :eligible_claim},
        {observer, profile, :mode_off}
      ) do
    Application.put_env(:lasso, :claim_audit_mode, :off)
    send(observer, {:census_writer, :mode_off})
  end

  def census(
        _event,
        _measurements,
        %{profile: profile, method: @method, audit_role: :peer, category: :none},
        {observer, profile, :cross_deadline}
      ) do
    send(observer, {:census_writer, :cross_deadline})
    Process.sleep(750)
  end

  def census(
        _event,
        _measurements,
        %{profile: profile, method: @block, category: :none},
        {observer, profile, :slow_success}
      ) do
    send(observer, {:census_writer, :slow_success})
    Process.sleep(750)
  end

  def census(_event, _measurements, _metadata, _config), do: :ok

  defp with_upstreams(names, tenant_opts, fun) do
    fleets = Enum.map(names, &Fleet.start!(self(), &1))

    try do
      tenant = Tenant.open!(fleets, tenant_opts)

      try do
        fun.(fleets, tenant)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp options(tenant),
    do: %RequestOptions{
      profile: tenant.profile,
      strategy: :priority,
      transport: :http,
      timeout_ms: 2_000
    }

  defp put_env(key, value) do
    previous = Application.fetch_env(:lasso, key)
    Application.put_env(:lasso, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:lasso, key, old)
        :error -> Application.delete_env(:lasso, key)
      end
    end)
  end
end
