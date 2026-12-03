# Lists every leaf result that differs between two recordings, and every export or case one of
# them lacks. Exits 1 when anything differs. Results pair by the position of their case's input;
# an input built from a build's own request context differs in shape between builds, so inputs
# are shown, not compared.
[base_file, head_file] = System.argv()
read = fn file -> file |> File.read!() |> :erlang.binary_to_term() end
{base, head} = {read.(base_file), read.(head_file)}

removed =
  for {module, functions} <- base.exports,
      function <- functions,
      function not in Map.get(head.exports, module, []),
      do: {module, function}

for {module, {name, arity}} <- removed,
    do: IO.puts("REMOVED #{inspect(module)}.#{name}/#{arity}")

for {module, name, arity} <- head.uncovered,
    do: IO.puts("UNCOVERED #{inspect(module)}.#{name}/#{arity}")

differing =
  for {key, base_results} <- Enum.sort(base.cases) do
    head_results = Map.get(head.cases, key, [])

    differences =
      if length(head_results) != length(base_results) do
        [{:input_count, length(base_results), length(head_results)}]
      else
        for {{position, input, left}, {head_position, _head_input, right}} <-
              Enum.zip(base_results, head_results),
            position !== head_position or left !== right,
            do:
              {input, left,
               if(position === head_position, do: right, else: {:position, head_position})}
      end

    {module, name, arity} = key

    IO.puts(
      "#{inspect(module)}.#{name}/#{arity}: #{length(base_results)} inputs, #{length(differences)} differ"
    )

    for {input, left, right} <- Enum.take(differences, 2) do
      IO.puts("  input: " <> inspect(input, limit: 12, printable_limit: 120))
      IO.puts("   base: " <> inspect(left, limit: 25, printable_limit: 200))
      IO.puts("   head: " <> inspect(right, limit: 25, printable_limit: 200))
    end

    length(differences)
  end

only_one =
  for key <- Enum.sort(Map.keys(head.cases) -- Map.keys(base.cases)),
      do: IO.puts("ONLY IN HEAD #{inspect(key)}")

unreached =
  for {{module, name, arity}, 0} <- Enum.sort(Map.get(head, :core_reach, %{})),
      do: IO.puts("UNREACHED #{inspect(module)}.#{name}/#{arity}")

total = Enum.sum(differing)
inputs = base.cases |> Map.values() |> Enum.map(&length/1) |> Enum.sum()

IO.puts(
  "#{map_size(base.cases)} functions, #{inputs} inputs, #{total} differ, #{length(removed)} exports removed, " <>
    "#{length(head.uncovered)} uncovered, #{length(only_one)} only in head, #{length(unreached)} core exports unreached"
)

if total + length(removed) + length(head.uncovered) + length(only_one) > 0, do: System.halt(1)
