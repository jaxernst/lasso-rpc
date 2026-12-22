defmodule LassoCore.EngineHedgeSearchTest do
  @moduledoc """
  A seeded random search of hedged reads against the same reads walked serially, through the
  Engine and the simulated walk, over the fleets `Lasso.Test.HedgeFleet` draws. It runs with
  the `:short` breaker cooldown, where open circuits clear during the read, and the default.

  A case fails when the serial walk answers and the hedged walk does not. The one excuse needs
  three or more candidates and a serial answer that depended on something changing during the
  read: the answering candidate's refusal cleared or the block reached it, the hedged walk
  reached it while it was still refused or missing the block, and replaying the case with that
  change removed makes the serial walk lose its answer or gives the hedged walk one.
  `HEDGE_SEARCH_CASES` and `HEDGE_SEARCH_SEED` set the cases per cooldown and the first seed.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.{EngineSimulation, HedgeFleet}

  @deadline 2_000
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @within_cap Map.merge(@serial, %{hedge: :budgeted})
  @spare Map.merge(@within_cap, %{hedge_send: :spare})
  @shown 12
  @tally %{cases: 0, losses: [], lost: 0, excused: 0, gained: 0}

  for cooldown <- [:short, :default] do
    @tag cooldown: cooldown
    @tag timeout: :infinity
    test "a hedged read loses no answer the serial walk gets, #{cooldown} breaker cooldown",
         %{cooldown: cooldown} do
      first = env_integer("HEDGE_SEARCH_SEED", 1)
      cases = env_integer("HEDGE_SEARCH_CASES", 100_000)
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
      HedgeFleet.turn(0, {:failure, 0, :network_error, :fallback, %{}}, 400, :open),
      HedgeFleet.turn(1, {:ok, 1}, 0, {:blocked_until, 500, {:route, :walk_on}}),
      HedgeFleet.turn(2, {:failure, 2, :network_error, :fallback, %{}}, 700, :open)
    ]

    serial = EngineSimulation.run(@serial, @deadline, fleet)
    assert HedgeFleet.served(fleet, serial) == :error
    assert Enum.map(serial.sends, &elem(&1, 1)) == [0, 2]

    for policy <- [@within_cap, @spare] do
      hedged = EngineSimulation.run(policy, @deadline, fleet, hedge_after: 200)
      assert HedgeFleet.served(fleet, hedged) == HedgeFleet.served(fleet, serial)
      assert Enum.map(hedged.sends, &elem(&1, 1)) == [0, 2]
    end
  end

  defp search(seed, cooldown) do
    %{fleet: fleet, hedge_after: hedge_after, spare?: spare?} = HedgeFleet.draw(seed, cooldown)
    policy = if spare?, do: @spare, else: @within_cap

    replay = &runs(&1, policy, hedge_after)
    {serial, hedged} = replay.(fleet)

    case {HedgeFleet.served(fleet, serial), HedgeFleet.served(fleet, hedged)} do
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
        HedgeFleet.served(fleet, serial) == :error or HedgeFleet.served(fleet, hedged) != :error
      end)
  end

  # The answering candidate with each change the hedged walk met before it happened held off:
  # a refusal it met that later cleared, or a block it reported missing that later arrived.
  defp seen_changes(%{route: route} = upstream, hedged) do
    refused? = Enum.any?(hedged.log, &match?({_at, {:refused, ^route}}, &1))

    missing? =
      Enum.any?(hedged.sends, fn {id, sent} -> sent == route and missing?(hedged, id) end)

    refusals = if refused?, do: HedgeFleet.held(upstream, :refusal, @deadline), else: []
    arrivals = if missing?, do: HedgeFleet.held(upstream, :arrival, @deadline), else: []
    refusals ++ arrivals
  end

  defp missing?(run, id) do
    Enum.any?(run.log, fn
      {_at, {:event, {:result, ^id, {:failure, _, :block_not_available, _, _}}}} -> true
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
