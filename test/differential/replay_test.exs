defmodule Lasso.Test.Differential.ReplayTest do
  @moduledoc """
  The replay must refuse a recording whose shell or machine went wrong in any one way, so a
  checker that compares less than it says cannot pass these.
  """
  use ExUnit.Case, async: true

  alias Lasso.Test.Differential.Replay
  alias LassoCore.{Budget, Request}

  @request {:shell, 1}

  # A request refused for its method: one step from a fresh state, its command performed and
  # its answer returned.
  defp refused do
    state = Request.new(Budget.new(1_000, {:replay_safe, :registry}, :none, "nonce"))
    observation = {:method, :disallowed}
    {next, commands} = Request.step(state, observation)

    [{:step, @request, state, observation, next, commands}] ++
      for(command <- commands, do: {:performed, @request, command}) ++
      [{:answer, @request, :error}]
  end

  # A request walked through preparation to its selection.
  defp prepared do
    state = Request.new(Budget.new(1_000, {:replay_safe, :registry}, :none, "nonce"))

    {events, _state} =
      Enum.flat_map_reduce(
        [
          {:method, :allowed, "eth_getBalance"},
          :head_initialized,
          {:route_captured, :ok},
          {:payload, :ok, :ok},
          {:override, :ok, :unpinned},
          {:declared, :serves},
          {:local, :closed, :deadline_exhausted}
        ],
        state,
        fn observation, state ->
          {next, commands} = Request.step(state, observation)

          {[{:step, @request, state, observation, next, commands}] ++
             for(command <- commands, do: {:performed, @request, command}), next}
        end
      )

    events ++ [{:answer, @request, :error}]
  end

  defp problems(events), do: elem(Replay.check(%{1 => {"label", events}}), 1)

  test "a faithful recording replays" do
    assert problems(refused()) == []
    assert problems(prepared()) == []
  end

  test "a step whose recorded commands differ from the machine's is refused" do
    events =
      Enum.map(prepared(), fn
        {:step, r, s, {:route_captured, _} = o, n, _commands} ->
          {:step, r, s, o, n, [:check_local]}

        event ->
          event
      end)

    assert [{"label", 1, {:replayed, 3, {:route_captured, :ok}, _, _}} | _] = problems(events)
  end

  test "an emitted command the shell never performed is refused" do
    events = List.delete(prepared(), {:performed, @request, :capture_route})
    assert Enum.any?(problems(events), &match?({_, _, {:unperformed, [:capture_route], _}}, &1))
  end

  test "a command the machine did not emit is refused" do
    events = List.insert_at(prepared(), 2, {:performed, @request, :check_override})
    assert Enum.any?(problems(events), &match?({_, _, {:performed, :check_override, _}}, &1))
  end

  test "a performed command with a changed payload is refused" do
    events =
      Enum.map(prepared(), fn
        {:performed, r, {:bounded, _}} -> {:performed, r, {:bounded, :caller_abandoned}}
        event -> event
      end)

    assert Enum.any?(problems(events), &match?({_, _, {:performed, {:bounded, _}, _}}, &1))
  end

  test "a request with a step the shell decided for the machine is refused" do
    events =
      Enum.reject(prepared(), fn
        {:step, _, _, {:payload, _, _}, _, _} -> true
        {:performed, _, :check_override} -> true
        _ -> false
      end)

    assert problems(events) != []
  end

  test "a state edited between steps is refused" do
    events =
      Enum.map(prepared(), fn
        {:step, r, s, {:payload, _, _} = o, n, c} -> {:step, r, %{s | retries: 1}, o, n, c}
        event -> event
      end)

    assert Enum.any?(problems(events), &match?({_, _, {:edited, 4, _}}, &1))
  end

  test "a state outside the declared type is refused" do
    [{:step, r, s, o, n, c} | rest] = refused()
    events = [{:step, r, Map.put(s, :untyped, 1), o, Map.put(n, :untyped, 1), c} | rest]
    assert Enum.any?(problems(events), &match?({_, _, {:state, 1, _}}, &1))
  end

  test "an equal-valued float in the state is not the recorded integer" do
    [{:step, r, s, o, n, c} | rest] = refused()
    events = [{:step, r, s, o, %{n | retries: 0.0}, c} | rest]
    assert Enum.any?(problems(events), &match?({_, _, {:replayed, 1, _, _, _}}, &1))
  end

  test "a request that never answers, or answers before its commands run, is refused" do
    assert Enum.any?(problems(Enum.drop(refused(), -1)), &match?({_, _, {:unanswered, _, _}}, &1))

    [step, performed, answer] = refused()

    assert Enum.any?(
             problems([step, answer, performed]),
             &match?({_, _, {:unperformed, _, :answer}}, &1)
           )
  end

  test "a shell that answers while the machine still waits on an observation is refused" do
    events =
      Enum.take_while(prepared(), &(not match?({:step, _, _, {:override, _, _}, _, _}, &1)))

    assert Enum.any?(
             problems(events ++ [{:answer, @request, :ok}]),
             &match?({_, _, {:not_ended, :check_override}}, &1)
           )
  end
end
