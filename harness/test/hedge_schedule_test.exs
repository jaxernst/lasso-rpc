defmodule Lasso.Harness.HedgeScheduleTest do
  @moduledoc """
  Draws schedules of slow, hung, failing and refusing providers, and runs each with hedging off
  and on. A read answered without hedging is answered with it, but for the known loss: the hedge
  fails, its provider would have answered a fresh send, and the last try goes to a third provider
  that looks ready and is not. That read must end in an error the client can retry.

  `HEDGE_SEED` reruns a failure and `HEDGE_ROUNDS` sets how many schedules are drawn.
  """
  use ExUnit.Case, async: false
  import Lasso.Test.Harness.Hedged
  alias Lasso.Test.Harness.Settle

  @moduletag :harness
  @moduletag feature: ["core-failover-14"]
  @moduletag timeout: 600_000
  @balance "eth_getBalance"

  # One second a read cuts a first try at 600 ms; the hedge goes at 100 ms. Nothing drawn below
  # changes within 100 ms of either moment.
  @deadline_ms 1_000
  @after_ms 100
  @batch 15
  @answer {:answer, "0x20"}
  @missing {:error, -32_000, "header not found"}
  @busy {:status, 429, [], "Too Many Requests"}
  @broken {:status, 503, [], "unavailable"}
  @error {:error, -32_000, "upstream failed"}

  setup do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, @balance, @deadline_ms))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
  end

  test "no drawn schedule loses a read to hedging" do
    seed = String.to_integer(System.get_env("HEDGE_SEED") || "#{ExUnit.configuration()[:seed]}")
    rounds = String.to_integer(System.get_env("HEDGE_ROUNDS") || "60")
    mismatches = Settle.listen([:lasso, :rpc, :runner_send_mismatch])

    {schedules, _} =
      Enum.map_reduce(1..rounds, :rand.seed_s(:exsss, {seed, seed, seed}), &draw/2)

    results =
      schedules |> Enum.chunk_every(@batch) |> Enum.flat_map(&Enum.zip(&1, run(&1)))

    # A busy machine can move a reply past a cut, so a loss counts once it repeats alone.
    lost =
      for {schedule, result} <- results,
          lost?(schedule, result),
          again = for(_ <- 1..2, do: hd(run([schedule]))),
          Enum.all?(again, &lost?(schedule, &1)),
          do: {schedule, result}

    known = Enum.count(results, fn {schedule, result} -> known_loss?(schedule, result) end)
    answered = Enum.count(results, fn {_, {today, _}} -> match?({:ok, _}, today.reply) end)
    sooner = Enum.count(results, fn {_, {today, hedged}} -> hedged.ms + 200 < today.ms end)

    IO.puts(
      "\nHEDGE_SEED=#{seed}: #{answered} of #{rounds} answered today, #{known} known losses"
    )

    # Enough reads must answer, and enough hedges win, for the comparison to mean anything.
    assert answered > div(rounds, 2), "HEDGE_SEED=#{seed}: only #{answered} answered"
    assert sooner > div(rounds, 10), "HEDGE_SEED=#{seed}: only #{sooner} came sooner"

    assert lost == [],
           "HEDGE_SEED=#{seed} HEDGE_ROUNDS=#{rounds}: #{length(lost)} of #{answered} answered " <>
             "reads lost\n" <> Enum.map_join(lost, "\n", &inspect(&1, limit: :infinity))

    for {_, {today, hedged}} <- results do
      assert Enum.sum(hedged.calls) <= 3
      for {:ok, value} <- [today.reply, hedged.reply], do: assert(value == "0x20")
    end

    refute_received {:surface, _, [:lasso, :rpc, :runner_send_mismatch], _, _}
    Settle.unlisten(mismatches)
  end

  defp lost?(schedule, {today, hedged} = result),
    do:
      match?({:ok, _}, today.reply) and not match?({:ok, _}, hedged.reply) and
        not known_loss?(schedule, result)

  # Two phases mean a provider that recovers. The hedge met its trouble, and someone else was
  # asked last.
  defp known_loss?([_first, second | _], {today, %{reply: reply, calls: [_, hedge | later]}}),
    do:
      match?({:ok, _}, today.reply) and length(second) == 2 and hedge == 1 and
        Enum.sum(later) > 0 and retryable?(reply)

  # Each schedule's two worlds are opened first, so its reads run side by side.
  defp run(schedules) do
    worlds =
      for schedule <- schedules, opts <- [[], [after: @after_ms]] do
        world = open!(length(schedule), opts)

        for {fleet, phases} <- Enum.zip(world.fleets, schedule),
            do: behave(world, fleet, @balance, phases)

        world
      end

    try do
      worlds
      |> Enum.map(&Task.async(fn -> read(&1) end))
      |> Task.await_many(30_000)
      |> Enum.chunk_every(2)
      |> Enum.map(fn [today, hedged] -> {today, hedged} end)
    after
      Enum.each(worlds, &close!/1)
    end
  end

  # The first provider is in trouble more often than not, or no hedge would go.
  defp draw(_round, random) do
    {count, random} = pick([3, 3, 4], random)
    {first, random} = pick([:slow, :hang, :hang, :fails_late, :any], random)
    {first, random} = phases(first, random)
    {rest, random} = Enum.map_reduce(2..count, random, fn _, acc -> phases(:any, acc) end)
    {[first | rest], random}
  end

  defp phases(:any, random) do
    {kind, random} =
      pick([:ok, :ok, :slow, :hang, :fails, :fails_late, :refuses, :recovers], random)

    phases(kind, random)
  end

  defp phases(:ok, random), do: {[{:infinity, @answer}], random}
  defp phases(:hang, random), do: {[{:infinity, :hang}], random}

  defp phases(:slow, random) do
    {ms, random} = pick([50, 250, 400], random)
    {[{:infinity, {:slow, ms, @answer}}], random}
  end

  defp phases(:fails, random) do
    {action, random} = pick([@broken, @error, {:disconnect, 1011}], random)
    {[{:infinity, action}], random}
  end

  defp phases(:fails_late, random) do
    {ms, random} = pick([250, 400], random)
    {action, random} = pick([@broken, @error, @missing, @busy], random)
    {[{:infinity, {:slow, ms, action}}], random}
  end

  defp phases(:refuses, random) do
    {action, random} = pick([@missing, @busy], random)
    {[{:infinity, action}], random}
  end

  # Only trouble that a fresh send can survive goes away within a read.
  defp phases(:recovers, random) do
    {action, random} = pick([@missing, @busy, :hang], random)
    {[{350, action}, {:infinity, @answer}], random}
  end

  defp pick(options, random) do
    {n, random} = :rand.uniform_s(length(options), random)
    {Enum.at(options, n - 1), random}
  end
end
