defmodule Lasso.Harness.HeadPollRecoveryTest do
  @moduledoc """
  A provider whose circuit opened ranks behind a closed, healthy peer once the circuit is
  half-open, so client reads do not reach it and cannot close the circuit. A head poll that
  finds the circuit half-open closes it, so the recovered provider returns to service at its
  next head poll. Without head polls it stays out of service while the peer stays healthy.
  """
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-failover-4"]
  @moduletag timeout: 60_000

  @interval_ms 1_000
  @chain %{"monitoring" => %{"http_heads_interval_ms" => @interval_ms}}
  @unavailable {:status, 503, [], "<html>Service Unavailable</html>"}
  @recovered_read {:answer, "0x30"}
  @recovered_head {:answer, "0x3e9"}

  test "a head poll closes a half-open circuit and the recovered provider serves the next read" do
    world(true, fn tenant, [down, _healthy] = fleets, signals ->
      recovered_at = recover(tenant, fleets, signals)

      {outcome, reads} =
        read_until_closed(tenant, fleets, signals, recovered_at + 10 * @interval_ms)

      received = Fleet.drain(down)

      report =
        "outcome #{inspect(outcome)}; reads: #{inspect(Enum.frequencies(reads))}; " <>
          "down received: #{inspect(wire(received))}"

      assert outcome == :closed, report

      assert Enum.any?(
               received,
               &(&1.request["method"] == "eth_blockNumber" and &1.action == @recovered_head)
             ),
             "the circuit closed before an answered head poll reached the down provider; #{report}"

      assert {"0x30", [down.name]} == read(tenant, fleets)
    end)
  end

  test "with head polls off, a half-open circuit beside a healthy peer stays half-open" do
    world(false, fn tenant, [down, healthy] = fleets, signals ->
      recover(tenant, fleets, signals)
      cursor = length(Fleet.drain(down))
      Settle.event(signals.half_open, signals.match, 5_000)

      window_ms = 5 * @interval_ms

      {outcome, reads} =
        read_until_closed(
          tenant,
          fleets,
          signals,
          System.monotonic_time(:millisecond) + window_ms
        )

      since = Fleet.drain(down) |> Enum.drop(cursor)

      report =
        "outcome #{inspect(outcome)}; reads: #{inspect(Enum.frequencies(reads))}; " <>
          "down received: #{inspect(wire(since))}"

      assert outcome == :open, report
      assert reads != []
      assert Enum.all?(reads, &(&1 == [healthy.name])), report

      refute Enum.any?(since, &(&1.request["method"] in ["eth_getBalance", "eth_blockNumber"])),
             report
    end)
  end

  defp world(head_polls?, fun) do
    unique = Lasso.Test.Harness.Unique.integer()

    [down, _healthy] =
      fleets = for name <- ["down", "healthy"], do: Fleet.start!(self(), "#{name}-#{unique}")

    try do
      tenant =
        Tenant.open!(fleets,
          chain: @chain,
          providers: %{down.name => %{"background_observations" => head_polls?}}
        )

      try do
        instance = Lasso.Providers.Catalog.lookup_instance_id(tenant.profile, 31_337, down.name)

        signals = %{
          opened: Settle.listen([:lasso, :circuit_breaker, :open]),
          half_open: Settle.listen([:lasso, :circuit_breaker, :proactive_recovery]),
          closed: Settle.listen([:lasso, :circuit_breaker, :close]),
          match: &(&1.instance_id == instance and &1.transport == :http),
          instance: instance,
          down: down.pid
        }

        fun.(tenant, fleets, signals)
      after
        Tenant.close!(tenant)
      end
    after
      Enum.each(fleets, &Fleet.stop/1)
    end
  end

  # Opens the down provider's circuit with failing reads and head polls, then lets it answer
  # every read and head poll again, and returns when it did.
  defp recover(tenant, [down, healthy] = fleets, signals) do
    Fleet.script(healthy, "eth_getBalance", [], {:answer, "0x20"})
    Fleet.script(down, "eth_getBalance", [], @unavailable)
    Fleet.script(down, "eth_blockNumber", [], @unavailable)

    opened_after =
      Enum.find(1..30, fn _ ->
        assert {"0x20", sends} = read(tenant, fleets)
        assert List.last(sends) == healthy.name
        event?(signals.opened, signals.instance)
      end)

    assert opened_after, "30 reads answered 503 without opening the circuit"

    for _ <- 1..3, do: assert({"0x20", [healthy.name]} == read(tenant, fleets))

    Fleet.script(down, "eth_getBalance", [], @recovered_read)
    Fleet.script(down, "eth_blockNumber", [], @recovered_head)
    System.monotonic_time(:millisecond)
  end

  # Keeps reading until the down provider's circuit closes, a read reaches it first, or the
  # deadline passes, and returns the fleets each read reached.
  defp read_until_closed(tenant, fleets, signals, deadline, reads \\ []) do
    outcome = closed_or_read(signals)

    cond do
      outcome != nil ->
        {outcome, Enum.reverse(reads)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:open, Enum.reverse(reads)}

      true ->
        {_result, sends} = read(tenant, fleets)
        Process.sleep(50)
        read_until_closed(tenant, fleets, signals, deadline, [sends | reads])
    end
  end

  # A read in flight as the circuit closes may be routed to the down provider just after, so
  # the order the two arrived in decides, not the read's result.
  defp closed_or_read(%{closed: %{id: ref}, instance: instance, down: down}) do
    receive do
      {:surface, ^ref, _event, _measurements, %{instance_id: ^instance, transport: :http}} ->
        :closed

      {:fleet, ^down, %{request: %{"method" => "eth_getBalance"}, action: @recovered_read}} ->
        :read_before_close
    after
      0 -> nil
    end
  end

  defp read(tenant, fleets) do
    address =
      Lasso.Test.Harness.Unique.integer() |> Integer.to_string(16) |> String.pad_leading(40, "0")

    params = ["0x" <> address, "latest"]

    {response, sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    {response.body["result"], Enum.map(sends, & &1.fleet)}
  end

  defp event?(%{id: ref}, instance) do
    receive do
      {:surface, ^ref, _event, _measurements, %{instance_id: ^instance, transport: :http}} -> true
    after
      0 -> false
    end
  end

  defp wire(reports), do: Enum.map(reports, &{&1.request["method"], elem(&1.action, 0)})
end
