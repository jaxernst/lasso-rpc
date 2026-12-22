defmodule LassoCore.EngineHedgeSearchDiagTest do
  use ExUnit.Case, async: true

  alias Lasso.Test.EngineSimulation

  @serial %{settle: :first_accepted, max_sends: 3, hedge: :none}
  @spare %{settle: :first_accepted, max_sends: 3, hedge: :budgeted, hedge_send: :spare}
  @steer {"eth_call", 100}

  defp missing(route), do: {:failure, route, :block_not_available, :fallback, %{}}

  defp up(route, kind, result, delay, head, extra \\ %{}) do
    Map.merge(
      %{
        route: route,
        instance: route,
        kind: kind,
        gate: :open,
        result: result,
        delay: delay,
        head: head,
        steer: @steer
      },
      extra
    )
  end

  defp cases do
    [
      {1943, 345,
       [
         up(0, :catchup, missing(0), 769, 99, %{
           instance: :shared,
           catchup: {246, 100, {:ok, 0}}
         }),
         up(1, :hang, :hang, 0, 99),
         up(2, :revert, {:failure, 2, :execution_revert, :terminal, %{}}, 750, 100, %{
           instance: :shared,
           gate: {:blocked_until, 938, {:route, :walk_on}}
         }),
         up(3, :catchup, missing(3), 215, 99, %{catchup: {102, 100, {:ok, 3}}})
       ]},
      {17178, 211,
       [
         up(0, :catchup, missing(0), 875, 99, %{catchup: {1021, 100, {:ok, 0}}}),
         up(1, :hang, :hang, 0, 99, %{gate: {:blocked_until, 206, {:route, :walk_on}}}),
         up(2, :missing, missing(2), 307, nil, %{refusal: {:budget, 1000}}),
         up(3, :catchup, missing(3), 2, 99, %{catchup: {542, 100, {:ok, 3}}})
       ]},
      {5043, 385,
       [
         up(0, :missing, missing(0), 416, 100),
         up(1, :missing, missing(1), 245, 99),
         up(2, :terminal, {:failure, 2, :invalid_params, :terminal, %{}}, 585, 100, %{
           gate: {:blocked_until, 557, {:route, :walk_on}}
         }),
         up(3, :answer, {:ok, 3}, 690, 99)
       ]}
    ]
  end

  test "print serial and hedged logs for the search losses" do
    for {seed, hedge_after, fleet} <- cases() do
      serial = EngineSimulation.run(@serial, 2_000, fleet)
      hedged = EngineSimulation.run(@spare, 2_000, fleet, hedge_after: hedge_after)

      for {name, run} <- [serial: serial, hedged: hedged] do
        IO.puts("SEARCH DIAG #{seed} #{name} sends=#{inspect(run.sends)}")

        for entry <- run.log,
            do: IO.puts("SEARCH DIAG #{seed} #{name} #{inspect(entry, limit: :infinity)}")
      end
    end
  end
end
