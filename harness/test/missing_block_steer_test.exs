defmodule Lasso.Harness.MissingBlockSteerTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-9"]
  @decision [:lasso, :rpc, :null_recovery, :decision]
  @lagging 9_000
  @reached 10_002

  @block 10_001
  @params ["0x" <> String.duplicate("11", 20), "0x2711"]

  # Breakers read their recovery timeout when an upstream's instance starts, so a
  # short one lets a supporter whose breaker opened reach half-open within the journey.
  setup do
    previous = Application.get_env(:lasso, :circuit_breaker, [])
    Application.put_env(:lasso, :circuit_breaker, Keyword.put(previous, :recovery_timeout, 50))
    on_exit(fn -> Application.put_env(:lasso, :circuit_breaker, previous) end)
    :ok
  end

  test "a missing block reaches its half-open supporter ahead of known laggards" do
    world("steer-laggards", [@lagging, @lagging, @lagging, @reached], fn tenant,
                                                                         [
                                                                           first,
                                                                           second,
                                                                           third,
                                                                           supporter
                                                                         ] = fleets ->
      for fleet <- [first, second, third], do: missing(fleet)
      half_open!(tenant, supporter)
      decisions = Settle.listen(@decision)

      {response, sent} = read(tenant, fleets, "priority")

      assert response.body["result"] == "0x10", inspect({response.body, sent})
      assert length(sent) == 2
      assert supporter.name in sent

      assert {_, _, %{reason: :proposed, steered_next: false}} =
               Settle.event(decisions, &(&1.profile == tenant.profile))
    end)
  end

  test "a WebSocket read of a missing block reaches its supporter ahead of known laggards" do
    world("steer-socket", [@lagging, @lagging, @lagging, @reached], fn tenant, fleets ->
      [first, second, third, supporter] = fleets
      for fleet <- [first, second, third], do: missing(fleet)
      half_open!(tenant, supporter)
      decisions = Settle.listen(@decision)

      {response, sent} =
        Settle.closed(fn -> socket_read(tenant) end, fleets, %{
          method: "eth_getBalance",
          params: @params
        })

      sent = Enum.map(sent, & &1.fleet)
      assert response["result"] == "0x10", inspect({response, sent})
      assert length(sent) == 2
      assert supporter.name in sent

      assert {_, _, %{reason: :proposed, steered_next: false}} =
               Settle.event(decisions, &(&1.profile == tenant.profile))
    end)
  end

  test "a slow half-open supporter leaves the deadline to a ready upstream with an unknown head" do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, "eth_getBalance", 350))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, timeouts) end)

    world("slow", [@block + 1, nil, @block + 1], fn tenant, fleets ->
      [missing, serving, slow] = fleets
      Fleet.script(missing, "eth_getBalance", [], {:error, -32_000, "header not found"})
      half_open!(tenant, slow)
      token = make_ref()
      Fleet.script(slow, "eth_getBalance", [], {:hold, token})

      try do
        {response, sent} = read(tenant, fleets, "priority")
        assert response.body["result"] == "0x10", inspect({response.body, sent})
        assert sent == [missing.name, serving.name]
      after
        Fleet.release(slow, token, {:answer, "0x10"})
      end
    end)
  end

  test "a missing-block error leaves the extra send for a null that follows it" do
    world("then-null", [@block + 1, @block + 1, @block + 1], fn tenant, fleets ->
      [missing, null, serving] = fleets
      block = %{"number" => hex(@block), "hash" => "0x" <> String.duplicate("ab", 32)}
      params = [hex(@block), false]
      Fleet.script(missing, "eth_getBlockByNumber", [], {:error, -32_000, "header not found"})
      Fleet.script(null, "eth_getBlockByNumber", [], {:answer, nil})
      Fleet.script(serving, "eth_getBlockByNumber", [], {:answer, block})

      decisions = Settle.listen(@decision)
      {response, sent} = read(tenant, fleets, "priority", "eth_getBlockByNumber", params)
      assert response.body["result"] == block, inspect({response.body, sent})
      assert sent == Enum.map(fleets, & &1.name)

      assert {_, _, %{steered_next: true}} =
               Settle.event(decisions, &(&1.profile == tenant.profile and &1.reason == :proposed))

      assert {_, _, %{steered_next: :none}} =
               Settle.event(decisions, &(&1.profile == tenant.profile and &1.reason == :proposed))
    end)
  end

  test "accurate below-block evidence preserves a route that can answer null" do
    world("steer-valid-null", [@reached, @lagging, @reached, @reached], fn tenant, fleets ->
      [first, null, a, b] = fleets
      method = "eth_getBlockByNumber"
      params = [hex(@block), false]
      Fleet.script(first, method, [], {:error, -32_000, "header not found"})
      Fleet.script(null, method, [], {:answer, nil})

      for supporter <- [a, b] do
        half_open!(tenant, supporter)
        Fleet.script(supporter, method, [], {:status, 503, [], "unavailable"})
      end

      {response, sent} = read(tenant, fleets, "priority", method, params)
      assert %{"result" => nil} = response.body
      assert null.name in sent
    end)
  end

  test "steering looks no further than eight candidates after a missing-block error" do
    world("steer-eight", [@reached | List.duplicate(@lagging, 8)] ++ [@reached], fn tenant,
                                                                                    fleets ->
      [first | rest] = fleets
      {laggards, [supporter]} = Enum.split(rest, 8)
      missing(first)
      half_open!(tenant, supporter)

      for fleet <- laggards,
          do: Fleet.script(fleet, "eth_getBalance", [], {:status, 503, [], "unavailable"})

      decisions = Settle.listen(@decision)
      {response, sent} = read(tenant, fleets, "priority")

      assert {_, _, %{reason: :no_fresh_evidence, steered_next: :none}} =
               Settle.event(decisions, &(&1.profile == tenant.profile))

      assert response.body["error"]
      refute supporter.name in sent
    end)
  end

  test "a wrong below-block observation can defer a caught-up upstream past the dispatch limit" do
    world("steer-caught-up", [@reached, @lagging, @reached, @reached], fn tenant,
                                                                          [first, caught_up, a, b] =
                                                                            fleets ->
      missing(first)

      for fleet <- [a, b] do
        half_open!(tenant, fleet)
        Fleet.script(fleet, "eth_getBalance", [], {:status, 503, [], "unavailable"})
      end

      # The node has caught up, but its last reported head still says it lacks the block.
      Fleet.script(caught_up, "eth_blockNumber", [], {:answer, hex(@reached)})
      Fleet.script(caught_up, "eth_getBalance", [], {:answer, "0x42"})

      {response, sent} = read(tenant, fleets, "priority")
      assert response.body["error"], inspect({response.body, sent})
      assert sent == [first.name, a.name, b.name]

      # Once the same provider reports its new head through Lasso, the read can reach it.
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> caught_up.name}
      assert Rpc.call(pinned, "eth_blockNumber").body["result"] == hex(@reached)
      {response, sent} = read(tenant, fleets, "priority")
      assert response.body["result"] == "0x42", inspect({response.body, sent})
      assert sent == [first.name, caught_up.name]
    end)
  end

  test "ordinary failover still reaches a deferred route after the supporter fails" do
    world("steer-resume", [@reached, @lagging, @reached], fn tenant,
                                                             [first, deferred, supporter] = fleets ->
      missing(first)
      half_open!(tenant, supporter)
      Fleet.script(supporter, "eth_getBalance", [], {:status, 503, [], "unavailable"})
      Fleet.script(deferred, "eth_getBalance", [], {:answer, "0x42"})
      projection = Settle.listen(@decision)

      {response, sent} = read(tenant, fleets, "priority")

      assert response.body["result"] == "0x42"
      assert sent == [first.name, deferred.name, supporter.name]

      assert {_, _, %{reason: :proposed, steered_next: false}} =
               Settle.event(projection, &(&1.profile == tenant.profile))
    end)
  end

  # The passed-over route's circuit reads half-open by the second send, so no time is kept for it,
  # though it might have admitted a trial send. This does not show a circuit refusing a send.
  test "a passed-over route whose circuit is no longer closed takes no time from the slow supporter" do
    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, "eth_getBalance", 4_000))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, timeouts) end)

    world("steer-held", [@reached, @lagging, @reached], fn tenant, fleets ->
      [first, passed_over, supporter] = fleets
      missing(first)
      half_open!(tenant, supporter)
      # Longer than 60% of the read's four seconds.
      Fleet.script(supporter, "eth_getBalance", [], {:after, 2_900, {:answer, "0x42"}})
      pause_at_decision(tenant.profile)

      pending = Task.async(fn -> read(tenant, fleets, "priority") end)
      assert_receive {:decided, request, %{reason: :proposed, steered_next: false}}, 5_000
      half_open!(tenant, passed_over)
      send(request, :resume)

      {response, sent} = Task.await(pending, 8_000)
      assert response.body["result"] == "0x42", inspect({response.body, sent})
      assert sent == [first.name, supporter.name]
    end)
  end

  test "catalog replacement cannot revive a deferred route" do
    world("steer-republish", [@reached, @lagging, @reached], fn tenant, fleets ->
      [first, removed, supporter] = fleets
      token = make_ref()
      missing(first)
      half_open!(tenant, supporter)
      Fleet.script(removed, "eth_getBalance", [], {:answer, "0x42"})
      Fleet.script(supporter, "eth_getBalance", [], {:hold, token})

      pending = Task.async(fn -> read(tenant, fleets, "priority") end)
      supporter_pid = supporter.pid
      assert_receive {:fleet, ^supporter_pid, %{action: {:hold, ^token}}}, 5_000
      Tenant.replace!(tenant, [first, supporter])
      :ok = Fleet.release(supporter, token, {:status, 503, [], "unavailable"})

      {response, sent} = Task.await(pending)
      assert response.body["error"]
      assert sent == [first.name, supporter.name]
    end)
  end

  test "numeric state reads in HTTP batches keep ordinary failover order" do
    world("steer-batch", [@reached, @lagging, @reached], fn tenant,
                                                            [first, laggard, supporter] = fleets ->
      missing(first)
      missing(laggard)
      half_open!(tenant, supporter)
      Fleet.script(supporter, "eth_getBalance", [], {:answer, "0x99"})

      method = "eth_getBalance"
      request = [%{jsonrpc: "2.0", id: 1, method: method, params: @params}]

      {response, sent} =
        Settle.closed(
          fn ->
            Finch.build(
              :post,
              tenant.rpc_url,
              [{"content-type", "application/json"}],
              Jason.encode!(request)
            )
            |> Finch.request(Lasso.Finch)
          end,
          fleets,
          %{method: method, params: @params}
        )

      assert {:ok, %{status: 200, body: body}} = response
      assert [%{"id" => 1, "result" => "0x99"}] = Jason.decode!(body)
      assert Enum.map(sent, & &1.fleet) == [first.name, laggard.name, supporter.name]
    end)
  end

  test "latest, pending, safe, finalized and hash selectors keep ordinary failover order" do
    selectors = [
      "latest",
      "pending",
      "safe",
      "finalized",
      %{"blockHash" => "0x" <> String.duplicate("ab", 32)}
    ]

    for selector <- selectors do
      world("steer-selector", [@reached, @lagging, @reached], fn tenant,
                                                                 [first, ready, supporter] =
                                                                   fleets ->
        missing(first)
        half_open!(tenant, supporter)
        Fleet.script(ready, "eth_getBalance", [], {:answer, "0x42"})
        Fleet.script(supporter, "eth_getBalance", [], {:status, 503, [], "unavailable"})

        {response, sent} =
          read(tenant, fleets, "priority", "eth_getBalance", [hd(@params), selector])

        assert response.body["result"] == "0x42", inspect({selector, response.body, sent})
        assert sent == [first.name, ready.name], inspect({selector, sent})
      end)
    end
  end

  test "stale below-block evidence keeps a ready route ahead of a half-open supporter" do
    monitoring = %{
      "http_heads_interval_ms" => 1_000,
      "probe_interval_ms" => 1_000,
      "evidence_freshness_ms" => 1_000
    }

    world(
      "steer-stale",
      [@reached, @lagging, @reached],
      fn tenant, [first, stale, supporter] = fleets ->
        missing(first)
        token = make_ref()
        Fleet.script(stale, "eth_blockNumber", [], {:hold, token})
        half_open!(tenant, supporter)
        Fleet.script(stale, "eth_getBalance", [], {:answer, "0x42"})
        Fleet.script(supporter, "eth_getBalance", [], {:status, 503, [], "unavailable"})

        try do
          stale_pid = stale.pid
          assert_receive {:fleet, ^stale_pid, %{action: {:hold, ^token}}}, 5_000

          # The held poll keeps the last below-block observation from being refreshed.
          Process.sleep(3_500)
          {response, sent} = read(tenant, fleets, "priority")
          assert response.body["result"] == "0x42"
          assert sent == [first.name, stale.name]
        after
          Fleet.release(stale, token, {:answer, hex(@lagging)})
        end
      end,
      monitoring
    )
  end

  # The decision is reported inside the request, after it has set routes aside and before its
  # next send, so holding the handler holds the read there.
  defp pause_at_decision(profile) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, @decision, &__MODULE__.pause/4, {self(), profile})
    on_exit(fn -> :telemetry.detach(ref) end)
  end

  @doc false
  def pause(_event, _measurements, %{profile: profile} = metadata, {owner, profile}) do
    send(owner, {:decided, self(), metadata})

    receive do
      :resume -> :ok
    after
      3_000 -> :ok
    end
  end

  def pause(_event, _measurements, _metadata, _config), do: :ok

  defp missing(fleet),
    do: Fleet.script(fleet, "eth_getBalance", [], {:error, -32_000, "header not found"})

  defp world(prefix, heads, fun, monitoring \\ %{"http_heads_interval_ms" => 600_000}) do
    fleets =
      for {head, i} <- Enum.with_index(heads, 1) do
        fleet = Fleet.start!(self(), "#{prefix}-#{i}")
        Fleet.script(fleet, "eth_blockNumber", [], head_answer(head))
        fleet
      end

    tenant =
      Tenant.open!(fleets,
        chain: %{
          "block_time_ms" => 2_000,
          "monitoring" => monitoring
        },
        providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
      )

    try do
      Settle.await("every upstream reports its head", fn ->
        if Enum.all?(fleets, &head_polled?/1), do: {:ok, :polled}
      end)

      for fleet <- fleets do
        Fleet.script(fleet, "fixture_warm", [], {:answer, true})
        pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
        assert Rpc.call(pinned, "fixture_warm").body["result"] == true
      end

      fun.(tenant, fleets)
    after
      Tenant.close!(tenant)
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Five HTTP 503s to a pinned read open the upstream's breaker, which turns
  # half-open once its recovery timeout passes.
  defp half_open!(tenant, fleet) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
    recovered = Settle.listen([:lasso, :circuit_breaker, :proactive_recovery])

    try do
      Fleet.script(fleet, "fixture_breaker", [], {:status, 503, [], "unavailable"})
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
      for _ <- 1..5, do: assert(Rpc.call(pinned, "fixture_breaker").body["error"])
      Settle.event(recovered, &(&1.instance_id == instance and &1.transport == :http))
      instance
    after
      Settle.unlisten(recovered)
    end
  end

  defp read(tenant, fleets, strategy, method \\ "eth_getBalance", params \\ @params) do
    url = String.replace(tenant.rpc_url, "/priority/", "/#{strategy}/")

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(%{rpc_url: url}, method, params) end,
        fleets,
        %{method: method, params: params}
      )

    # Sends come back grouped by fleet, in the order the fleets are passed.
    {response, Enum.map(sends, & &1.fleet)}
  end

  defp socket_read(tenant) do
    wire =
      tenant.rpc_url
      |> String.replace("http://", "ws://")
      |> String.replace("/rpc/", "/ws/rpc/")
      |> Rpc.wire!()

    ref = wire.reference

    try do
      Rpc.send!(wire, "eth_getBalance", @params)
      assert_receive {:rpc_frame, ^ref, {:text, text}}, 5_000
      Jason.decode!(text)
    after
      Rpc.close!(wire)
    end
  end

  defp head_polled?(fleet),
    do: Enum.any?(Fleet.drain(fleet), &(&1.request["method"] == "eth_blockNumber"))

  defp head_answer(nil), do: {:error, -32_603, "internal error"}
  defp head_answer(head), do: {:answer, hex(head)}

  defp hex(n), do: "0x" <> Integer.to_string(n, 16)
end
