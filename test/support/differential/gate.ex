defmodule Lasso.Test.Differential.Gate do
  @moduledoc """
  Decides a whole differential run from the summaries of its shards.

      gate [--outcomes FILE] SUMMARY...

  Every shard's comparison must have been equal and name the same two builds. Trace points and
  outcomes are counted across all shards: each side must reach every required trace point and
  every outcome in `Outcomes.required/0` at least once. The tests that reached each outcome
  are printed and, with `--outcomes`, written to a file, so a pass names its witnesses.
  """

  alias Lasso.Test.Differential.{Outcomes, Recorder}

  def main(args) do
    {opts, files} = OptionParser.parse!(args, strict: [outcomes: :string])
    summaries = Enum.map(files, &{&1, &1 |> File.read!() |> :erlang.binary_to_term()})

    unequal =
      for {file, %{equal: false} = summary} <- summaries,
          do: "SHARD #{file} compared with #{summary.differences} differences"

    builds =
      case summaries |> Enum.map(fn {_file, s} -> s.builds end) |> Enum.uniq() do
        [_one] -> []
        builds -> ["BUILDS the shards name different builds: #{inspect(builds)}"]
      end

    sides = [{0, "first"}, {1, "second"}]

    hits =
      for {side, which} <- sides,
          {module, function, arity} = mfa <- Recorder.required_trace_points(),
          summaries
          |> Enum.map(fn {_file, s} -> s.hits |> elem(side) |> Map.get(mfa, 0) end)
          |> Enum.sum() == 0,
          do: "TRACE POINT #{inspect(module)}.#{function}/#{arity} never ran in the #{which} runs"

    reached =
      for {side, _which} <- sides,
          into: %{},
          do: {side, merge(Enum.map(summaries, fn {_file, s} -> elem(s.outcomes, side) end))}

    short =
      for {side, which} <- sides,
          outcome <- Outcomes.required(),
          Map.get(reached[side], outcome, []) == [],
          do: "OUTCOME #{inspect(outcome)} was never reached in the #{which} runs"

    for outcome <- Enum.sort(Enum.uniq(Map.keys(reached[0]) ++ Map.keys(reached[1]))) do
      labels = Map.get(reached[1], outcome, [])

      IO.puts(
        "#{inspect(outcome)}: #{length(labels)} tests, such as #{inspect(Enum.take(labels, 2))}"
      )
    end

    if file = opts[:outcomes], do: File.write!(file, :erlang.term_to_binary(reached))

    failures = unequal ++ builds ++ hits ++ short
    for failure <- failures, do: IO.puts(failure)
    IO.puts("gate: #{length(summaries)} shards, #{length(failures)} failures")
    if failures != [] or summaries == [], do: System.halt(1)
  end

  defp merge(maps),
    do: Enum.reduce(maps, %{}, &Map.merge(&2, &1, fn _outcome, a, b -> Enum.sort(a ++ b) end))
end
