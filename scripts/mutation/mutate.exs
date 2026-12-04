defmodule Mutation do
  @tests ~w(
    test/lasso_core/classify_rulings_test.exs
    test/lasso_core/laws_test.exs
    test/lasso_core/second_shell_test.exs
    test/lasso_core/step_vectors_test.exs
    test/lasso_core/request_step_test.exs
    test/lasso_core/request_surface_test.exs
    test/lasso_core/hedge_claim_vectors_test.exs
    test/lasso_core/vectors_test.exs
  )
  @witnessed "test/lasso_core/request_step_test.exs"
  @def_forms [:def, :defp]
  @comparisons %{:< => :<=, :<= => :<, :> => :>=, :>= => :>, :== => :!=, :!= => :==}
  @logical %{and: :or, or: :and, &&: :||, ||: :&&}
  @arithmetic [:+, :-, :*, :div]
  @budget_calls [
    :admit_candidate,
    :reserve_dispatch,
    :attempt_deadline_us,
    :deadline_denied?,
    :remaining_ms
  ]
  @ending_macros [
    :response,
    :deadline,
    :transport_failure,
    :predispatch_failure,
    :invalid_response
  ]

  def main([file | args]) do
    unless Regex.match?(~r{^lib/lasso_core/(?:[a-z0-9_]+/)*[a-z0-9_]+\.ex$}, file),
      do: raise("expected a source file under lib/lasso_core/")

    {options, [], []} =
      OptionParser.parse(args,
        strict: [
          limit: :integer,
          only: :string,
          inventory: :boolean,
          expect: :string,
          witnesses: :boolean,
          timeout: :integer
        ]
      )

    Code.put_compiler_option(:ignore_module_conflict, true)

    {:ok, compiled, _warnings} =
      Kernel.ParallelCompiler.compile(Path.wildcard("lib/lasso_core/**/*.ex"))

    original = File.read!(file)
    ast = parse(original)
    [{module, beam}] = Code.compile_quoted(unmark(ast), file)
    true = module in compiled
    request = if module == LassoCore.Request, do: beam, else: request_beam()
    types = Mutation.Shapes.types(request)
    commands = Mutation.Shapes.shapes(types, :command)
    mutations = inventory(ast, commands, file)

    if options[:inventory] do
      Enum.each(mutations, fn {id, path, line, kind, old, new} ->
        IO.puts(Enum.join([id, line, kind, inspect(path), diff(old, new)], "\t"))
      end)
    else
      run(file, ast, module, beam, mutations, options)
    end
  end

  defp request_beam do
    [{LassoCore.Request, beam}] = Code.compile_file("lib/lasso_core/request.ex")
    beam
  end

  defp parse(source) do
    Code.string_to_quoted!(source,
      literal_encoder: fn value, meta ->
        if is_integer(value) or value in [true, false, nil],
          do: {:ok, {:__block__, meta, [value]}},
          else: {:ok, value}
      end
    )
  end

  defp inventory(ast, commands, file) do
    descend(ast, [], 1, false, commands)
    |> Enum.uniq_by(fn {path, _line, _kind, _old, new} -> {path, strip(new)} end)
    |> Enum.map(fn {path, line, kind, old, new} ->
      key = {file, path, kind, strip(old), strip(new)}

      id =
        :crypto.hash(:sha256, :erlang.term_to_binary(key, [:deterministic]))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 12)

      {id, path, line, kind, old, new}
    end)
  end

  defp descend(node, path, line, in_def, commands) do
    line =
      case node do
        {_, meta, _} when is_list(meta) -> Keyword.get(meta, :line, line)
        _ -> line
      end

    in_def =
      in_def or match?({form, _, _} when form in @def_forms, node) or
        match?({:@, _, [{:evidence, _, [_]}]}, node)

    local = candidates(node, in_def, commands)

    at_node =
      Enum.map(local, fn {kind, changed, site} ->
        {path, site || line, kind, node, changed}
      end)

    children =
      cond do
        is_list(node) -> node
        is_tuple(node) and tuple_size(node) == 2 -> Tuple.to_list(node)
        match?({_, _, args} when is_list(args), node) -> [elem(node, 0), elem(node, 2)]
        true -> []
      end

    indexed =
      if tuple_size_if(node) == 3, do: Enum.zip(children, [0, 2]), else: Enum.with_index(children)

    at_node ++
      Enum.flat_map(indexed, fn {child, index} ->
        descend(child, path ++ [index], line, in_def, commands)
      end)
  end

  defp tuple_size_if(value) when is_tuple(value), do: tuple_size(value)
  defp tuple_size_if(_), do: 0
  defp at(value, index) when is_tuple(value), do: elem(value, index)
  defp at(value, index), do: Enum.at(value, index)
  defp replace(_value, [], with_value), do: with_value

  defp replace(value, [index | rest], with_value) do
    child = replace(at(value, index), rest, with_value)

    if is_tuple(value),
      do: put_elem(value, index, child),
      else: List.replace_at(value, index, child)
  end

  defp candidates({:__block__, meta, values}, _in_def, _commands) when length(values) > 1 do
    clauses(values, @def_forms)
    |> Enum.map(fn {kind, changed, line} -> {kind, {:__block__, meta, changed}, line} end)
  end

  defp candidates({:__block__, meta, [value]}, true, _) when is_integer(value),
    do: offsets(value, fn x -> {:__block__, meta, [x]} end, "integer")

  defp candidates({:__block__, meta, [value]}, true, _) when value in [nil, true, false] do
    replacement = %{nil: false, false: true, true: false}[value]
    [{"literal-flip", {:__block__, meta, [replacement]}, nil}]
  end

  defp candidates({op, meta, [left, right]}, true, _)
       when is_map_key(@comparisons, op) or is_map_key(@logical, op) do
    if is_map_key(@comparisons, op) do
      swap = {"comparison", {@comparisons[op], meta, [left, right]}, nil}
      changes = [{left, right, 0}, {right, left, 1}]

      arithmetic =
        for {{aop, _, _} = expr, _, slot} <- changes,
            aop in @arithmetic,
            {kind, shifted, line} <- offsets(expr, & &1, "comparison-arithmetic") do
          {kind, {op, meta, List.replace_at([left, right], slot, shifted)}, line}
        end

      [swap | arithmetic]
    else
      [{"logic", {@logical[op], meta, [left, right]}, nil}]
    end
  end

  defp candidates({op, _, [expr]}, true, _) when op in [:not, :!],
    do: [{"remove-negation", expr, nil}]

  defp candidates({{:., _, [_module, name]} = call, meta, args}, true, _)
       when name in @budget_calls do
    slot = if name == :reserve_dispatch, do: 3, else: 1

    offsets(Enum.at(args, slot), & &1, "budget-clock")
    |> Enum.map(fn {kind, shifted, line} ->
      {kind, {call, meta, List.replace_at(args, slot, shifted)}, line}
    end)
  end

  defp candidates({form, meta, [value, [do: arms]]}, true, _)
       when form in [:case, :with] and is_list(arms) do
    Enum.map(clauses(arms, [:->]), fn {kind, changed, line} ->
      {kind, {form, meta, [value, [do: changed]]}, line}
    end)
  end

  defp candidates({:%{}, meta, [{:|, pipe, [map, fields]}]}, true, _) do
    Enum.with_index(fields, fn {field, _}, index ->
      replacement =
        case List.delete_at(fields, index) do
          [] -> map
          remaining -> {:%{}, meta, [{:|, pipe, [map, remaining]}]}
        end

      {"delete-update-#{field}", replacement, nil}
    end)
  end

  defp candidates({left, commands}, true, shapes) when is_list(commands) do
    if command_list?(commands, shapes) do
      returned =
        case left do
          {name, _, nil} when name in [:request, :state] ->
            []

          {_, meta, args} when is_list(args) ->
            case Macro.prewalk({nil, [], args}, nil, fn
                   {name, _, nil} = variable, nil when name in [:request, :state] ->
                     {variable, variable}

                   node, seen ->
                     {node, seen}
                 end) do
              {_, nil} -> []
              {_, input} -> [{"return-input-state", {input, commands}, meta[:line]}]
            end

          _ ->
            []
        end

      if commands == [:refuse_method] and match?({:request, _, nil}, left),
        do: [
          {"refusal-recovering", {{:%{}, [], [{:|, [], [left, [recovering: true]]}]}, commands},
           nil}
        ],
        else: returned
    else
      []
    end
  end

  defp candidates(list, true, shapes) when is_list(list) do
    cond do
      command_list?(list, shapes) ->
        list_mutations(list, shapes)

      match?([{:|, _, [head, _]}] when is_atom(head), list) ->
        [{:|, meta, [head, tail]}] = list
        if head in shapes, do: [{"drop-command-head", tail, meta[:line]}], else: []

      true ->
        []
    end
  end

  defp candidates(_, _, _), do: []

  defp offsets(value, wrap, kind) do
    for {operator, label} <- [{:+, "plus"}, {:-, "minus"}] do
      changed =
        if is_integer(value),
          do: apply(Kernel, operator, [value, 1]),
          else: {operator, [], [value, 1]}

      {"#{kind}-#{label}-one", wrap.(changed), nil}
    end
  end

  defp clauses(values, forms) do
    for {{form, meta, _} = clause, index} <- Enum.with_index(values),
        form in forms,
        mutation <- clause_changes(values, clause, index, meta),
        do: mutation
  end

  defp clause_changes(values, clause, index, meta) do
    deletion = {"delete-clause", List.delete_at(values, index), meta[:line]}
    following = Enum.at(values, index + 1)

    case {signature(clause), signature(following)} do
      {{name, patterns}, {name, other}} when length(patterns) == length(other) ->
        if Enum.zip_with(patterns, other, &compatible?/2) |> Enum.all?() do
          swapped =
            values |> List.replace_at(index, following) |> List.replace_at(index + 1, clause)

          [deletion, {"swap-overlapping-clauses", swapped, meta[:line]}]
        else
          [deletion]
        end

      _ ->
        [deletion]
    end
  end

  defp signature({:->, _, [patterns, _]}), do: {:arrow, patterns}

  defp signature({form, _, [head | _]}) when form in @def_forms do
    {name, _, patterns} = unguard(head)
    {{form, name}, patterns || []}
  end

  defp signature(_), do: nil
  defp unguard({:when, _, [head | _]}), do: head
  defp unguard(head), do: head

  defp compatible?({:__block__, _, [a]}, b), do: compatible?(a, b)
  defp compatible?(a, {:__block__, _, [b]}), do: compatible?(a, b)
  defp compatible?({:when, _, [a | _]}, b), do: compatible?(a, b)
  defp compatible?(a, {:when, _, [b | _]}), do: compatible?(a, b)
  defp compatible?({:=, _, [a, b]}, c), do: compatible?(a, c) and compatible?(b, c)
  defp compatible?(a, {:=, _, [b, c]}), do: compatible?(a, b) and compatible?(a, c)
  defp compatible?({name, _, nil}, _) when is_atom(name), do: true
  defp compatible?(_, {name, _, nil}) when is_atom(name), do: true

  defp compatible?({:%{}, _, a}, {:%{}, _, b}) do
    b = Map.new(b)
    Enum.all?(a, fn {key, value} -> not Map.has_key?(b, key) or compatible?(value, b[key]) end)
  end

  defp compatible?({:{}, _, a}, {:{}, _, b}), do: compatible_lists?(a, b)

  defp compatible?({:{}, _, _}, b) when is_atom(b) or (is_tuple(b) and tuple_size(b) == 2),
    do: false

  defp compatible?(a, {:{}, _, _}) when is_atom(a) or (is_tuple(a) and tuple_size(a) == 2),
    do: false

  defp compatible?(a, b) when is_tuple(a) and tuple_size(a) == 2 and is_atom(b), do: false
  defp compatible?(a, b) when is_atom(a) and is_tuple(b) and tuple_size(b) == 2, do: false

  defp compatible?(a, b)
       when is_tuple(a) and tuple_size(a) == 2 and is_tuple(b) and tuple_size(b) == 2,
       do: compatible_lists?(Tuple.to_list(a), Tuple.to_list(b))

  defp compatible?(a, b) when is_list(a) and is_list(b), do: compatible_lists?(a, b)

  defp compatible?({{:., _, [_, a]}, _, _}, {{:., _, [_, b]}, _, _})
       when a in @ending_macros and b in @ending_macros,
       do: a == b

  defp compatible?(a, b) when is_tuple(a) or is_tuple(b), do: true
  defp compatible?(a, b), do: a === b

  defp compatible_lists?(a, b),
    do: length(a) == length(b) and Enum.all?(Enum.zip_with(a, b, &compatible?/2))

  defp command_list?(list, shapes),
    do: list != [] and Enum.all?(list, &(not is_nil(command_shape(&1, shapes))))

  defp command_shape(atom, shapes) when is_atom(atom), do: Enum.find(shapes, &(&1 == atom))

  defp command_shape({tag, _}, shapes) when is_atom(tag),
    do: Enum.find(shapes, &match?({^tag, _}, &1))

  defp command_shape({:{}, _, [tag, _, _]}, shapes),
    do: Enum.find(shapes, &match?({^tag, _, _}, &1))

  defp command_shape(_, _), do: nil

  defp list_mutations(commands, shapes) do
    for(
      {command, i} <- Enum.with_index(commands),
      do:
        [{"drop-command-#{i}", List.delete_at(commands, i), nil}] ++
          case sibling(command, shapes) do
            nil -> []
            other -> [{"replace-command-#{i}", List.replace_at(commands, i, other), nil}]
          end ++
          case Enum.fetch(commands, i + 1) do
            {:ok, next} when next != command ->
              [
                {"swap-commands-#{i}",
                 commands |> List.replace_at(i, next) |> List.replace_at(i + 1, command), nil}
              ]

            _ ->
              []
          end
    )
    |> List.flatten()
  end

  defp sibling(command, shapes) when is_atom(command) do
    atoms = Enum.filter(shapes, &is_atom/1)

    case Enum.split_while(atoms, &(&1 != command)) do
      {_, [_, next | _]} -> next
      {[first | _], [_]} -> first
      _ -> nil
    end
  end

  defp sibling({tag, value}, shapes) when is_atom(tag) and is_atom(value) do
    Enum.find(shapes, fn
      {^tag, other} -> is_atom(other) and other != :__open_value__ and other != value
      _ -> false
    end)
  end

  defp sibling({:{}, meta, [tag, left, right]}, shapes) do
    Enum.find_value(shapes, fn
      {^tag, ^left, other} when other != :__open_value__ and other != right ->
        {:{}, meta, [tag, left, other]}

      _ ->
        nil
    end)
  end

  defp sibling(_, _), do: nil

  defp unmark(ast) do
    Macro.prewalk(ast, fn
      {:__block__, _, [value]} when is_integer(value) or value in [true, false, nil] -> value
      other -> other
    end)
  end

  defp strip(ast) do
    Macro.prewalk(ast, fn
      {form, meta, args} when is_list(meta) -> {form, [], args}
      other -> other
    end)
  end

  defp diff({:__block__, _, old}, {:__block__, _, new}) when length(old) > 1, do: diff(old, new)

  defp diff({form, _, [value, [do: old]]}, {form, _, [value, [do: new]]})
       when form in [:case, :with],
       do: diff(old, new)

  defp diff(old, new) do
    cond do
      is_list(old) and is_list(new) and length(old) > 1 ->
        {a, b} = changed_slice(old, new)
        "#{compact(a)} → #{compact(b)}"

      true ->
        "#{compact(old)} → #{compact(new)}"
    end
  end

  defp changed_slice([same | left], [same | right]), do: changed_slice(left, right)

  defp changed_slice(left, right) do
    pair = trim_suffix(Enum.reverse(left), Enum.reverse(right))
    {Enum.reverse(elem(pair, 0)), Enum.reverse(elem(pair, 1))}
  end

  defp trim_suffix([same | left], [same | right]), do: trim_suffix(left, right)
  defp trim_suffix(left, right), do: {left, right}
  defp compact(ast), do: ast |> Macro.to_string() |> String.replace(~r/\s+/, " ")

  defp run(file, ast, module, beam, mutations, options) do
    ExUnit.start(
      autorun: false,
      formatters: [Mutation.Formatter],
      seed: 0,
      max_cases: 1,
      timeout: options[:timeout] || 60_000
    )

    Process.register(self(), :mutation_results)
    modules = Enum.flat_map(@tests, &load_test(&1, options[:witnesses]))
    Process.put(:initial_suite, true)
    verify_green(modules)
    selected = select(mutations, options)
    start = System.monotonic_time(:millisecond)

    statuses =
      Map.new(selected, fn {id, path, line, kind, old, new} ->
        changed = replace(ast, path, new)
        {status, detail} = trial(file, changed, module, beam, modules)
        IO.puts(Enum.join([id, "#{file}:#{line}", kind, status, detail, diff(old, new)], "\t"))
        if options[:witnesses], do: Mutation.Witness.print_smallest(id)
        {id, status}
      end)

    counts = Enum.frequencies(Map.values(statuses))

    IO.puts(
      "summary #{inspect(counts)} elapsed_ms=#{System.monotonic_time(:millisecond) - start}"
    )

    if options[:expect], do: expect(statuses, options[:expect])
  end

  # Every survivor must be listed as surviving, with its reason, and every listed mutant must
  # still exist and end as listed, so a list written for older source fails until reviewed.
  defp expect(statuses, file) do
    listed =
      for line <- String.split(File.read!(file), "\n", trim: true),
          not String.starts_with?(line, "#"),
          into: %{} do
        [id, status, _reason] = String.split(line, "\t", parts: 3)
        {id, status}
      end

    problems =
      for {id, status} <- Enum.sort(statuses),
          status == "survived" and Map.get(listed, id) != "survived",
          do: "#{id} survived unexplained"

    problems =
      problems ++
        for {id, status} <- Enum.sort(listed),
            Map.get(statuses, id) != status,
            do: "#{id} listed #{status}, ended #{Map.get(statuses, id, "absent")}"

    Enum.each(problems, &IO.puts("EXPECT #{&1}"))
    IO.puts("expect #{length(problems)} problems against #{file}")
    if problems != [], do: System.halt(1)
  end

  defp select(mutations, options) do
    mutations =
      if options[:only] do
        selected = String.split(options[:only], ",")

        Enum.filter(mutations, fn {id, _, _, kind, _, _} -> id in selected or kind in selected end)
      else
        mutations
      end

    if options[:limit], do: Enum.take(mutations, options[:limit]), else: mutations
  end

  defp load_test(file, witnesses?) do
    source = File.read!(file)

    source =
      if file == @witnessed and witnesses?, do: Mutation.Witness.instrument(source), else: source

    # Fast failures keep the full generated walk from running for already killed mutants.
    source =
      String.replace(
        source,
        ~s(  test "every generated walk finishes once and disposes of each lease at most once"),
        ~s(  @tag :long_walk\n  test "every generated walk finishes once and disposes of each lease at most once")
      )

    for {module, _beam} <- Code.compile_string(source, file),
        function_exported?(module, :__ex_unit__, 0),
        do: module
  end

  defp verify_green(modules) do
    case suite(modules, []) do
      {[], total} -> IO.puts("baseline #{total} passed")
      {failures, _} -> raise("baseline failed: #{inspect(failures, limit: :infinity)}")
    end
  end

  defp trial(file, ast, module, beam, modules) do
    result =
      try do
        Code.with_diagnostics(fn -> Code.compile_quoted(unmark(ast), file) end)
        :compiled
      rescue
        error -> {:invalid, error |> Exception.message() |> String.split("\n") |> hd()}
      end

    try do
      case result do
        :compiled ->
          {fast, _} = suite(modules, exclude: [:long_walk])
          failures = if fast == [], do: elem(suite(modules, []), 0), else: fast

          case failures do
            [] -> {"survived", ""}
            _ -> {"killed", Enum.map_join(failures, "; ", fn {name, _} -> name end)}
          end

        {:invalid, message} ->
          {"invalid", message}
      end
    after
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, String.to_charlist(file), beam)
      :code.purge(module)
    end
  end

  defp suite(modules, filters) do
    ExUnit.configure([include: [], exclude: []] |> Keyword.merge(filters))

    unless Process.delete(:initial_suite) do
      Enum.each(modules, fn module ->
        ExUnit.Server.add_module(module, module.__ex_unit__(:config))
      end)
    end

    %{total: total, failures: count} = ExUnit.run()

    failures =
      for _ <- List.duplicate(nil, count) do
        receive do
          {:mutation_failure, name, state} -> {name, state}
        after
          2_000 -> raise "missing ExUnit failure"
        end
      end

    {Enum.sort(failures), total}
  end
