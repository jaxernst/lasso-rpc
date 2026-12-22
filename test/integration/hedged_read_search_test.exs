defmodule Lasso.Integration.HedgedReadSearchTest do
  @moduledoc """
  A seeded random search of hedged reads against the same reads sent serially, through the
  runner, the candidate cursor, the request budget and the dispatch capacity gate.

  Each case draws a fleet of two to four mock providers. Each answers, fails, finds the block
  missing, gets the block during the read, or answers slowly, and its dispatch capacity may
  deny sends until a time in the read or throughout it. The read goes out once as a client read,
  which hedges, and once as a system read, which walks serially, each on a fresh chain.

  A case fails when the serial read answers and the hedged read does not, twice in a row,
  unless the fleet has three or more providers and the loss is a known limit. The timing limit:
  the hedged read was denied a provider with no call in flight, the serial read sent to that
  provider after its denials cleared, and the serial answer came from it or from a provider
  after it. The block-arrival limit: the serial answer came from a provider the hedged read
  asked, which reported the block missing, and the block reached it after that call. With two
  providers a single loss fails. `HEDGE_HTTP_SEARCH_CASES` and `HEDGE_SEARCH_SEED` set the
  number of cases and the first seed.
  """
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.{ChainHelper, MockProviderBehavior}

  @balance ["0x0000000000000000000000000000000000000001", "latest"]
  @delays [60, 430, 870]
  @clears [310, 680, 1_130, 1_590, :always]
  @arrivals [290, 720, 1_170]
  @slow 1_500
  @behaviours [answer: 2, fail: 3, missing: 2, catchup: 1, slow: 1]
  @tally %{lost: [], timing: 0, arrival: 0, gained: 0, unsteady: 0}

  # Denies a provider's dispatches until the time `deny_until/3` sets, noting each denial.
  defmodule DeniesUntil do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        {until, observer} ->
          now = System.monotonic_time(:millisecond)

          if now < until do
            send(observer, {:denied, provider_id, now})
            {:deny, 100, :test_capacity}
          else
            {:ok, nil}
          end

        nil ->
          {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  setup do
    original = Application.get_env(:lasso, :provider_capacity)
    Application.put_env(:lasso, :provider_capacity, DeniesUntil)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :provider_capacity, original),
        else: Application.delete_env(:lasso, :provider_capacity)
    end)
  end

  @tag timeout: :infinity
  test "a hedged read loses no answer the serial read gets" do
    first = env_integer("HEDGE_SEARCH_SEED", 1)
    seeds = first..(first + env_integer("HEDGE_HTTP_SEARCH_CASES", 12) - 1)

    tally =
      Enum.reduce(seeds, @tally, fn seed, tally -> tally(search(seed), tally) end)

    IO.puts(
      "hedged read search over HTTP, seeds #{seeds.first}..#{seeds.last}: " <>
        "#{length(tally.lost)} lost, #{tally.timing} excused as timing, " <>
        "#{tally.arrival} excused as block arrival, #{tally.gained} gained, " <>
        "#{tally.unsteady} lost once and not again"
    )

    assert tally.lost == [], Enum.map_join(tally.lost, "\n", &inspect(&1, limit: :infinity))
  end

  # The first provider fails at 400 ms, the second answers at once but its circuit is open with
  # a 500 ms recovery, and the third fails at 700 ms. The hedge waits at the open circuit; when
  # the first attempt fails, nothing is in flight and the circuit is still open, so the walk
  # drops it and is never sent to it, as the serial read is.
  test "a hedged read gives the serial read's outcome when a circuit opens before the hedge" do
    original = Application.get_env(:lasso, :circuit_breaker)
    Application.put_env(:lasso, :circuit_breaker, recovery_timeout: 500)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :circuit_breaker, original),
        else: Application.delete_env(:lasso, :circuit_breaker)
    end)

    fleet = [
      %{behaviour: {:fail, 400}, denied_until: nil},
      %{behaviour: {:answer, 0}, denied_until: nil, open: true},
      %{behaviour: {:fail, 700}, denied_until: nil}
    ]

    serial = read(0, fleet, :system)
    hedged = read(0, fleet, :client)

    assert serial.answered == nil
    assert hedged.answered == serial.answered
    assert Enum.map(serial.calls, &elem(&1, 0)) == [0, 2]
    assert Enum.map(hedged.calls, &elem(&1, 0)) == [0, 2]
  end

  defp search(seed) do
    :rand.seed(:exsss, {seed, 13, 17})
    fleet = fleet()

    case compare(seed, fleet) do
      {:lost, limit} when limit in [:timing, :arrival] ->
        limit

      {:lost, false} when length(fleet) < 3 ->
        {:lost, %{seed: seed, fleet: fleet}}

      {:lost, false} ->
        if compare(seed, fleet) == {:lost, false},
          do: {:lost, %{seed: seed, fleet: fleet}},
          else: :unsteady

      outcome ->
        outcome
    end
  end

  defp tally({:lost, example}, tally), do: %{tally | lost: tally.lost ++ [example]}
  defp tally(:timing, tally), do: %{tally | timing: tally.timing + 1}
  defp tally(:arrival, tally), do: %{tally | arrival: tally.arrival + 1}
  defp tally(:unsteady, tally), do: %{tally | unsteady: tally.unsteady + 1}
  defp tally(:gained, tally), do: %{tally | gained: tally.gained + 1}
  defp tally(:same, tally), do: tally

  defp compare(seed, fleet) do
    serial = read(seed, fleet, :system)
    hedged = read(seed, fleet, :client)

    case {serial.answered, hedged.answered} do
      {answered, nil} when answered != nil -> {:lost, limit(fleet, serial, hedged)}
      {nil, answered} when answered != nil -> :gained
      _same -> :same
    end
  end

  defp limit(fleet, serial, hedged) do
    cond do
      length(fleet) < 3 -> false
      timing?(fleet, serial, hedged) -> :timing
      arrival?(fleet, serial, hedged) -> :arrival
      true -> false
    end
  end

  # The block-arrival limit: the serial answer came from a provider catching up, which reported
  # the block missing to a call from the hedged read because the block reached it after that.
  defp arrival?(fleet, %{answered: answered}, hedged) when is_integer(answered) do
    match?(%{behaviour: {{:catchup, _}, _}}, Enum.at(fleet, answered)) and
      Enum.any?(hedged.calls, &match?({^answered, _, _, false}, &1))
  end

  defp arrival?(_fleet, _serial, _hedged), do: false

  # The timing limit: a provider the hedged read was denied with no call in flight, which the
  # serial read sent to, at or before the provider whose answer it served.
  defp timing?(fleet, serial, hedged) do
    serial_calls = Enum.map(serial.calls, &elem(&1, 0))
    answered = Enum.find_index(serial_calls, &(&1 == serial.answered)) || -1

    Enum.any?(0..(length(fleet) - 1), fn index ->
      called = Enum.find_index(serial_calls, &(&1 == index))

      called != nil and called <= answered and
        Enum.any?(hedged.denied, fn {denied, at} -> denied == index and idle?(hedged, at) end)
    end)
  end

  defp idle?(run, at),
    do: not Enum.any?(run.calls, fn {_, started, ended, _} -> started <= at and at < ended end)

  defp read(seed, fleet, origin) do
    chain = 1_000_000_000 + System.unique_integer([:positive, :monotonic])
    tag = "search-#{seed}-#{origin}-#{System.unique_integer([:positive])}"
    started = :atomics.new(1, signed: true)
    observer = self()

    specs =
      fleet
      |> Enum.with_index()
      |> Enum.map(fn {provider, index} ->
        %{
          id: "#{tag}-#{index}",
          priority: 10 * (index + 1),
          behavior: behaviour(provider, {tag, index}, started, observer)
        }
      end)

    setup_providers(specs, chain: chain)

    for {%{open: true}, index} <- Enum.with_index(fleet) do
      instance = Catalog.lookup_instance_id("public", chain, "#{tag}-#{index}")
      CircuitBreaker.open({instance, :http})
      assert CircuitBreaker.get_state({instance, :http}).state == :open
    end

    now = System.monotonic_time(:millisecond)
    :atomics.put(started, 1, now)

    for {%{denied_until: until}, index} <- Enum.with_index(fleet), until != nil do
      until = if until == :always, do: now + 60_000, else: now + until
      :persistent_term.put({DeniesUntil, "#{tag}-#{index}"}, {until, observer})
    end

    options = %RequestOptions{
      profile: "public",
      strategy: :priority,
      timeout_ms: 8_000,
      request_origin: origin
    }

    result = RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, options)
    run = observe(tag, now, %{calls: [], denied: []})

    for index <- 0..(length(fleet) - 1),
        do: :persistent_term.erase({DeniesUntil, "#{tag}-#{index}"})

    ChainHelper.remove_chain("public", chain)

    answered =
      if match?({:ok, _, _}, result),
        do: Enum.find_value(run.calls, :unknown, fn {index, _, _, ok?} -> if ok?, do: index end)

    %{calls: run.calls, denied: run.denied, answered: answered}
  end

  # Collects the read's calls in the order they started and its denials, waiting for calls still
  # running to end.
  defp observe(tag, now, run) do
    pending? = Enum.any?(run.calls, &match?({_index, _started, nil, _ok?}, &1))

    receive do
      {:call_started, ^tag, index, at} ->
        observe(tag, now, %{run | calls: run.calls ++ [{index, at - now, nil, false}]})

      {:call_ended, ^tag, index, at, ok?} ->
        open = Enum.find_index(run.calls, &match?({^index, _started, nil, _ok?}, &1))

        calls =
          List.update_at(run.calls, open, fn {^index, started, nil, false} ->
            {index, started, at - now, ok?}
          end)

        observe(tag, now, %{run | calls: calls})

      {:call_started, _earlier, _index, _at} ->
        observe(tag, now, run)

      {:call_ended, _earlier, _index, _at, _ok?} ->
        observe(tag, now, run)

      {:denied, provider_id, at} ->
        if String.starts_with?(provider_id, tag <> "-") do
          index = provider_id |> String.split("-") |> List.last() |> String.to_integer()
          observe(tag, now, %{run | denied: run.denied ++ [{index, at - now}]})
        else
          observe(tag, now, run)
        end
    after
      if(pending?, do: @slow + 500, else: 100) -> run
    end
  end

  defp behaviour(provider, call, started, observer) do
    {:conditional,
     fn
       method, params, state when method in ["eth_chainId", "eth_blockNumber"] ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         call(provider, call, started, observer)
     end}
  end

  defp call(provider, {tag, index}, started, observer) do
    send(observer, {:call_started, tag, index, System.monotonic_time(:millisecond)})
    {kind, delay} = provider.behaviour
    Process.sleep(delay)
    elapsed = System.monotonic_time(:millisecond) - :atomics.get(started, 1)

    reply =
      case kind do
        :answer -> {:ok, "0x1"}
        :slow -> {:ok, "0x1"}
        :fail -> {:error, %{code: -32_000, message: "internal error"}}
        :missing -> {:error, %{code: -32_000, message: "header not found"}}
        {:catchup, at} when elapsed >= at -> {:ok, "0x1"}
        {:catchup, _at} -> {:error, %{code: -32_000, message: "header not found"}}
      end

    ended = System.monotonic_time(:millisecond)
    send(observer, {:call_ended, tag, index, ended, match?({:ok, _}, reply)})
    reply
  end

  defp fleet do
    size = 1 + :rand.uniform(3)

    for _index <- 1..size do
      behaviour =
        case pick(@behaviours) do
          :slow -> {:slow, @slow}
          :catchup -> {{:catchup, Enum.random(@arrivals)}, Enum.random(@delays)}
          kind -> {kind, Enum.random(@delays)}
        end

      until = if :rand.uniform(100) <= 35, do: Enum.random(@clears)
      %{behaviour: behaviour, denied_until: until}
    end
  end

  defp pick(weighted) do
    roll = :rand.uniform(Enum.sum(Keyword.values(weighted)))

    Enum.reduce_while(weighted, roll, fn {choice, weight}, left ->
      if left <= weight, do: {:halt, choice}, else: {:cont, left - weight}
    end)
  end

  defp env_integer(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
