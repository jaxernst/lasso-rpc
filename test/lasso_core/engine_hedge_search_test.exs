defmodule LassoCore.EngineHedgeSearchTest do
  @moduledoc """
  A seeded random search of hedged reads against the same reads walked serially, through the
  Engine and the simulated walk, over the fleets `Lasso.Test.HedgeFleet` draws. It runs with
  the `:short` breaker cooldown, where open circuits clear during the read, and the default.
  Both walks follow the runner's client read: candidates whose head is known below the block go
  last, the first send is cut at 60% of the time left, and a missing block steers the walk.

  A case fails when the serial walk answers and the hedged walk does not. The one excuse needs
  three or more candidates and a change during the read on the serial walk's path: a refusal
  that clears or a block that arrives at a candidate the serial walk reached. Each such change
  is replayed removed, one at a time, both ways: the change never happening, or the candidate
  fine from the start. The loss is excused, and printed with the replay, only when one replay
  leaves the serial walk without an answer. A change on the candidate the serial walk answers
  from excuses only when the hedged walk tried that candidate before the change and was
  refused or found the block missing.
  `HEDGE_SEARCH_CASES` and `HEDGE_SEARCH_SEED` set the cases per cooldown and the first seed.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.{EngineSimulation, HedgeFleet}

  @deadline 2_000
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @within_cap Map.merge(@serial, %{hedge: :budgeted})
  @spare Map.merge(@within_cap, %{hedge_send: :spare})
  @shown 5
  @tally %{cases: 0, losses: [], lost: 0, excused: [], gained: 0}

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

      for excuse <- tally.excused,
          do: IO.puts("excused, #{cooldown} cooldown: #{inspect(excuse)}")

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
      HedgeFleet.turn(0, {:failure, 0, :network_error, :fallback, %{}}, 400, :open),
      HedgeFleet.turn(1, {:ok, 1}, 0, {:blocked_until, 500, {:route, :walk_on}}),
      HedgeFleet.turn(2, {:failure, 2, :network_error, :fallback, %{}}, 700, :open)
    ]

    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    assert HedgeFleet.served(fleet, serial) == :error
    assert Enum.map(serial.sends, &elem(&1, 1)) == [0, 2]

    for policy <- [@within_cap, @spare] do
      hedged = EngineSimulation.run(policy, @deadline, fleet, HedgeFleet.walk(hedge_after: 200))
      assert HedgeFleet.served(fleet, hedged) == HedgeFleet.served(fleet, serial)
      assert Enum.map(hedged.sends, &elem(&1, 1)) == [0, 2]
    end
  end

  test "a hedged read gives the serial walk's answer when a steer reaches a refusal" do
    fleet = HedgeFleet.steer_to_refusal()
    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    assert HedgeFleet.served(fleet, serial) == {:answer, 3}, inspect(serial.log, limit: :infinity)
    assert Enum.map(serial.sends, &elem(&1, 1)) == [0, 3]
    assert {769, {:refused, 2}} in serial.log

    for policy <- [@within_cap, @spare] do
      hedged = EngineSimulation.run(policy, @deadline, fleet, HedgeFleet.walk(hedge_after: 200))
      log = inspect(hedged.log, limit: :infinity)
      assert [{_primary, 0}, {_hedge, 1} | _] = hedged.sends
      assert {769, {:refused, 2}} in hedged.log, log
      assert HedgeFleet.served(fleet, hedged) == {:answer, 3}, log
    end
  end

  # Two upstreams serve both transports; the first hangs on each. The serial walk's retry after
  # the first send's cut-off takes the hung upstream's other transport and the deadline ends
  # the read. The hedge waits rather than race the hung instance, and the retry's own hedge
  # point sends to the second upstream.
  test "a hedged read reaches the second upstream when the first hangs on both transports" do
    hang = fn route ->
      %{HedgeFleet.turn(route, {:ok, route}, 0, :open) | kind: :hang, result: :hang, instance: 0}
    end

    answer = fn route -> %{HedgeFleet.turn(route, {:ok, route}, 2, :open) | instance: 1} end
    fleet = [hang.(0), hang.(1), answer.(2), answer.(3)]

    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    assert HedgeFleet.served(fleet, serial) == :error
    assert [{0, 0}, {1_200, 1}] = sent(serial)

    hedged =
      EngineSimulation.run(@within_cap, @deadline, fleet, HedgeFleet.walk(hedge_after: 200))

    assert HedgeFleet.served(fleet, hedged) == {:answer, 2}, inspect(hedged.log, limit: :infinity)
    assert [{0, 0}, {1_200, 1}, {1_400, 2}] = sent(hedged)
  end

  defp sent(run), do: for({at, {:sent, _id, route}} <- run.log, do: {at, route})

  defp search(seed, cooldown) do
    %{fleet: fleet, hedge_after: hedge_after, spare?: spare?} = HedgeFleet.draw(seed, cooldown)
    policy = if spare?, do: @spare, else: @within_cap

    replay = &runs(&1, policy, hedge_after)
    {serial, hedged} = replay.(fleet)

    case {HedgeFleet.served(fleet, serial), HedgeFleet.served(fleet, hedged)} do
      {{:answer, _route}, :error} ->
        case excuse(fleet, serial, hedged, replay) do
          nil -> {:lost, %{seed: seed, hedge_after: hedge_after, fleet: fleet}}
          {route, name, why} -> {:excused, %{seed: seed, route: route, replay: name, why: why}}
        end

      {:error, {:answer, _route}} ->
        :gained

      _same ->
        :same
    end
  end

  defp tally({:lost, example}, tally) do
    %{tally | lost: tally.lost + 1, losses: Enum.take(tally.losses ++ [example], @shown)}
  end

  defp tally({:excused, excuse}, tally), do: %{tally | excused: tally.excused ++ [excuse]}
  defp tally(:gained, tally), do: %{tally | gained: tally.gained + 1}
  defp tally(:same, tally), do: tally

  defp summary(cooldown, seeds, tally) do
    excused = length(tally.excused)
    flag = if excused * 2 >= tally.gained and excused > 0, do: " FLAG", else: ""

    own = Enum.count(tally.excused, &(&1.why == :own_tried_before))

    "hedge search, #{cooldown} cooldown, seeds #{seeds.first}..#{seeds.last}: " <>
      "#{tally.lost} lost, #{excused} excused (#{excused - own} by a change on another " <>
      "provider, #{own} on the answering provider tried before it), " <>
      "#{tally.gained} gained, #{tally.cases} cases#{flag}"
  end

  defp runs(fleet, policy, hedge_after) do
    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    options = HedgeFleet.walk(hedge_after: hedge_after)
    hedged = EngineSimulation.run(policy, @deadline, fleet, options)
    {serial, hedged}
  end

  # The first replay, as the candidate, the replay's name and why it counts, of a change on the
  # serial walk's path that leaves the serial walk without an answer.
  defp excuse(fleet, serial, hedged, replay) when length(fleet) >= 3 do
    {:answer, answering} = HedgeFleet.served(fleet, serial)
    refused = for {_at, {:refused, route}} <- serial.log, do: route
    path = Enum.map(serial.sends, &elem(&1, 1)) ++ refused

    Enum.find_value(fleet, fn upstream ->
      if upstream.route in path do
        Enum.find_value(HedgeFleet.replays(upstream, @deadline), fn {name, unchanged} ->
          fleet = List.replace_at(fleet, upstream.route, unchanged)
          {serial, _hedged} = replay.(fleet)

          cond do
            HedgeFleet.served(fleet, serial) != :error -> nil
            upstream.route != answering -> {upstream.route, name, :another_provider}
            tried_before?(hedged, upstream, name) -> {upstream.route, name, :own_tried_before}
            true -> nil
          end
        end)
      end
    end)
  end

  defp excuse(_fleet, _serial, _hedged, _replay), do: nil

  # Whether the hedged walk was refused by the candidate, or sent to it and found the block
  # missing, before the replayed change.
  defp tried_before?(hedged, %{route: route} = upstream, name) do
    at = HedgeFleet.changed_at(upstream, name)
    sent = for {sent_at, {:sent, id, ^route}} <- hedged.log, sent_at < at, do: id

    Enum.any?(hedged.log, fn
      {refused_at, {:refused, ^route}} -> refused_at < at
      {_at, {:event, {:result, id, {:failure, ^route, :block_not_available, _, _}}}} -> id in sent
      _entry -> false
    end)
  end

  defp env_integer(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
