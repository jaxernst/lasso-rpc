# Serial walk against: the hedged walk with the known-reached filter, the same with the move,
# and the serial walk with the move. Splits every comparison by provider count.
alias Lasso.Test.{EngineSimulation, HedgeFleet}
serial = %{settle: :first_accepted, max_sends: 3, hedge: :none}
within = Map.merge(serial, %{hedge: :budgeted})
spare = Map.merge(within, %{hedge_send: :spare})
seeds = String.to_integer(System.get_env("SEEDS", "20000"))
cd = String.to_existing_atom(System.get_env("COOLDOWN", "default"))

run = fn policy, fleet, walk, filter, move ->
  System.put_env("HEDGE_KNOWN_REACHED", filter)
  System.put_env("MOVE_ON_TIMEOUT", move)
  r = EngineSimulation.run(policy, 2_000, fleet, walk)
  [at] = for {at, {:finish, _}} <- r.log, do: at
  {HedgeFleet.served(fleet, r), at, length(r.sends)}
end

kind = fn {s, st, _}, {x, xt, _} ->
  cond do
    s != :error and x == :error -> :lost
    s == :error and x != :error -> :gained
    s != :error and xt > st -> :later
    s != :error and xt < st -> :sooner
    true -> :same
  end
end

t =
  Enum.reduce(1..seeds, %{}, fn seed, t ->
    %{fleet: fleet, hedge_after: h, spare?: sp} = HedgeFleet.draw(seed, cd)
    providers = length(Enum.uniq(Enum.map(fleet, & &1.instance)))
    hedged = if sp, do: spare, else: within
    hw = HedgeFleet.walk(hedge_after: h)
    s = run.(serial, fleet, HedgeFleet.walk(), "0", "0")

    arms = %{
      r2: run.(hedged, fleet, hw, "0", "0"),
      filter: run.(hedged, fleet, hw, "1", "0"),
      filter_move: run.(hedged, fleet, hw, "1", "1"),
      serial_move: run.(serial, fleet, HedgeFleet.walk(), "0", "1")
    }

    t = Map.update(t, {:sends, :serial}, elem(s, 2), &(&1 + elem(s, 2)))
    t = Map.update(t, {:providers, providers}, 1, &(&1 + 1))

    Enum.reduce(arms, t, fn {arm, x}, t ->
      k = kind.(s, x)
      t = Map.update(t, {:sends, arm}, elem(x, 2), &(&1 + elem(x, 2)))
      t = Map.update(t, {arm, k}, 1, &(&1 + 1))
      t = Map.update(t, {arm, k, min(providers, 3)}, 1, &(&1 + 1))
      if k == :lost, do: Map.update(t, {arm, :lost_seeds}, [{seed, providers}], &[{seed, providers} | &1]), else: t
    end)
  end)

IO.puts("== #{cd} cooldown, seeds 1..#{seeds}")
for {{:providers, p}, c} <- Enum.sort(t), do: IO.puts("fleets with #{p} providers: #{c}")
IO.puts("serial sends per read: #{Float.round(t[{:sends, :serial}] / seeds, 3)}")

for arm <- [:r2, :filter, :filter_move, :serial_move] do
  counts = for k <- [:lost, :gained, :later, :sooner], do: "#{k} #{Map.get(t, {arm, k}, 0)}"
  split =
    for k <- [:lost, :gained], p <- [1, 2, 3],
        do: "#{k}@#{if p == 3, do: "3+", else: p}p #{Map.get(t, {arm, k, p}, 0)}"
  IO.puts("#{arm}: #{Enum.join(counts, ", ")}; sends per read #{Float.round(t[{:sends, arm}] / seeds, 3)}")
  IO.puts("  by providers: #{Enum.join(split, ", ")}")
  IO.puts("  lost {seed, providers}: #{inspect(Enum.reverse(Map.get(t, {arm, :lost_seeds}, [])), limit: :infinity)}")
end
