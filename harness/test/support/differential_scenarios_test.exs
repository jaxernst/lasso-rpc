defmodule Lasso.Test.Harness.DifferentialScenariosTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Differential.Scenario

  @moduletag :differential
  @moduletag timeout: 60_000

  {first, last} =
    case System.get_env("LASSO_DIFF_SEEDS", "1-50") |> String.split("-") do
      [first, last] -> {String.to_integer(first), String.to_integer(last)}
      [only] -> {String.to_integer(only), String.to_integer(only)}
    end

  for seed <- first..last do
    test "seed #{seed}" do
      Scenario.run(Scenario.generate(unquote(seed)))
    end
  end
end
