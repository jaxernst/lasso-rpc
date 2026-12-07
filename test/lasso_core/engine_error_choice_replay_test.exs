defmodule LassoCore.EngineErrorChoiceReplayTest do
  use ExUnit.Case, async: true

  alias LassoCore.Engine

  @vectors Path.wildcard(Path.join(__DIR__, "vectors/request_error_choice*.vectors"))

  test "replay the legacy error choices which have Engine inputs" do
    results =
      for file <- @vectors,
          {:ok, [_module | cases]} = :file.consult(file),
          {vector, index} <- Enum.with_index(cases, 1) do
        outcome =
          case project(vector) do
            {:walk, categories, stop, legacy} ->
              {reply, ending} = replay(categories, stop)

              case {reply, ending, legacy} do
                {^legacy, _, _} -> :match
                {_, ^legacy, _} -> :match
                _ -> {:difference, legacy, reply}
              end

            {:unmapped, reason} ->
              {:unmapped, reason}
          end

        {Path.basename(file), index, outcome}
      end

    differences =
      for {file, index, {:difference, _, _} = diff} <- results, do: {file, index, diff}

    assert differences == []

    unmapped =
      for {file, index, {:unmapped, reason}} <- results, do: {reason, {file, index}}

    IO.inspect(Enum.group_by(unmapped, &elem(&1, 0), &elem(&1, 1)),
      label: "Unmapped legacy error vectors"
    )

    matches = Enum.count(results, &match?({_, _, :match}, &1))

    IO.puts(
      "Legacy error vectors: #{matches} matched, #{length(differences)} differed, #{length(unmapped)} unmapped"
    )

    assert matches == 16
    assert length(results) == 75
  end

  defp project({:bounded, [reason], {:ok, _code_and_category}}),
    do: {:walk, [], {:request, reason}, {:local, reason}}

  defp project({:no_candidates, [reason], {:ok, reason}})
       when reason in [:archive_required, :transport_unavailable],
       do: {:walk, [], {:request, reason}, {:local, reason}}

  defp project(
         {:request_ending, [:error, false, :none, false, false, {:some, {:timeout, _}}, _],
          {:ok, :deadline}}
       ),
       do: {:walk, [], :deadline, :deadline}

  defp project(
         {:method_rejection,
          [
            %{
              last_attempt_error: {:some, :method_not_found},
              terminal_response?: true,
              attempts: [_ | _] = attempts
            },
            _category
          ], {:ok, decision}}
       )
       when decision in [{:keep, true}, {:answer, {:held, :last_attempt, :as_is}, true}] do
    categories = Enum.map(attempts, & &1.category)
    {:walk, categories, :no_candidate, {:held, length(categories), :as_is}}
  end

  defp project(
         {:exhaustion,
          [
            %{
              dispatch_spent?: true,
              last_attempt_error: {:some, :method_not_found},
              terminal_response?: true,
              attempts: [_ | _] = attempts
            }
          ], {:ok, {:providers_exhausted, {:held, :last_attempt, :not_retriable}}}}
       ) do
    categories = Enum.map(attempts, & &1.category)
    {:walk, categories, :dispatch_limit, {:held, length(categories), :not_retriable}}
  end

  defp project(
         {:mixed_method_not_found?, [[%{category: :method_not_found}], :method_not_found],
          {:ok, false}}
       ),
       do: {:walk, [:method_not_found], :no_candidate, {:held, 1, :as_is}}

  defp project({:mixed_method_not_found?, [attempts, :method_not_found], {:ok, true}}) do
    categories = Enum.map(attempts, & &1.category)

    if Enum.all?(categories, &(is_atom(&1) and &1 not in [false, nil])) do
      # The predicate suppresses the method error. The actionable rate limit survives settlement.
      {:walk, categories, :no_candidate, {:held, 1, :as_is}}
    else
      {:unmapped, :synthetic_attempt_category}
    end
  end

  defp project({:recovery_wait, _, _}), do: {:unmapped, :shell_recovery_wait_rendering}
  defp project({:no_candidates, _, _}), do: {:unmapped, :selection_reason_and_recovery_wait}
  defp project({:no_candidates_retriable?, _, _}), do: {:unmapped, :shell_local_retry_policy}
  defp project({:request_ending, _, _}), do: {:unmapped, :legacy_request_ending_facts}

  defp project({:mixed_method_not_found?, _, _}),
    do: {:unmapped, :predicate_without_method_answer}

  defp project({:profile_exhaustion, _, _}), do: {:unmapped, :intermediate_profile_choice}
  defp project({:method_rejection, _, _}), do: {:unmapped, :intermediate_given_or_unheld_answer}

  defp project({function, [facts], _}) when function in [:exhaustion, :dispatch_exhaustion] do
    reason =
      cond do
        facts.log_range_advice? -> :translated_range_advice
        facts.head_policy_error != :none -> :separately_held_head_error
        facts.last_attempt_error != :none -> :synthetic_attempt_category
        true -> :dispatch_history_without_attempt_reports
      end

    {:unmapped, reason}
  end

  defp replay(categories, stop) do
    cap = length(categories) + if(stop == :dispatch_limit, do: 0, else: 1)
    policy = %{max_sends: cap, hedge_after_us: :none, settle: :first_accepted}
    state = Engine.new(policy, %{deadline_us: 100})
    {state, commands} = Engine.step(state, {:start, %{}, %{}, %{}}, 0, 0)

    {state, commands} =
      Enum.reduce(categories, {state, commands}, fn category, {state, commands} ->
        [{:dispatch, id, _, _, :request, 100}] = commands
        Engine.step(state, {:result, id, {:failure, id, category}}, id, 0)
      end)

    commands =
      case stop do
        :dispatch_limit ->
          commands

        :deadline ->
          {_, commands} = Engine.step(state, :timeout, 100, 0)
          commands

        reason ->
          [{:dispatch, id, _, binding, :request, 100}] = commands
          event = {:result, id, {:predispatch, binding, reason, nil}}
          {_, commands} = Engine.step(state, event, id, 0)
          commands
      end

    {:finish, %{reply: reply, ending: ending}} = List.last(commands)
    {normalize_reply(reply), ending}
  end

  defp normalize_reply({:local, {:request, reason}}), do: {:local, reason}
  defp normalize_reply(reply), do: reply
end
