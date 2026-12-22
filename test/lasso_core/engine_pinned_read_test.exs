defmodule LassoCore.EnginePinnedReadTest do
  @moduledoc """
  A state read pinned to a block number, hedged, against the same read walked serially.

  Every fleet of one to four candidates is enumerated. Each candidate answers, reports the
  block missing, fails, or hangs, landing before or after the hedge point, and the runner
  knows its head as reached, below the block, or not at all. A missing block arrives as a
  `block_not_available` failure whose head window steers the next send. The hedged walk's
  first hedge adds one send, as the runner grants a pinned state read. Fleets of two or three
  candidates are enumerated again with each pair of them as the two transports of one upstream
  instance, which a hedge passes over while the other is in flight.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation

  @deadline 1_000
  @hedge_after 200
  @height 100
  @max_sends 3
  @serial %{settle: :first_accepted, max_sends: @max_sends, hedge: :none}
  @hedged Map.merge(@serial, %{hedge: :budgeted, hedge_send: :spare})

  # The largest delay the enumeration shows today for an error the hedged walk returns later than
  # the serial walk: a regression pin taken from the model, not a latency promise. It comes from
  # waiting on an attempt that could still answer.
  @later_error_pin 560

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

  test "hedging a pinned read loses no answer, serves none later and bounds a later error" do
    comparisons = for fleet <- fleets(4) ++ shared_instance_fleets(3), do: compare(fleet)

    lost =
      for {fleet, {:answer, _, _} = serial, {:error, _, _} = hedged, _} <- comparisons,
          do: {fleet, serial, hedged}

    later =
      for {fleet, {:answer, _, serial_at} = serial, {:answer, _, hedged_at} = hedged, _} <-
            comparisons,
          hedged_at > serial_at,
          do: {fleet, serial, hedged, hedged_at - serial_at}

    late_errors =
      for {fleet, {:error, _, serial_at} = serial, {:error, _, hedged_at} = hedged, _} <-
            comparisons,
          hedged_at - serial_at > @later_error_pin,
          do: {fleet, serial, hedged, hedged_at - serial_at}

    idle_errors =
      for {fleet, _serial, {:error, _, hedged_at} = hedged, ending} <- comparisons,
          hedged_at > @deadline or ending.idle?,
          do: {fleet, hedged}

    over_cap =
      for {fleet, _serial, hedged, ending} <- comparisons,
          ending.sends > @max_sends + if(ending.hedged?, do: 1, else: 0),
          do: {fleet, hedged, ending}

    assert lost == [], report("answers lost", lost, comparisons)
    assert later == [], report("answers later than serial", later, comparisons)

    assert late_errors == [],
           report("errors later than serial past the pin", late_errors, comparisons)

    assert idle_errors == [],
           report("errors held idle or past the deadline", idle_errors, comparisons)

    assert over_cap == [], report("sends past the cap", over_cap, comparisons)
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

  test "a hedge passes over the other transport of the instance in flight, left for the retry" do
    fleet = [{:missing_slow, :reached, :shared}, {:answer_fast, :reached, :shared}]

    for {_policy, run} <- runs(fleet) do
      assert {%{reply: {:attempt, _}}, 420} = finish(run)
      assert [{1, 0}, {_, 1}] = run.sends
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

  defp shared_instance_fleets(size) do
    for fleet <- fleets(size),
        first <- 0..(length(fleet) - 2)//1,
        second <- (first + 1)..(length(fleet) - 1)//1 do
      fleet |> List.update_at(first, &shared/1) |> List.update_at(second, &shared/1)
    end
  end

  defp shared({behaviour, head}), do: {behaviour, head, :shared}

  defp compare(fleet) do
    [serial: serial, hedged: hedged] = runs(fleet)
    {fleet, served(serial), served(hedged), ending(hedged)}
  end

  # Whether the walk finished at the deadline with nothing left in flight, how many attempts it
  # sent and whether one of them was a hedge.
  defp ending(run) do
    {before, _} = Enum.split_while(run.log, fn {_, entry} -> not match?({:finish, _}, entry) end)

    {step, [{_, {:event, event}} | _]} =
      before
      |> Enum.reverse()
      |> Enum.split_while(fn {_, entry} -> not match?({:event, _}, entry) end)

    %{
      idle?: event == :timeout and not Enum.any?(step, &match?({_, {:cancel, _, _}}, &1)),
      sends: length(run.sends),
      hedged?: Enum.any?(before, &match?({_, {:dispatch, _, :hedge, _, _, _}}, &1))
    }
  end

  defp runs(fleet) do
    upstreams = fleet |> Enum.with_index() |> Enum.map(&upstream/1)

    [
      serial: EngineSimulation.run(@serial, @deadline, upstreams),
      hedged: EngineSimulation.run(@hedged, @deadline, upstreams, hedge_after: @hedge_after)
    ]
  end

  defp upstream({{behaviour, head, :shared}, route}),
    do: %{upstream({{behaviour, head}, route}) | instance: :shared}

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
      instance: route,
      gate: :open,
      result: result,
      delay: delay,
      head: Keyword.fetch!(@heads, head),
      steer: {"eth_call", @height}
    }
  end

  defp behaviour(fleet, route),
    do: Keyword.fetch!(@behaviours, elem(Enum.at(fleet, route), 0))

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
