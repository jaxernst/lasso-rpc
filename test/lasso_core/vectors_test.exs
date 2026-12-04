defmodule LassoCore.VectorsTest do
  @moduledoc """
  Calls each core function on the inputs in `test/lasso_core/vectors/` and compares what it
  returns or raises with the recorded result, exactly.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("vectors", __DIR__)

  for path <- Path.wildcard(Path.join(@dir, "*.vectors")) do
    @external_resource path
    @path path

    test "#{Path.basename(path)}" do
      {:ok, [{:module, module} | vectors]} = :file.consult(String.to_charlist(@path))

      mismatches =
        for {function, args, expected} <- vectors,
            actual = call(module, function, args),
            actual !== expected,
            do: {function, args, expected, actual}

      assert mismatches == [],
             "#{length(mismatches)} differ, first: #{inspect(List.first(mismatches))}"
    end
  end

  defp call(module, function, args) do
    {:ok, apply(module, function, args)}
  catch
    class, %{__exception__: true} = error -> {:raise, class, error.__struct__}
    class, reason -> {:raise, class, reason}
  end
end
