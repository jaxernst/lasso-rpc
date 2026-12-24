defmodule Lasso.Harness.SubscriptionLaggingFailoverTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-websocket-6"]

  # Two upstreams serve one chain. The client receives heads 101 to 105 from the first,
  # which then dies; the replacement trails it by `lag` blocks and advances one block per tick.
  @start 100
  @delivered 105
  @ticks 8
  @tick_ms 250
  @address "0x00000000000000000000000000000000000000aa"

  test "newHeads continues contiguously on a replacement 1, 2 or 3 blocks behind" do
    for lag <- 1..3, do: assert_contiguous(run(:newHeads, lag: lag), lag)
  end

  test "newHeads continues contiguously on a replacement at the delivered head" do
    assert_contiguous(run(:newHeads, lag: 0), 0)
  end

  test "a replacement behind on another branch at the delivered head is replayed as a reorg" do
    for lag <- [0, 2] do
      w = run(:newHeads, lag: lag, fork_at: @delivered)
      last = @delivered - lag + @ticks

      assert {lag, w.closed} == {lag, nil}
      # The client sees the competing block at the delivered height before any child of it.
      assert {lag, numbers(w)} ==
               {lag, Enum.to_list(101..@delivered) ++ Enum.to_list(@delivered..last)}

      assert {lag, Enum.map(Enum.drop(w.events, @delivered - @start), & &1["hash"])} ==
               {lag, Enum.map(@delivered..last, &hash(:fork, &1))}

      assert linked?(w.events)
    end
  end

  @tag timeout: 90_000
  test "a replacement that never reaches the delivered head closes at the recovery deadline" do
    w = run(:newHeads, lag: 2, frozen: true, wait_ms: 36_000)

    assert {:remote, 1011, _} = w.closed.reason
    assert w.closed.at_ms in 29_000..33_000
    assert numbers(w) == Enum.to_list(101..@delivered)
  end

  @tag timeout: 60_000
  test "a replacement head announced during its backfill reaches the client while HTTP trails it" do
    w = run(:newHeads, lag: 0, follow: &announce_during_backfill/1)

    assert w.closed == nil
    assert numbers(w) == Enum.to_list(101..(@delivered + 2))
    assert Enum.all?(w.events, &(&1["hash"] == hash(:main, number(&1))))
    assert linked?(w.events)
  end

  test "a replacement that announces every second head while HTTP catches up recovers once" do
    w = run(:newHeads, lag: 0, delivered: 102, follow: &announce_even_heads/1)

    assert w.closed == nil
    assert numbers(w) == Enum.to_list(101..115)
    assert Enum.all?(w.events, &(&1["hash"] == hash(:main, number(&1))))
    assert linked?(w.events)
  end

  test "a replacement that announces heads while HTTP catches up to it recovers once" do
    w =
      run(:newHeads,
        lag: 0,
        delivered: 102,
        socket_at: 104,
        follow: &announce_while_http_trails/1
      )

    assert w.closed == nil
    assert numbers(w) == Enum.to_list(101..108)
    assert Enum.all?(w.events, &(&1["hash"] == hash(:main, number(&1))))
    assert linked?(w.events)
  end

  test "fork heads announced while replay reads the old branch are replayed as a reorg" do
    w = run(:newHeads, lag: 0, socket_at: 106, follow: &fork_during_replay/1)
    assert w.closed == nil
    assert linked?(w.events)
  end

  test "a second held head at the same height on another branch is replayed as a reorg" do
    w = run(:newHeads, lag: 0, follow: &fork_held_head/1)
    assert w.closed == nil
    assert linked?(w.events)
  end

  test "a live head on another branch ahead of HTTP keeps the stream open" do
    w = run(:newHeads, lag: 0, hold: false, follow: &live_fork_ahead_of_http/1)
    assert w.closed == nil
    assert linked?(w.events)
  end

  test "heads that link past an HTTP head one block below the replacement's finish recovery" do
    w = run(:newHeads, lag: 0, socket_at: 106, follow: &heads_past_stalled_http/1)

    assert w.closed == nil
    assert numbers(w) == Enum.to_list(101..108)
    assert Enum.all?(w.events, &(&1["hash"] == hash(:main, number(&1))))
    assert linked?(w.events)
  end

  test "a log emitted before the replacement subscribed is replayed once HTTP reaches it" do
    w = replay_logs(live: [log_at(:main, 104)])
    assert additions(w) == main_logs(101..105)
  end

  test "a log owed across rounds reaches a client that has received no log yet" do
    quiet = %{{:main, 101} => [], {:main, 102} => []}
    w = replay_logs(live: [log_at(:main, 104)], delivered: @start, block_logs: quiet)
    assert additions(w) == main_logs(103..105)
  end

  test "a stream with no log delivered replays only the window below the boundary" do
    window = %{"websocket" => %{"failover" => %{"max_backfill_blocks" => 4}}}

    w =
      replay_logs(
        delivered: @start,
        socket_at: 110,
        answers: [{[], 101}],
        served: 110,
        chain: window
      )

    assert additions(w) == main_logs(106..111)
  end

  test "a held log marks where a replacement without a socket head began" do
    quiet = %{{:main, 101} => [], {:main, 102} => []}

    w =
      replay_logs(
        live: [log_at(:main, 104)],
        delivered: @start,
        block_logs: quiet,
        ws_head: {:error, -32_601, "the method eth_blockNumber does not exist"}
      )

    assert additions(w) == main_logs(103..105)
  end

  test "a held log marks where a replacement whose socket never answers eth_blockNumber began" do
    quiet = %{{:main, 101} => [], {:main, 102} => []}

    w =
      replay_logs(
        live: [log_at(:main, 104)],
        delivered: @start,
        block_logs: quiet,
        ws_head: :unanswered
      )

    assert additions(w) == main_logs(103..105)
  end

  test "a held removal below a held log does not end replay short of that log without a socket head" do
    w =
      replay_logs(
        live: [removed(log_at(:fork, 104)), log_at(:main, 106)],
        served: 106,
        ws_head: {:error, -32_601, "the method eth_blockNumber does not exist"}
      )

    assert additions(w) == main_logs(101..107)
  end

  @tag timeout: 90_000
  test "logs close at the deadline when HTTP never reaches the replacement's head" do
    degraded = Settle.listen([:lasso, :subs, :failover, :degraded])

    w =
      run(:logs,
        lag: 0,
        delivered: 102,
        socket_at: 106,
        http_head: 104,
        hold: false,
        follow: &logs_past_stalled_http/1
      )

    assert {:remote, 1011, _} = w.closed.reason
    assert w.closed.at_ms in 29_000..33_000
    assert additions(w) == main_logs(101..102)
    Settle.event(degraded, &(&1.reason == :boundary_unreached))
  end

  test "a late log at the replayed head does not hide a held log past it without a socket head" do
    w =
      replay_logs(
        live: [log_at(:main, 102), log_at(:main, 104)],
        delivered: 101,
        ws_head: {:error, -32_601, "the method eth_blockNumber does not exist"}
      )

    assert additions(w) == main_logs(101..105)
  end

  test "replay covers the whole block at the replacement's head" do
    w =
      replay_logs(
        live: [log_at(:main, 104, 1)],
        socket_at: 104,
        block_logs: %{{:main, 104} => [0, 1]}
      )

    assert additions(w) == main_logs(101..104) ++ [log_at(:main, 104, 1), log_at(:main, 105)]
  end

  test "a replacement's delayed removal below replay does not mark where its logs began" do
    w = replay_logs(live: [removed(log_at(:fork, 102)), log_at(:main, 104)], a_fork: 102)
    assert additions(w) == [log_at(:main, 101), log_at(:fork, 102) | main_logs(102..105)]
  end

  test "a replacement's late log at the replayed head does not mark where its logs began" do
    w = replay_logs(live: [log_at(:main, 102), log_at(:main, 104)])
    assert additions(w) == main_logs(101..105)
  end

  test "a replacement's removal at its head leaves the replayed logs whole" do
    w = replay_logs(live: [removed(log_at(:fork, 104))], socket_at: 104)
    assert additions(w) == main_logs(101..105)
  end

  @tag timeout: 60_000
  test "a replacement's log announced during backfill reaches the client while HTTP trails it" do
    w =
      run(:logs,
        lag: 0,
        http_lag: 1,
        hold: false,
        ws_head: {:answer, hex(@delivered)},
        follow: &announce_log_during_backfill/1
      )

    assert w.closed == nil
    assert additions(w) == main_logs(101..(@delivered + 2))
  end

  test "logs recover well before the deadline while HTTP trails the socket every block" do
    w = run(:logs, lag: 0, http_lag: 1, hold: false, follow: &follow_with_http_one_behind/1)
    last = @delivered + @ticks

    assert w.closed == nil
    assert additions(w) == main_logs(101..last)
  end

  test "a reorg below the boundary before replay completes is replayed and then followed" do
    for kind <- [:newHeads, :logs] do
      w = run(kind, lag: 0, socket_at: 106, follow: &reorg_below_boundary/1)
      assert {kind, w.closed} == {kind, nil}

      case kind do
        :newHeads ->
          assert numbers(w) == Enum.to_list(101..105) ++ Enum.to_list(104..107)

          assert Enum.map(Enum.drop(w.events, 5), & &1["hash"]) ==
                   Enum.map(104..107, &hash(:fork, &1))

          assert linked?(Enum.drop(w.events, 5))

        :logs ->
          assert additions(w) == main_logs(101..105) ++ Enum.map(104..107, &log_at(:fork, &1))

          assert w.events |> Enum.filter(& &1["removed"]) |> Enum.take(2) ==
                   Enum.map(104..105, &removed(log_at(:main, &1)))
      end
    end
  end

  test "a reorg while the replacement's socket is down replays a log new to its block" do
    live = [log_at(:main, 104), removed(log_at(:other, 106))]

    w =
      run(:logs,
        lag: 0,
        delivered: 102,
        socket_at: 106,
        block_logs: %{{:main, 103} => []},
        follow: &reorg_while_socket_down(&1, live)
      )

    assert w.closed == nil
    assert Enum.take(additions(w), 2) == main_logs(101..102)

    assert Enum.filter(additions(w), &(&1["blockHash"] != hash(:main, height(&1)))) ==
             Enum.map(103..107, &log_at(:fork, &1))
  end

  test "a live log on another branch reaches the client while HTTP serves the old one" do
    w = run(:logs, lag: 0, live: true, follow: &live_fork_log/1)
    assert w.closed == nil
  end

  test "replay up to the replacement's head stays within its log range limit" do
    w = replay_logs(answers: http_trailing(), socket_at: 106, served: 106, logs_range: 3)
    assert additions(w) == main_logs(101..107)
  end

  test "a reorg between the halves of a refused log range replays the new branch whole" do
    w =
      replay_logs(
        answers: http_trailing(),
        socket_at: 106,
        served: 106,
        logs_range: 3,
        block_logs: %{{:main, 103} => []},
        reorg_before_logs_from: 105
      )

    assert Enum.take(additions(w), 2) == main_logs(101..102)

    assert Enum.filter(additions(w), &(&1["blockHash"] != hash(:main, height(&1)))) ==
             Enum.map(103..107, &log_at(:fork, &1))
  end

  test "a split log range whose last block briefly goes missing waits for the new branch" do
    w =
      replay_logs(
        answers: http_trailing(),
        socket_at: 106,
        served: 106,
        logs_range: 3,
        tip_reorg_at: 106
      )

    assert additions(w) == main_logs(101..105) ++ Enum.map(106..107, &log_at(:fork, &1))
  end

  test "a split log range whose tip regresses waits for the chain to reach the boundary again" do
    w =
      run(:logs,
        lag: 0,
        delivered: 102,
        socket_at: 106,
        logs_range: 3,
        tip_regress_at: 106,
        follow: &regrow_past_regressed_tip/1
      )

    assert w.closed == nil
    assert additions(w) == main_logs(101..105) ++ Enum.map(106..107, &log_at(:fork, &1))
  end

  test "a log range refused with plan wording is fetched in halves" do
    w =
      replay_logs(
        answers: http_trailing(),
        socket_at: 106,
        served: 106,
        logs_range: 3,
        refusal: {-32_600, "Free tier max block range is 3. Upgrade your plan."}
      )

    assert additions(w) == main_logs(101..107)
  end

  test "replay across an outage wider than the log range limit recovers in range-sized requests" do
    w = replay_logs(socket_at: 118, served: 118, logs_range: 4)
    assert additions(w) == main_logs(101..119)
  end

  # Blocks 103 and 104 each hold three 3 MB logs, more together than one eth_getLogs response
  # may carry, and HTTP refuses ranges over 2 blocks.
  @tag timeout: 60_000
  test "halves of a refused log range stop at one response's size cap" do
    big = Map.new([103, 104], &{{:main, &1}, [0, 1, 2]})

    w =
      run(:logs,
        lag: 0,
        delivered: 102,
        socket_at: 108,
        logs_range: 2,
        block_logs: big,
        log_data_bytes: Map.new([103, 104], &{&1, 3_000_000}),
        follow: &replay_past_cap/1
      )

    assert {:remote, 1011, _} = w.closed.reason
    assert w.log_requests != []
    assert Enum.all?(w.log_requests, fn {from, _to} -> from <= 104 end)
  end

  test "logs continue without a gap or duplicate on a replacement 2 blocks behind" do
    w = run(:logs, lag: 2)
    blocks = Enum.map(w.events, &hex(&1["blockNumber"]))

    assert w.closed == nil
    assert blocks == Enum.to_list(101..(@delivered - 2 + @ticks))
    assert Enum.all?(w.events, &(&1["blockHash"] == hash(:main, hex(&1["blockNumber"]))))
  end

  defp assert_contiguous(w, lag) do
    assert {lag, w.closed} == {lag, nil}
    assert {lag, numbers(w)} == {lag, Enum.to_list(101..(@delivered - lag + @ticks))}
    assert Enum.all?(w.events, &(&1["hash"] == hash(:main, number(&1))))
    assert linked?(w.events)
  end

  defp run(kind, opts) do
    lag = Keyword.fetch!(opts, :lag)
    delivered = Keyword.get(opts, :delivered, @delivered)

    {:ok, chain} =
      Agent.start_link(fn ->
        %{
          a: @start,
          b: @start - lag,
          a_dead: false,
          fork_at: opts[:fork_at],
          a_fork: opts[:a_fork],
          block_logs: Keyword.get(opts, :block_logs, %{}),
          log_data_bytes: Keyword.get(opts, :log_data_bytes, %{}),
          refusal: Keyword.get(opts, :refusal, {-32_602, "block range too large"}),
          logs_range: opts[:logs_range],
          reorg_before_logs_from: opts[:reorg_before_logs_from],
          tip_reorg_at: opts[:tip_reorg_at],
          tip_regress_at: opts[:tip_regress_at],
          http_lag: Keyword.get(opts, :http_lag, 0),
          ws_head: opts[:ws_head],
          http_head: opts[:http_head],
          hold: false
        }
      end)

    suffix = Lasso.Test.Harness.Unique.integer()
    a = Fleet.start!(self(), "lagging-a-#{suffix}")
    b = Fleet.start!(self(), "lagging-b-#{suffix}")
    script(a, :a, chain)
    script(b, :b, chain)

    providers =
      Map.new([a, b], &{&1.name, %{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}})

    # These headers don't hash to their hash, which Lasso takes from a single provider only when no
    # other may be asked.
    no_other = %{"unsupported_methods" => ["eth_getBlockByHash"]}
    providers = put_in(providers, [a.name, "capabilities"], no_other)

    tenant = Tenant.open!([a, b], providers: providers, chain: Keyword.get(opts, :chain, %{}))
    held = Settle.listen([:lasso, :subs, :recovery, :event_held])
    released = Settle.listen([:lasso, :upstream_admission, :released])

    url = %{
      URI.parse(tenant.rpc_url)
      | scheme: "ws",
        path: "/ws" <> URI.parse(tenant.rpc_url).path
    }

    wire = Rpc.wire!(URI.to_string(url))

    w = %{
      kind: kind,
      chain: chain,
      fleets: %{a: a, b: b},
      ref: wire.reference,
      profile: tenant.profile,
      held: held,
      released: released,
      released_logs: 0,
      client_sub: nil,
      subs: %{a: [], b: []},
      events: [],
      holds: [],
      upgrades: [],
      log_requests: [],
      closed: nil,
      killed_at: nil
    }

    try do
      # Priority applies to connected upstreams. Begin failover scenarios on the preferred one.
      Rpc.await_upstream_websocket(tenant, a)

      params = if kind == :logs, do: ["logs", %{"address" => @address}], else: ["newHeads"]
      Rpc.send!(wire, "eth_subscribe", params, 1)

      w =
        await(
          w,
          &(&1.client_sub != nil and &1.subs.a != []),
          "client and preferred upstream subscriptions (#{kind}, lag #{lag})"
        )

      w =
        Enum.reduce((@start + 1)..delivered//1, w, fn n, w ->
          Agent.update(chain, &%{&1 | a: n, b: n - lag})
          notify(w, :a, n)
          notify(w, :b, n - lag)
          await(w, &(length(&1.events) == n - @start), "head #{n} from the first upstream")
        end)

      case {opts[:live], opts[:follow]} do
        {true, scripted} -> scripted.(w)
        {_, nil} -> w |> fail_first() |> follow(lag, opts)
        {_, scripted} -> w |> hold_heads(opts) |> fail_first() |> scripted.()
      end
    after
      close_client(wire)
      Settle.unlisten(held)
      Settle.unlisten(released)
      Tenant.close!(tenant)
      Fleet.resume_listener(a)
      Fleet.stop(a)
      Fleet.stop(b)
      Agent.stop(chain)
    end
  end

  # The client process exits once Lasso closes its socket.
  defp close_client(wire) do
    Rpc.close!(wire)
  catch
    :exit, _reason -> :ok
  end

  defp fail_first(w) do
    Agent.update(w.chain, &%{&1 | a_dead: true})
    :ok = Fleet.suspend_listener(w.fleets.a)
    for report <- w.subs.a, do: send(report.connection, :fixture_disconnect)
    %{w | killed_at: now()}
  end

  defp follow(w, lag, opts) do
    w =
      Enum.reduce_while(1..@ticks, w, fn tick, w ->
        w = pump(w, w.killed_at + tick * @tick_ms)

        cond do
          w.closed -> {:halt, w}
          opts[:frozen] -> {:cont, w}
          true -> {:cont, advance_b(w, @delivered - lag + tick)}
        end
      end)

    cond do
      w.closed -> w
      opts[:frozen] -> pump(w, w.killed_at + Keyword.fetch!(opts, :wait_ms))
      true -> pump(w, now() + 1_000)
    end
  end

  # The replacement's head over HTTP trails its WebSocket by one block. Its head is announced
  # while the backfill's head request is held, so recovery buffers it before replay returns.
  defp announce_during_backfill(w) do
    w = w |> await_head_request() |> announce(@delivered + 1) |> serve_head(@delivered)
    w = await(w, &reached?(&1, @delivered + 1), "head #{@delivered + 1}", 35_000)
    Agent.update(w.chain, &%{&1 | b: @delivered + 1})
    notify(w, :b, @delivered + 2)
    await(w, &reached?(&1, @delivered + 2), "head #{@delivered + 2}")
  end

  # Each round the replacement announces the next even head while a head request is held, and
  # HTTP answers it at the previous announcement; HTTP reaches 114 once the announcements stop.
  defp announce_even_heads(w) do
    w =
      Enum.reduce(104..114//2, await_head_request(w), fn n, w ->
        answer_head(w, n - 2, n, &announce(&1, n))
      end)

    w = serve_head(w, 114)
    w = await(w, &reached?(&1, 114), "heads through 114")
    w = advance_b(w, 115)
    await(w, &reached?(&1, 115), "head 115")
  end

  # The replacement announces 105 to 107 while HTTP answers head requests four blocks behind
  # each announcement, then HTTP reaches 107.
  defp announce_while_http_trails(w) do
    w =
      Enum.reduce(105..107, await_head_request(w), fn n, w ->
        answer_head(w, n - 4, n, &announce(&1, n))
      end)

    w = serve_head(w, 107)
    w = await(w, &reached?(&1, 107), "heads through 107")
    w = advance_b(w, 108)
    await(w, &reached?(&1, 108), "head 108")
  end

  # The replacement's socket reports the delivered head and HTTP trails it by one block, so
  # recovery waits on HTTP until the replacement announces the next log, which recovery holds
  # before HTTP reaches the delivered head.
  defp announce_log_during_backfill(w) do
    w = await_replacement_logs(w)
    notify(w, :b, @delivered + 1)
    w = await_buffered(w, @delivered + 1)
    Agent.update(w.chain, &%{&1 | b: @delivered + 1})
    w = await(w, &reached?(&1, @delivered + 1), "log #{@delivered + 1}", 35_000)
    w = advance_b(w, @delivered + 2)
    await(w, &reached?(&1, @delivered + 2), "log #{@delivered + 2}")
  end

  # HTTP reads the old branch through 106, the replacement's head when it subscribed, and its
  # read of block 106 is held while the chain reorgs from 104 and the replacement announces the
  # new branch through 106; the read is then answered with the old block.
  defp fork_during_replay(w) do
    w = await_head_request(w)
    old_tip = block(:b, 106, Agent.get(w.chain, & &1))

    Fleet.script(
      w.fleets.b,
      "eth_getBlockByNumber",
      [],
      {:respond,
       fn %{"params" => [tag | _]} ->
         s = Agent.get(w.chain, & &1)
         n = hex(tag)

         if n == 106 and s.fork_at == nil,
           do: {:hold, make_ref()},
           else: {:answer, block(:b, n, s)}
       end}
    )

    w = serve_head(w, 106)
    w = await(w, &(&1.holds != []), "a held read of block 106 on the old branch")
    Agent.update(w.chain, &%{&1 | fork_at: 104})
    w = Enum.reduce(104..106, w, &announce(&2, &1))
    for token <- w.holds, do: Fleet.release(w.fleets.b, token, {:answer, old_tip})
    await(%{w | holds: []}, &delivered?(&1, :fork, 106), "head 106 on the new branch")
  end

  # Replay ends at 105. While its head request is held, the replacement announces 106, then
  # the chain reorgs at 106 and it announces the new block there; the new branch then grows.
  defp fork_held_head(w) do
    w = w |> await_head_request() |> announce(106)
    Agent.update(w.chain, &%{&1 | fork_at: 106})
    w = w |> announce(106) |> serve_head(106)
    w = await(w, &delivered?(&1, :fork, 106), "head 106 on the new branch")
    w = advance_b(w, 107)
    await(w, &reached?(&1, 107), "head 107")
  end

  # The replacement subscribes at 106 and pushes 106 and 107 while recovery's HTTP head request
  # is held; HTTP then stays at 105.
  defp heads_past_stalled_http(w) do
    w = w |> await_head_request() |> announce(106)
    Agent.update(w.chain, &%{&1 | b: 107})
    w = announce(w, 107)
    Agent.update(w.chain, &%{&1 | hold: false, http_head: 105})
    for token <- w.holds, do: :ok = Fleet.release(w.fleets.b, token, {:answer, hex(105)})
    w = await(%{w | holds: []}, &reached?(&1, 107), "heads through 107")
    w = advance_b(w, 108)
    await(w, &reached?(&1, 108), "head 108")
  end

  # The replacement subscribes at 106, after the matching logs at 105 and 106, while HTTP stays
  # at 104. Two seconds later it pushes logs at 107 and 108.
  defp logs_past_stalled_http(w) do
    w = w |> await_replacement_logs() |> pump(now() + 2_000)
    Agent.update(w.chain, &%{&1 | b: 108})
    w = push_logs(w, [log_at(:main, 107), log_at(:main, 108)])
    pump(w, w.killed_at + 36_000)
  end

  # Once the replacement serves the stream, it announces a block 106 on another branch while
  # HTTP still serves the old one; HTTP then reaches the new branch, which grows to 107.
  defp live_fork_ahead_of_http(w) do
    w = advance_b(w, 106)
    w = await(w, &reached?(&1, 106), "head 106")
    fork = %{block(:b, 106, Agent.get(w.chain, & &1)) | "hash" => hash(:fork, 106)}
    for report <- w.subs.b, do: Fleet.notify(report, fork)
    w = pump(w, now() + 300)
    Agent.update(w.chain, &%{&1 | fork_at: 106})
    w = advance_b(w, 107)
    await(w, &delivered?(&1, :fork, 107), "head 107 on the new branch")
  end

  # The serving upstream's socket announces a log on another branch at the delivered block
  # while its HTTP still serves the old one.
  defp live_fork_log(w) do
    for report <- w.subs.a, logs?(report), do: Fleet.notify(report, log_at(:fork, @delivered))
    await(w, &delivered?(&1, :fork, @delivered), "log #{@delivered} on the new branch")
  end

  # The replacement advances one block per tick while HTTP reports the block before its socket's.
  defp follow_with_http_one_behind(w) do
    w = await_replacement_logs(w)

    w =
      Enum.reduce(1..@ticks, w, fn tick, w ->
        w |> pump(w.killed_at + tick * @tick_ms) |> advance_b(@delivered + tick)
      end)

    w = await(w, &reached?(&1, @delivered + @ticks), "logs through #{@delivered + @ticks}", 1_000)
    assert now() - w.killed_at < @ticks * @tick_ms + 1_000
    w
  end

  # While the replacement's head request is held, its chain reorgs from 104 and it pushes the
  # new branch through 106, its head when it subscribed.
  defp reorg_below_boundary(w) do
    w = await_head_request(w)
    Agent.update(w.chain, &%{&1 | fork_at: 104})

    w =
      case w.kind do
        :newHeads ->
          Enum.reduce(104..106, w, &announce(&2, &1))

        :logs ->
          removals = Enum.map(104..106, &removed(log_at(:main, &1)))
          push_logs(w, removals ++ Enum.map(104..106, &log_at(:fork, &1)))
      end

    w = serve_head(w, 106)
    w = await(w, &delivered?(&1, :fork, 106), "the new branch through 106")
    w = advance_b(w, 107)
    await(w, &delivered?(&1, :fork, 107), "block 107 on the new branch")
  end

  # Replay's last block disappears and the replacement's head drops below it, then a block on
  # another branch takes its place.
  defp regrow_past_regressed_tip(w) do
    w = w |> await_head_request() |> serve_head(106)
    w = await(w, fn _ -> Agent.get(w.chain, & &1.tip_regress_at) == nil end, "the tip to regress")
    Agent.update(w.chain, &%{&1 | fork_at: 106, b: 106})
    w = await(w, &delivered?(&1, :fork, 106), "log 106 on the new branch")
    w = advance_b(w, 107)
    await(w, &reached?(&1, 107), "log 107")
  end

  defp delivered?(w, branch, n) do
    key = if w.kind == :logs, do: "blockHash", else: "hash"
    Enum.any?(w.events, &(&1[key] == hash(branch, n) and not Map.get(&1, "removed", false)))
  end

  # The replacement subscribed after block 103's logs, so it never pushes them, and its socket
  # reports `socket_at` after the subscribe ack. It pushes each answer's live logs while a head
  # request is held, and HTTP answers that request at the answer's head. By default it pushes
  # `live` while HTTP answers at 102, then HTTP answers at 103 and serves 104.
  defp replay_logs(opts) do
    {live, opts} = Keyword.pop(opts, :live, [])
    {answers, opts} = Keyword.pop(opts, :answers, [{live, 102}, {[], 103}])
    {served, opts} = Keyword.pop(opts, :served, 104)
    follow = &buffer_logs_above_replay(&1, answers, served, opts[:reorg_before_logs_from])
    w = run(:logs, Keyword.merge([lag: 0, delivered: 102, socket_at: 103, follow: follow], opts))
    assert w.closed == nil
    w
  end

  # The replacement pushes the log at 104 while HTTP answers at 102, and an unrelated removal at
  # 106 while HTTP answers at 104.
  defp http_trailing,
    do: [{[log_at(:main, 104)], 102}, {[removed(log_at(:other, 106))], 104}]

  defp buffer_logs_above_replay(w, answers, served, reorg_from) do
    w = await_head_request(w)

    w =
      Enum.reduce(answers, w, fn {live, head}, w ->
        answer_head(w, head, served, &push_logs(&1, live))
      end)

    w = serve_head(w, served)
    w = if reorg_from, do: reorg_before_logs(w, reorg_from, served), else: w
    w = await(w, &reached?(&1, served), "logs through #{served}")
    w = advance_b(w, served + 1)
    w = await(w, &reached?(&1, served + 1), "log #{served + 1}")

    if reorg_from do
      w = w |> pump(now() + 300) |> tally_released()
      assert w.released_logs == answered_logs(w)
      w
    else
      w
    end
  end

  # Counts the replacement's eth_getLogs responses whose upstream admission leases have
  # returned their bytes, from the admission's release telemetry.
  defp tally_released(%{released: %{id: ref}} = w) do
    receive do
      {:surface, ^ref, _event, %{bytes: bytes}, %{reason: reason}}
      when reason in [:backfill_handed_off, :backfill_discarded] and bytes > 0 ->
        tally_released(%{w | released_logs: w.released_logs + 1})

      {:surface, ^ref, _event, _measurements, _metadata} ->
        tally_released(w)
    after
      0 -> w
    end
  end

  # The replacement's eth_getLogs requests within its range limit, answered or held.
  defp answered_logs(w) do
    range = Agent.get(w.chain, & &1.logs_range)
    Enum.count(w.log_requests, fn {from, to} -> to - from + 1 <= range end)
  end

  # HTTP reaches the replacement's head at 108 with no event held, so one replay covers 102
  # to 108.
  defp replay_past_cap(w) do
    w = w |> await_head_request() |> serve_head(108)
    await(w, &(&1.closed != nil), "the subscription to close", 35_000)
  end

  # Holds the replacement's eth_getLogs from `from`, reorgs its chain from 103 onto a branch
  # whose block 103 has a matching log, then answers the held request on that branch.
  defp reorg_before_logs(w, from, to) do
    w = await(w, &(&1.holds != []), "a held eth_getLogs from #{from}")
    # The first half's response stays charged while the second half is held.
    w = w |> pump(now() + 300) |> tally_released()
    assert w.released_logs == answered_logs(w) - 2
    Agent.update(w.chain, &%{&1 | fork_at: 103, reorg_before_logs_from: nil})
    state = Agent.get(w.chain, & &1)

    for token <- w.holds,
        do: Fleet.release(w.fleets.b, token, {:answer, logs_in(:b, from..to, state)})

    %{w | holds: []}
  end

  # Block 103 has no matching log on the first branch. While HTTP trails the replacement's head
  # at 106, its socket goes down with its reconnects held, and the chain reorgs from 103 onto a
  # branch whose block 103 has a matching log; HTTP then serves that branch. The replay after
  # resubscribing reads the head HTTP serves, so the chain moves to 107 only once it has asked.
  defp reorg_while_socket_down(w, live) do
    w = w |> await_head_request() |> push_logs(live)
    w = w |> answer_head(102, 104) |> answer_head(104, 106) |> await_head_request()

    Fleet.script(w.fleets.b, "fixture_upgrade", [], {:respond, fn _ -> {:hold, make_ref()} end})
    for report <- w.subs.b, do: send(report.connection, :fixture_disconnect)
    Agent.update(w.chain, &%{&1 | fork_at: 103})
    w = serve_head(w, 106)
    w = await(w, &reached?(&1, 106), "logs through 106")

    asked = length(w.log_requests)
    Fleet.script(w.fleets.b, "fixture_upgrade", [], {:answer, true})
    for token <- w.upgrades, do: Fleet.release(w.fleets.b, token, {:answer, true})
    w = await(w, &(Enum.count(&1.subs.b, fn report -> logs?(report) end) > 1), "resubscription")

    w =
      await(
        w,
        &Enum.any?(Enum.drop(&1.log_requests, asked), fn {from, _to} -> from == 104 end),
        "the replay after resubscribing"
      )

    w = advance_b(%{w | upgrades: []}, 107)
    await(w, &reached?(&1, 107), "log 107")
  end

  defp logs?(report), do: match?(["logs" | _], report.request["params"])
  defp additions(w), do: Enum.reject(w.events, & &1["removed"])
  defp main_logs(range), do: Enum.map(range, &log_at(:main, &1))
  defp removed(log), do: %{log | "removed" => true}

  # Holds the replacement's HTTP head requests unless `hold: false`, and given `socket_at` moves
  # its chain there before it subscribes, so its socket reports that head after the ack.
  defp hold_heads(w, opts) do
    hold = Keyword.get(opts, :hold, true)
    Agent.update(w.chain, &%{&1 | hold: hold, b: Keyword.get(opts, :socket_at, &1.b)})
    w
  end

  defp await_head_request(w),
    do: await(w, &(&1.holds != []), "a held HTTP head request on the replacement")

  defp await_replacement_logs(w),
    do: await(w, &Enum.any?(&1.subs.b, fn report -> logs?(report) end), "the replacement's logs")

  # Answers the replacement's next head request at `head` once `before` has run, unless recovery
  # has already delivered the announced height without asking again.
  defp answer_head(w, head, announced, before \\ & &1) do
    w = await(w, &(&1.holds != [] or reached?(&1, announced)), "head request at #{head}")
    w = before.(w)
    Agent.update(w.chain, &%{&1 | b: head})

    case w.holds do
      [token | rest] ->
        :ok = Fleet.release(w.fleets.b, token, {:answer, hex(head)})
        %{w | holds: rest}

      [] ->
        w
    end
  end

  # Answers held and later head requests at `head` without holding them.
  defp serve_head(w, head) do
    Agent.update(w.chain, &%{&1 | b: head, hold: false})
    for token <- w.holds, do: :ok = Fleet.release(w.fleets.b, token, {:answer, hex(head)})
    %{w | holds: []}
  end

  defp announce(w, n) do
    notify(w, :b, n)
    await_held(w, n)
  end

  defp push_logs(w, logs) do
    for log <- logs, report <- w.subs.b, logs?(report), do: Fleet.notify(report, log)
    Enum.reduce(logs, w, &await_held(&2, height(&1)))
  end

  # While a head request is held, waits until recovery has buffered the replacement's event at
  # height `n`, so releasing the request cannot complete recovery before the event arrives.
  defp await_held(%{holds: []} = w, _n), do: w
  defp await_held(w, n), do: await_buffered(w, n)

  defp await_buffered(w, n) do
    type = if w.kind == :logs, do: :logs, else: :new_heads

    Settle.event(
      w.held,
      &(&1.profile == w.profile and &1.subscription_type == type and &1.block_number == n)
    )

    w
  end

  defp reached?(w, n), do: Enum.any?(w.events, &(height(&1) >= n))
  defp height(event), do: hex(event["number"] || event["blockNumber"])

  defp advance_b(w, n) do
    Agent.update(w.chain, &%{&1 | b: n})
    notify(w, :b, n)
    w
  end

  defp notify(w, id, n) do
    state = Agent.get(w.chain, & &1)

    for report <- w.subs[id] do
      case report.request["params"] do
        ["newHeads" | _] -> Fleet.notify(report, block(id, n, state))
        ["logs" | _] -> Fleet.notify(report, log(id, n, state))
      end
    end
  end

  defp await(w, done?, name, timeout \\ 5_000) do
    deadline = now() + timeout

    Stream.iterate(w, &pump(&1, min(now() + 20, deadline)))
    |> Enum.find(&(done?.(&1) or &1.closed != nil or now() >= deadline))
    |> tap(fn w ->
      subscriptions = Map.new(w.subs, fn {upstream, reports} -> {upstream, length(reports)} end)
      state = Map.take(w, [:closed, :events, :client_sub])

      assert done?.(w), "#{name}: #{inspect(state)}, upstream counts: #{inspect(subscriptions)}"
    end)
  end

  defp pump(w, until) do
    ref = w.ref

    receive do
      {:rpc_frame, ^ref, {:text, bytes}} ->
        w |> frame(Jason.decode!(bytes)) |> pump(until)

      {:rpc_disconnect, ^ref, %{reason: reason}} ->
        %{w | closed: %{reason: reason, at_ms: now() - w.killed_at}}

      {:fleet, _pid, report} ->
        w |> track(report) |> pump(until)
    after
      max(until - now(), 0) -> w
    end
  end

  defp frame(w, %{"id" => 1, "result" => sub}), do: %{w | client_sub: sub}

  defp frame(%{client_sub: sub} = w, %{"params" => %{"subscription" => sub, "result" => r}}),
    do: %{w | events: w.events ++ [r]}

  defp frame(w, _other), do: w

  defp track(
         w,
         %{transport: :ws, request: %{"method" => "eth_subscribe"}, action: {:answer, _}} = r
       ),
       do: update_in(w.subs[id(w, r)], &(&1 ++ [r]))

  defp track(w, %{request: %{"method" => "eth_unsubscribe", "params" => [sub | _]}} = r),
    do:
      update_in(w.subs[id(w, r)], fn subs -> Enum.reject(subs, &(&1.action == {:answer, sub})) end)

  defp track(w, %{request: %{"method" => "fixture_upgrade"}, action: {:hold, token}}),
    do: %{w | upgrades: w.upgrades ++ [token]}

  defp track(w, %{transport: :http, action: {:hold, token}} = r),
    do: record_log_request(%{w | holds: w.holds ++ [token]}, r)

  defp track(w, %{transport: :http} = r), do: record_log_request(w, r)

  defp track(w, _report), do: w

  defp record_log_request(
         w,
         %{request: %{"method" => "eth_getLogs", "params" => [%{"fromBlock" => _} = filter]}} =
           report
       ) do
    if id(w, report) == :b,
      do: %{
        w
        | log_requests: w.log_requests ++ [{hex(filter["fromBlock"]), hex(filter["toBlock"])}]
      },
      else: w
  end

  defp record_log_request(w, _report), do: w

  defp id(w, report), do: if(report.fleet == w.fleets.a.name, do: :a, else: :b)

  defp script(fleet, id, chain) do
    respond = fn handler ->
      {:respond,
       fn request ->
         state = Agent.get(chain, & &1)
         if id == :a and state.a_dead, do: {:disconnect, 1011}, else: handler.(request, state)
       end}
    end

    Fleet.script(fleet, "eth_chainId", [], respond.(fn _, _ -> {:answer, "0x7a69"} end))

    # The socket reports the upstream's own head unless `ws_head` gives the replacement's
    # answer, and HTTP reports it unless `http_head` pins it; only HTTP head requests are
    # tracked as held.
    Fleet.script(
      fleet,
      "eth_blockNumber",
      [],
      {:respond,
       fn _request, transport ->
         s = Agent.get(chain, & &1)

         cond do
           id == :a and s.a_dead -> {:disconnect, 1011}
           id == :b and transport == :http and s.hold -> {:hold, make_ref()}
           id == :b and transport == :http and s.http_head != nil -> {:answer, hex(s.http_head)}
           id == :b and transport == :http -> {:answer, hex(s.b - s.http_lag)}
           id == :b and s.ws_head != nil -> s.ws_head
           true -> {:answer, hex(s[id])}
         end
       end}
    )

    Fleet.script(
      fleet,
      "eth_getBlockByHash",
      [],
      respond.(fn %{"params" => [hash | _]}, s ->
        n = height_of(id, hash, s)
        {:answer, if(n, do: block(id, n, s))}
      end)
    )

    Fleet.script(
      fleet,
      "eth_getBlockByNumber",
      [],
      respond.(fn %{"params" => [tag | _]}, s ->
        n = if String.starts_with?(tag, "0x"), do: hex(tag), else: s[id]

        cond do
          # A tip reorg: the block is missing for one read, then a block on another branch
          # takes its place.
          id == :b and n == s.tip_reorg_at ->
            Agent.update(chain, &%{&1 | tip_reorg_at: nil, fork_at: n})
            {:answer, nil}

          # The tip regresses for good: the block is gone and the head is its parent.
          id == :b and n == s.tip_regress_at ->
            Agent.update(chain, &%{&1 | tip_regress_at: nil, b: n - 1})
            {:answer, nil}

          true ->
            {:answer, if(n <= s[id], do: block(id, n, s))}
        end
      end)
    )

    Fleet.script(
      fleet,
      "eth_getLogs",
      [],
      respond.(fn %{"params" => [filter | _]}, s ->
        by_hash = filter["blockHash"]
        from = if by_hash, do: height_of(id, by_hash, s), else: hex(filter["fromBlock"])
        to = if by_hash, do: from, else: hex(filter["toBlock"])

        cond do
          by_hash != nil ->
            {:answer, logs_in(id, from..to//1, s)}

          id == :b and s.logs_range != nil and to - from + 1 > s.logs_range ->
            {code, message} = s.refusal
            {:error, code, message}

          id == :b and s.reorg_before_logs_from == from ->
            {:hold, make_ref()}

          true ->
            {:answer, logs_in(id, from..min(to, s[id])//1, s)}
        end
      end)
    )

    Fleet.script(
      fleet,
      "eth_subscribe",
      [],
      respond.(fn _, _ -> {:answer, "0x#{id}#{Lasso.Test.Harness.Unique.integer()}"} end)
    )
  end

  defp height_of(id, hash, state),
    do: Enum.find(0..state[id], &(hash(branch(id, &1, state), &1) == hash))

  defp logs_in(id, range, state) do
    Enum.flat_map(range, fn n ->
      branch = branch(id, n, state)
      data = "0x" <> String.duplicate("0", Map.get(state.log_data_bytes, n, 0))

      for index <- Map.get(state.block_logs, {branch, n}, [0]),
          do: %{log_at(branch, n, index) | "data" => data}
    end)
  end

  defp branch(:a, n, %{a_fork: n}), do: :fork
  defp branch(:b, n, %{fork_at: fork_at}) when is_integer(fork_at) and n >= fork_at, do: :fork
  defp branch(_id, _n, _state), do: :main

  defp block(id, n, state) do
    parent = if branch(id, n, state) == :fork and n > state.fork_at, do: :fork, else: :main

    %{
      "number" => hex(n),
      "hash" => hash(branch(id, n, state), n),
      "parentHash" => hash(parent, n - 1),
      "timestamp" => hex(1_700_000_000 + n),
      "miner" => "0x" <> String.duplicate("0", 40),
      "gasLimit" => "0x1c9c380",
      "gasUsed" => "0x0"
    }
  end

  defp log(id, n, state), do: log_at(branch(id, n, state), n)

  defp log_at(branch, n, index \\ 0) do
    %{
      "address" => @address,
      "topics" => [hash(:topic, 0)],
      "data" => "0x",
      "blockNumber" => hex(n),
      "blockHash" => hash(branch, n),
      "transactionHash" => hash("tx#{index}", n),
      "transactionIndex" => hex(index),
      "logIndex" => hex(index),
      "removed" => false
    }
  end

  defp hash(branch, n),
    do: "0x" <> Base.encode16(:crypto.hash(:sha256, "lagging-#{branch}-#{n}"), case: :lower)

  defp linked?(events) do
    events
    |> Enum.reduce_while(%{}, fn head, seen ->
      n = number(head)

      if map_size(seen) == 0 or seen[n - 1] == head["parentHash"],
        do: {:cont, Map.put(seen, n, head["hash"])},
        else: {:halt, :unlinked}
    end)
    |> is_map()
  end

  defp numbers(w), do: Enum.map(w.events, &number/1)
  defp number(head), do: hex(head["number"])
  defp now, do: System.monotonic_time(:millisecond)
  defp hex("0x" <> digits), do: String.to_integer(digits, 16)
  defp hex(n) when is_integer(n), do: "0x" <> Integer.to_string(n, 16)
end
