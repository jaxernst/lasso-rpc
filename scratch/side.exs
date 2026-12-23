# Serial walk today against the same walk with one side request: after a delay, one extra
# request to another provider, outside the walk. The walk is unchanged, so the side request is
# computed from the serial run: it answers first and ends the read, or it is dropped; a walk
# that ends in a retryable failure waits for it within the deadline; a definitive error ends
# the read at once. SIDE_FILTER=1 sends it only to a provider whose head has reached the block.
# SIDE_MODE=search runs the 20,000 seeds of one COOLDOWN; SIDE_MODE=enum the exhaustive fleets.
alias Lasso.Test.{EngineSimulation, HedgeFleet}
System.put_env("HEDGE_KNOWN_REACHED", "0")
System.put_env("MOVE_ON_TIMEOUT", "0")
serial = %{settle: :first_accepted, max_sends: 3, hedge: :none}
deadline = 2_000
height = HedgeFleet.height()
filter? = System.get_env("SIDE_FILTER") == "1"

at_time = fn u, t ->
  case u do
    %{catchup: {at, head, result}} when t >= at -> %{u | head: head, result: result}
    u -> u
  end
end

available? = fn u, t ->
  not Map.get(u, :circuit, false) and not Map.has_key?(u, :refusal) and
    case u.gate do
      :open -> true
      {:blocked_until, at, _} -> at <= t
      _blocked -> false
    end
end

reached? = fn u -> is_integer(u.head) and u.head >= height end

side = fn fleet, run, delay ->
  sent = for {at, {:sent, _id, route}} <- run.log, do: {at, route}
  [finish_at] = for {at, {:finish, _}} <- run.log, do: at
  served = HedgeFleet.served(fleet, run)
  tried = for {at, route} <- sent, at <= delay, do: Map.get(Enum.at(fleet, route), :instance, route)

  definitive? =
    served == :error and
      Enum.any?(sent, fn {at, route} ->
        u = at_time.(Enum.at(fleet, route), at)
        match?({:failure, _, _, :terminal, _}, u.result) and at + u.delay <= finish_at
      end)

  target =
    if finish_at > delay,
      do:
        Enum.find(fleet, fn u ->
          u = at_time.(u, delay)
          Map.get(u, :instance, u.route) not in tried and available?.(u, delay) and
            (not filter? or reached?.(u))
        end)

  side_at =
    case target && at_time.(target, delay) do
      %{result: {:ok, _}, delay: d} when delay + d < deadline -> delay + d
      _none -> nil
    end

  {result, at} =
    cond do
      side_at && side_at < finish_at -> {:side, side_at}
      served != :error -> {served, finish_at}
      definitive? -> {:error, finish_at}
      side_at -> {:side, side_at}
      true -> {:error, finish_at}
    end

  walk_sends = if result == :side, do: Enum.count(sent, fn {a, _} -> a < side_at end), else: length(sent)
  {result, at, walk_sends + if(target, do: 1, else: 0), served, finish_at, length(sent)}
end

kind = fn {s, st}, {x, xt} ->
  cond do
    s != :error and x == :error -> :lost
    s == :error and x != :error -> :gained
    s != :error and xt > st -> :later
    s != :error and xt < st -> :sooner
    true -> :same
  end
end

tally = fn t, fleet, delay, label ->
  run = EngineSimulation.run(serial, deadline, fleet, HedgeFleet.walk())
  {x, xt, xs, s, st, ss} = side.(fleet, run, delay)
  providers = min(length(Enum.uniq(Enum.map(fleet, &Map.get(&1, :instance, &1.route)))), 3)
  k = kind.({s, st}, {x, xt})
  t
  |> Map.update(k, 1, &(&1 + 1))
  |> Map.update({k, providers}, 1, &(&1 + 1))
  |> Map.update(:serial_sends, ss, &(&1 + ss))
  |> Map.update(:side_sends, xs, &(&1 + xs))
  |> Map.update(:cases, 1, &(&1 + 1))
  |> then(fn t -> if k == :lost, do: Map.update(t, :lost_cases, [label], &[label | &1]), else: t end)
end

report = fn t, title ->
  n = t[:cases]
  IO.puts("== #{title}, side filter #{filter?}, #{n} cases")
  for k <- [:lost, :gained, :later, :sooner],
      do: IO.puts("#{k} #{Map.get(t, k, 0)}: 1p #{Map.get(t, {k, 1}, 0)}, 2p #{Map.get(t, {k, 2}, 0)}, 3+p #{Map.get(t, {k, 3}, 0)}")
  IO.puts("sends per read: serial #{Float.round(t.serial_sends / n, 3)}, with side #{Float.round(t.side_sends / n, 3)}")
  IO.puts("lost cases: #{inspect(Enum.take(Map.get(t, :lost_cases, []), 10), limit: :infinity)}")
end

case System.get_env("SIDE_MODE", "search") do
  "search" ->
    cd = String.to_existing_atom(System.get_env("COOLDOWN", "default"))
    t =
      Enum.reduce(1..20_000, %{}, fn seed, t ->
        %{fleet: fleet, hedge_after: h} = HedgeFleet.draw(seed, cd)
        tally.(t, fleet, h, seed)
      end)
    report.(t, "search, #{cd} cooldown")

  "enum" ->
    missing = fn r -> {:failure, r, :block_not_available, :fallback, %{}} end
    behaviours = %{
      answer_fast: fn r -> {{:ok, r}, 20, nil, nil} end,
      answer_slow: fn r -> {{:ok, r}, 400, nil, nil} end,
      answer_late: fn r -> {{:ok, r}, 1_500, nil, nil} end,
      fail_fast: fn r -> {{:failure, r, :network_error, :fallback, %{}}, 20, nil, nil} end,
      fail_slow: fn r -> {{:failure, r, :network_error, :fallback, %{}}, 400, nil, nil} end,
      hang: fn _r -> {:hang, 0, nil, nil} end,
      terminal: fn r -> {{:failure, r, :invalid_params, :terminal, %{}}, 20, nil, nil} end,
      revert: fn r -> {{:failure, r, :execution_revert, :terminal, %{}}, 20, nil, nil} end,
      missing: fn r -> {missing.(r), 20, 99, nil} end,
      catchup: fn r -> {missing.(r), 20, 99, {1_300, 100, {:ok, r}}} end
    }
    names = Map.keys(behaviours) |> Enum.sort()
    build = fn combo, instances ->
      combo |> Enum.with_index() |> Enum.map(fn {name, r} ->
        {result, delay, head, catchup} = behaviours[name].(r)
        turn = HedgeFleet.turn(r, if(result == :hang, do: {:ok, r}, else: result), delay, :open)
        u = %{turn | instance: Enum.at(instances, r), head: head, kind: if(name == :revert, do: :revert, else: turn.kind)}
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
    combos = fn n -> Enum.reduce(1..n, [[]], fn _, acc -> for c <- acc, x <- names, do: c ++ [x] end) end
    t =
      for n <- 1..4, part <- partitions.(n), combo <- combos.(n), reduce: %{} do
        t -> tally.(t, build.(combo, part), 200, Enum.zip(combo, part))
      end
    report.(t, "exhaustive, routes up to 4, side after 200 ms")
end
