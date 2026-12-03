# The request machine's progress numbers, read from compiled modules: the distinct core
# functions the shell calls directly, with their call sites, and the branches left in the
# request driver (clauses of each case, receive and if, and each function clause after a
# function's first). The unguarded clauses of the driver's command interpreter, `perform` and
# `effect`, are counted apart: they dispatch on a command's tag and decide nothing; a guarded
# clause decides, so it counts as a branch. Branches outside those two and outside the
# `observe` functions, which only turn an effect's result into an observation, are counted
# again on their own: they are where the driver still decides.
#
# Core calls are split between the request path and the modules listed in `elsewhere`, which
# run apart from any one request, each with its reason.
# Usage: elixir scripts/core_progress.exs [EBIN], default _build/test.
ebin = List.first(System.argv(), "_build/test/lib/lasso/ebin")
beams = Path.wildcard(Path.join(ebin, "Elixir.*.beam"))

forms = fn path ->
  {:ok, {mod, [abstract_code: {:raw_abstract_v1, forms}]}} =
    :beam_lib.chunks(String.to_charlist(path), [:abstract_code])
  {mod, forms}
end

core? = fn mod -> String.starts_with?(Atom.to_string(mod), "Elixir.LassoCore") end

walk = fn walk, term, acc ->
  acc =
    case term do
      {:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args} -> [{:call, m, f, length(args)} | acc]
      {:case, _, _, clauses} -> [{:branches, length(clauses)} | acc]
      {:receive, _, clauses} -> [{:branches, length(clauses)} | acc]
      {:receive, _, clauses, _, _} -> [{:branches, length(clauses) + 1} | acc]
      {:if, _, clauses} -> [{:branches, length(clauses)} | acc]
      {:function, _, f, _, clauses} when f in [:perform, :effect] ->
        guarded = Enum.count(clauses, &match?({:clause, _, _, [_ | _], _}, &1))
        [{:dispatch, max(length(clauses) - guarded - 1, 0)}, {:branches, guarded} | acc]

      {:function, _, _, _, clauses} -> [{:branches, length(clauses) - 1} | acc]
      _ -> acc
    end

  cond do
    is_tuple(term) -> term |> Tuple.to_list() |> Enum.reduce(acc, &walk.(walk, &1, &2))
    is_list(term) -> Enum.reduce(term, acc, &walk.(walk, &1, &2))
    true -> acc
  end
end

elsewhere = %{
  Lasso.Core.Support.CircuitBreaker =>
    "a route's breaker, one process shared by every request on the route",
  Lasso.Config.FileSchema => "configuration loading at boot"
}

shell = for path <- beams, {mod, fs} = forms.(path), not core?.(mod), do: {mod, walk.(walk, fs, [])}

calls = for {mod, events} <- shell, {:call, m, f, a} <- events, core?.(m), do: {mod, {m, f, a}}
distinct = calls |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
IO.puts("direct core calls: #{length(distinct)} functions, #{length(calls)} sites, #{calls |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length()} shell modules")

{away, request_path} = Enum.split_with(calls, fn {mod, _mfa} -> Map.has_key?(elsewhere, mod) end)
IO.puts("request-path core calls: #{request_path |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length()} functions")

for {mod, reason} <- elsewhere,
    do: IO.puts("  elsewhere #{inspect(mod)}: #{away |> Enum.filter(&(elem(&1, 0) == mod)) |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length()} functions; #{reason}")

for driver <- [Lasso.RPC.RequestPipeline] do
  {_, events} = List.keyfind(shell, driver, 0)
  count = fn kind -> events |> Enum.map(fn {^kind, n} -> n; _ -> 0 end) |> Enum.sum() end
  IO.puts("driver branches #{inspect(driver)}: #{count.(:branches)}, command dispatch clauses: #{count.(:dispatch)}")

  {^driver, forms} = forms.(Path.join(ebin, "#{driver}.beam"))

  deciding =
    for {:function, _, name, _, _} = form <- forms,
        name not in [:perform, :effect] and not String.starts_with?(Atom.to_string(name), "observe"),
        {:branches, n} <- walk.(walk, form, []),
        reduce: 0,
        do: (acc -> acc + n)

  IO.puts("driver branches outside perform, effect and observe: #{deciding}")
end

if System.get_env("LIST"), do: for(mfa <- Enum.sort(distinct), do: IO.puts("  #{inspect(mfa)}"))