end

defmodule Mutation.Formatter do
  use GenServer
  def init(_), do: {:ok, nil}

  def handle_cast({:test_finished, %{state: {:failed, _} = state} = test}, value) do
    send(:mutation_results, {:mutation_failure, "#{inspect(test.module)}: #{test.name}", state})
    {:noreply, value}
  end

  def handle_cast(_, value), do: {:noreply, value}
end

defmodule Mutation.Witness do
  @call "Request.step(input, observation)"
  def instrument(source) do
    true = String.contains?(source, @call)

    String.replace(
      source,
      @call,
      "Mutation.Witness.check(Request, input, observation, {expected, commands})"
    )
  end

  def check(request, input, observation, expected) do
    actual = request.step(input, observation)
    if actual !== expected, do: note(input, observation, expected, actual)
    actual
  catch
    kind, reason ->
      note(input, observation, expected, {:raised, kind, reason})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp note(input, observation, expected, actual),
    do: send(:mutation_results, {:mutation_vector, {input, observation, expected, actual}})

  defp drain(acc) do
    receive do
      {:mutation_vector, vector} -> drain([vector | acc])
    after
      0 -> acc
    end
  end

  def print_smallest(id) do
    case Enum.min_by(
           drain([]),
           fn {input, observation, _, _} ->
             byte_size(:erlang.term_to_binary({input, observation}))
           end,
           fn -> nil end
         ) do
      nil ->
        :ok

      vector ->
        fields =
          vector
          |> Tuple.to_list()
          |> Enum.map(&inspect(&1, limit: :infinity, printable_limit: :infinity))

        IO.puts(Enum.join(["vector", id | fields], "\t"))
    end
  end
end

Code.require_file("shapes.exs", __DIR__)
Mutation.main(System.argv())
