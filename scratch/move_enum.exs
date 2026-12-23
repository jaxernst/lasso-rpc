# Exhaustive serial walk against the serial walk with a timed-out instance's other routes moved
# behind the other providers, split by provider count, with each loss classified by cause.
alias Lasso.Test.{EngineSimulation, HedgeFleet}
serial = %{settle: :first_accepted, max_sends: String.to_integer(System.get_env("MAX_SENDS", "3")), hedge: :none}
missing = fn r -> {:failure, r, :block_not_available, :fallback, %{}} end
behaviours = %{
  answer_fast: fn r -> {{:ok, r}, 20, nil, nil} end,
  answer_slow: fn r -> {{:ok, r}, 400, nil, nil} end,
  answer_late: fn r -> {{:ok, r}, 1_500, nil, nil} end,
  fail_fast: fn r -> {{:failure, r, :network_error, :fallback, %{}}, 20, nil, nil} end,
  fail_slow: fn r -> {{:failure, r, :network_error, :fallback, %{}}, 400, nil, nil} end,
  hang: fn _r -> {:hang, 0, nil, nil} end,
  terminal: fn r -> {{:failure, r, :invalid_params, :terminal, %{}}, 20, nil, nil} end,
  missing: fn r -> {missing.(r), 20, 99, nil} end,
  catchup: fn r -> {missing.(r), 20, 99, {1_300, 100, {:ok, r}}} end
}
names = Map.keys(behaviours) |> Enum.sort()
build = fn combo, instances ->
  combo |> Enum.with_index() |> Enum.map(fn {name, r} ->
    {result, delay, head, catchup} = behaviours[name].(r)
    turn = HedgeFleet.turn(r, if(result == :hang, do: {:ok, r}, else: result), delay, :open)
    u = Map.put(%{turn | instance: Enum.at(instances, r), head: head}, :kind, name)
    u = if result == :hang, do: %{u | result: :hang}, else: u
    if catchup, do: Map.put(u, :catchup, catchup), else: u
  end)
end
partitions = fn n ->
  Enum.reduce(0..(n - 1), [[]], fn _, acc ->
    for p <- acc, i <- 0..length(p), Enum.count(p, &(&1 == i)) < 2,
        i <= Enum.max([-1 | p]) + 1, do: p ++ [i]
  end)
end
outcome = fn fleet, move ->
  System.put_env("MOVE_ON_TIMEOUT", move)
  run = EngineSimulation.run(serial, 2_000, fleet, HedgeFleet.walk())
  [at] = for {at, {:finish, _}} <- run.log, do: at
  {HedgeFleet.served(fleet, run), at, Enum.map(run.sends, &elem(&1, 1))}
end
cause = fn combo, part, {{:answer, sr}, _, _}, {_, _, ms} ->
  hung = hd(part)
  ahead = ms |> Enum.drop(1) |> Enum.map(&Enum.at(combo, &1))
  cond do
    Enum.at(part, sr) != hung -> :pinned_early_ask
    :terminal in ahead -> :definitive_error_ahead
    Enum.any?(ahead, &(&1 in [:hang, :answer_late])) -> :hang_ahead_to_deadline
    sr not in ms -> :send_cap
    true -> :other
  end
end
combos = fn n -> Enum.reduce(1..n, [[]], fn _, acc -> for c <- acc, x <- names, do: c ++ [x] end) end
max_n = String.to_integer(System.get_env("MAX_N", "4"))
tally =
  for n <- 1..max_n, part <- partitions.(n), combo <- combos.(n), reduce: %{} do
    t ->
      fleet = build.(combo, part)
      s = outcome.(fleet, "0")
      m = outcome.(fleet, "1")
      {sa, st, _} = s
      {ma, mt, _} = m
      key =
        cond do
          sa != :error and ma == :error -> :lost
          sa == :error and ma != :error -> :gained
          sa != :error and mt > st -> :later
          sa != :error and mt < st -> :sooner
          true -> :same
        end
      p = length(Enum.uniq(part))
      t = Map.update(t, {n, p, key}, 1, &(&1 + 1))
      if key == :lost do
        c = cause.(combo, part, s, m)
        t = Map.update(t, {:cause, p, c}, 1, &(&1 + 1))
        Map.update(t, {:example, p, c}, [{Enum.zip(combo, part), s, m}], fn l ->
          if length(l) < 2, do: [{Enum.zip(combo, part), s, m} | l], else: l
        end)
      else
        t
      end
  end
IO.puts("== max_sends #{serial.max_sends}, routes up to #{max_n}")
for {{n, p, k}, c} <- Enum.sort(Enum.filter(tally, fn {k, _} -> tuple_size(k) == 3 and is_integer(elem(k, 0)) end)),
    k != :same, do: IO.puts("routes #{n}, providers #{p}, #{k}: #{c}")
for {{:cause, p, c}, v} <- Enum.sort(tally), do: IO.puts("lost, providers #{p}, #{c}: #{v}")
for {{:example, p, c}, l} <- Enum.sort(tally), ex <- l,
    do: IO.puts("example providers #{p} #{c}: #{inspect(ex)}")
