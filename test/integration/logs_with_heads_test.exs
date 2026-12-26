defmodule Lasso.LogsWithHeadsTest do
  @moduledoc """
  A client that only listens to `logs`, on a provider whose open subscriptions all go silent
  while its socket stays up and the chain keeps moving. Each block carries one log. Silence is
  the failure: the client either gets every log of the silent stretch, once and in order, or is
  closed.
  """
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Config.ConfigStore
  alias Lasso.Test.Harness.{Fleet, Rpc}
  alias Lasso.Testing.ChainHelper

  @moduletag timeout: 90_000
  @first 100

  test "2 s blocks: every log of the silent stretch arrives once, in order, and the client stays",
       %{chain: chain} do
    # A second, healthy provider's newHeads and polls show the chain moving past the silent
    # socket.
    run =
      drive(chain, ["silent", "healthy"],
        block_ms: 2_000,
        chain: %{websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 5_000}},
        warm_ms: 6_000,
        after_mute_ms: 20_000
      )

    assert run.closed == nil
    numbers = Enum.map(run.logs, &hex_int(&1["blockNumber"]))
    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    assert List.last(numbers) >= run.height - 1
    assert hd(numbers) <= run.mute_height

    identities = Enum.map(run.logs, &{&1["blockHash"], &1["logIndex"]})
    assert length(Enum.uniq(identities)) == length(identities)
  end

  test "2 s blocks: only newHeads goes silent, and each log still arrives exactly once, in order",
       %{chain: chain} do
    # Logs keep flowing on the silent socket's own subscription, and the move overlaps them.
    run =
      drive(chain, ["silent", "healthy"],
        block_ms: 2_000,
        chain: %{websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 5_000}},
        warm_ms: 6_000,
        after_mute_ms: 20_000,
        mute: "newHeads"
      )

    assert run.closed == nil
    numbers = Enum.map(run.logs, &hex_int(&1["blockNumber"]))
    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    assert List.last(numbers) >= run.height - 1

    identities = Enum.map(run.logs, &{&1["blockHash"], &1["logIndex"]})
    assert length(Enum.uniq(identities)) == length(identities)
  end

  for dead <- [:silent, :unanswered] do
    @tag dead: dead
    test "2 s blocks: a provider gone fully silent (#{dead}) loses the logs to the healthy one",
         %{chain: chain, dead: dead} do
      run =
        drive(chain, ["silent", "healthy"],
          block_ms: 2_000,
          chain: %{websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 5_000}},
          warm_ms: 6_000,
          after_mute_ms: 20_000,
          dead: dead
        )

      assert run.closed == nil
      assert run.moved_to != [] and Enum.all?(run.moved_to, &(&1 == "healthy-#{chain}"))
      assert_every_event_once(run)
    end
  end

  test "2 s blocks: a newHeads client's feed ends on the healthy provider", %{chain: chain} do
    run =
      drive(chain, ["silent", "healthy"],
        block_ms: 2_000,
        chain: %{websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 5_000}},
        warm_ms: 6_000,
        after_mute_ms: 25_000,
        dead: :silent,
        client: "newHeads"
      )

    assert run.closed == nil
    assert_every_event_once(run)

    # Remade on the silent provider, the feed would wait out the new subscription's first-event
    # grace of at least 30 s; on the healthy one, heads keep arriving every block.
    recent = Enum.count(run.arrivals, &(&1 > run.muted_at + 15_000))
    assert recent >= 3, "#{recent} heads in the last 10 s"
  end

  test "2 s blocks: the silent provider alone keeps the client fed or closes it",
       %{chain: chain} do
    # With no other provider the logs go back to the silent one; the gap fill still replays the
    # stretch over HTTP each time, so the client gets the logs in bursts.
    run =
      drive(chain, ["silent"],
        block_ms: 2_000,
        chain: %{
          websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 5_000},
          monitoring: %{http_heads_interval_ms: 1_000, http_backup_interval_ms: 1_000}
        },
        warm_ms: 6_000,
        after_mute_ms: 20_000,
        dead: :silent
      )

    numbers = Enum.map(run.logs, &event_number/1)
    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    assert List.last(numbers) > run.mute_height

    case run.closed do
      nil -> assert Enum.all?(run.moved_to, &(&1 == "silent-#{chain}"))
      {_at, {:remote, 1011, reason}} -> assert reason =~ "continuity"
    end
  end

  test "250 ms blocks: a stretch longer than the gap fill closes the client with 1011", %{
    chain: chain
  } do
    # One provider; its own HTTP polls show the chain moving. The replay window is 5 blocks, so a
    # 5 s silence (20 blocks) is longer than the gap fill covers.
    run =
      drive(chain, ["silent"],
        block_ms: 250,
        chain: %{
          websocket: %{
            subscribe_new_heads: true,
            new_heads_timeout_ms: 5_000,
            failover: %{max_backfill_blocks: 5, backfill_timeout_ms: 1_000}
          },
          monitoring: %{http_heads_interval_ms: 1_000, http_backup_interval_ms: 1_000}
        },
        warm_ms: 3_000,
        after_mute_ms: 55_000,
        stop_on_close: true
      )

    assert {at_ms, {:remote, 1011, reason}} = run.closed
    assert at_ms - run.muted_at <= 55_000
    assert reason =~ "continuity"

    numbers = Enum.map(run.logs, &hex_int(&1["blockNumber"]))
    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
  end

  # Runs a small chain: every `block_ms` the head moves on, each live newHeads subscription gets
  # the block's header and each live logs subscription its log. After `warm_ms` of logs reaching
  # the client, every subscription then open on the first fleet goes silent, or with `mute:` only
  # those of that kind; HTTP keeps showing the chain. Subscriptions made after that are live.
  defp drive(chain, names, opts) do
    original_http = Application.get_env(:lasso, :http_client)
    original_ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, original_http)
      Application.put_env(:lasso, :ws_client_module, original_ws)
    end)

    block_ms = Keyword.fetch!(opts, :block_ms)
    head = :atomics.new(1, signed: false)
    :atomics.put(head, 1, @first)
    t0 = System.os_time(:second) - div(@first * block_ms, 1_000)
    fleets = Enum.map(names, &Fleet.start!(self(), "#{&1}-#{chain}"))

    on_exit(fn ->
      for fleet <- fleets do
        monitor = Process.monitor(fleet.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      end
    end)

    for fleet <- fleets, do: script(fleet, chain, head, t0, block_ms)

    assert :ok =
             ChainHelper.put_chain(
               "public",
               chain,
               Map.merge(%{block_time_ms: block_ms, providers: []}, opts[:chain])
             )

    assert :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    for {fleet, priority} <- Enum.with_index(fleets, 1) do
      config = %{
        id: fleet.name,
        url: fleet.url,
        ws_url: fleet.ws_url,
        priority: priority,
        subscribe_new_heads: true,
        # Block sync's newHeads on each socket is what goes stale; its polls and feeds are
        # evidence.
        background_observations: true
      }

      assert :ok = ConfigStore.register_provider_runtime("public", chain, config)
      assert :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)
    end

    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")

    on_exit(fn ->
      monitor = Process.monitor(wire.pid)
      if Process.alive?(wire.pid), do: Process.exit(wire.pid, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    client = Keyword.get(opts, :client, "logs")
    params = if client == "logs", do: ["logs", %{}], else: ["newHeads"]
    Rpc.send!(wire, "eth_subscribe", params, 1)
    silent = hd(fleets).pid
    now = now_ms()

    s = %{
      wire: wire,
      names: Map.new(fleets, &{&1.pid, &1.name}),
      dead: nil,
      head: head,
      t0: t0,
      block_ms: block_ms,
      next_tick: now + block_ms,
      subs: [],
      logs: [],
      arrivals: [],
      subscription: nil,
      closed: nil,
      muted_at: nil,
      mute_height: nil
    }

    # The mute waits until the silent provider's newHeads has had a head that counts: one sent
    # more than 500 ms after its subscription was made, so Lasso had registered it. Without one
    # the first stale round has no last head to compare, and the move comes a round later.
    warm? = fn s ->
      length(s.logs) > 0 and now_ms() - now > opts[:warm_ms] and counted_head?(s, silent)
    end

    s = loop(s, warm?, now + 60_000)
    assert warm?.(s), "no counted head on the silent provider, or no log, before the silence"

    kind = Keyword.get(opts, :mute, :all)
    mute? = &(&1.fleet == silent and (kind == :all or &1.kind == kind))
    subs = Enum.map(s.subs, &if(mute?.(&1), do: %{&1 | muted: true}, else: &1))

    # A provider that has really gone silent sends nothing on new subscriptions either: it
    # accepts them and stays silent, or never answers them at all.
    case opts[:dead] do
      :unanswered -> Fleet.script(hd(fleets), "eth_subscribe", [], :unanswered)
      _ -> :ok
    end

    dead = if opts[:dead], do: silent
    s = %{s | subs: subs, dead: dead, muted_at: now_ms(), mute_height: :atomics.get(head, 1)}

    done = if opts[:stop_on_close], do: &(&1.closed != nil), else: fn _ -> false end
    s = loop(s, done, s.muted_at + opts[:after_mute_ms])

    # The fleets that took a client subscription of the client's kind after the silence began.
    moved_to =
      for %{kind: ^client, at: at, fleet: pid} <- Enum.reverse(s.subs),
          at > s.muted_at,
          do: s.names[pid]

    s |> Map.put(:height, :atomics.get(head, 1)) |> Map.put(:moved_to, moved_to)
  end

  defp counted_head?(s, fleet) do
    Enum.any?(s.subs, fn sub ->
      sub.fleet == fleet and sub.kind == "newHeads" and now_ms() - sub.at > s.block_ms + 500
    end)
  end

  defp assert_every_event_once(run) do
    numbers = Enum.map(run.logs, &event_number/1)
    assert numbers == Enum.to_list(hd(numbers)..List.last(numbers))
    assert List.last(numbers) >= run.height - 1
    assert hd(numbers) <= run.mute_height

    identities = Enum.map(run.logs, &{&1["blockHash"] || &1["hash"], &1["logIndex"]})
    assert length(Enum.uniq(identities)) == length(identities)
  end

  defp event_number(event), do: hex_int(event["blockNumber"] || event["number"])

  defp loop(s, done?, until) do
    now = now_ms()

    cond do
      done?.(s) or now >= until ->
        s

      now >= s.next_tick ->
        n = :atomics.add_get(s.head, 1, 1)

        for %{muted: false} = sub <- s.subs,
            do: Fleet.notify(sub.report, event(sub.kind, n, s.t0, s.block_ms))

        loop(%{s | next_tick: s.next_tick + s.block_ms}, done?, until)

      true ->
        loop(receive_one(s, min(s.next_tick, until) - now), done?, until)
    end
  end

  defp receive_one(s, timeout_ms) do
    ref = s.wire.reference

    receive do
      {:fleet, pid, %{transport: :ws, request: %{"method" => "eth_subscribe"}} = report} ->
        [kind | _] = report.request["params"]
        sub = %{fleet: pid, kind: kind, report: report, muted: pid == s.dead, at: now_ms()}
        %{s | subs: [sub | s.subs]}

      {:fleet, _pid, _report} ->
        s

      {:rpc_frame, ^ref, {:text, raw}} ->
        case Jason.decode!(raw) do
          %{"id" => 1, "result" => subscription} ->
            %{s | subscription: subscription}

          %{"method" => "eth_subscription", "params" => %{"result" => log}} ->
            %{s | logs: s.logs ++ [log], arrivals: [now_ms() | s.arrivals]}

          _other ->
            s
        end

      {:rpc_disconnect, ^ref, %{reason: reason}} ->
        %{s | closed: {now_ms(), reason}}
    after
      max(timeout_ms, 0) -> s
    end
  end

  defp event("newHeads", n, t0, block_ms), do: header(n, t0, block_ms)
  defp event("logs", n, t0, block_ms), do: log(n, t0, block_ms)

  # Every answer follows the moving head, over HTTP and over the WebSocket alike.
  defp script(fleet, chain, head, t0, block_ms) do
    current = fn -> :atomics.get(head, 1) end
    Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain)})
    Fleet.script(fleet, "eth_blockNumber", [], {:respond, fn _ -> {:answer, hex(current.())} end})

    Fleet.script(
      fleet,
      "eth_subscribe",
      [],
      {:respond, fn _ -> {:answer, hex(System.unique_integer([:positive]))} end}
    )

    Fleet.script(
      fleet,
      "eth_getBlockByNumber",
      [],
      {:respond,
       fn %{"params" => [number | _]} ->
         n = if number in ["latest", "safe", "finalized"], do: current.(), else: hex_int(number)
         {:answer, if(n <= current.(), do: header(n, t0, block_ms), else: nil)}
       end}
    )

    Fleet.script(
      fleet,
      "eth_getLogs",
      [],
      {:respond,
       fn %{"params" => [filter]} ->
         top = current.()
         from = block_param(filter["fromBlock"], top)
         to = min(block_param(filter["toBlock"], top), top)
         {:answer, for(n <- max(from, @first)..to//1, do: log(n, t0, block_ms))}
       end}
    )
  end

  defp block_param(nil, top), do: top
  defp block_param(tag, top) when tag in ["latest", "safe", "finalized"], do: top
  defp block_param(number, _top), do: hex_int(number)

  defp header(n, t0, block_ms) do
    %{
      "number" => hex(n),
      "hash" => hash(n),
      "parentHash" => hash(n - 1),
      "timestamp" => hex(t0 + div(n * block_ms, 1_000)),
      "transactions" => []
    }
  end

  defp log(n, t0, block_ms) do
    %{
      "blockNumber" => hex(n),
      "blockHash" => header(n, t0, block_ms)["hash"],
      "transactionHash" => hash(n + 1_000_000),
      "transactionIndex" => "0x0",
      "logIndex" => "0x0",
      "removed" => false,
      "address" => "0x" <> String.duplicate("1", 40),
      "topics" => [],
      "data" => "0x"
    }
  end

  defp hash(n), do: "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")
  defp hex(n), do: "0x" <> Integer.to_string(n, 16)
  defp hex_int("0x" <> digits), do: String.to_integer(digits, 16)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
