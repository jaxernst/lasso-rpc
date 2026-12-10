defmodule Lasso.RPC.ProviderKnowledge.ClosedLoopSimulationTest do
  use ExUnit.Case, async: true

  alias Lasso.Test.ClosedLoopSimulation

  # Upper bounds measured over the fixed seed set on the shipped reducers.
  @bounds %{
    method: %{attempts: 12, last_failure_ms: 11_700, recovery_ms: 3_600_000},
    logs: %{attempts: 2, last_failure_ms: 6_992, recovery_ms: 1_800_130},
    history: %{attempts: 2, last_failure_ms: 7_032, recovery_ms: 1_800_260}
  }

  for seed <- 1..200 do
    test "the fleet converges and recovers on seed #{seed}" do
      run = ClosedLoopSimulation.run(unquote(seed))

      for {kind, bound} <- @bounds do
        trace =
          for phase <- [:last_failure, :fault, :recovery],
              entry <- Enum.reverse(Map.get(run.feature_traces, {phase, kind}, [])),
              do: inspect(entry)

        context = Enum.join(["seed #{run.seed}, #{kind}" | trace], "\n")
        recovered = Map.get(run.recovered, kind)

        assert run.failure_counts[kind] in 1..bound.attempts, context
        assert run.last_failure[kind] <= bound.last_failure_ms, context
        assert is_integer(recovered) and recovered <= bound.recovery_ms, context
      end

      assert run.routes_used == MapSet.new(["primary", "backup", "lagging"]), "seed #{run.seed}"
    end
  end
end
