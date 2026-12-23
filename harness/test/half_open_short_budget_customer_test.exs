defmodule Lasso.Harness.HalfOpenShortBudgetCustomerTest do
  @moduledoc """
  A profile's only upstream fails until its circuit opens, then answers every request after
  400 ms. One customer reads balances 50 times a second under a 150 ms budget, so each of its
  attempts times out; another reads nonces under the default 2 s budget, once every 100 ms until
  one is answered. The test measures how long the second customer waits to be served.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-5"]
  @moduletag timeout: 180_000

  @slow_ms 400
  @short_budget_ms 150
  @short_interval_ms 20
  @normal_interval_ms 100
  @deadline_ms 60_000

  test "a normal customer on a held upstream is served beside a non-stop short-budget one" do
    previous = Application.get_env(:lasso, :method_timeouts)
    timeouts = Map.put(previous || %{}, "eth_getBalance", @short_budget_ms)
    Application.put_env(:lasso, :method_timeouts, timeouts)
    fleet = Fleet.start!(self(), "slow-#{Lasso.Test.Harness.Unique.integer()}")

    try do
      tenant = Tenant.open!([fleet])

      try do
        measure(tenant, fleet)
      after
        Tenant.close!(tenant)
      end
    after
      if previous,
        do: Application.put_env(:lasso, :method_timeouts, previous),
        else: Application.delete_env(:lasso, :method_timeouts)

      Fleet.stop(fleet)
    end
  end

  defp measure(tenant, fleet) do
    instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, fleet.name)
    credentials = Tenant.credentials(tenant)
    opened = Settle.listen([:lasso, :circuit_breaker, :open])
    closed = Settle.listen([:lasso, :circuit_breaker, :close])

    Fleet.script(fleet, "eth_getBalance", [], {:status, 500, [], "upstream down"})
    assert open_circuit(credentials, opened, instance, now() + 30_000)

    Fleet.script(fleet, "eth_getBalance", [], :default)
    Fleet.pace(fleet, @slow_ms)
    started = now()
    deadline = started + @deadline_ms

    normal = Task.async(fn -> serve(credentials, deadline, 0) end)
    short = load(credentials, normal, deadline)
    served = Task.await(normal, @deadline_ms + 10_000)
    short_reads = Task.await_many(short.tasks, 30_000)

    served_ms = if served, do: served.at - started
    timeouts = Enum.count(short_reads, &timeout?/1)
    reopens = count(opened, instance, &(&1[:from_state] == :half_open))
    closes = count(closed, instance, fn _ -> true end)

    IO.puts(
      "half-open short-budget customer: served_after_ms=#{served_ms || "never"} " <>
        "normal_attempts=#{if served, do: served.attempts} short_reads=#{length(short_reads)} " <>
        "short_timeouts=#{timeouts} reopens=#{reopens} closes=#{closes}"
    )

    assert served, "the normal customer was not served within #{@deadline_ms} ms"
    assert timeouts > 0
  end

  defp open_circuit(credentials, opened, instance, deadline) do
    cond do
      count(opened, instance, fn _ -> true end) > 0 ->
        true

      now() >= deadline ->
        false

      true ->
        Rpc.call(credentials, "eth_getBalance", [address(0), "latest"])
        open_circuit(credentials, opened, instance, deadline)
    end
  end

  # Normal-budget nonce reads, one every 100 ms, until one is answered or the deadline passes.
  defp serve(credentials, deadline, attempts) do
    response =
      Rpc.call(credentials, "eth_getTransactionCount", [address(attempts), "latest"],
        receive_timeout: 15_000
      )

    cond do
      Map.has_key?(response.body, "result") ->
        %{at: now(), attempts: attempts + 1}

      now() >= deadline ->
        nil

      true ->
        Process.sleep(@normal_interval_ms)
        serve(credentials, deadline, attempts + 1)
    end
  end

  # One short-budget balance read every 20 ms until the normal customer is done.
  defp load(credentials, normal, deadline, tasks \\ [], n \\ 0) do
    if Process.alive?(normal.pid) and now() < deadline do
      task = Task.async(fn -> short_read(credentials, n + 1) end)
      Process.sleep(@short_interval_ms)
      flush_fleet_reports()
      load(credentials, normal, deadline, [task | tasks], n + 1)
    else
      %{tasks: tasks}
    end
  end

  defp short_read(credentials, n),
    do: Rpc.call(credentials, "eth_getBalance", [address(n), "latest"], receive_timeout: 15_000)

  defp flush_fleet_reports do
    receive do
      {:fleet, _pid, _report} -> flush_fleet_reports()
    after
      0 -> :ok
    end
  end

  defp timeout?(%{body: %{"error" => %{"code" => -32_007}}}), do: true
  defp timeout?(_response), do: false

  defp count(%{id: ref} = listener, instance, keep?, n \\ 0) do
    receive do
      {:surface, ^ref, _event, _measurements, %{instance_id: ^instance, transport: :http} = m} ->
        count(listener, instance, keep?, if(keep?.(m), do: n + 1, else: n))
    after
      0 -> n
    end
  end

  defp address(n), do: "0x" <> String.pad_leading(Integer.to_string(n, 16), 40, "0")

  defp now, do: System.monotonic_time(:millisecond)
end
