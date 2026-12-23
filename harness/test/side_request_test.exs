defmodule Lasso.Harness.SideRequestTest do
  use ExUnit.Case, async: false
  alias Lasso.RPC.AttemptProjection
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}
  @moduletag :harness
  @moduletag feature: ["core-failover-5"]

  @address "0x" <> String.duplicate("11", 20)
  @balance {"eth_getBalance", [@address, "latest"]}
  @call {"eth_call", [%{"to" => @address, "data" => "0x12345678"}, "latest"]}
  @raw "0x02f86c0180843b9aca00825208"
  @latest {"eth_getBlockByNumber", ["latest", false]}
  @unavailable {:status, 503, [], "unavailable"}
  @reverted {:error, 3, "execution reverted", "0x08c379a0"}

  defmodule Capacity do
    @behaviour Lasso.RPC.ProviderCapacity
    @table :side_request_capacity

    def table!, do: :ets.new(@table, [:named_table, :public, :set])

    def acquire(:dispatch, %{provider_id: provider}) do
      if :ets.update_counter(@table, {:held, provider}, 1, {{:held, provider}, 0}) > 1 do
        :ets.update_counter(@table, {:held, provider}, -1)
        :ets.update_counter(@table, {:denied, provider}, 1, {{:denied, provider}, 0})
        {:deny, 100, :inflight}
      else
        :ets.update_counter(@table, {:leases, provider}, 1, {{:leases, provider}, 0})
        {:ok, provider}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}

    def release(nil), do: :ok

    def release(provider) do
      :ets.update_counter(@table, {:held, provider}, -1)
      :ets.update_counter(@table, {:returned, provider}, 1, {{:returned, provider}, 0})
      :ok
    end

    def count(key) do
      case :ets.lookup(@table, key) do
        [{^key, count}] -> count
        [] -> 0
      end
    end
  end

  @tag timeout: 60_000
  test "a hung first upstream is answered by the next within the side request's wait" do
    for strategy <- ["priority", "balanced-fast"] do
      with_fleets(["hung", "next"], fn [first, second] = fleets, tenant ->
        warm(tenant, fleets, @balance, strategy, if(strategy == "priority", do: first))
        Fleet.script(first, "eth_getBalance", [], hung())

        waits =
          for _ <- 1..5 do
            {response, sends, ms} = timed(tenant, fleets, @balance, strategy)
            both = Enum.sort([first.name, second.name])
            # The latency-ranked route may send a read straight to the next upstream.
            allowed = if strategy == "priority", do: [both], else: [both, [second.name]]
            assert Enum.sort(sends) in allowed
            assert response.body["result"] == "0x10"
            ms
          end

        IO.puts("side request #{strategy}: hung reads answered in #{inspect(waits)} ms")
        assert Enum.all?(waits, &(&1 < 1_000))
      end)
    end
  end

  @tag timeout: 120_000
  test "healthy reads, fast or slow, send no side request" do
    for strategy <- ["priority", "balanced-fast"] do
      with_fleets(["fast-a", "fast-b"], fn fleets, tenant ->
        sends = for _ <- 1..50, do: length(elem(timed(tenant, fleets, @balance, strategy), 1))
        IO.puts("side request #{strategy}: 50 fast reads, #{Enum.sum(sends)} sends")
        assert Enum.sum(sends) <= 51
      end)

      with_fleets(["slow-a", "slow-b"], fn fleets, tenant ->
        for fleet <- fleets,
            do: Fleet.script(fleet, "eth_call", [], {:after, 1_300, {:answer, "0x10"}})

        sends = for _ <- 1..10, do: length(elem(timed(tenant, fleets, @call, strategy), 1))
        IO.puts("side request #{strategy}: 10 reads at 1.3 s, #{Enum.sum(sends)} sends")
        assert Enum.sum(sends) <= 11
      end)
    end
  end

  # The rows tagged :slow_route print numbers to read beside the same file run on main's lib/;
  # they assert only that every read is answered.
  @tag :slow_route
  @tag timeout: 300_000
  test "beside main: thirty hung reads in a row on /priority and the default route" do
    lost =
      for strategy <- ["priority", "balanced-fast"] do
        with_fleets(["drift-hung", "drift-next"], fn [first, _] = fleets, tenant ->
          warm(tenant, fleets, @balance, strategy, if(strategy == "priority", do: first))
          Fleet.script(first, "eth_getBalance", [], hung())
          reads = for _ <- 1..30, do: timed(tenant, fleets, @balance, strategy)

          IO.puts(
            "drift #{strategy}: waits #{inspect(Enum.map(reads, &elem(&1, 2)))} ms, " <>
              "#{Enum.count(reads, &(first.name in elem(&1, 1)))} reads sent to the hung " <>
              "upstream, #{Enum.sum(Enum.map(reads, &length(elem(&1, 1))))} sends, " <>
              "hung upstream #{evidence(tenant, first)}"
          )

          Enum.count(reads, fn {response, _sends, _ms} -> response.body["result"] != "0x10" end)
        end)
      end

    assert lost == [0, 0]
  end

  @tag :slow_route
  @tag timeout: 900_000
  test "beside main: a heavy-tailed upstream, slow one read in ten, on three routes" do
    # About 50 ms on average: 10 ms, with every tenth read at 400 ms, well within the cut.
    tail = fn n -> after_ms(if rem(n, 10) == 0, do: 400, else: 10) end
    steady = fn _n -> after_ms(20) end
    plan = [{"peer-a", steady}, {"tail", tail}, {"peer-b", steady}]
    matrix("heavy tail", plan, 600, [{"balanced-fast", 3}, {"fastest", 1}, {"load-balanced", 1}])
  end

  @tag :slow_route
  @tag timeout: 900_000
  test "beside main: an upstream that hangs one read in ten, on three routes" do
    flaky = fn n -> if rem(n, 10) == 0, do: {:hold, make_ref()}, else: after_ms(20) end
    steady = fn _n -> after_ms(20) end
    plan = [{"peer-a", steady}, {"flaky", flaky}, {"peer-b", steady}]
    matrix("flaky", plan, 600, [{"balanced-fast", 3}, {"fastest", 1}, {"load-balanced", 1}])
  end

  @tag :slow_route
  @tag timeout: 300_000
  test "beside main: three healthy upstreams on three routes" do
    steady = fn _n -> after_ms(20) end
    plan = [{"peer-a", steady}, {"peer-b", steady}, {"peer-c", steady}]
    matrix("healthy", plan, 200, [{"balanced-fast", 1}, {"fastest", 1}, {"load-balanced", 1}])
  end

  # The rows tagged :lifetime run past the five-minute evidence lifetime, one read a second.
  @tag :lifetime
  @tag timeout: 1_800_000
  test "beside main: the first upstream slows from 50 ms to a steady 300 ms" do
    lost =
      for strategy <- ["priority", "balanced-fast"] do
        with_fleets(["slows-first", "slows-next"], fn [first, _] = fleets, tenant ->
          Fleet.script(first, "eth_getBalance", [], after_ms(50))
          warm(tenant, fleets, @balance, strategy, if(strategy == "priority", do: first), 10)
          Fleet.script(first, "eth_getBalance", [], after_ms(300))
          reads = paced(tenant, fleets, strategy, 330_000)
          uncut = Enum.find(reads, fn {_at, _response, sends, _ms} -> sends == [first.name] end)
          doubled = Enum.filter(reads, fn {_at, _response, sends, _ms} -> length(sends) > 1 end)

          IO.puts(
            "slowdown #{strategy}: #{paced_summary(reads)}, " <>
              "#{length(doubled)} reads sent twice, the last at " <>
              "#{inspect(doubled |> List.last() |> at_s())} s, first uncut read to the slowed " <>
              "upstream at #{inspect(at_s(uncut))} s, #{evidence(tenant, first)}"
          )

          unanswered(reads)
        end)
      end

    assert lost == [0, 0]
  end

  @tag :lifetime
  @tag timeout: 1_800_000
  test "beside main: a hang on /priority longer than the evidence lifetime" do
    with_fleets(["long-hung", "long-next"], fn [first, _] = fleets, tenant ->
      warm(tenant, fleets, @balance, "priority", first)
      Fleet.script(first, "eth_getBalance", [], hung())
      reads = paced(tenant, fleets, "priority", 360_000)
      waits = Enum.map(reads, fn {at, _response, _sends, ms} -> {div(at, 1_000), ms} end)
      slow = Enum.find(reads, fn {_at, _response, _sends, ms} -> ms >= 1_000 end)

      IO.puts(
        "long hang priority: #{paced_summary(reads)}, first read over 1 s at " <>
          "#{inspect(at_s(slow))} s, hung upstream #{evidence(tenant, first)}"
      )

      IO.puts("long hang priority: {second, wait ms} #{inspect(waits, limit: :infinity)}")
      assert unanswered(reads) == 0
    end)
  end

  test "a send never takes a side request" do
    # The test config cuts a send's first attempt at 300 ms; a longer cut leaves the side
    # request's 200 ms wait clear of the walk's own failover.
    timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :method_timeouts, %{"eth_sendRawTransaction" => 10_000})
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, timeouts) end)

    with_fleets(["send-a", "send-b"], fn [first, second] = fleets, tenant ->
      warm(tenant, fleets, {"eth_sendRawTransaction", [@raw]}, "priority", first, 1)
      Fleet.script(first, "eth_sendRawTransaction", [], hung())
      cursor = length(Fleet.drain(second))

      read =
        Task.async(fn ->
          Rpc.call(Tenant.credentials(tenant), "eth_sendRawTransaction", [@raw])
        end)

      Process.sleep(900)

      later = Enum.drop(Fleet.drain(second), cursor)
      assert Enum.filter(later, &(&1.request["method"] == "eth_sendRawTransaction")) == []
      release_holds(fleets)
      Task.await(read, 10_000)
    end)
  end

  @tag timeout: 60_000
  test "side requests never hold more capacity than a provider allows, and return it all" do
    Capacity.table!()
    Application.put_env(:lasso, :provider_capacity, Capacity)
    on_exit(fn -> Application.delete_env(:lasso, :provider_capacity) end)

    with_fleets(["lease-a", "lease-b"], fn [first, second] = fleets, tenant ->
      warm(tenant, fleets, @balance, "priority", first)
      Fleet.script(first, "eth_getBalance", [], hung())

      for _ <- 1..3 do
        {response, _sends, ms} = timed(tenant, fleets, @balance, "priority")
        assert response.body["result"] == "0x10"
        assert ms < 1_000
      end

      {method, params} = @balance

      reads =
        for _ <- 1..2,
            do: Task.async(fn -> Rpc.call(Tenant.credentials(tenant), method, params) end)

      Enum.each(reads, &Task.await(&1, 10_000))
      release_holds(fleets)

      for fleet <- [first, second] do
        Settle.await("#{fleet.name} has every lease back", fn ->
          case Capacity.count({:held, fleet.name}) do
            0 -> {:ok, 0}
            held -> {:held, held}
          end
        end)

        IO.puts(
          "side request leases #{fleet.name}: taken #{Capacity.count({:leases, fleet.name})}, " <>
            "returned #{Capacity.count({:returned, fleet.name})}, " <>
            "refused #{Capacity.count({:denied, fleet.name})}"
        )

        assert Capacity.count({:leases, fleet.name}) == Capacity.count({:returned, fleet.name})
      end
    end)
  end

  @tag timeout: 60_000
  test "a side request at latest never goes to an upstream behind the one the walk would use" do
    names = ["head-a", "head-behind", "head-c"]

    with_fleets(names, &lagging/2, fn fleets ->
      for {fleet, height} <- Enum.zip(fleets, [10_000, 9_950, 10_000]),
          do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})

      [
        chain: %{
          "selection" => %{"max_lag_blocks" => 10},
          "monitoring" => %{"http_heads_interval_ms" => 600_000}
        }
      ]
    end)
  end

  defp lagging([first, behind, third] = fleets, tenant) do
    Settle.identified(fleets)
    warm(tenant, fleets, @balance, "priority", first)
    Fleet.script(first, "eth_getBalance", [], hung())

    rounds =
      Settle.await(
        "the side request skips the upstream that is behind",
        fn ->
          {_response, sends, _ms} = read = timed(tenant, fleets, @balance, "priority")
          if behind.name in sends, do: {:behind, read}, else: {:ok, sends}
        end,
        20_000
      )

    assert Enum.sort(rounds) == Enum.sort([first.name, third.name])

    for _ <- 1..3 do
      {response, sends, _ms} = timed(tenant, fleets, @balance, "priority")
      refute behind.name in sends
      assert response.body["result"] == "0x10"
    end
  end

  @tag timeout: 60_000
  test "the first burst after an upstream turns slow is answered by the next upstream" do
    with_fleets(["burst-a", "burst-b"], fn [first, _second] = fleets, tenant ->
      warm(tenant, fleets, @balance, "priority", first)
      warm(tenant, fleets, @call, "priority", first)

      for method <- ["eth_getBalance", "eth_call"],
          do: Fleet.script(first, method, [], {:after, 2_500, {:answer, "0x10"}})

      reads = List.duplicate(@balance, 9) ++ List.duplicate(@call, 10)

      waits =
        reads
        |> Enum.map(fn {method, params} ->
          Task.async(fn ->
            started = now()
            Rpc.call(Tenant.credentials(tenant), method, params)
            now() - started
          end)
        end)
        |> Enum.map(&Task.await(&1, 10_000))

      slow = Enum.count(waits, &(&1 > 500))
      IO.puts("side request burst: 19 reads, #{slow} over 500 ms, waits #{inspect(waits)} ms")
      assert slow <= 2
    end)
  end

  @tag timeout: 60_000
  test "a walk that fails after the side request is sent answers with the side request" do
    with_fleets(["fails-first", "fails-next"], fn fleets, tenant ->
      [{response, sends, ms}] = fails_after_side(tenant, fleets, 1)
      IO.puts("walk fails first: #{inspect(response.body)} in #{ms} ms, sends #{inspect(sends)}")
      assert response.body["result"] == "0x20"
    end)
  end

  @tag timeout: 60_000
  test "a definitive error from the walk answers at once while the side request runs" do
    with_fleets(["revert-first", "revert-next"], fn [first, second] = fleets, tenant ->
      warm(tenant, fleets, @call, "priority", first)
      Fleet.script(first, "eth_call", [], {:after, 300, @reverted})
      Fleet.script(second, "eth_call", [], {:after, 700, {:answer, "0x20"}})
      {response, sends, ms} = timed(tenant, fleets, @call, "priority")
      IO.puts("walk reverts: #{inspect(response.body)} in #{ms} ms, sends #{inspect(sends)}")
      assert response.body["error"]["code"] == 3
      assert ms < 700
    end)
  end

  @tag timeout: 120_000
  test "repeated cut reads never open the cut upstream's circuit" do
    with_fleets(["cut-hung", "cut-next"], fn [first, _] = fleets, tenant ->
      warm(tenant, fleets, @balance, "priority", first)
      opened = Settle.listen([:lasso, :circuit_breaker, :open])
      failures = Settle.listen([:lasso, :circuit_breaker, :failure])
      Fleet.script(first, "eth_getBalance", [], hung())
      reads = for _ <- 1..30, do: timed(tenant, fleets, @balance, "priority")
      # A breaker report lands within an attempt's window of its read.
      Process.sleep(1_500)
      instance = instance(tenant, first)
      opens = for event <- surfaced(opened), event.instance_id == instance, do: event
      failed = for event <- surfaced(failures), event.instance_id == instance, do: event

      IO.puts(
        "cut reads: #{reached(reads, first)} of 30 reads cut, waits #{waits(reads)} ms, " <>
          "#{length(failed)} breaker failures and #{length(opens)} opens on the cut upstream"
      )

      assert Enum.count(reads, fn {response, _, _} -> response.body["result"] != "0x10" end) == 0
      assert opens == []
    end)
  end

  @tag timeout: 120_000
  test "cut reads never reopen a half-open circuit" do
    previous = Application.get_env(:lasso, :circuit_breaker, [])
    Application.put_env(:lasso, :circuit_breaker, Keyword.put(previous, :recovery_timeout, 50))
    on_exit(fn -> Application.put_env(:lasso, :circuit_breaker, previous) end)

    with_fleets(["reopen-hung", "reopen-next"], fn [first, _] = fleets, tenant ->
      warm(tenant, fleets, @balance, "priority", first)
      instance = half_open!(tenant, first)
      opened = Settle.listen([:lasso, :circuit_breaker, :open])
      closed = Settle.listen([:lasso, :circuit_breaker, :close])
      Fleet.script(first, "eth_getBalance", [], hung())
      reads = for _ <- 1..10, do: timed(tenant, fleets, @balance, "priority")
      Process.sleep(1_500)
      reopens = for event <- surfaced(opened), event.instance_id == instance, do: event
      closes = for event <- surfaced(closed), event.instance_id == instance, do: event

      IO.puts(
        "half-open cut reads: #{reached(reads, first)} of 10 reads reached the half-open " <>
          "upstream, waits #{waits(reads)} ms, #{length(closes)} closes and " <>
          "#{length(reopens)} reopens"
      )

      assert Enum.count(reads, fn {response, _, _} -> response.body["result"] != "0x10" end) == 0
      assert reopens == []
    end)
  end

  @tag :slow_route
  @tag timeout: 300_000
  test "beside main: latest blocks when the next upstream is one or two blocks behind" do
    rows =
      for behind <- [1, 2], {label, delay} <- [{"slow", after_ms(400)}, {"hung", hung()}] do
        config = fn [first, second] ->
          for {fleet, height} <- [{first, 10_000}, {second, 10_000 - behind}] do
            Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
            Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, header(height)})
          end

          [chain: %{"monitoring" => %{"http_heads_interval_ms" => 600_000}}]
        end

        # Main answers a slow first upstream from it, and a hung one from the upstream behind.
        main = if label == "slow", do: 10_000, else: 10_000 - behind

        with_fleets(
          ["latest-first", "latest-behind"],
          fn [first, _] = fleets, tenant ->
            Settle.identified(fleets)
            warm(tenant, fleets, @latest, "priority", nil)
            Fleet.script(first, "eth_getBlockByNumber", [], latest_after(delay))
            reads = for _ <- 1..10, do: timed(tenant, fleets, @latest, "priority")
            heights = Enum.map(reads, fn {response, _, _} -> height(response) end)
            older = Enum.count(heights, &(is_integer(&1) and &1 < main))

            IO.puts(
              "latest #{label} first, next #{behind} behind: heights #{inspect(heights)}, " <>
                "#{older} of 10 older than main's #{main}, waits #{waits(reads)} ms, " <>
                "sends #{inspect(Enum.map(reads, &length(elem(&1, 1))))}"
            )

            {label, Enum.count(heights, &is_nil/1), older}
          end,
          config
        )
      end

    assert Enum.all?(rows, fn {_label, lost, _older} -> lost == 0 end)
    slow = for {"slow", _lost, older} <- rows, do: older
    assert slow == [0, 0]
  end

  @tag :slow_route
  @tag timeout: 600_000
  test "beside main: a hung first upstream on a 2 s chain whose heads arrive unevenly" do
    chain_world(["chain-first", "chain-a", "chain-b"], fn [first | _] = fleets, tenant, table ->
      :ets.insert(table, {{:mode, first.name}, :reads_hung})
      reads = for _ <- 1..60, do: chain_read(tenant, fleets, table, first)
      fast = Enum.count(reads, &(&1.ms < 1_000))
      older = Enum.count(reads, &(is_integer(&1.height) and &1.height < &1.first_head))

      IO.puts(
        "2 s chain hung first: #{fast} of 60 answered under 1 s, #{older} of 60 older than " <>
          "the first upstream's head when sent, behind it by " <>
          "#{inspect(Enum.map(reads, &behind/1))}, waits #{inspect(Enum.map(reads, & &1.ms))} ms"
      )

      assert Enum.all?(reads, &is_integer(&1.height))
    end)
  end

  @tag :slow_route
  @tag timeout: 600_000
  test "beside main: a hang longer than head freshness beside a peer stuck below its last head" do
    names = ["stale-first", "stale-stuck", "stale-peer"]

    chain_world(names, fn [first, stuck, _peer] = fleets, tenant, table ->
      last = chain_head(table, first)
      :ets.insert(table, [{{:mode, first.name}, :hung}, {{:mode, stuck.name}, :stuck}])
      :ets.insert(table, {stuck.name, last - 1})
      started = now()

      reads =
        Stream.repeatedly(fn -> chain_read(tenant, fleets, table, first) end)
        |> Enum.take_while(fn _read -> now() - started < 75_000 end)

      fast = Enum.filter(reads, &(&1.ms < 1_000))
      below = &Enum.count(&1, fn read -> is_integer(read.height) and read.height < last end)
      timeline = Enum.map(reads, &{div(&1.at - started, 1_000), &1.ms, &1.height})

      IO.puts(
        "stale hang: #{length(reads)} reads over 75 s, #{length(fast)} answered under 1 s, " <>
          "#{Enum.count(fast, &(stuck.name in &1.sends))} of those sent to the peer stuck " <>
          "below the first's last head #{last}, answers below it: #{below.(fast)} fast, " <>
          "#{below.(reads)} in all, {s, ms, height} #{inspect(timeline, limit: :infinity)}"
      )

      assert Enum.all?(reads, &is_integer(&1.height))
    end)
  end

  @tag :slow_route
  @tag timeout: 120_000
  test "beside main: a next upstream with no request budget left" do
    budget = %{"requests_per_second" => 0.0833, "burst" => 1}

    config = fn [_, second] ->
      [providers: %{second.name => %{"request_budget" => budget}}]
    end

    with_fleets(
      ["budget-first", "budget-next"],
      fn fleets, tenant -> limit_row("request budget", tenant, fleets) end,
      config
    )
  end

  @tag :slow_route
  @tag timeout: 120_000
  test "beside main: a next upstream with no connection free" do
    Capacity.table!()
    Application.put_env(:lasso, :provider_capacity, Capacity)
    on_exit(fn -> Application.delete_env(:lasso, :provider_capacity) end)

    with_fleets(["conn-first", "conn-next"], fn [_, second] = fleets, tenant ->
      Fleet.script(second, "eth_call", [], hung())
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> second.name}
      {method, params} = @call
      held = Task.async(fn -> Rpc.call(pinned, method, params) end)

      Settle.await("the pinned read holds the next upstream's connection", fn ->
        case Capacity.count({:held, second.name}) do
          1 -> {:ok, 1}
          held -> {:held, held}
        end
      end)

      limit_row("connection limit", tenant, fleets)

      refused = Capacity.count({:denied, second.name})
      IO.puts("limit connection limit: the next upstream refused #{refused} leases")

      release_holds(fleets)
      Task.await(held, 10_000)
    end)
  end

  @tag :slow_route
  @tag timeout: 120_000
  test "beside main: a walk that fails over to the upstream the side request went to" do
    with_fleets(["dup-first", "dup-next"], fn [_, second] = fleets, tenant ->
      reads = fails_after_side(tenant, fleets, 3)
      next_sends = for {_, sends, _} <- reads, do: Enum.count(sends, &(&1 == second.name))

      IO.puts(
        "limit duplicate send: answers #{inspect(Enum.map(reads, &elem(&1, 0).body))}, " <>
          "sends to the next upstream #{inspect(next_sends)}, waits #{waits(reads)} ms"
      )

      assert Enum.all?(reads, fn {response, _, _} -> response.body["result"] == "0x20" end)
    end)
  end

  @tag :slow_route
  @tag timeout: 600_000
  test "beside main: a slow but healthy upstream's share on load-balanced" do
    steady = fn _n -> after_ms(20) end
    slow = fn _n -> after_ms(300) end
    plan = [{"peer-a", steady}, {"slow", slow}, {"peer-b", steady}]
    matrix("slow healthy", plan, 300, [{"load-balanced", 2}])
  end

  defp warm(tenant, fleets, read, strategy, first, count \\ 5) do
    measured!(fleets)

    for _ <- 1..count do
      {_response, sends, _ms} = timed(tenant, fleets, read, strategy)
      if first, do: assert(sends == [first.name])
    end
  end

  defp timed(tenant, fleets, {method, params}, strategy) do
    credentials = %{rpc_url: String.replace(tenant.rpc_url, "/priority/", "/#{strategy}/")}
    started = now()

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(credentials, method, params) end,
        fleets,
        %{method: method, params: params}
      )

    {response, Enum.map(sends, & &1.fleet), now() - started}
  end

  # The first upstream fails once the side request is out; the next answers both sends late.
  defp fails_after_side(tenant, [first, second] = fleets, count) do
    warm(tenant, fleets, @balance, "priority", first)
    Fleet.script(first, "eth_getBalance", [], {:after, 300, @unavailable})
    Fleet.script(second, "eth_getBalance", [], {:after, 400, {:answer, "0x20"}})
    for _ <- 1..count, do: timed(tenant, fleets, @balance, "priority")
  end

  # The first upstream answers in 400 ms, inside its cut, so a side request that is refused
  # leaves the read to the walk.
  defp limit_row(label, tenant, [first, second] = fleets) do
    warm(tenant, fleets, @balance, "priority", first)
    Fleet.script(first, "eth_getBalance", [], after_ms(400))
    Fleet.script(second, "eth_getBalance", [], {:answer, "0x20"})
    reads = for _ <- 1..5, do: timed(tenant, fleets, @balance, "priority")

    IO.puts(
      "limit #{label}: answers #{inspect(Enum.map(reads, &elem(&1, 0).body["result"]))}, " <>
        "sends #{inspect(Enum.map(reads, &elem(&1, 1)))}, waits #{waits(reads)} ms"
    )

    assert Enum.all?(reads, fn {response, _, _} -> response.body["result"] in ~w(0x10 0x20) end)
  end

  defp latest_after({:after, ms, _answer}), do: {:after, ms, {:answer, header(10_000)}}

  defp latest_after(hold), do: hold

  defp header(height) do
    %{
      "number" => hex(height),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
      "timestamp" => Fleet.block_timestamp(),
      "transactions" => []
    }
  end

  defp height(%{body: %{"result" => %{"number" => "0x" <> number}}}),
    do: String.to_integer(number, 16)

  defp height(_response), do: nil

  defp waits(reads), do: inspect(Enum.map(reads, &elem(&1, 2)))
  defp reached(reads, fleet), do: Enum.count(reads, &(fleet.name in elem(&1, 1)))

  defp instance(tenant, fleet),
    do: Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)

  defp surfaced(%{id: ref} = listener) do
    receive do
      {:surface, ^ref, _event, _measurements, metadata} -> [metadata | surfaced(listener)]
    after
      0 -> []
    end
  end

  defp half_open!(tenant, fleet) do
    instance = instance(tenant, fleet)
    recovered = Settle.listen([:lasso, :circuit_breaker, :proactive_recovery])

    try do
      Fleet.script(fleet, "fixture_breaker", [], @unavailable)
      pinned = %{rpc_url: tenant.rpc_url <> "?provider=" <> fleet.name}
      for _ <- 1..5, do: assert(Rpc.call(pinned, "fixture_breaker").body["error"])
      Settle.event(recovered, &(&1.instance_id == instance and &1.transport == :http))
      instance
    after
      Settle.unlisten(recovered)
    end
  end

  # Head rounds poll every upstream once its worker starts; the round closes on the last
  # answer, a moment before its lags are written.
  defp measured!(fleets) do
    for fleet <- fleets do
      Settle.await(
        "#{fleet.name} answers a head poll",
        fn ->
          if Enum.any?(Fleet.drain(fleet), &(&1.request["method"] == "eth_blockNumber")),
            do: {:ok, :polled},
            else: :unpolled
        end,
        15_000
      )
    end

    Process.sleep(250)
  end

  # A 2 s chain with five-second head checks and newHeads on. Each block reaches the first
  # upstream within 300 ms and each peer within 900 ms of its tick, drawn from a fixed seed, so
  # heads arrive at uneven moments. An upstream's mode can hang its reads, hang everything and
  # stop its heads, or hold its head where it is.
  defp chain_world(names, fun) do
    table = :ets.new(:side_request_chain, [:public, :set])

    config = fn fleets ->
      for fleet <- fleets, do: chain_responders(table, fleet)
      ws = &%{"ws_url" => &1.ws_url, "subscribe_new_heads" => true}

      [
        chain: %{"block_time_ms" => 2_000, "monitoring" => %{"http_heads_interval_ms" => 5_000}},
        providers: Map.new(fleets, &{&1.name, ws.(&1)})
      ]
    end

    with_fleets(
      names,
      fn [first | _] = fleets, tenant ->
        subscriptions = Map.new(fleets, &{&1.name, subscription!(&1)})
        producer = spawn_link(fn -> produce(table, fleets, subscriptions) end)

        try do
          # Six blocks and two head rounds before the first upstream turns.
          warmed = now() + 12_000

          Stream.repeatedly(fn -> chain_read(tenant, fleets, table, first) end)
          |> Enum.take_while(fn _read -> now() < warmed end)

          fun.(fleets, tenant, table)
        after
          Process.unlink(producer)
          Process.exit(producer, :kill)
        end
      end,
      config
    )
  end

  defp chain_responders(table, fleet) do
    :ets.insert(table, {fleet.name, 10_000})

    reply = fn kind, answer ->
      {:respond,
       fn _request ->
         case {chain_mode(table, fleet), kind} do
           {:hung, _kind} -> {:hold, make_ref()}
           {:reads_hung, :read} -> {:hold, make_ref()}
           _live -> {:answer, answer.(chain_head(table, fleet))}
         end
       end}
    end

    Fleet.script(fleet, "eth_blockNumber", [], reply.(:head, &hex/1))
    Fleet.script(fleet, "eth_getBlockByNumber", [], reply.(:read, &header/1))
  end

  defp produce(table, fleets, subscriptions) do
    :rand.seed(:exsss, {7, 11, 13})

    Stream.iterate(10_001, &(&1 + 1))
    |> Enum.each(fn height ->
      Process.sleep(2_000)

      for {fleet, i} <- Enum.with_index(fleets) do
        delay = :rand.uniform(if i == 0, do: 300, else: 900)
        spawn(fn -> arrive(table, fleet, subscriptions[fleet.name], height, delay) end)
      end
    end)
  end

  defp arrive(table, fleet, subscription, height, delay) do
    Process.sleep(delay)

    if chain_mode(table, fleet) in [:live, :reads_hung] do
      :ets.insert(table, {fleet.name, height})
      Fleet.notify(subscription, header(height))
    end
  end

  defp chain_head(table, fleet), do: :ets.lookup_element(table, fleet.name, 2)

  defp chain_mode(table, fleet) do
    case :ets.lookup(table, {:mode, fleet.name}) do
      [{_key, mode}] -> mode
      [] -> :live
    end
  end

  # One latest read with the first upstream's head when it was sent, then a pause of up to
  # 700 ms so reads land across the block interval.
  defp chain_read(tenant, fleets, table, first) do
    {at, first_head} = {now(), chain_head(table, first)}
    {response, sends, ms} = timed(tenant, fleets, @latest, "priority")
    Process.sleep(:rand.uniform(700))
    %{at: at, first_head: first_head, height: height(response), sends: sends, ms: ms}
  end

  defp behind(%{height: height, first_head: head}) when is_integer(height), do: head - height
  defp behind(_read), do: nil

  defp subscription!(fleet) do
    Settle.await(
      "#{fleet.name} receives the newHeads subscription",
      fn ->
        case Enum.find(Fleet.drain(fleet), &(&1.request["method"] == "eth_subscribe")) do
          nil -> :waiting
          report -> {:ok, report}
        end
      end,
      15_000
    )
  end

  defp hung, do: {:respond, fn _ -> {:hold, make_ref()} end}
  defp after_ms(ms), do: {:after, ms, {:answer, "0x10"}}

  defp matrix(label, plan, count, routes) do
    lost =
      for {strategy, runs} <- routes, run <- 1..runs do
        with_fleets(Enum.map(plan, &elem(&1, 0)), fn fleets, tenant ->
          arrivals = :ets.new(:side_request_arrivals, [:ordered_set, :public])

          for {fleet, {_name, action}} <- Enum.zip(fleets, plan),
              do: counted(fleet, arrivals, action)

          measured!(fleets)

          reads = for _ <- 1..count, do: first_attempt(tenant, fleets, arrivals, strategy)
          report("#{label} #{strategy} run #{run}", fleets, reads, tenant)
        end)
      end

    assert Enum.all?(lost, &(&1 == 0))
  end

  defp paced(tenant, fleets, strategy, for_ms) do
    started = now()

    Stream.repeatedly(fn ->
      at = now() - started
      {response, sends, ms} = timed(tenant, fleets, @balance, strategy)
      Process.sleep(max(0, 1_000 - ms))
      {at, response, sends, ms}
    end)
    |> Enum.take_while(fn {at, _response, _sends, _ms} -> at < for_ms end)
  end

  # Sends per read in each 30 s window, then client p50 and p99 over the whole run.
  defp paced_summary(reads) do
    windows =
      reads
      |> Enum.group_by(fn {at, _response, _sends, _ms} -> div(at, 30_000) * 30 end)
      |> Enum.sort()
      |> Enum.map_join(" ", fn {from, window} ->
        sends = Enum.sum(Enum.map(window, &length(elem(&1, 2))))
        "#{from}s:#{length(window)}/#{sends}"
      end)

    latencies = reads |> Enum.map(&elem(&1, 3)) |> Enum.sort()

    "#{length(reads)} reads, reads/sends per 30 s #{windows}, " <>
      "p50 #{percentile(latencies, 50)} ms, p99 #{percentile(latencies, 99)} ms"
  end

  defp unanswered(paced), do: Enum.count(paced, &(elem(&1, 1).body["result"] != "0x10"))
  defp at_s(nil), do: nil
  defp at_s({at, _response, _sends, _ms}), do: div(at, 1_000)

  # Each arrival is stamped in order, so a read's first attempt is its earliest arrival.
  defp counted(fleet, arrivals, action) do
    calls = :counters.new(1, [])

    responder = fn _request ->
      :counters.add(calls, 1, 1)
      :ets.insert(arrivals, {:erlang.unique_integer([:monotonic]), fleet.name})
      action.(:counters.get(calls, 1))
    end

    Fleet.script(fleet, "eth_getBalance", [], {:respond, responder})
  end

  defp first_attempt(tenant, fleets, arrivals, strategy) do
    :ets.delete_all_objects(arrivals)
    {response, sends, ms} = timed(tenant, fleets, @balance, strategy)

    first =
      case :ets.first(arrivals) do
        :"$end_of_table" -> nil
        key -> :ets.lookup_element(arrivals, key, 2)
      end

    {response, sends, ms, first}
  end

  defp report(label, fleets, reads, tenant) do
    firsts = Enum.frequencies(Enum.map(reads, &elem(&1, 3)))
    latencies = reads |> Enum.map(&elem(&1, 2)) |> Enum.sort()
    shares = Enum.map_join(fleets, ", ", &"#{short(&1)} #{Map.get(firsts, &1.name, 0)}")

    IO.puts(
      "matrix #{label}: #{length(reads)} reads, first attempts #{shares}, " <>
        "p50 #{percentile(latencies, 50)} ms, p99 #{percentile(latencies, 99)} ms, " <>
        "#{Enum.sum(Enum.map(reads, &length(elem(&1, 1))))} sends"
    )

    for fleet <- fleets,
        do: IO.puts("matrix #{label}: #{short(fleet)} #{evidence(tenant, fleet)}")

    Enum.count(reads, fn {response, _, _, _} -> response.body["result"] != "0x10" end)
  end

  defp percentile(sorted, p), do: Enum.at(sorted, div(length(sorted) * p + 99, 100) - 1)
  defp short(fleet), do: fleet.name |> String.split("-") |> Enum.drop(-1) |> Enum.join("-")

  # No public surface reports a route's routing evidence, so this diagnostic reads the
  # projection; nothing asserts on it, and a failed read prints instead of failing the test.
  defp evidence(tenant, fleet) do
    instance = instance(tenant, fleet)
    workload = Workload.encode(Workload.for_request(:client, "eth_getBalance"))
    scope = AttemptProjection.scope_state(tenant.profile, 31_337)

    case AttemptProjection.route_state(scope, instance, :http, workload) do
      %{} = row ->
        "mean #{inspect(row.mean_latency_ms)} ms, " <>
          "success mean #{inspect(Map.get(row, :success_latency_ms))} ms, " <>
          "#{row.consecutive_failures} failures in a row, #{row.total_failures} failures"

      nil ->
        "evidence unavailable: no visible route row"
    end
  rescue
    error -> "evidence unavailable: #{Exception.message(error)}"
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end

  # Every upstream observes heads, so a read at the moving head has the round lags its side
  # request is checked against.
  defp with_fleets(names, fun, opts \\ fn _fleets -> [] end) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = Enum.map(names, &Fleet.start!(self(), "#{&1}-#{unique}"))

    try do
      opts = opts.(fleets)
      given = Keyword.get(opts, :providers, %{})
      observing = &Map.merge(%{"background_observations" => true}, Map.get(given, &1, %{}))
      providers = Map.new(fleets, &{&1.name, observing.(&1.name)})
      tenant = Tenant.open!(fleets, Keyword.put(opts, :providers, providers))

      try do
        fun.(fleets, tenant)
      after
        release_holds(fleets)
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp hex(n), do: "0x" <> Integer.to_string(n, 16)
  defp now, do: System.monotonic_time(:millisecond)
end
