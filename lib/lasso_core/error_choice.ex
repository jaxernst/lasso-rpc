defmodule LassoCore.ErrorChoice do
  @moduledoc """
  Which error a request answers with when it does not answer with an upstream success, and
  which request ending that answer records.

  A choice names where the answer comes from and how Lasso shapes it:

  - `{:held, source, retry}`: an error the request already holds, answered as it is or with
    its retry flag cleared. `source` is `:head_policy`, `:last_attempt`, `:log_range` or
    `:given`, the error the caller of the rule passed in. A held upstream error keeps its
    response bytes.
  - `{:bounded, reason}`, `:budget_exhausted`, `{:last_attempt_summary, code, category}` and
    `{:no_upstream_completed, reason}`: an error Lasso makes, with no upstream bytes.

  The shell supplies the request's error facts and renders a choice's wording and bytes.
  """

  require Record
  require LassoCore.Ending
  alias LassoCore.Ending

  Record.defrecord(:facts, [
    :method,
    :execution_safety,
    :dispatch_count,
    :dispatch_limit,
    :budget_only?,
    :head_policy_error,
    :last_attempt_error,
    :log_range_error,
    :policy_dispatched?,
    :terminal_response?,
    :attempt_categories,
    :last_attempt
  ])

  @type category :: atom()
  @type held_source :: :head_policy | :last_attempt | :log_range | :given
  @type choice ::
          {:held, held_source(), :as_is | :not_retriable}
          | {:bounded,
             :deadline_exhausted | :dispatch_budget_exhausted | :candidate_budget_exhausted}
          | :budget_exhausted
          | {:last_attempt_summary, {:some, integer()} | :none, {:some, category()} | :none}
          | {:no_upstream_completed, :upstream_attempts_exhausted | :admission_unavailable}
  @type facts ::
          record(:facts,
            method: binary(),
            execution_safety: atom(),
            dispatch_count: non_neg_integer(),
            dispatch_limit: pos_integer(),
            budget_only?: boolean(),
            head_policy_error: {:some, category()} | :none,
            last_attempt_error: {:some, category()} | :none,
            log_range_error: {:some, category()} | :none,
            policy_dispatched?: boolean(),
            terminal_response?: boolean(),
            attempt_categories: [category() | nil],
            last_attempt:
              {:some, {{:some, integer()} | :none, {:some, category()} | :none}} | :none
          )

  @bounded %{
    deadline_exhausted: :timeout,
    dispatch_budget_exhausted: :provider_error,
    candidate_budget_exhausted: :local_capacity_rejection
  }

  @doc "The code and category of a bounded local error. It is never retriable."
  @spec bounded(atom()) :: {integer(), category()}
  def bounded(reason) do
    category = Map.fetch!(@bounded, reason)
    {if(category == :local_capacity_rejection, do: -32_005, else: -32_000), category}
  end

  @doc "A log read's range advice replaces any other error the request ends with."
  @spec advice(facts(), choice()) :: choice()
  def advice(facts(method: "eth_getLogs", log_range_error: {:some, _}), _choice),
    do: {:held, :log_range, :as_is}

  def advice(_facts, choice), do: choice

  @doc "Why the routes ran out, and the error that says so."
  @spec exhaustion(facts()) :: {atom(), choice()}
  def exhaustion(facts) do
    {reason, choice} = ordinary_exhaustion(facts)
    {reason, advice(facts, choice)}
  end

  @doc "The error for a replay-safe request that spent its dispatch limit."
  @spec dispatch_exhaustion(facts()) :: choice()
  def dispatch_exhaustion(facts), do: advice(facts, ordinary_dispatch_exhaustion(facts))

  @doc """
  The error a request answers with once its profile has no route left, given the error the
  exhaustion produced, and whether a held method-not-found rejection becomes the upstream's
  own answer.
  """
  @spec profile_exhaustion(facts(), category()) :: {choice(), boolean()}
  def profile_exhaustion(facts, given_category) do
    choice =
      cond do
        dispatch_spent?(facts) -> elem(exhaustion(facts), 1)
        match?({:some, _}, facts(facts, :log_range_error)) -> {:held, :log_range, :as_is}
        facts(facts, :policy_dispatched?) -> {:held, :last_attempt, :as_is}
        true -> {:held, :given, :as_is}
      end

    case category(facts, choice, given_category) do
      :provider_error ->
        if rejection_is_answer?(facts),
          do: {{:held, :last_attempt, :as_is}, true},
          else: {choice, false}

      :method_not_found ->
        if rejection_is_answer?(facts),
          do: {choice, true},
          else: {elem(exhaustion(facts), 1), false}

      _other ->
        {choice, false}
    end
  end

  @doc """
  Whether every upstream the request reached answered that the method is unsupported and the
  latest rejection is still held whole, so that rejection is the answer.
  """
  @spec rejection_is_answer?(facts()) :: boolean()
  def rejection_is_answer?(
        facts(
          last_attempt_error: {:some, :method_not_found},
          terminal_response?: true,
          attempt_categories: [_ | _] = categories
        )
      ),
      do: Enum.all?(categories, &(&1 == :method_not_found))

  def rejection_is_answer?(_facts), do: false

  @doc "Whether a method-not-found rejection sits among attempts that failed otherwise."
  @spec mixed_method_not_found?(facts(), category()) :: boolean()
  def mixed_method_not_found?(facts(attempt_categories: categories), :method_not_found),
    do: Enum.any?(categories, &(&1 != :method_not_found))

  def mixed_method_not_found?(_facts, _category), do: false

  @doc """
  The error an attempt's own ending makes when nothing earlier chose one: an unsafe send of
  unknown outcome, an attempt cutoff, a cancellation, an invalid response, or the attempt's
  own reason.
  """
  @spec owner_terminal(boolean(), Ending.t()) ::
          :indeterminate_dispatch
          | :attempt_timeout
          | :cancelled
          | :invalid_response
          | :from_reason
  def owner_terminal(true, _ending), do: :indeterminate_dispatch
  def owner_terminal(false, Ending.deadline()), do: :attempt_timeout
  def owner_terminal(false, Ending.cancelled()), do: :cancelled
  def owner_terminal(false, Ending.invalid_response()), do: :invalid_response
  def owner_terminal(false, _ending), do: :from_reason

  @doc "Whether a request that found no candidate may be retried as it is."
  @spec no_candidates_retriable?(atom()) :: boolean()
  def no_candidates_retriable?(reason),
    do:
      reason not in [
        :archive_required,
        :transport_unavailable,
        :no_providers_configured,
        :providers_excluded
      ]

  @doc """
  The request ending the final answer records. `value` is the answer's error category and
  whether it is a global block-publication refusal, or `:none` when the answer is not an
  error value.
  """
  @spec request_ending(
          :ok | :error | term(),
          boolean(),
          {:some, atom()} | :none,
          atom() | nil,
          boolean(),
          {:some, {category(), boolean()}} | :none,
          boolean()
        ) ::
          :unsafe_indeterminate_exhaustion
          | :caller_abandonment
          | :upstream_response
          | :deadline
          | {:local_failure, atom()}
          | {:local_success, :published_block}
          | :ordinary_exhaustion
  def request_ending(
        status,
        unsafe_projection?,
        cancelled_reason,
        terminal_reason,
        public_response?,
        value,
        global_head_policy?
      ) do
    cond do
      unsafe_projection? ->
        :unsafe_indeterminate_exhaustion

      cancelled_reason in [{:some, :caller_abandoned}, {:some, :owner_shutdown}] ->
        :caller_abandonment

      terminal_reason == :caller_abandoned ->
        :caller_abandonment

      status in [:ok, :error] and public_response? ->
        :upstream_response

      true ->
        value_ending(status, value, global_head_policy?)
    end
  end

  defp value_ending(:error, {:some, {:timeout, _global?}}, _head), do: :deadline

  defp value_ending(:error, {:some, {:invalid_params, _}}, _head),
    do: {:local_failure, :invalid_request}

  defp value_ending(:error, {:some, {:local_capacity_rejection, _}}, _head),
    do: {:local_failure, :capacity}

  defp value_ending(:error, {:some, {:block_not_available, true}}, _head),
    do: {:local_failure, :block_publication}

  defp value_ending(:ok, _value, true), do: {:local_success, :published_block}
  defp value_ending(:error, {:some, _}, _head), do: :ordinary_exhaustion
  defp value_ending(_status, _value, _head), do: {:local_failure, :internal}

  defp ordinary_exhaustion(facts(budget_only?: true)),
    do: {:upstream_request_budget_exhausted, :budget_exhausted}

  defp ordinary_exhaustion(facts(execution_safety: :replay_safe) = facts) do
    if dispatch_spent?(facts),
      do: {:providers_exhausted, dispatch_exhaustion(facts)},
      else: ordinary_exhaustion_after_cap(facts)
  end

  defp ordinary_exhaustion(facts), do: ordinary_exhaustion_after_cap(facts)

  defp ordinary_exhaustion_after_cap(facts(head_policy_error: {:some, _})),
    do: {:providers_exhausted, {:held, :head_policy, :as_is}}

  defp ordinary_exhaustion_after_cap(facts(dispatch_count: count)) do
    {:providers_exhausted,
     {:no_upstream_completed,
      if(count > 0, do: :upstream_attempts_exhausted, else: :admission_unavailable)}}
  end

  defp ordinary_dispatch_exhaustion(facts(head_policy_error: {:some, _})),
    do: {:held, :head_policy, :not_retriable}

  defp ordinary_dispatch_exhaustion(facts(last_attempt_error: {:some, category}) = facts) do
    if category == :method_not_found and not rejection_is_answer?(facts),
      do: {:bounded, :dispatch_budget_exhausted},
      else: {:held, :last_attempt, :not_retriable}
  end

  defp ordinary_dispatch_exhaustion(facts(last_attempt: {:some, {code, category}})),
    do: {:last_attempt_summary, code, category}

  defp ordinary_dispatch_exhaustion(_facts), do: {:bounded, :dispatch_budget_exhausted}

  defp dispatch_spent?(
         facts(execution_safety: safety, dispatch_count: count, dispatch_limit: limit)
       ),
       do: count >= limit and safety == :replay_safe

  defp category(_facts, :budget_exhausted, _given), do: :local_capacity_rejection

  defp category(facts(head_policy_error: {:some, category}), {:held, :head_policy, _}, _given),
    do: category

  defp category(facts(last_attempt_error: {:some, category}), {:held, :last_attempt, _}, _given),
    do: category

  defp category(facts(log_range_error: {:some, category}), {:held, :log_range, _}, _given),
    do: category

  defp category(_facts, {:held, :given, _}, given), do: given
  defp category(_facts, {:bounded, reason}, _given), do: elem(bounded(reason), 1)
  defp category(_facts, {:last_attempt_summary, _code, {:some, category}}, _given), do: category
  defp category(_facts, {:last_attempt_summary, _code, :none}, _given), do: :provider_error
  defp category(_facts, {:no_upstream_completed, _reason}, _given), do: :provider_error
end
