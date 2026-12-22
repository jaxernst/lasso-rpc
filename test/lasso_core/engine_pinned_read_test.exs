defmodule LassoCore.EnginePinnedReadTest do
  @moduledoc """
  A state read pinned to a block number, hedged, against the same read walked serially.

  Every fleet of one to four candidates is enumerated. Each candidate answers, reports the
  block missing, fails, or hangs, landing before or after the hedge point, and the runner
  knows its head as reached, below the block, or not at all. A missing block arrives as a
  `block_not_available` failure whose head window steers the next send.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation

  @deadline 1_000
  @hedge_after 200
  @height 100
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @hedged %{@serial | hedge: :budgeted}

  @behaviours [
    answer_fast: {:answer, 20},
    answer_slow: {:answer, 400},
    missing_fast: {:missing, 20},
    missing_slow: {:missing, 400},
    fail_fast: {:fail, 20},
    fail_slow: {:fail, 400},
    hang: :hang
  ]
  @heads [reached: @height, below: @height - 1, unknown: nil]
  @shown 12

  test "hedging a pinned read loses no answer and serves none later than the serial walk" do
    comparisons = for fleet <- fleets(4), do: compare(fleet)

    lost =
      for {fleet, {:answer, _, _} = serial, {:error, _, _} = hedged} <- comparisons,
          do: {fleet, serial, hedged}

    later =
      for {fleet, {:answer, _, serial_at} = serial, {:answer, _, hedged_at} = hedged} <-
            comparisons,
          hedged_at > serial_at,
          do: {fleet, serial, hedged, hedged_at - serial_at}

    later_errors =
      for {fleet, {:error, _, serial_at} = serial, {:error, _, hedged_at} = hedged} <-
            comparisons,
          hedged_at > serial_at,
          do: {fleet, serial, hedged, hedged_at - serial_at}

    assert lost == [], report("answers lost", lost, comparisons)
    assert later == [], report("answers later than serial", later, comparisons)
    assert later_errors == [], report("errors later than serial", later_errors, comparisons)
  end

  test "a hedged pinned read serves only a candidate that answered" do
    for fleet <- fleets(3), {_policy, run} <- runs(fleet) do
      case finish(run) do
        {%{reply: {:attempt, id}}, _at} ->
          {^id, route} = List.keyfind(run.sends, id, 0)
          assert {:answer, _} = behaviour(fleet, route), inspect(fleet)

        _error ->
          :ok
      end
    end
  end

  test "a missing block steers the retry past a candidate known to lag" do
    fleet = [{:missing_fast, :below}, {:hang, :below}, {:answer_fast, :reached}]

    for {_policy, run} <- runs(fleet) do
      assert {%{reply: {:attempt, _}}, 40} = finish(run)
      assert [{1, 0}, {2, 2}] = run.sends
    end
  end

  defp fleets(size) do
    candidates = for {behaviour, _} <- @behaviours, {head, _} <- @heads, do: {behaviour, head}

    Enum.flat_map(1..size, fn count ->
      Enum.reduce(1..count, [[]], fn _, fleets ->
        for fleet <- fleets, candidate <- candidates, do: fleet ++ [candidate]
      end)
    end)
  end

  defp compare(fleet) do
    [serial: serial, hedged: hedged] = runs(fleet)
    {fleet, served(serial), served(hedged)}
  end

  defp runs(fleet) do
    upstreams = fleet |> Enum.with_index() |> Enum.map(&upstream/1)

    [
      serial: EngineSimulation.run(@serial, @deadline, upstreams),
      hedged: EngineSimulation.run(@hedged, @deadline, upstreams, hedge_after: @hedge_after)
    ]
  end

  defp upstream({{behaviour, head}, route}) do
    {result, delay} =
      case Keyword.fetch!(@behaviours, behaviour) do
        {:answer, delay} -> {{:ok, route}, delay}
        {:missing, delay} -> {{:failure, route, :block_not_available, :fallback, %{}}, delay}
        {:fail, delay} -> {{:failure, route, :network_error, :fallback, %{}}, delay}
        :hang -> {:hang, 0}
      end

    %{
      route: route,
      gate: :open,
      result: result,
      delay: delay,
      head: Keyword.fetch!(@heads, head),
      steer: {"eth_call", @height}
    }
  end

  defp behaviour(fleet, route) do
    {behaviour, _head} = Enum.at(fleet, route)
    Keyword.fetch!(@behaviours, behaviour)
  end

  defp served(run) do
    case finish(run) do
      {%{reply: {:attempt, id}}, at} ->
        {^id, route} = List.keyfind(run.sends, id, 0)
        {:answer, route, at}

      {%{reply: reply}, at} ->
        {:error, reply, at}
    end
  end

  defp finish(run) do
    [finish] = for {at, {:finish, finish}} <- run.log, do: {finish, at}
    finish
  end

  defp report(label, cases, comparisons) do
    shown = cases |> Enum.take(@shown) |> Enum.map_join("\n", &inspect/1)
    "#{length(cases)} of #{length(comparisons)} fleets: #{label}\n#{shown}"
  end
end
