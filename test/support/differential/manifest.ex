defmodule Lasso.Test.Differential.Manifest do
  @moduledoc """
  Lists the tests a recording must contain, from the test files themselves rather than from
  any recording.

  The arguments are those of the recorded `mix test` run, with the exclusions its test helper
  configures given as `--exclude`: test paths, `--include`, `--exclude` and `--only`. Each
  test file is compiled without running anything, and every test the filters keep is expected,
  `:skipped` when a skip tag excludes it and `:passed` otherwise. Generated tests, such as the
  seeded scenarios, are listed from the same environment the run reads, so the configured seed
  range decides them.
  """

  @doc "Writes the manifest of the tests the arguments select to `file`."
  def main([file | args]) do
    expected = expected(args)
    File.write!(file, :erlang.term_to_binary(expected, [:deterministic]))

    IO.puts(
      "manifest: #{map_size(expected)} tests, #{inspect(Enum.frequencies(Map.values(expected)))}"
    )
  end

  @doc "Maps each selected test's label to the state a passing run gives it."
  def expected(args) do
    {opts, paths} =
      OptionParser.parse!(args, strict: [include: :keep, exclude: :keep, only: :keep])

    only = for {:only, tag} <- opts, do: tag
    include = ExUnit.Filters.parse(for({:include, tag} <- opts, do: tag) ++ only)
    exclude = ExUnit.Filters.parse(for({:exclude, tag} <- opts, do: tag))
    exclude = if only == [], do: exclude, else: [:test | exclude]
    {include, exclude} = ExUnit.Filters.normalize(include, exclude)

    ExUnit.start(autorun: false)
    {:ok, modules, _warnings} = Kernel.ParallelCompiler.require(Enum.flat_map(paths, &files/1))

    for module <- modules,
        function_exported?(module, :__ex_unit__, 0),
        test <- module.__ex_unit__().tests,
        state = state(ExUnit.Filters.eval(include, exclude, test.tags, [])),
        state != :excluded,
        into: %{},
        do: {"#{inspect(module)} #{test.name}", state}
  end

  defp files(path) do
    if File.dir?(path),
      do: path |> Path.join("**/*_test.exs") |> Path.wildcard() |> Enum.sort(),
      else: [path]
  end

  defp state(:ok), do: :passed
  defp state({:skipped, _}), do: :skipped
  defp state({:excluded, _}), do: :excluded
end
