defmodule Lasso.Harness.SmallBudgetIdleTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-14"]
  @moduletag timeout: 120_000

  # Chain defaults that would poll heads and check identity every second. The small-budget
  # rule ignores chain defaults, so only a provider-level setting brings that work back.
  @observing_chain %{
    "monitoring" => %{"http_heads_interval_ms" => 1_000, "chain_identity_interval_ms" => 1_000}
  }
  # Five requests a minute: one token every 12 seconds, capped at one.
  @five_a_minute %{"requests_per_second" => 0.0833, "burst" => 1}
  @half_a_second %{"requests_per_second" => 0.5, "burst" => 5}
  @observe_ms 5_000

  test "a budget below one request a second spends its tokens on client reads, not idle polls" do
    with_fleet(fn [metered] = fleets ->
      tenant =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @five_a_minute,
              "background_observations" => nil
            }
          }
        )

      try do
        started_ms = System.monotonic_time(:millisecond)

        # A read every 4.5 s for 18 s. The 12 s refill admits the first read and the one at
        # 13.5 s; the spacing stays inside the endpoint's keep-alive window.
        served =
          for step <- 0..4 do
            wait_until(started_ms + step * 4_500)
            served?(tenant, fleets)
          end

        idle = background(metered)
        IO.puts("reads served at 0, 4.5, 9, 13.5 and 18 s: #{inspect(served)}")
        IO.puts("idle requests the upstream received: #{length(idle)}")
        assert served == [true, false, false, true, false]
        assert idle == []
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "an explicit head interval brings back head polls but not identity checks" do
    with_fleet(fn [metered] = fleets ->
      tenant =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @half_a_second,
              "background_observations" => nil,
              "observation_overrides" => %{"http_heads_interval_ms" => 1_000}
            }
          }
        )

      try do
        observed = observe(metered)
        assert "eth_blockNumber" in observed
        refute "eth_chainId" in observed
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "a budget of one request a second, or an explicit background_observations: true, keeps all idle observation" do
    for fields <- [
          %{"request_budget" => %{"requests_per_second" => 1, "burst" => 10}},
          %{"request_budget" => @half_a_second, "background_observations" => true}
        ] do
      with_fleet(fn [metered] = fleets ->
        tenant =
          Tenant.open!(fleets,
            chain: @observing_chain,
            providers: %{metered.name => Map.put_new(fields, "background_observations", nil)}
          )

        # A short window keeps the two idle observations, which share the budget, from running
        # it dry, so which of them a refusal falls on never decides how many probes are sent.
        try do
          observed = observe(metered, 1_500)
          assert "eth_blockNumber" in observed, inspect(fields)
          assert "eth_chainId" in observed, inspect(fields)
        after
          Tenant.close!(tenant)
        end
      end)
    end
  end

  # A head poll is a pinned system read, and a pin outside the routes that name a reserved
  # provider is refused, so a reserved provider never takes head polls; its entry can ask for
  # identity probes back.
  test "a reserved provider gets no idle observation unless its own entry asks for identity probes" do
    for {fields, identity?} <- [{%{}, false}, {%{"background_observations" => true}, true}] do
      with_fleets(2, fn [pool, relay] = fleets ->
        tenant =
          Tenant.open!(fleets,
            chain: Map.put(@observing_chain, "routes", %{"sends" => %{"only" => [relay.name]}}),
            providers: %{
              pool.name => %{"background_observations" => nil},
              relay.name =>
                Map.merge(%{"role" => "reserved", "background_observations" => nil}, fields)
            }
          )

        try do
          observed = observe(relay)
          refute "eth_blockNumber" in observed, inspect(fields)
          assert "eth_chainId" in observed == identity?, inspect(fields)
        after
          Tenant.close!(tenant)
        end
      end)
    end
  end

  test "an unbudgeted reference to the same upstream keeps observing and spends the shared budget" do
    with_fleet(fn [metered] = fleets ->
      budgeted =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @half_a_second,
              "background_observations" => nil
            }
          }
        )

      try do
        assert observe(metered) == []

        unbudgeted =
          Tenant.open!(fleets,
            chain: @observing_chain,
            providers: %{metered.name => %{"background_observations" => nil}}
          )

        try do
          observed = observe(metered)
          assert "eth_blockNumber" in observed
          assert "eth_chainId" in observed
        after
          Tenant.close!(unbudgeted)
        end
      after
        Tenant.close!(budgeted)
      end
    end)
  end

  # A logs specialist at five requests a minute goes first by priority. With no head polls it
  # has no head evidence, so it keeps that position while it lags at @primary_head and answers
  # `[]` for every range. The public peer polls heads, stands at @peer_head, serves its last
  # @retained blocks and refuses older ranges the way a node with expired history does.
  @primary_head 9_950
  @peer_head 10_000
  @retained 128
  @reads 1_000

  test "a lagging small-budget primary's empty tip logs reach the current peer; history reads stay at one send" do
    with_logs_world(fn tenant, [primary, peer] = fleets ->
      tip = [%{"fromBlock" => hex(@peer_head), "toBlock" => hex(@peer_head)}]
      {response, sent} = log_read(tenant, fleets, tip)
      assert response.body["result"] == logs_at(@peer_head)
      assert Enum.map(sent, & &1.fleet) == [primary.name, peer.name]

      history = [%{"fromBlock" => hex(1_000), "toBlock" => hex(1_999)}]
      {response, sent} = log_read(tenant, fleets, history)
      assert response.body["result"] == []
      assert Enum.map(sent, & &1.fleet) == [primary.name]

      tip_heavy = extra_sends(tenant, fleets, log_mix(900))
      history_heavy = extra_sends(tenant, fleets, log_mix(0))

      IO.puts(
        "extra sends per #{@reads} log reads: tip-heavy #{tip_heavy}, history-heavy #{history_heavy}"
      )

      assert tip_heavy == 900
      assert history_heavy == 0
    end)
  end

  test "a missing-block decline serves the held empty logs after its writer crosses the deadline" do
    timeouts = Application.fetch_env!(:lasso, :method_timeouts)
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, "eth_getLogs", 600))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, timeouts) end)

    with_fleets(2, fn retry_routes ->
      # Two retryable responses leave one dispatch for the empty logs answer.
      for route <- retry_routes do
        Fleet.script(route, "eth_getLogs", [], {:status, 503, [], "unavailable"})
      end

      with_logs_world([@peer_head], retry_routes, fn tenant, [primary, _peer] = fleets ->
        handler = make_ref()

        :ok =
          :telemetry.attach(
            handler,
            [:lasso, :rpc, :null_recovery, :decision],
            &__MODULE__.slow_dispatch_decline/4,
            {self(), tenant.profile}
          )

        try do
          tip = [%{"fromBlock" => hex(@peer_head), "toBlock" => hex(@peer_head)}]
          {reply, reports} = log_read(tenant, retry_routes ++ fleets, tip)
          {retries, sends} = Enum.split(reports, length(retry_routes))
          assert Enum.map(retries, & &1.fleet) == Enum.map(retry_routes, & &1.name)
          assert_received :dispatch_decline_entered
          assert Enum.map(sends, & &1.fleet) == [primary.name]
          assert %{"result" => []} = reply.body
        after
          :telemetry.detach(handler)
        end
      end)
    end)
  end

  @doc false
  def slow_dispatch_decline(
        _,
        _,
        %{profile: profile, result: :dispatch_budget_denied},
        {observer, profile}
      ) do
    send(observer, :dispatch_decline_entered)
    Process.sleep(750)
  end

  def slow_dispatch_decline(_, _, _, _), do: :ok

  test "an empty tip answer recovers through the in-band peer, past every further peer that pruned the block" do
    # Eight further peers fill the request's ten candidates with the primary and the in-band
    # peer, so recovery has to reach the last candidate.
    far_heads = List.duplicate(@peer_head + 130, 8)

    with_logs_world(far_heads ++ [@peer_head], fn tenant, [primary | peers] = fleets ->
      near = List.last(peers)
      tip = [%{"fromBlock" => hex(@peer_head), "toBlock" => hex(@peer_head)}]
      {response, sent} = log_read(tenant, fleets, tip)
      assert response.body["result"] == logs_at(@peer_head)
      assert Enum.map(sent, & &1.fleet) == [primary.name, near.name]
    end)
  end

  # `tip_reads` ranges end at the peer's head or one block below it, inside the band of a 12 s
  # chain; the rest are 1,000-block ranges of history the peer no longer keeps.
  defp log_mix(tip_reads) do
    for i <- 0..(@reads - 1) do
      if i < tip_reads do
        to = @peer_head - rem(i, 2)
        %{"fromBlock" => hex(to - rem(i, 5)), "toBlock" => hex(to)}
      else
        from = 1_000 * rem(i, 8)
        %{"fromBlock" => hex(from), "toBlock" => hex(from + 999)}
      end
    end
  end

  # Every read goes to the primary first, so each log request the peer receives is an extra send.
  defp extra_sends(tenant, fleets, filters) do
    cursors = Enum.map(fleets, &length(Fleet.drain(&1)))

    for filter <- filters do
      response = Rpc.call(Tenant.credentials(tenant), "eth_getLogs", [filter])
      assert Map.has_key?(response.body, "result"), inspect(response.body)
    end

    [primary_reads, peer_reads] =
      for {fleet, cursor} <- Enum.zip(fleets, cursors) do
        fleet
        |> Fleet.drain()
        |> Enum.drop(cursor)
        |> Enum.count(&(&1.request["method"] == "eth_getLogs"))
      end

    assert primary_reads == length(filters)
    peer_reads
  end

  defp log_read(tenant, fleets, params) do
    Settle.closed(
      fn -> Rpc.call(Tenant.credentials(tenant), "eth_getLogs", params) end,
      fleets,
      %{method: "eth_getLogs", params: params}
    )
  end

  defp with_logs_world(peer_heads \\ [@peer_head], retry_routes \\ [], scenario) do
    primary = Fleet.start!(self(), "small-budget-logs-#{Lasso.Test.Harness.Unique.integer()}")

    # Each peer answers 15 ms after the one before it, so the newest of equal heads is the same
    # in every run.
    peers =
      for {head, i} <- Enum.with_index(peer_heads) do
        peer = Fleet.start!(self(), "public-peer-#{Lasso.Test.Harness.Unique.integer()}")
        Fleet.pace(peer, i * 15)
        Fleet.script(peer, "eth_blockNumber", [], {:answer, hex(head)})
        Fleet.script(peer, "eth_getLogs", [], {:respond, &peer_logs(&1, head)})
        peer
      end

    try do
      Fleet.script(primary, "eth_blockNumber", [], {:answer, hex(@primary_head)})
      Fleet.script(primary, "eth_getLogs", [], {:answer, []})

      tenant =
        Tenant.open!(retry_routes ++ [primary | peers],
          chain: %{
            "block_time_ms" => 12_000,
            "monitoring" => %{
              "http_heads_interval_ms" => 1_000,
              "chain_identity_interval_ms" => 0
            }
          },
          providers:
            Map.new(peers, &{&1.name, %{"background_observations" => true}})
            |> Map.put(primary.name, %{
              # Five a minute, with a burst that covers every read so none is refused.
              "request_budget" => %{"requests_per_second" => 0.0833, "burst" => 2_100},
              "background_observations" => nil
            })
        )

      try do
        for peer <- peers do
          Settle.await("the peer's head is observed", fn ->
            case Enum.count(Fleet.drain(peer), &(&1.request["method"] == "eth_blockNumber")) do
              0 -> :unobserved
              polls -> {:ok, polls}
            end
          end)
        end

        # The slowest peer answers its first poll a pace step per peer after it arrives.
        wait_until(System.monotonic_time(:millisecond) + length(peers) * 15 + 50)
        assert background(primary) == []
        scenario.(tenant, [primary | peers])
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each([primary | peers], &Fleet.stop/1)
    end
  end

  defp peer_logs(%{"params" => [%{"fromBlock" => from, "toBlock" => to}]}, head) do
    if block(from) < head - @retained + 1,
      do: {:error, 4444, "pruned history unavailable"},
      else: {:answer, logs_at(block(to))}
  end

  defp logs_at(height), do: [%{"blockNumber" => hex(height), "data" => "0x1234"}]

  defp block("0x" <> digits), do: String.to_integer(digits, 16)
  defp hex(height), do: "0x" <> String.downcase(Integer.to_string(height, 16))

  defp observe(fleet, observe_ms \\ @observe_ms) do
    Fleet.drain(fleet)
    count = length(Fleet.drain(fleet))
    wait_until(System.monotonic_time(:millisecond) + observe_ms)
    fleet |> Fleet.drain() |> Enum.drop(count) |> methods()
  end

  defp background(fleet), do: fleet |> Fleet.drain() |> methods()

  defp methods(reports) do
    for %{request: %{"method" => method}} <- reports,
        method in ["eth_blockNumber", "eth_chainId", "eth_subscribe"],
        do: method
  end

  defp served?(tenant, fleets) do
    params = [
      "0x" <>
        (Lasso.Test.Harness.Unique.integer()
         |> Integer.to_string(16)
         |> String.pad_leading(40, "0")),
      "latest"
    ]

    {response, _sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    Map.has_key?(response.body, "result")
  end

  defp wait_until(deadline_ms) do
    receive do
    after
      max(0, deadline_ms - System.monotonic_time(:millisecond)) -> :ok
    end
  end

  defp with_fleet(scenario), do: with_fleets(1, scenario)

  defp with_fleets(count, scenario) do
    fleets =
      for n <- 1..count,
          do: Fleet.start!(self(), "small-budget-#{n}-#{Lasso.Test.Harness.Unique.integer()}")

    try do
      scenario.(fleets)
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end
end
