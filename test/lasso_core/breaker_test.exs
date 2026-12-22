defmodule LassoCore.BreakerTest do
  use ExUnit.Case, async: true

  alias LassoCore.Breaker

  @threshold 5

  defp run(steps) do
    Enum.reduce(steps, {:closed, {0, 0}}, fn
      {origin, :success}, {:closed, counts} ->
        {:clear_failures, counts} = Breaker.success(:closed, origin, counts)
        {:closed, counts}

      {origin, :failure}, {:closed, counts} ->
        case Breaker.failure(:closed, origin, counts, @threshold) do
          {:open, counts} -> {:open, counts}
          {:count, counts} -> {:closed, counts}
        end
    end)
  end

  test "head polls answering between failed reads do not keep the breaker closed" do
    rounds = List.duplicate([{:system, :success}, {:client, :failure}], 4)

    assert {:open, {5, 0}} = run(List.flatten(rounds) ++ [{:client, :failure}])
  end

  test "a client success between failed reads keeps the breaker closed" do
    rounds = List.duplicate([{:client, :success}, {:client, :failure}], 4)

    assert {:closed, {2, 0}} = run(List.flatten(rounds) ++ [{:client, :failure}])
  end

  test "a poll success forgets failed polls, so sporadic poll failures never open it" do
    rounds = List.duplicate([{:system, :failure}, {:system, :success}], 10)

    assert {:closed, {0, 0}} = run(List.flatten(rounds))
  end

  test "failed polls and failed reads together reach the threshold" do
    steps = [system: :failure, client: :failure, system: :failure, client: :failure]

    assert {:open, {3, 2}} = run(steps ++ [client: :failure])
  end
end
