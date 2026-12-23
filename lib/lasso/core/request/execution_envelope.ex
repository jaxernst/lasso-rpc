defmodule Lasso.RPC.ExecutionEnvelope do
  @moduledoc """
  The shell's entry to a request's `LassoCore.Budget`: it supplies the method classification
  and the execution nonce, and turns an absolute monotonic deadline into one counted from the
  request's start.
  """

  alias LassoCore.{Budget, MethodKind}

  @type execution_safety :: Budget.execution_safety()

  @doc "Least time a request needs left to dispatch."
  defdelegate minimum_attempt_ms, to: Budget

  @doc """
  The budget of a request for `method` started at `started_at_us`, counted from that start,
  with a fresh execution nonce and capped at the absolute `deadline_us` when one is given.
  """
  @spec budget(String.t(), term(), non_neg_integer(), integer(), integer() | nil) :: Budget.t()
  def budget(method, params, timeout_ms, started_at_us, deadline_us) do
    deadline =
      case deadline_us do
        value when is_integer(value) -> {:some, value - started_at_us}
        nil -> :none
        _ -> raise ArgumentError, "deadline_us must be an absolute monotonic integer"
      end

    nonce = Base.url_encode64(:erlang.term_to_binary(make_ref()), padding: false)
    timeout_ms
    |> Budget.new(MethodKind.classify(method, params), deadline, nonce)
    |> trial_limit(System.get_env("LASSO_TRIES_RULE", "A"))
  end

  defp trial_limit(%{execution_safety: :replay_safe} = budget, "C"),
    do: %{budget | dispatch_limit: Budget.max_candidate_admissions()}

  defp trial_limit(%{execution_safety: :replay_safe} = budget, "E"),
    do: %{budget | dispatch_limit: 5}

  defp trial_limit(budget, _rule), do: budget

  @spec classify(String.t()) :: execution_safety()
  def classify(method), do: method |> MethodKind.classify() |> elem(0)
end
