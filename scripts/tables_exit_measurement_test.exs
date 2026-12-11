# Run with scripts/verify-harness scripts/tables_exit_measurement_test.exs --seed 598
# Set LASSO_COMMIT_LOAD=1 for the 60-second commit benchmark. Use the same
# script and test/support/harness/fleet.ex when replaying on the baseline.
defmodule Lasso.Harness.TablesExitMeasurementTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet.{Source, Tables}
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.{Fleet, Settle, Tenant}

  @moduletag :tables_exit_measurement
  @tag timeout: 180_000
  test "measure HTTP failures across 20 Tables exits" do
    upstream = Fleet.start!(self(), "tables-exit", record_calls?: false)
    tenant = Tenant.open!([upstream])
    original = ConfigStore.published_fleet().documents
    template = Enum.find(original, &(&1.profile_id == tenant.profile))
    [{_, chain}] = Map.to_list(template.chains)
    [provider] = chain.providers
    authority = URI.parse(tenant.rpc_url)
    origin = URI.to_string(%{authority | path: nil})
    source = make_ref()

    # Each chain has six distinct physical instance identities, all served by
    # one loopback listener. The normal request and HTTP provider paths run.
    documents =
      for {count, offset} <- [{7, 0}, {6, 7}, {6, 13}, {6, 19}] do
        profile = "tables-measure-#{offset}"

        chains =
          for n <- (offset + 1)..(offset + count), into: %{} do
            name = "measure-#{n}"

            providers =
              for i <- 1..6 do
                id = "provider-#{i}"
                %{provider | id: id, name: id, priority: i, url: "#{upstream.url}/#{n}/#{i}"}
              end

            {name,
             %{chain | chain_id: 40_000 + n, name: name, url_aliases: [], providers: providers}}
          end

        %{template | profile_id: profile, slug: profile, name: profile, chains: chains}
      end

    rpc =
      for doc <- documents, {_, config} <- doc.chains do
        Finch.build(
          :post,
          "#{origin}/rpc/profile/#{doc.slug}/priority/#{config.chain_id}",
          [{"content-type", "application/json"}],
          Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "eth_gasPrice", params: []})
        )
      end
      |> List.to_tuple()

    ready = Finch.build(:get, origin <> "/api/ready")

    try do
      assert :ok = Source.push({source, 1, documents}, 30_000)
      snapshot = Catalog.snapshot()
      assert map_size(snapshot.fleet.profiles) == 4
      assert map_size(snapshot.routing_plans) == 25
      assert length(Catalog.routing_control_routes()) == 150

      for request <- Tuple.to_list(rpc) ++ [ready] do
        Settle.await("warm measurement route", fn ->
          case outcome(request) do
            {200, :ok} -> {:ok, :ready}
            _ -> nil
          end
        end)
      end

      if System.get_env("LASSO_COMMIT_LOAD") == "1" do
        measure_commits(source, documents, rpc, upstream)
      else
        IO.puts("shape: profiles=4 chains=25 providers=150 rpc_workers=8 readiness_workers=2")

        IO.puts(
          "trial,pid,rpc_requests,rpc_failures,rpc_404,rpc_first_200_us,ready_requests,ready_failures,ready_503,ready_first_200_us"
        )

        for n <- 1..20 do
          measure(n, rpc, ready, n == 20)
        end
      end
    after
      Source.push({source, 100, original}, 30_000)
      Tenant.close!(tenant)
      Fleet.stop(upstream)
    end
  end

  defp measure_commits(source, documents, rpc, upstream) do
    watch = :ets.new(:commit_request_heaps, [:public, :set])

    timings =
      :ets.new(:commit_request_timings, [:duplicate_bag, :public, write_concurrency: true])

    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:phoenix, :router_dispatch, :start], &__MODULE__.track/4, watch)

    :ok =
      :telemetry.attach(
        {handler, :stop},
        [:phoenix, :router_dispatch, :stop],
        &__MODULE__.track/4,
        watch
      )

    start = System.monotonic_time(:millisecond) + 500
    until = System.convert_time_unit(start + 60_000, :millisecond, :native)
    slow = elem(rpc, 0)

    slow = %{
      slow
      | body:
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: 2,
            method: "eth_getBalance",
            params: ["0x" <> String.duplicate("00", 20), "latest"]
          })
    }

    clients =
      for i <- 0..7 do
        Task.async(fn ->
          Process.sleep(max(start - System.monotonic_time(:millisecond), 0))
          sample_latency(rpc, i, until, timings)
        end)
      end

    try do
      heaps =
        for i <- 0..59 do
          at = start + 1_000 * i
          Process.sleep(max(at - 120 - System.monotonic_time(:millisecond), 0))
          tokens = for _ <- 1..2, do: make_ref()

          Fleet.script(
            upstream,
            "eth_getBalance",
            Enum.map(tokens, &{:hold, &1}),
            {:answer, "0x10"}
          )

          slow_clients = for _ <- tokens, do: Task.async(fn -> outcome(slow) end)

          for token <- tokens do
            assert_receive {:fleet, _, %{action: {:hold, ^token}}}, 1_000
          end

          Process.sleep(max(at - System.monotonic_time(:millisecond), 0))
          baseline = Process.list() |> Map.new(&{&1, heap_words(&1)})
          active = :ets.tab2list(watch) |> Map.new()
          assert map_size(active) >= 2
          sampler = Task.async(fn -> sample_heaps(watch, baseline, active, {0, 0}) end)
          assert :ok = Source.push({source, i + 2, documents})
          Process.sleep(50)
          send(sampler.pid, :done)
          heaps = Task.await(sampler)
          for token <- tokens, do: Fleet.release(upstream, token, {:answer, "0x10"})
          assert [{200, :ok}, {200, :ok}] = Task.await_many(slow_clients)
          heaps
        end

      Task.await_many(clients, 5_000)
      rows = :ets.tab2list(timings)
      failures = Enum.count(rows, fn {_, success?} -> not success? end)

      latency =
        rows
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      percentile = fn p -> Enum.at(latency, ceil(length(latency) * p) - 1) end

      IO.inspect(
        %{
          requests: length(rows),
          failed: failures,
          p50_us: percentile.(0.5),
          p99_us: percentile.(0.99),
          max_us: List.last(latency),
          max_request_heap_growth_words: heaps |> Enum.map(&elem(&1, 0)) |> Enum.max(),
          max_total_heap_growth_words: heaps |> Enum.map(&elem(&1, 1)) |> Enum.max()
        },
        label: "commit-load"
      )
    after
      :telemetry.detach(handler)
      :telemetry.detach({handler, :stop})
    end
  end

  defp sample_latency(rpc, index, until, timings) do
    started = System.monotonic_time()

    if started < until do
      result = outcome(elem(rpc, rem(index, tuple_size(rpc))))
      elapsed = System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)
      :ets.insert(timings, {elapsed, result == {200, :ok}})
      Process.sleep(1)
      sample_latency(rpc, index + 1, until, timings)
    end
  end

  def track([:phoenix, :router_dispatch, phase], _, %{conn: %{request_path: "/rpc/" <> _}}, watch) do
    case phase do
      :start -> :ets.insert(watch, {self(), heap_words(self())})
      :stop -> :ets.delete(watch, self())
    end
  end

  def track(_, _, _, _), do: :ok

  defp sample_heaps(watch, baseline, active, {request_peak, total_peak}) do
    receive do
      :done -> {request_peak, total_peak}
    after
      0 ->
        {request_growth, total_growth} =
          Process.list()
          |> Enum.reduce({0, -Enum.sum(Map.values(baseline))}, fn pid, {request, total} ->
            heap = heap_words(pid)

            case Map.fetch(active, pid) do
              {:ok, initial} ->
                {max(request, heap - max(initial, Map.get(baseline, pid, 0))), total + heap}

              :error ->
                initial =
                  case :ets.lookup(watch, pid) do
                    [{^pid, words}] -> words
                    [] -> heap
                  end

                {max(request, heap - initial), total + heap}
            end
          end)

        Process.sleep(2)

        sample_heaps(
          watch,
          baseline,
          active,
          {max(request_peak, request_growth), max(total_peak, total_growth)}
        )
    end
  end

  defp heap_words(pid) do
    case Process.info(pid, :total_heap_size) do
      {:total_heap_size, words} -> words
      nil -> 0
    end
  end

  defp measure(n, rpc, ready, last?) do
    # Leave a full supervision restart window between faults so this
    # measures isolated owner exits, even if another child also restarts.
    started = System.monotonic_time(:millisecond)
    until = System.monotonic_time() + System.convert_time_unit(1_600, :millisecond, :native)

    workers =
      for i <- 0..9 do
        Task.async(fn ->
          if i < 8 do
            sample(fn j -> elem(rpc, rem(j, tuple_size(rpc))) end, i, until, [])
          else
            sample(fn _ -> ready end, i, until, [])
          end
        end)
      end

    Process.sleep(100)
    owner = Process.whereis(Tables)
    1 = :erlang.trace(owner, true, [:procs, :monotonic_timestamp])
    Process.exit(owner, :kill)

    exit_time =
      receive do
        {:trace_ts, ^owner, :exit, :killed, time} -> time
      after
        2_000 -> flunk("did not observe Tables exit")
      end

    {rpc_rows, ready_rows} = workers |> Task.await_many(5_000) |> Enum.split(8)
    rpc_stats = stats(List.flatten(rpc_rows), exit_time, 404)
    ready_stats = stats(List.flatten(ready_rows), exit_time, 503)
    IO.puts(Enum.join([n, inspect(owner)] ++ rpc_stats ++ ready_stats, ","))

    unless last? do
      Process.sleep(max(started + 5_200 - System.monotonic_time(:millisecond), 0))
    end
  end

  defp sample(request, index, until, rows) do
    started = System.monotonic_time()

    if started < until do
      result = outcome(request.(index))
      finished = System.monotonic_time()
      Process.sleep(1)
      sample(request, index + 1, until, [{started, finished, result} | rows])
    else
      rows
    end
  end

  defp outcome(request) do
    case Finch.request(request, Lasso.Finch, receive_timeout: 2_000) do
      {:ok, %{status: status, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"result" => "0x10"}} -> {status, :ok}
          {:ok, %{"status" => "ready"}} -> {status, :ok}
          _ -> {status, body}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp stats(rows, exit_time, failure_status) do
    assert Enum.any?(rows, fn {_, finished, result} ->
             finished < exit_time and result == {200, :ok}
           end)

    first_200 =
      rows
      |> Enum.flat_map(fn
        {started, finished, {200, :ok}} when started >= exit_time -> [finished]
        _ -> []
      end)
      |> Enum.min(fn ->
        flunk(
          "no successful response started after exit, offset range and outcomes: #{inspect(sample_summary(rows, exit_time))}"
        )
      end)

    # Count every failed response in the trial, including calls already in
    # flight at the instant of exit. A 200 JSON-RPC error is also a failure.
    failures = Enum.reject(rows, fn {_, _, result} -> result == {200, :ok} end)
    status_count = Enum.count(failures, fn {_, _, {status, _}} -> status == failure_status end)

    for {{status, body}, count} <- Enum.frequencies_by(failures, &elem(&1, 2)),
        status != failure_status do
      IO.puts("other failure: #{inspect({status, body, count})}")
    end

    [
      length(rows),
      length(failures),
      status_count,
      System.convert_time_unit(first_200 - exit_time, :native, :microsecond)
    ]
  end

  defp sample_summary(rows, exit_time) do
    offsets =
      Enum.map(rows, fn {started, _, _} ->
        System.convert_time_unit(started - exit_time, :native, :microsecond)
      end)

    {Enum.min_max(offsets), Enum.frequencies_by(rows, fn {_, _, {status, _}} -> status end),
     Catalog.ready?()}
  end
end
