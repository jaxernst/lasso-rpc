defmodule Lasso.Test.Differential.Reach do
  @moduledoc """
  Which constructors of the request machine's declared `observation` and `command` types the
  scored runs reached.

      reach FILE...

  A constructor is one alternative of the type with each position whose type is a finite set of
  atoms, such as a boolean or `openness()`, fixed to one of them; any other position, such as an
  integer, a string, a map or a nested record, matches any value. Each file is a recording,
  whose machine logs hold steps, or a list of `{observation, commands}` pairs a test run
  collected. Every constructor must be reached by some file; the run fails on any that is not.
  """

  @machine LassoCore.Request

  def main(files) do
    pairs = Enum.flat_map(files, &pairs/1)
    {reached, unreached} = check(pairs)

    for {type, constructor} <- unreached,
        do: IO.puts("UNREACHED #{type} #{inspect(constructor)}")

    IO.puts(
      "reach: #{length(pairs)} steps, #{reached} constructors reached, #{length(unreached)} unreached"
    )

    if unreached != [] or pairs == [], do: System.halt(1)
  end

  @doc "How many constructors the steps reached and every `{type, constructor}` they did not."
  def check(pairs) do
    observations = constructors(:observation)
    commands = constructors(:command)

    seen =
      MapSet.new(
        for {o, cs} <- pairs,
            term <- [{:observation, o} | for(c <- cs, do: {:command, c})],
            do: term
      )

    reached_by = fn type, constructor ->
      Enum.any?(seen, fn {t, term} -> t == type and matches?(term, constructor) end)
    end

    all = for(c <- observations, do: {:observation, c}) ++ for(c <- commands, do: {:command, c})
    unreached = Enum.reject(all, fn {type, c} -> reached_by.(type, c) end)
    {length(all) - length(unreached), unreached}
  end

  @doc "Every constructor of the machine's type `name`."
  def constructors(name) do
    types = types(@machine)

    types
    |> Map.fetch!({@machine, name, 0})
    |> alternatives(types)
    |> Enum.flat_map(&expand(&1, types))
  end

  @doc """
  Collects every observation the machine is given in this test run, with the commands it
  returned, and writes them to `file` after the suite.
  """
  def attach(file) do
    collector =
      spawn(fn ->
        Code.ensure_loaded!(@machine)
        :erlang.trace_pattern({@machine, :step, 2}, [{:_, [], [{:return_trace}]}], [:global])
        :erlang.trace(:all, true, [:call, {:tracer, self()}])
        :erlang.trace(self(), false, [:call])
        collect(%{}, [])
      end)

    ExUnit.after_suite(fn _ ->
      ref = :erlang.trace_delivered(:all)

      receive do
        {:trace_delivered, :all, ^ref} -> :ok
      end

      send(collector, {:write, file, self()})

      receive do
        :written -> :ok
      end
    end)
  end

  defp collect(calls, pairs) do
    receive do
      {:trace, pid, :call, {@machine, :step, [_state, observation]}} ->
        collect(Map.put(calls, pid, observation), pairs)

      {:trace, pid, :return_from, {@machine, :step, 2}, {_next, commands}} ->
        {observation, calls} = Map.pop(calls, pid)
        collect(calls, [{observation, commands} | pairs])

      {:trace, pid, :exception_from, {@machine, :step, 2}, _exception} ->
        collect(Map.delete(calls, pid), pairs)

      {:write, file, from} ->
        File.write!(file, :erlang.term_to_binary(Enum.uniq(pairs)))
        send(from, :written)

      _other ->
        collect(calls, pairs)
    end
  end

  defp pairs(file) do
    case file |> File.read!() |> :erlang.binary_to_term() do
      %{machine: logs} ->
        for {_id, {_label, events}} <- logs,
            {:step, _request, _state, observation, _next, commands} <- events,
            do: {observation, commands}

      pairs when is_list(pairs) ->
        pairs
    end
  end

  defp matches?(_term, :_), do: true
  defp matches?(term, {:atom, atom}), do: term === atom

  defp matches?(term, {:tuple, elements}) when is_tuple(term),
    do:
      tuple_size(term) == length(elements) and
        term
        |> Tuple.to_list()
        |> Enum.zip(elements)
        |> Enum.all?(fn {t, e} -> matches?(t, e) end)

  defp matches?(_term, {:tuple, _elements}), do: false

  # The alternatives of a union, through the named types it is built from.
  defp alternatives({:type, _, :union, alternatives}, types),
    do: Enum.flat_map(alternatives, &alternatives(&1, types))

  defp alternatives({:user_type, _, name, []}, types),
    do: types |> Map.fetch!({types.module, name, 0}) |> alternatives(types)

  defp alternatives({:ann_type, _, [_name, type]}, types), do: alternatives(type, types)
  defp alternatives(type, _types), do: [type]

  defp expand({:atom, _, atom}, _types), do: [{:atom, atom}]

  defp expand({:type, _, :tuple, elements}, types) when is_list(elements) do
    elements
    |> Enum.map(&domain(&1, types))
    |> Enum.reduce([[]], fn domain, prefixes ->
      for prefix <- prefixes, value <- domain, do: prefix ++ [value]
    end)
    |> Enum.map(&{:tuple, &1})
  end

  defp expand(_type, _types), do: [:_]

  # A position's values when its type is a finite set of atoms, otherwise any value.
  defp domain(type, types) do
    alternatives = alternatives(boolean(type), types)

    if Enum.all?(alternatives, &match?({:atom, _, _}, &1)),
      do: for({:atom, _, atom} <- alternatives, do: {:atom, atom}),
      else: [:_]
  end

  defp boolean({:type, line, :boolean, []}),
    do: {:type, line, :union, [{:atom, line, true}, {:atom, line, false}]}

  defp boolean(type), do: type

  defp types(module) do
    {:ok, types} = Code.Typespec.fetch_types(module)

    Map.new(types, fn {_kind, {name, type, args}} -> {{module, name, length(args)}, type} end)
    |> Map.put(:module, module)
  end
end
