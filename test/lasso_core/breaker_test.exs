defmodule LassoCore.BreakerTest do
  use ExUnit.Case, async: true

  alias LassoCore.Breaker

  defp run(steps, threshold \\ 5) do
    Enum.reduce(steps, {:closed, 0, false}, fn
      {origin, :success}, {:closed, failures, client_failed?} ->
        case Breaker.success(:closed, origin, client_failed?) do
          :clear_failures -> {:closed, 0, false}
          :keep_failures -> {:closed, failures, false}
        end

      {origin, :failure}, {:closed, failures, client_failed?} ->
        client_failed? = Breaker.client_failed?(origin, client_failed?)

        case Breaker.failure(:closed, failures, threshold) do
          {:open, failures} -> {:open, failures, client_failed?}
          {:count, failures} -> {:closed, failures, client_failed?}
        end
    end)
  end

  defp rounds(round, times), do: List.flatten(List.duplicate(round, times))

  test "head polls answering between failed reads do not keep the breaker closed" do
    steps = rounds([system: :success, client: :failure], 4) ++ [client: :failure]

    assert {:open, 5, true} = run(steps)
  end

  test "a client success between failed reads keeps the breaker closed" do
    steps = rounds([client: :success, client: :failure], 4) ++ [client: :failure]

    assert {:closed, 2, true} = run(steps)
  end

  test "two polls with no failed read between them clear what earlier reads left" do
    steps = rounds([client: :failure], 4) ++ rounds([system: :success], 2)

    assert {:closed, 0, false} = run(steps)
  end

  test "reads failing about as often as polls open late when an interval holds no read" do
    steps =
      rounds([system: :success, client: :failure], 3) ++
        [system: :success, system: :success] ++
        rounds([system: :success, client: :failure], 4)

    assert {:closed, 4, true} = run(steps)
  end

  test "failed polls that alternate with successful polls never open the breaker" do
    assert {:closed, 0, false} = run(rounds([system: :failure, system: :success], 10))
  end

  test "sparse failed reads spread across poll intervals never open a backup" do
    steps = rounds([client: :failure, system: :success, system: :success], 5)

    assert {:closed, 0, false} = run(steps)
  end

  test "failed reads cleared by quiet polls leave one failed poll below a threshold of three" do
    steps = rounds([client: :failure], 2) ++ rounds([system: :success], 2) ++ [system: :failure]

    assert {:closed, 1, false} = run(steps, 3)
  end
end
