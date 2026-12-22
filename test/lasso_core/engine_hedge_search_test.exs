defmodule LassoCore.EngineHedgeSearchTest do
  @moduledoc """
  A seeded random search of hedged reads against the same reads walked serially, through the
  Engine and the simulated walk.

  Each case draws a fleet of two to four candidates. Each answers, finds the block missing,
  fails, hangs, reverts, returns a definitive error or gets the block during the read, after a
  random delay, with its head known as reached, below the block or not at all. A candidate's
  circuit may be open, a send-time refusal may clear during the read, or its quota may refuse
  it, and two candidates may share an upstream instance. With a 1 s breaker cooldown an open
  circuit clears during the read; with the default cooldown it stays open.

  A case fails when the serial walk answers and the hedged walk does not. The one excuse needs
  three or more candidates and a serial answer that depended on something changing during the
  read: the answering candidate's refusal cleared or the block reached it, the hedged walk
  reached it while it was still refused or missing the block, and replaying the case with that
  change removed makes the serial walk lose its answer or gives the hedged walk one.
  `HEDGE_SEARCH_CASES` and `HEDGE_SEARCH_SEED` set the cases per cooldown and the first seed.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation

  @deadline 2_000
  @height 100
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @within_cap Map.merge(@serial, %{hedge: :budgeted})
  @spare Map.merge(@within_cap, %{hedge_send: :spare})

  @behaviours [answer: 2, missing: 2, fail: 2, hang: 2, terminal: 1, revert: 1, catchup: 1]
  @gates [open: 10, circuit: 3, clears: 5, quota: 2]
  @heads [@height, @height - 1, nil]
  @shown 5
  @tally %{cases: 0, losses: [], lost: 0, excused: 0, gained: 0}

  for cooldown <- [:short, :default] do
    @tag cooldown: cooldown
    @tag timeout: :infinity
    test "a hedged read loses no answer the serial walk gets, #{cooldown} breaker cooldown",
         %{cooldown: cooldown} do
      first = env_integer("HEDGE_SEARCH_SEED", 1)
      cases = env_integer("HEDGE_SEARCH_CASES", 20_000)
      assert cases > 0, "HEDGE_SEARCH_CASES must be positive, got #{cases}"
      seeds = first..(first + cases - 1)//1

      tally =
        seeds
        |> Task.async_stream(&search(&1, cooldown), ordered: false, timeout: :infinity)
        |> Enum.reduce(@tally, fn {:ok, found}, tally ->
          tally(found, %{tally | cases: tally.cases + 1})
        end)

      IO.puts(summary(cooldown, seeds, tally))
      assert tally.cases == cases, "ran #{tally.cases} of #{cases} cases"
      assert tally.lost == 0, Enum.map_join(tally.losses, "\n", &inspect(&1, limit: :infinity))
    end
  end

  # The first provider fails at 400 ms, the second answers at once but its circuit is open until
  # 500 ms, and the third fails at 700 ms. The hedge waits at the open circuit; when the first
  # attempt fails, nothing is in flight and the circuit is still open, so the walk drops it, as
  # the serial walk does.
  test "a hedged read gives the serial walk's outcome when a circuit opens before the hedge" do
    fleet = [
      turn(0, {:failure, 0, :network_error, :fallback, %{}}, 400, :open),
      turn(1, {:ok, 1}, 0, {:blocked_until, 500, {:route, :walk_on}}),
      turn(2, {:failure, 2, :network_error, :fallback, %{}}, 700, :open)
    ]

    serial = EngineSimulation.run(@serial, @deadline, fleet)
    assert served(fleet, serial) == :error
    assert Enum.map(serial.sends, &elem(&1, 1)) == [0, 2]

    for policy <- [@within_cap, @spare] do
      hedged = EngineSimulation.run(policy, @deadline, fleet, hedge_after: 200)
      assert served(fleet, hedged) == served(fleet, serial)
      assert Enum.map(hedged.sends, &elem(&1, 1)) == [0, 2]
    end
  end

  defp turn(route, result, delay, gate) do
    %{
      route: route,
      instance: route,
      kind: elem(result, 0),
      gate: gate,
      result: result,
      delay: delay,
      head: nil,
      steer: {"eth_call", @height}
    }
  end

  defp search(seed, cooldown) do
    :rand.seed(:exsss, {seed, 7, 11})
    fleet = fleet(cooldown)
    hedge_after = 199 + :rand.uniform(201)

    policy =
      if Enum.any?(fleet, &(&1.kind in [:missing, :catchup])) or :rand.uniform(2) == 1,
        do: @spare,
        else: @within_cap

    replay = &runs(&1, policy, hedge_after)
    {serial, hedged} = replay.(fleet)

    case {served(fleet, serial), served(fleet, hedged)} do
      {{:answer, route}, :error} ->
        if excused?(fleet, hedged, route, replay),
          do: :excused,
          else: {:lost, %{seed: seed, hedge_after: hedge_after, fleet: fleet}}

      {:error, {:answer, _route}} ->
        :gained

      _same ->
        :same
    end
  end

  defp tally({:lost, example}, tally) do
    %{tally | lost: tally.lost + 1, losses: Enum.take(tally.losses ++ [example], @shown)}
  end

  defp tally(:excused, tally), do: %{tally | excused: tally.excused + 1}
  defp tally(:gained, tally), do: %{tally | gained: tally.gained + 1}
  defp tally(:same, tally), do: tally

  defp summary(cooldown, seeds, tally) do
    flag = if tally.excused * 2 >= tally.gained and tally.excused > 0, do: " FLAG", else: ""

    "hedge search, #{cooldown} cooldown, seeds #{seeds.first}..#{seeds.last}: " <>
      "#{tally.lost} lost, #{tally.excused} excused, #{tally.gained} gained, " <>
      "#{tally.cases} cases#{flag}"
  end

  defp runs(fleet, policy, hedge_after) do
    serial = EngineSimulation.run(@serial, @deadline, fleet)
    {serial, EngineSimulation.run(policy, @deadline, fleet, hedge_after: hedge_after)}
  end

  # Each change to the answering candidate is replayed removed, and the excuse holds only if
  # every replay leaves the serial walk without an answer or gives the hedged walk one.
  defp excused?(fleet, hedged, route, replay) do
    changes = seen_changes(Enum.at(fleet, route), hedged)

    length(fleet) >= 3 and changes != [] and
      Enum.all?(changes, fn unchanged ->
        fleet = List.replace_at(fleet, route, unchanged)
        {serial, hedged} = replay.(fleet)
        served(fleet, serial) == :error or served(fleet, hedged) != :error
      end)
  end

  # The candidate with each change the hedged walk saw before it happened held for the whole
  # read: a refusal it met that later cleared, or a block it reported missing that later arrived.
  defp seen_changes(%{route: route} = upstream, hedged) do
    refused =
      case upstream.gate do
        {:blocked_until, at, reason} when at < @deadline ->
          if Enum.any?(hedged.log, &match?({_at, {:refused, ^route}}, &1)),
            do: [%{upstream | gate: {:blocked, reason}}],
            else: []

        _gate ->
          []
      end

    missing? =
      Enum.any?(hedged.sends, fn {id, sent} -> sent == route and missing?(hedged, id) end)

    case upstream do
      %{catchup: {at, _head, _result}} when at < @deadline and missing? ->
        [Map.delete(upstream, :catchup) | refused]

      _upstream ->
        refused
    end
  end

  defp missing?(run, id) do
    Enum.any?(run.log, fn
      {_at, {:event, {:result, ^id, {:failure, _, :block_not_available, _, _}}}} -> true
      _entry -> false
    end)
  end

  defp fleet(cooldown) do
    size = 1 + :rand.uniform(3)
    fleet = for route <- 0..(size - 1), do: candidate(route, cooldown)

    if :rand.uniform(10) <= 3 do
      [first, second] = Enum.take_random(0..(size - 1), 2)

      fleet
      |> List.update_at(first, &%{&1 | instance: :shared})
      |> List.update_at(second, &%{&1 | instance: :shared})
    else
      fleet
    end
  end

  defp candidate(route, cooldown) do
    kind = pick(@behaviours)
    delay = :rand.uniform(900)

    {result, delay} =
      case kind do
        :answer -> {{:ok, route}, delay}
        kind when kind in [:missing, :catchup] -> {missing(route), delay}
        :fail -> {{:failure, route, :network_error, :fallback, %{}}, delay}
        :revert -> {{:failure, route, :execution_revert, :terminal, %{}}, delay}
        :terminal -> {{:failure, route, :invalid_params, :terminal, %{}}, delay}
        :hang -> {:hang, 0}
      end

    upstream = %{
      route: route,
      instance: route,
      kind: kind,
      gate: :open,
      result: result,
      delay: delay,
      head: Enum.random(@heads),
      steer: {"eth_call", @height}
    }

    upstream =
      if kind == :catchup,
        do: Map.put(%{upstream | head: @height - 1}, :catchup, catchup(route)),
        else: upstream

    gate(upstream, pick(@gates), cooldown)
  end

  defp catchup(route), do: {:rand.uniform(1_200), @height, {:ok, route}}

  defp gate(upstream, :open, _cooldown), do: upstream

  defp gate(upstream, :circuit, :short),
    do: %{upstream | gate: {:blocked_until, :rand.uniform(999), {:route, :walk_on}}}

  defp gate(upstream, :circuit, :default), do: %{upstream | gate: {:blocked, {:route, :walk_on}}}

  defp gate(upstream, :clears, _cooldown),
    do: %{upstream | gate: {:blocked_until, :rand.uniform(1_500), {:route, :walk_on}}}

  defp gate(upstream, :quota, _cooldown), do: Map.put(upstream, :refusal, {:budget, 1_000})

  defp pick(weighted) do
    roll = :rand.uniform(Enum.sum(Keyword.values(weighted)))

    Enum.reduce_while(weighted, roll, fn {choice, weight}, left ->
      if left <= weight, do: {:halt, choice}, else: {:cont, left - weight}
    end)
  end

  defp missing(route), do: {:failure, route, :block_not_available, :fallback, %{}}

  # A revert counts as an answer.
  defp served(fleet, run) do
    [finish] = for {_at, {:finish, finish}} <- run.log, do: finish

    case finish do
      %{reply: {:attempt, id}} ->
        {:answer, route(run, id)}

      %{reply: {:held, id, _}} ->
        route = route(run, id)
        if Enum.at(fleet, route).kind == :revert, do: {:answer, route}, else: :error

      _error ->
        :error
    end
  end

  defp route(run, id) do
    {^id, route} = List.keyfind(run.sends, id, 0)
    route
  end

  defp env_integer(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
