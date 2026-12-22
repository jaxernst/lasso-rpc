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

      for {:lost, row} <- results, do: IO.puts("DIAG #{cooldown} lost #{inspect(row)}")

      never = Enum.count(results, &match?({:gained, _}, &1))
      sooner = for {:sooner, ms} <- results, do: ms
      later = for {:later, ms} <- results, do: ms
      other = Enum.count(results, &match?({:other_answer, _}, &1))
      trivial = Enum.count(results, &match?({:lost, %{trivial_only: true}}, &1))
      lost = Enum.count(results, &match?({:lost, _}, &1))

      IO.puts(
        "DIAG #{cooldown} split: serial error and hedged answer #{never}; " <>
          "both answer, hedged sooner #{length(sooner)} #{stats(sooner)}; " <>
          "hedged later #{length(later)} #{stats(later)}; other route #{other}; " <>
          "serial answer lost #{lost}, excused only by its own provider #{trivial}"
      )
    end
  end

  defp case_for(seed, cooldown) do
    %{fleet: fleet, hedge_after: hedge_after, spare?: spare?} = HedgeFleet.draw(seed, cooldown)
    policy = if spare?, do: @spare, else: @within_cap
    replay = &runs(&1, policy, hedge_after)
    {serial, hedged} = replay.(fleet)
    {so, st} = outcome(fleet, serial)
    {ho, ht} = outcome(fleet, hedged)

    case {so, ho} do
      {{:answer, route}, :error} ->
        found = excuses(fleet, serial, replay)
        own = [:never_arrives, :refused_throughout]
        trivial = for {r, name} <- found, r == route, name in own, do: {r, name}

        {:lost,
         %{
           seed: seed,
           serial: {route, st},
           hedged_at: ht,
           sends: {routes(serial), routes(hedged)},
           excuses: found,
           trivial_only: found != [] and length(trivial) == length(found),
           fleet: Enum.map(fleet, &Map.take(&1, [:kind, :head, :gate, :delay, :catchup]))
         }}

      {:error, {:answer, _}} ->
        {:gained, ht}

      {{:answer, r}, {:answer, r}} when ht < st ->
        {:sooner, st - ht}

      {{:answer, r}, {:answer, r}} when ht > st ->
        {:later, ht - st}

      {{:answer, _}, {:answer, _}} when ht != st ->
        {:other_answer, st - ht}

      _same ->
        :same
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
