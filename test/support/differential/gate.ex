defmodule Lasso.Test.Differential.Gate do
  @moduledoc """
  Decides a whole differential run from the summaries of its shards.

      gate --shards ID,ID... [--outcomes FILE] SUMMARY...

  The summaries must be exactly the named shards, each once, compared under one manifest
  between two different builds; a comparison of a build with itself measures base and cannot
  pass a gate. Every shard's comparison must have been equal. Trace points and
  outcomes are counted across all shards: each side must reach every required trace point and
  every outcome in `Outcomes.required/0` at least once. The tests that reached each outcome
  are printed and, with `--outcomes`, written to a file, so a pass names its witnesses.
  """

  alias Lasso.Test.Differential.{Outcomes, Recorder}

  def main(args) do
    {opts, files} = OptionParser.parse!(args, strict: [outcomes: :string, shards: :string])
    summaries = Enum.map(files, &{&1, &1 |> File.read!() |> :erlang.binary_to_term()})
    expected = opts |> Keyword.fetch!(:shards) |> String.split(",")
    {reached, failures} = decide(summaries, expected)

    for outcome <- Enum.sort(Enum.uniq(Map.keys(reached[0]) ++ Map.keys(reached[1]))) do
      labels = Map.get(reached[1], outcome, [])

      IO.puts(
        "#{inspect(outcome)}: #{length(labels)} tests, such as #{inspect(Enum.take(labels, 2))}"
      )
    end

    if file = opts[:outcomes], do: File.write!(file, :erlang.term_to_binary(reached))

    for failure <- failures, do: IO.puts(failure)
    IO.puts("gate: #{length(summaries)} shards, #{length(failures)} failures")
    if failures != [], do: System.halt(1)
  end

  @doc """
  The outcomes each side reached and every reason the summaries, given as `{file, summary}`,
  fail a gate that expects exactly the shards named.
  """
  def decide(summaries, expected) do
    sides = [{0, "first"}, {1, "second"}]

    reached =
      for {side, _which} <- sides,
          into: %{},
          do: {side, merge(Enum.map(summaries, fn {_file, s} -> elem(s.outcomes, side) end))}

    hits =
      for {side, which} <- sides,
          {module, function, arity} = mfa <- Recorder.required_trace_points(),
          summaries
          |> Enum.map(fn {_file, s} -> s.hits |> elem(side) |> Map.get(mfa, 0) end)
          |> Enum.sum() == 0,
          do: "TRACE POINT #{inspect(module)}.#{function}/#{arity} never ran in the #{which} runs"

    short =
      for {side, which} <- sides,
          outcome <- Outcomes.required(),
          Map.get(reached[side], outcome, []) == [],
          do: "OUTCOME #{inspect(outcome)} was never reached in the #{which} runs"

    unequal =
      for {file, %{equal: false} = summary} <- summaries,
          do: "SHARD #{file} compared with #{summary.differences} differences"

    builds =
      case summaries |> Enum.map(fn {_file, s} -> s.builds end) |> Enum.uniq() do
        [_one] -> []
        builds -> ["BUILDS the shards name different builds: #{inspect(builds)}"]
      end

    failures =
      inventory(summaries, expected) ++
        unequal ++
        builds ++
        hits ++
        short ++
        if summaries == [], do: ["SHARDS none given"], else: []

    {reached, failures}
  end

  defp inventory(summaries, expected) do
    shards = Enum.map(summaries, fn {_file, s} -> Map.get(s, :shard) end)

    for(shard <- expected -- shards, do: "SHARD #{inspect(shard)} is missing") ++
      for(
        shard <- Enum.uniq(shards -- Enum.uniq(shards)),
        do: "SHARD #{inspect(shard)} is given more than once"
      ) ++
      for(shard <- Enum.uniq(shards) -- expected, do: "SHARD #{inspect(shard)} was not expected") ++
      for(
        {file, s} <- summaries,
        Map.get(s, :self, true),
        do: "SHARD #{file} compares a build with itself"
      ) ++
      for(
        {file, %{builds: {same, same}}} <- summaries,
        do: "SHARD #{file} names one build on both sides"
      ) ++
      case summaries |> Enum.map(fn {_file, s} -> Map.get(s, :manifest) end) |> Enum.uniq() do
        [digest] when is_binary(digest) -> []
        [] -> []
        digests -> ["MANIFEST the shards were compared under #{inspect(digests)}"]
      end
  end

  defp merge(maps),
    do: Enum.reduce(maps, %{}, &Map.merge(&2, &1, fn _outcome, a, b -> Enum.sort(a ++ b) end))
end
