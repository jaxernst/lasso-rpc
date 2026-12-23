defmodule Lasso.Harness.HalfOpenHangCost do
  @moduledoc """
  Drives 50 balance reads a second at a profile whose first upstream accepts every request and
  never answers, its probes and head polls included, and measures, from the moment its circuit
  first opens, how many callers wait out an attempt on it, how long they wait, and how everyone
  else fares.
  """
  import ExUnit.Assertions
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @interval_ms 20
  @window_ms 45_000

  def measure(peer?, budget_ms) do
    unique = Lasso.Test.Harness.Unique.integer()
    hung = Fleet.start!(self(), "hung-#{unique}")
    fleets = if peer?, do: [hung, Fleet.start!(self(), "peer-#{unique}")], else: [hung]
    previous = Application.get_env(:lasso, :method_timeouts)
    timeouts = Map.put(previous || %{}, "eth_getBalance", budget_ms)
    Application.put_env(:lasso, :method_timeouts, timeouts)

    try do
      tenant = Tenant.open!(fleets)

      try do
        run(tenant, hung, peer?, budget_ms)
      after
        release_holds(fleets)
        Tenant.close!(tenant)
      end
    after
      if previous,
        do: Application.put_env(:lasso, :method_timeouts, previous),
        else: Application.delete_env(:lasso, :method_timeouts)

      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  defp run(tenant, hung, peer?, budget_ms) do
    for method <- ["eth_getBalance", "eth_chainId", "eth_blockNumber"],
        do: Fleet.script(hung, method, [], {:respond, fn _ -> {:hold, make_ref()} end})

    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, hung.name)
    opened = Settle.listen([:lasso, :circuit_breaker, :open])
    credentials = Tenant.credentials(tenant)

    warmup = load(credentials, fn -> opened?(opened, instance) end, now() + 60_000)
    assert opened?(warmup), "the hung upstream's circuit never opened"
    held_before = held_reads(hung)
    window = load(credentials, fn -> false end, now() + @window_ms)
    reads = Task.await_many(window.tasks, 30_000)
    Task.await_many(warmup.tasks, 30_000)
    waiting = held_reads(hung) - held_before

    reopens = reopens(opened, instance)

    {others, waiters} =
      reads |> Enum.sort_by(& &1.ms) |> Enum.split(max(length(reads) - waiting, 0))

    waited_ms = Enum.map(waiters, & &1.ms)
    waited_max = Enum.max(waited_ms, fn -> nil end)
    refused = Enum.count(others, &(not Map.has_key?(&1.body, "result")))
    p50 = others |> Enum.map(& &1.ms) |> percentile(50)
    per_minute = Float.round(waiting * 60_000 / @window_ms, 1)

    IO.puts(
      "half-open hang cost: peer=#{peer?} budget_ms=#{budget_ms} reads=#{length(reads)} " <>
        "waiting_per_min=#{per_minute} others=#{length(others)} " <>
        "others_refused=#{refused} others_p50_ms=#{p50} " <>
        "waited_p50_ms=#{percentile(waited_ms, 50)} waited_max_ms=#{waited_max} " <>
        "reopens_by_request=#{reopens.request} reopens_by_probe=#{reopens.probe}"
    )

    %{
      reads: reads,
      waiting: waiting,
      others: others,
      refused: refused,
      p50: p50,
      reopens: reopens,
      window_ms: @window_ms
    }
  end

  # One read every 20 ms until `stop?` holds or the deadline passes.
  defp load(credentials, stop?, deadline, tasks \\ [], n \\ 0) do
    cond do
      stop?.() ->
        %{tasks: tasks, opened?: true}

      now() >= deadline ->
        %{tasks: tasks, opened?: false}

      true ->
        task = Task.async(fn -> read(credentials, n) end)
        Process.sleep(@interval_ms)
        flush_fleet_reports()
        load(credentials, stop?, deadline, [task | tasks], n + 1)
    end
  end

  # Each fixture reports every request to its owner; the ledger in `Fleet.drain/1` is enough.
  defp flush_fleet_reports do
    receive do
      {:fleet, _pid, _report} -> flush_fleet_reports()
    after
      0 -> :ok
    end
  end

  defp held_reads(fleet) do
    Enum.count(Fleet.drain(fleet), fn call ->
      match?(%{action: {:hold, _}, request: %{"method" => "eth_getBalance"}}, call)
    end)
  end

  defp opened?(%{opened?: opened?}), do: opened?

  defp opened?(%{id: ref}, instance) do
    receive do
      {:surface, ^ref, _event, _measurements, %{instance_id: ^instance, transport: :http}} -> true
    after
      0 -> false
    end
  end

  defp reopens(%{id: ref} = opened, instance, counts \\ %{request: 0, probe: 0}) do
    receive do
      {:surface, ^ref, _event, _measurements,
       %{instance_id: ^instance, transport: :http, from_state: :half_open} = metadata} ->
        key = if metadata.reason == :manual_open, do: :probe, else: :request
        reopens(opened, instance, Map.update!(counts, key, &(&1 + 1)))
    after
      0 -> counts
    end
  end

  defp read(credentials, n) do
    started = now()

    params = ["0x" <> Integer.to_string(n, 16), "latest"]
    response = Rpc.call(credentials, "eth_getBalance", params, receive_timeout: 15_000)

    %{ms: now() - started, body: response.body}
  end

  defp percentile([], _p), do: nil

  defp percentile(values, p) do
    sorted = Enum.sort(values)
    Enum.at(sorted, min(length(sorted) - 1, div(length(sorted) * p, 100)))
  end

  defp release_holds(fleets) do
    for fleet <- fleets,
        %{action: {:hold, token}} <- Fleet.drain(fleet),
        do: Fleet.release(fleet, token, {:answer, "0x0"})
  end

  defp now, do: System.monotonic_time(:millisecond)
end

defmodule Lasso.Harness.HalfOpenHangAloneTest do
  use ExUnit.Case, async: false
  alias Lasso.Harness.HalfOpenHangCost
  @moduletag :harness
  @moduletag feature: ["core-failover-5"]
  @moduletag timeout: 180_000

  test "with no peer, one caller at a time waits on a hung upstream at a 3 s budget" do
    result = HalfOpenHangCost.measure(false, 3_000)

    # The half-open lease admits one attempt at a time, so at most one caller per budget waits.
    assert result.waiting <= div(result.window_ms, 3_000) + 2
    assert result.p50 < 250
    assert result.reopens.request + result.reopens.probe >= 1
  end

  test "with no peer, callers on a hung upstream at a 150 ms budget are measured" do
    result = HalfOpenHangCost.measure(false, 150)
    assert result.reads != []
    assert result.reopens.request + result.reopens.probe >= 1
  end
end

defmodule Lasso.Harness.HalfOpenHangBesidePeerTest do
  use ExUnit.Case, async: false
  alias Lasso.Harness.HalfOpenHangCost
  @moduletag :harness
  @moduletag feature: ["core-failover-5"]
  @moduletag timeout: 180_000

  test "beside a healthy peer, a hung upstream costs callers nothing at a 3 s budget" do
    result = HalfOpenHangCost.measure(true, 3_000)

    assert result.waiting <= div(result.window_ms, 3_000) + 2
    assert result.refused == 0
    assert result.p50 < 250
  end

  test "beside a healthy peer, callers at a 150 ms budget are measured" do
    result = HalfOpenHangCost.measure(true, 150)
    assert result.reads != []
  end
end
