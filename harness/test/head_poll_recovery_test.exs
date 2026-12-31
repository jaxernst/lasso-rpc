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

  test "a head poll closes a half-open circuit and the recovered provider serves reads again" do
    world(true, fn tenant, [down, healthy] = fleets, signals ->
      # The first head poll the recovering provider receives gets no answer until the release.
      # Every later one fails, so only the first can close the circuit.
      poll = make_ref()
      recover(tenant, fleets, signals, [{:hold, poll}], @unavailable)

      {polled?, reads} = read_until(tenant, fleets, 10, fn _reads -> held?(down, poll) end)
      assert polled?, "no head poll reached the down provider; #{report(reads, down)}"

      refute event?(signals.closed, signals.instance),
             "the circuit closed before a head poll was answered; #{report(reads, down)}"

      assert Enum.all?(reads, &(&1 == {"0x20", [healthy.name]})),
             "a read reached the down provider before a head poll was answered; " <>
               report(reads, down)

      assert :ok = Fleet.release(down, poll, @recovered_head)

      {served?, reads} =
        read_until(tenant, fleets, 10, &(List.first(&1) == {"0x30", [down.name]}))

      assert served?, "the down provider did not serve again; #{report(reads, down)}"
    end)
  end

  test "with head polls off, a half-open circuit beside a healthy peer stays half-open" do
    world(false, fn tenant, [down, healthy] = fleets, signals ->
      recover(tenant, fleets, signals, [], @recovered_head)
      received = wire(down)
      Settle.event(signals.half_open, signals.match, 5_000)

      {_done?, reads} = read_until(tenant, fleets, 5, fn _reads -> false end)

      assert reads != []
      assert Enum.all?(reads, &(&1 == {"0x20", [healthy.name]})), report(reads, down)

      # An attempt would reach the provider, and its outcome would close or reopen the circuit.
      assert wire(down) == received, report(reads, down)

      for {name, signal} <- Map.take(signals, [:opened, :half_open, :closed]) do
        refute event?(signal, signals.instance), "#{name} fired; #{report(reads, down)}"
      end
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
          instance: instance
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
  # every read again. Its head polls get `polls` in order, then `later_polls` every time.
  defp recover(tenant, [down, healthy] = fleets, signals, polls, later_polls) do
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
    Fleet.script(down, "eth_blockNumber", polls, later_polls)
  end

  # Keeps reading until `done?` accepts the reads so far, newest first, or the head intervals
  # pass. Returns whether it did, with each read's result and the fleets it reached.
  defp read_until(tenant, fleets, intervals, done?) do
    deadline = System.monotonic_time(:millisecond) + intervals * @interval_ms
    read_until(tenant, fleets, deadline, done?, [])
  end

  defp read_until(tenant, fleets, deadline, done?, reads) do
    cond do
      done?.(reads) ->
        {true, reads}

      System.monotonic_time(:millisecond) >= deadline ->
        {false, reads}

      true ->
        read = read(tenant, fleets)
        Process.sleep(50)
        read_until(tenant, fleets, deadline, done?, [read | reads])
    end
  end

  defp held?(%{pid: pid}, token) do
    receive do
      {:fleet, ^pid, %{action: {:hold, ^token}}} -> true
    after
      0 -> false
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

  # The reads and head polls the provider received; identity probes don't use the circuit.
  defp wire(fleet) do
    for %{request: %{"method" => method}, action: action} <- Fleet.drain(fleet),
        method in ["eth_getBalance", "eth_blockNumber"],
        do: {method, elem(action, 0)}
  end

  defp report(reads, down),
    do: "reads: #{inspect(Enum.frequencies(reads))}; down received: #{inspect(wire(down))}"
end
