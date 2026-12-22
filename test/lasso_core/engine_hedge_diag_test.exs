defmodule LassoCore.EngineHedgeDiagTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Lasso.Test.{EngineSimulation, HedgeFleet}

  @deadline 2_000
  @serial %{settle: :first_accepted, max_sends: 3, hedge: :none}
  @within_cap Map.merge(@serial, %{hedge: :budgeted})
  @spare Map.merge(@within_cap, %{hedge_send: :spare})

  @tag timeout: :infinity
  test "diag: excuses and gain split" do
    fixed = HedgeFleet.steer_to_refusal()
    {s, h} = runs(fixed, @spare, 200)
    IO.puts("DIAG fixed serial=#{inspect(outcome(fixed, s))}")
    IO.puts("DIAG fixed hedged=#{inspect(outcome(fixed, h))}")
    IO.puts("DIAG fixed hedged log=#{inspect(h.log, limit: :infinity)}")
    IO.puts("DIAG fixed excuses=#{inspect(excuses(fixed, s, &runs(&1, @spare, 200)))}")

    for cooldown <- [:default, :short], seed <- [7, 15, 1943, 5043, 17178] do
      %{fleet: fleet, hedge_after: after_ms, spare?: spare?} = HedgeFleet.draw(seed, cooldown)
      {s, h} = runs(fleet, if(spare?, do: @spare, else: @within_cap), after_ms)
      serial = inspect({outcome(fleet, s), routes(s)})
      hedged = inspect({outcome(fleet, h), routes(h)})
      IO.puts("DIAG seed #{seed} #{cooldown} serial=#{serial} hedged=#{hedged}")
    end

    for cooldown <- [:default, :short] do
      results =
        1..20_000
        |> Task.async_stream(&case_for(&1, cooldown), ordered: true, timeout: :infinity)
        |> Enum.map(fn {:ok, result} -> result end)

      lost = for %{lost: %{} = row} <- results, do: row
      own = Enum.count(lost, & &1.trivial_only)
      kinds = lost |> Enum.flat_map(& &1.excuses) |> Enum.frequencies_by(&elem(&1, 1))
      lost_line = "lost #{length(lost)}, only own provider #{own}, #{inspect(kinds)}"
      IO.puts("DIAG #{cooldown} #{lost_line}")

      for limit <- [250, 400, 500, 1_000, 2_000],
          do: IO.puts("DIAG #{cooldown} at #{limit} ms: " <> score(results, limit))
    end
  end

  defp score(results, limit) do
    by = fn {outcome, at} -> match?({:answer, _}, outcome) and at <= limit end
    answered = fn {outcome, _at} -> match?({:answer, _}, outcome) end

    never = Enum.count(results, &(by.(&1.hedged) and not answered.(&1.serial)))
    later = for r <- results, by.(r.hedged), answered.(r.serial), not by.(r.serial), do: r

    sooner =
      for r <- results,
          by.(r.hedged),
          by.(r.serial),
          elem(r.hedged, 1) < elem(r.serial, 1),
          do: elem(r.serial, 1) - elem(r.hedged, 1)

    behind = for r <- later, do: elem(r.serial, 1) - elem(r.hedged, 1)
    lost = Enum.filter(results, &(by.(&1.serial) and not by.(&1.hedged)))
    lost_never = Enum.count(lost, &(not answered.(&1.hedged)))

    "hedged answers serial never gets #{never}; " <>
      "serial gets later than the limit #{length(later)} #{stats(behind)}; " <>
      "both within, hedged sooner #{length(sooner)} #{stats(sooner)}; " <>
      "serial within and hedged not #{length(lost)} (#{lost_never} never)"
  end

  defp case_for(seed, cooldown) do
    %{fleet: fleet, hedge_after: hedge_after, spare?: spare?} = HedgeFleet.draw(seed, cooldown)
    policy = if spare?, do: @spare, else: @within_cap
    replay = &runs(&1, policy, hedge_after)
    {serial, hedged} = replay.(fleet)
    {so, st} = outcome(fleet, serial)
    {ho, ht} = outcome(fleet, hedged)

    row = %{seed: seed, serial: {so, st}, hedged: {ho, ht}, lost: nil}

    case {so, ho} do
      {{:answer, route}, :error} ->
        found = excuses(fleet, serial, replay)
        own = [:never_arrives, :refused_throughout]
        trivial = for {r, name} <- found, r == route, name in own, do: {r, name}
        only_own = found != [] and length(trivial) == length(found)
        %{row | lost: %{seed: seed, excuses: found, trivial_only: only_own}}

      _other ->
        row
    end
  end

  defp runs(fleet, policy, hedge_after) do
    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    options = HedgeFleet.walk(hedge_after: hedge_after)
    hedged = EngineSimulation.run(policy, @deadline, fleet, options)
    {serial, hedged}
  end

  defp outcome(fleet, run) do
    [at] = for {at, {:finish, _}} <- run.log, do: at
    {HedgeFleet.served(fleet, run), at}
  end

  defp routes(run), do: Enum.map(run.sends, &elem(&1, 1))

  defp excuses(fleet, serial, replay) when length(fleet) >= 3 do
    refused = for {_at, {:refused, route}} <- serial.log, do: route
    path = routes(serial) ++ refused

    for upstream <- fleet,
        upstream.route in path,
        {name, unchanged} <- HedgeFleet.replays(upstream, @deadline),
        replayed <- [List.replace_at(fleet, upstream.route, unchanged)],
        {s, _h} <- [replay.(replayed)],
        HedgeFleet.served(replayed, s) == :error,
        do: {upstream.route, name}
  end

  defp excuses(_fleet, _serial, _replay), do: []

  defp stats([]), do: ""

  defp stats(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    at = fn share -> Enum.at(sorted, min(count - 1, div(count * share, 100))) end

    "(ms sooner/later: min #{hd(sorted)}, median #{at.(50)}, p90 #{at.(90)}, " <>
      "max #{List.last(sorted)}, mean #{div(Enum.sum(sorted), length(sorted))})"
  end
end
