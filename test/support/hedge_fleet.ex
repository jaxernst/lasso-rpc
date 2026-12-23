defmodule Lasso.Test.HedgeFleet do
  @moduledoc """
  Seeded random fleets for the hedged-read searches. The Engine search runs them through the
  simulated walk and the HTTP search runs the same seeds through mock providers, so a seed
  names one fleet at both layers.

  Each case draws two to four candidates. Each answers, finds the block missing, fails, hangs,
  reverts, returns a definitive error or gets the block during the read, after a random delay,
  with its head known as reached, one block short, two blocks short or not at all. Only a head
  two short counts as below the block, since the runner credits an observation with a block.
  Any other candidate's head may move during the read without changing its reply: an unknown
  head to the block or two short of it, and a head short of the block to the block.
  A candidate's circuit may be open, a send-time refusal may clear during the read, or its
  quota may refuse it, and two candidates may share an upstream instance. With the `:short`
  cooldown an open circuit clears during the read; with `:default` it stays open.
  """

  @height 100
  @behaviours [answer: 2, missing: 2, fail: 2, hang: 2, terminal: 1, revert: 1, catchup: 1]
  @gates [open: 10, circuit: 3, clears: 5, quota: 2]
  @heads [@height, @height - 1, @height - 2, nil]

  def height, do: @height

  @doc """
  The simulated walk's options for these fleets, as the runner walks them: a candidate whose
  head is known below the block goes last, and the first send is cut at 60% of the time left.
  """
  def walk(options \\ []), do: options ++ [request_height: @height, first_share: 60]

  @doc "Draws a seed's fleet, when its hedge goes out, and whether it may spend the spare send."
  def draw(seed, cooldown) do
    :rand.seed(:exsss, {seed, 7, 11})
    fleet = fleet(cooldown)
    hedge_after = 199 + :rand.uniform(201)
    spare? = Enum.any?(fleet, &(&1.kind in [:missing, :catchup])) or :rand.uniform(2) == 1
    %{fleet: fleet, hedge_after: hedge_after, spare?: spare?}
  end

  @doc "A candidate with no known head whose gate and reply are given."
  def turn(route, result, delay, gate) do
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

  @doc """
  A steer that reaches a refusal beside a hung hedge. The first two candidates have no known
  head, so the hedge goes to the second, which hangs. Its head is seen two blocks short at
  300 ms, and the first finds the block missing at 769 ms. The block reaches the third and
  fourth at 102 ms. The third is refused until 938 ms and reverts 750 ms after it is sent. The
  missing block steers the serial walk past the second to the third, which it drops as refused,
  and the fourth answers at 984 ms.
  """
  def steer_to_refusal do
    blocked = {:blocked_until, 938, {:route, :walk_on}}
    revert = {:failure, 2, :execution_revert, :terminal, %{}}

    [
      turn(0, missing(0), 769, :open),
      %{turn(1, {:ok, 1}, 0, :open) | kind: :hang, result: :hang}
      |> Map.put(:catchup, {300, @height - 2, :hang}),
      %{turn(2, revert, 750, blocked) | kind: :revert, head: @height - 1}
      |> Map.put(:catchup, {102, @height, revert}),
      %{turn(3, missing(3), 215, :open) | kind: :catchup, head: @height - 1}
      |> Map.put(:catchup, {102, @height, {:ok, 3}})
    ]
  end

  @doc """
  The replays of a candidate's changes during the read, each named, with the change removed
  both ways: a refusal that clears never refusing or refusing throughout, and a block that
  arrives there from the start or never arriving.
  """
  def replays(upstream, deadline) do
    refusal =
      case upstream.gate do
        {:blocked_until, at, reason} when at < deadline ->
          [
            {:never_refused, %{upstream | gate: :open}},
            {:refused_throughout, %{upstream | gate: {:blocked, reason}}}
          ]

        _gate ->
          []
      end

    arrival =
      case upstream do
        %{catchup: {at, head, result}} when at < deadline ->
          arrived = %{Map.delete(upstream, :catchup) | head: head, result: result}
          [{:arrived_from_start, arrived}, {:never_arrives, Map.delete(upstream, :catchup)}]

        _upstream ->
          []
      end

    refusal ++ arrival
  end

  @doc "When the change a replay removes happens during the read."
  def changed_at(%{gate: {:blocked_until, at, _reason}}, name)
      when name in [:never_refused, :refused_throughout],
      do: at

  def changed_at(%{catchup: {at, _head, _result}}, name)
      when name in [:arrived_from_start, :never_arrives],
      do: at

  @doc "Whether a simulated walk answered, and from which candidate. A revert counts as one."
  def served(fleet, run) do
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
        do: Map.put(%{upstream | head: @height - :rand.uniform(2)}, :catchup, catchup(route)),
        else: moves(upstream)

    gate(upstream, pick(@gates), cooldown)
  end

  defp catchup(route), do: {:rand.uniform(1_200), @height, {:ok, route}}

  # A head seen to move during the read without changing the reply: an unknown head may turn
  # out two blocks short, and a head short of the block may reach it.
  defp moves(%{kind: :missing} = upstream), do: upstream

  defp moves(%{head: head, result: result} = upstream) do
    case {:rand.uniform(5), head} do
      {1, nil} ->
        Map.put(upstream, :catchup, {:rand.uniform(1_200), seen(), result})

      {1, head} when head < @height ->
        Map.put(upstream, :catchup, {:rand.uniform(1_200), @height, result})

      _no_move ->
        upstream
    end
  end

  defp seen, do: Enum.random([@height - 2, @height])

  defp gate(upstream, :open, _cooldown), do: upstream

  defp gate(upstream, :circuit, :short),
    do: circuit(%{upstream | gate: {:blocked_until, :rand.uniform(999), {:route, :walk_on}}})

  defp gate(upstream, :circuit, :default),
    do: circuit(%{upstream | gate: {:blocked, {:route, :walk_on}}})

  defp gate(upstream, :clears, _cooldown),
    do: %{upstream | gate: {:blocked_until, :rand.uniform(1_500), {:route, :walk_on}}}

  defp gate(upstream, :quota, _cooldown), do: Map.put(upstream, :refusal, {:budget, 1_000})

  defp circuit(upstream), do: Map.put(upstream, :circuit, true)

  defp pick(weighted) do
    roll = :rand.uniform(Enum.sum(Keyword.values(weighted)))

    Enum.reduce_while(weighted, roll, fn {choice, weight}, left ->
      if left <= weight, do: {:halt, choice}, else: {:cont, left - weight}
    end)
  end

  defp missing(route), do: {:failure, route, :block_not_available, :fallback, %{}}
end
