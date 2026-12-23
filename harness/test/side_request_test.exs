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
        },
        providers: Map.new(fleets, &{&1.name, %{"background_observations" => true}})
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

  defp warm(tenant, fleets, read, strategy, first, count \\ 5) do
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

  defp hung, do: {:respond, fn _ -> {:hold, make_ref()} end}
  defp after_ms(ms), do: {:after, ms, {:answer, "0x10"}}

  defp matrix(label, plan, count, routes) do
    lost =
      for {strategy, runs} <- routes, run <- 1..runs do
        with_fleets(Enum.map(plan, &elem(&1, 0)), fn fleets, tenant ->
          arrivals = :ets.new(:side_request_arrivals, [:ordered_set, :public])

          for {fleet, {_name, action}} <- Enum.zip(fleets, plan),
              do: counted(fleet, arrivals, action)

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
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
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

  defp with_fleets(names, fun, opts \\ fn _fleets -> [] end) do
    unique = Lasso.Test.Harness.Unique.integer()
    fleets = Enum.map(names, &Fleet.start!(self(), "#{&1}-#{unique}"))

    try do
      tenant = Tenant.open!(fleets, opts.(fleets))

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
