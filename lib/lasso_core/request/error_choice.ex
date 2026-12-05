defmodule LassoCore.Request.ErrorChoice do
  @moduledoc """
  Which error a request answers with when it does not answer with an upstream success, and
  which request ending that answer records.

  A choice names where the answer comes from and how Lasso shapes it:

  - `{:held, source, retry}`: an error the request already holds, answered as it is or with
    its retry flag cleared, and with whatever response bytes it retains. `source` is
    `:head_policy`, `:last_attempt`, `:log_range` or `:given`, the error the caller of the
    rule passed in.
  - `{:bounded, reason}`, `:budget_exhausted`, `{:last_attempt_summary, code, category}` and
    `{:no_upstream_completed, reason}`: an error Lasso makes, with no upstream bytes.
  - `{:replaced, made, answer}`: Lasso makes the error `made` and then answers with the choice
    `answer` instead, as a log read's range advice replaces any other error.

  The rules read the request's errors, which the request assembles, and the shell renders a
  choice's wording and bytes. Keys:

  - `:budget_only?`: every attempt was refused by an upstream request budget;
  - `:dispatch_spent?`: a replay-safe request reached its dispatch limit;
  - `:dispatch_count`: the request's sends so far;
  - `:head_policy_error`, `:last_attempt_error`: the category of the error held there, as
    `{:some, category}`, or `:none`;
  - `:last_attempt`: the last attempt's `{code, category}` as options, or `:none` without one;
  - `:log_range_advice?`: a log read holds range advice;
  - `:log_range_error?`: the request holds a log range error;
  - `:policy_dispatched?`: a routed signed transaction keeps its last dispatched error;
  - `:terminal_response?`: the latest attempt ended with an upstream response;
  - `:attempts`: the request's attempts in order, each with its `:category`.
  """

  @type category :: atom()
  @type held_source :: :head_policy | :last_attempt | :log_range | :given
  @type observed_category :: {:some, category()} | :none
  @type local_choice ::
          {:bounded,
           :deadline_exhausted | :dispatch_budget_exhausted | :candidate_budget_exhausted}
          | :budget_exhausted
          | {:last_attempt_summary, {:some, integer()} | :none, {:some, category()} | :none}
          | {:no_upstream_completed, :upstream_attempts_exhausted | :admission_unavailable}
  @type choice ::
          {:held, held_source(), :as_is | :not_retriable}
          | local_choice()
          | {:replaced, choice(), choice()}
  @type errors :: %{
          budget_only?: boolean(),
          dispatch_spent?: boolean(),
          dispatch_count: non_neg_integer(),
          head_policy_error: {:some, category()} | :none,
          last_attempt_error: {:some, category()} | :none,
          last_attempt:
            {:some, {{:some, integer()} | :none, {:some, category()} | :none}} | :none,
          log_range_advice?: boolean(),
          log_range_error?: boolean(),
          policy_dispatched?: boolean(),
          terminal_response?: boolean(),
          attempts: [LassoCore.Request.attempt()]
        }

  @bounded %{
    deadline_exhausted: :timeout,
    dispatch_budget_exhausted: :provider_error,
    candidate_budget_exhausted: :local_capacity_rejection
  }

  @doc "The category of an error constructed by Lasso."
  @spec local_category(local_choice()) :: category()
  def local_category({:bounded, reason}), do: Map.fetch!(@bounded, reason)
  def local_category(:budget_exhausted), do: :local_capacity_rejection
  def local_category({:last_attempt_summary, _code, {:some, category}}), do: category
  def local_category({:last_attempt_summary, _code, :none}), do: :provider_error
  def local_category({:no_upstream_completed, _reason}), do: :provider_error

  @doc "The code and category of a bounded local error. It is never retriable."
  @spec bounded(atom()) :: {integer(), category()}
  def bounded(reason) do
    category = local_category({:bounded, reason})
    {if(category == :local_capacity_rejection, do: -32_005, else: -32_000), category}
  end

  @doc "A log read's range advice replaces any other error the request ends with."
  @spec advice(errors() | %{log_range_advice?: boolean()}, choice()) :: choice()
  def advice(_errors, {:replaced, _made, {:held, :log_range, _retry}} = choice), do: choice

  def advice(%{log_range_advice?: true}, choice),
    do: {:replaced, choice, {:held, :log_range, :as_is}}

  def advice(_errors, choice), do: choice

  @doc "Why the routes ran out, and the error that says so."
  @spec exhaustion(errors()) :: {atom(), choice()}
  def exhaustion(errors) do
    {reason, choice} = ordinary_exhaustion(errors)
    {reason, advice(errors, choice)}
  end

  @doc "The error for a replay-safe request that spent its dispatch limit."
  @spec dispatch_exhaustion(errors()) :: choice()
  def dispatch_exhaustion(errors), do: advice(errors, ordinary_dispatch_exhaustion(errors))

  @doc """
  The error a request answers with once its profile has no route left, before
  `method_rejection/2` weighs the method-not-found rejections: the exhaustion error once a
  replay-safe request spent its dispatch limit, else a held log range error, the dispatched
  error a routed signed transaction keeps, or the error the exhaustion produced.
  """
  @spec profile_exhaustion(errors()) :: choice()
  def profile_exhaustion(%{dispatch_spent?: true} = errors), do: exhaustion_choice(errors)
  def profile_exhaustion(%{log_range_error?: true}), do: {:held, :log_range, :as_is}
  def profile_exhaustion(%{policy_dispatched?: true}), do: {:held, :last_attempt, :as_is}
  def profile_exhaustion(_errors), do: {:held, :given, :as_is}

  @doc """
  How the method-not-found rejections settle the error a request was about to answer with,
  given its category: when every upstream the request reached answered that the method is
  unsupported and the latest rejection is still held whole, that rejection is the answer and
  the request adopts its response; a rejection mixed with other outcomes answers with the
  exhaustion error instead. Answers `{:keep, adopt?}` or `{:answer, choice, adopt?}`.
  """
  @spec method_rejection(errors(), {:some, category()} | :none) ::
          {:keep, boolean()} | {:answer, choice(), boolean()}
  def method_rejection(errors, {:some, :provider_error}) do
    case rejection_is_answer?(errors) do
      true -> {:answer, {:held, :last_attempt, :as_is}, true}
      false -> {:keep, false}
    end
  end

  def method_rejection(errors, {:some, :method_not_found}) do
    case rejection_is_answer?(errors) do
      true -> {:keep, true}
      false -> {:answer, exhaustion_choice(errors), false}
    end
  end

  def method_rejection(_errors, _category), do: {:keep, false}

  @doc "Orders the profile and final choices while preserving the preliminary render."
  @spec finish_exhaustion(choice(), errors(), observed_category(), observed_category()) ::
          {choice(), choice(), boolean()}
  def finish_exhaustion(initial, errors, given, range) do
    profile = profile_exhaustion(errors)

    category =
      choice_category(profile, errors, choice_category(initial, errors, given, range), range)

    case method_rejection(errors, category) do
      {:keep, adopt?} -> {profile, {:held, :given, :as_is}, adopt?}
      {:answer, choice, adopt?} -> {profile, choice, adopt?}
    end
  end

  defp choice_category({:held, :given, _retry}, _errors, given, _range), do: given

  defp choice_category(
         {:held, :head_policy, _retry},
         %{head_policy_error: category},
         _given,
         _range
       ),
       do: category

  defp choice_category(
         {:held, :last_attempt, _retry},
         %{last_attempt_error: category},
         _given,
         _range
       ),
       do: category

  defp choice_category({:held, :log_range, _retry}, _errors, _given, range), do: range

  defp choice_category({:replaced, _made, answer}, errors, given, range),
    do: choice_category(answer, errors, given, range)

  defp choice_category(choice, _errors, _given, _range), do: {:some, local_category(choice)}

  defp exhaustion_choice(errors), do: elem(exhaustion(errors), 1)

  # Whether every upstream the request reached answered that the method is unsupported and the
  # latest rejection is still held whole, so that rejection is the answer.
  @spec rejection_is_answer?(errors()) :: boolean()
  defp rejection_is_answer?(%{
         last_attempt_error: {:some, :method_not_found},
         terminal_response?: true,
         attempts: [%{category: :method_not_found} | rest]
       }),
       do: :lists.all(fn attempt -> match?(%{category: :method_not_found}, attempt) end, rest)

  defp rejection_is_answer?(_errors), do: false

  @doc "Whether a method-not-found rejection sits among attempts that failed otherwise."
  @spec mixed_method_not_found?([map()], category()) :: boolean()
  def mixed_method_not_found?(attempts, :method_not_found),
    do:
      :lists.any(fn attempt -> not match?(%{category: :method_not_found}, attempt) end, attempts)

  def mixed_method_not_found?(_attempts, _category), do: false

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
  What a request that found no candidate says about its routes: archival support missing, the
  requested transport missing, or the generic exhaustion, which alone waits for a circuit to
  recover when no provider was eligible.
  """
  @spec no_candidates(atom()) ::
          :archive_required | :transport_unavailable | {:exhausted, boolean()}
  def no_candidates(:archive_required), do: :archive_required
  def no_candidates(:transport_unavailable), do: :transport_unavailable
  def no_candidates(:no_eligible_providers), do: {:exhausted, true}
  def no_candidates(_reason), do: {:exhausted, false}

  @doc """
  What the generic exhaustion says about the earliest recovery: none known, a positive wait in
  milliseconds with its whole seconds rounded down, or a wait that is not a positive integer.
  """
  @spec recovery_wait(term()) ::
          :unknown | {:retry_after, pos_integer(), non_neg_integer()} | :invalid
  def recovery_wait(nil), do: :unknown

  def recovery_wait(wait_ms) when is_integer(wait_ms) and wait_ms > 0,
    do: {:retry_after, wait_ms, div(wait_ms, 1_000)}

  def recovery_wait(_wait_ms), do: :invalid

  @doc """
  The request ending the final answer records. `value` is the answer's error category and
  whether it is a global block-publication refusal, or `:none` when the answer is not an
  error value.
  """
  @spec request_ending(
          :ok | :error | term(),
          boolean(),
          {:some, atom()} | :none,
          boolean(),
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
        abandoned?,
        public_response?,
        value,
        global_head_policy?
      ) do
    cond do
      unsafe_projection? ->
        :unsafe_indeterminate_exhaustion

      cancelled_reason in [{:some, :caller_abandoned}, {:some, :owner_shutdown}] ->
        :caller_abandonment

      abandoned? ->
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

  defp ordinary_exhaustion(%{budget_only?: true}),
    do: {:upstream_request_budget_exhausted, :budget_exhausted}

  defp ordinary_exhaustion(%{dispatch_spent?: true} = errors),
    do: {:providers_exhausted, dispatch_exhaustion(errors)}

  defp ordinary_exhaustion(%{head_policy_error: {:some, _category}}),
    do: {:providers_exhausted, {:held, :head_policy, :as_is}}

  defp ordinary_exhaustion(%{dispatch_count: count}) when count > 0,
    do: {:providers_exhausted, {:no_upstream_completed, :upstream_attempts_exhausted}}

  defp ordinary_exhaustion(_errors),
    do: {:providers_exhausted, {:no_upstream_completed, :admission_unavailable}}

  defp ordinary_dispatch_exhaustion(%{head_policy_error: {:some, _category}}),
    do: {:held, :head_policy, :not_retriable}

  defp ordinary_dispatch_exhaustion(%{last_attempt_error: {:some, :method_not_found}} = errors) do
    case rejection_is_answer?(errors) do
      true -> {:held, :last_attempt, :not_retriable}
      false -> {:bounded, :dispatch_budget_exhausted}
    end
  end

  defp ordinary_dispatch_exhaustion(%{last_attempt_error: {:some, _category}}),
    do: {:held, :last_attempt, :not_retriable}

  defp ordinary_dispatch_exhaustion(%{last_attempt: {:some, {code, category}}}),
    do: {:last_attempt_summary, code, category}

  defp ordinary_dispatch_exhaustion(_errors), do: {:bounded, :dispatch_budget_exhausted}
end
