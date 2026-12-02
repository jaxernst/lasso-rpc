defmodule LassoCore.ErrorChoice do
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

  The rules ask for the request's error facts as `LassoCore.Facts` describes, and the shell
  renders a choice's wording and bytes. Keys:

  - `:budget_only?`: every attempt was refused by an upstream request budget;
  - `:dispatch_spent?`, `:profile_dispatch_spent?`: a replay-safe request reached its
    dispatch limit, read where the routes ran out and where the profile did;
  - `:dispatch_count`: the request's sends so far;
  - `:head_policy_error`, `:last_attempt_error`: the category of the error held there, as
    `{:some, category}`, or `:none`;
  - `:last_attempt`: the last attempt's `{code, category}` as options, or `:none` without one;
  - `:log_range_advice?`: a log read holds range advice;
  - `:log_range_error?`: the request holds a log range error;
  - `:policy_dispatched?`: a routed signed transaction keeps its last dispatched error;
  - `:terminal_response?`: the latest attempt ended with an upstream response;
  - `{:attempt_category, index}`: the category of the attempt at `index`, as `{:some,
    category}`, or `:none` past the last one.
  """

  require LassoCore.Ending
  alias LassoCore.{Ending, Facts}

  @type category :: atom()
  @type held_source :: :head_policy | :last_attempt | :log_range | :given
  @type choice ::
          {:held, held_source(), :as_is | :not_retriable}
          | {:bounded,
             :deadline_exhausted | :dispatch_budget_exhausted | :candidate_budget_exhausted}
          | :budget_exhausted
          | {:last_attempt_summary, {:some, integer()} | :none, {:some, category()} | :none}
          | {:no_upstream_completed, :upstream_attempts_exhausted | :admission_unavailable}
          | {:replaced, choice(), choice()}
  @type asked(value) :: value | {:read, term()}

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
  @spec advice(Facts.t(), choice()) :: asked(choice())
  def advice(_facts, {:replaced, _made, {:held, :log_range, _retry}} = choice), do: choice

  def advice(facts, choice) do
    case Facts.read(facts, :log_range_advice?) do
      {:ok, true} -> {:replaced, choice, {:held, :log_range, :as_is}}
      {:ok, false} -> choice
      asked -> asked
    end
  end

  @doc "Why the routes ran out, and the error that says so."
  @spec exhaustion(Facts.t()) :: asked({atom(), choice()})
  def exhaustion(facts) do
    with {reason, choice} when reason != :read <- ordinary_exhaustion(facts) do
      case advice(facts, choice) do
        {:read, key} -> {:read, key}
        advised -> {reason, advised}
      end
    end
  end

  @doc "The error for a replay-safe request that spent its dispatch limit."
  @spec dispatch_exhaustion(Facts.t()) :: asked(choice())
  def dispatch_exhaustion(facts) do
    case ordinary_dispatch_exhaustion(facts) do
      {:read, key} -> {:read, key}
      choice -> advice(facts, choice)
    end
  end

  @doc """
  The error a request answers with once its profile has no route left, before
  `method_rejection/2` weighs the method-not-found rejections: the exhaustion error once a
  replay-safe request spent its dispatch limit, else a held log range error, the dispatched
  error a routed signed transaction keeps, or the error the exhaustion produced.
  """
  @spec profile_exhaustion(Facts.t()) :: asked(choice())
  def profile_exhaustion(facts) do
    with {:ok, false} <- Facts.read(facts, :profile_dispatch_spent?),
         {:ok, false} <- Facts.read(facts, :log_range_error?),
         {:ok, false} <- Facts.read(facts, :policy_dispatched?) do
      {:held, :given, :as_is}
    else
      {:read, key} -> {:read, key}
      {:ok, true} -> profile_held(facts)
    end
  end

  defp profile_held(%{profile_dispatch_spent?: true} = facts), do: exhaustion_choice(facts)
  defp profile_held(%{log_range_error?: true}), do: {:held, :log_range, :as_is}
  defp profile_held(_facts), do: {:held, :last_attempt, :as_is}

  @doc """
  How the method-not-found rejections settle the error a request was about to answer with,
  given its category: when every upstream the request reached answered that the method is
  unsupported and the latest rejection is still held whole, that rejection is the answer and
  the request adopts its response; a rejection mixed with other outcomes answers with the
  exhaustion error instead. Answers `{:keep, adopt?}` or `{:answer, choice, adopt?}`.
  """
  @spec method_rejection(Facts.t(), {:some, category()} | :none) ::
          asked({:keep, boolean()} | {:answer, choice(), boolean()})
  def method_rejection(facts, {:some, :provider_error}) do
    case rejection_is_answer?(facts) do
      true -> {:answer, {:held, :last_attempt, :as_is}, true}
      false -> {:keep, false}
      asked -> asked
    end
  end

  def method_rejection(facts, {:some, :method_not_found}) do
    case rejection_is_answer?(facts) do
      true -> {:keep, true}
      false -> with_choice(exhaustion_choice(facts))
      asked -> asked
    end
  end

  def method_rejection(_facts, _category), do: {:keep, false}

  defp with_choice({:read, key}), do: {:read, key}
  defp with_choice(choice), do: {:answer, choice, false}

  defp exhaustion_choice(facts) do
    case exhaustion(facts) do
      {:read, key} -> {:read, key}
      {_reason, choice} -> choice
    end
  end

  @doc """
  Whether every upstream the request reached answered that the method is unsupported and the
  latest rejection is still held whole, so that rejection is the answer.
  """
  @spec rejection_is_answer?(Facts.t()) :: asked(boolean())
  def rejection_is_answer?(facts) do
    with {:ok, {:some, :method_not_found}} <- Facts.read(facts, :last_attempt_error),
         {:ok, true} <- Facts.read(facts, :terminal_response?),
         {:ok, {:some, category}} <- Facts.read(facts, {:attempt_category, 0}) do
      category == :method_not_found and all_method_not_found?(facts, 1)
    else
      {:read, key} -> {:read, key}
      {:ok, _other} -> false
    end
  end

  defp all_method_not_found?(facts, index) do
    case Facts.read(facts, {:attempt_category, index}) do
      {:ok, {:some, :method_not_found}} -> all_method_not_found?(facts, index + 1)
      {:ok, {:some, _other}} -> false
      {:ok, :none} -> true
      asked -> asked
    end
  end

  @doc "Whether a method-not-found rejection sits among attempts that failed otherwise."
  @spec mixed_method_not_found?(Facts.t(), category()) :: asked(boolean())
  def mixed_method_not_found?(facts, :method_not_found), do: any_other_category?(facts, 0)
  def mixed_method_not_found?(_facts, _category), do: false

  defp any_other_category?(facts, index) do
    case Facts.read(facts, {:attempt_category, index}) do
      {:ok, {:some, :method_not_found}} -> any_other_category?(facts, index + 1)
      {:ok, {:some, _other}} -> true
      {:ok, :none} -> false
      asked -> asked
    end
  end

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
  What a request that found no candidate says about its routes: archival support missing, the
  requested transport missing, or the generic exhaustion, which alone waits for a circuit to
  recover when no provider was eligible.
  """
  @spec no_candidates(atom()) :: :archive_required | :transport_unavailable | {:exhausted, boolean()}
  def no_candidates(:archive_required), do: :archive_required
  def no_candidates(:transport_unavailable), do: :transport_unavailable
  def no_candidates(:no_eligible_providers), do: {:exhausted, true}
  def no_candidates(_reason), do: {:exhausted, false}

  @doc """
  What the generic exhaustion says about the earliest recovery: none known, a positive wait in
  milliseconds with its whole seconds rounded down, or a wait that is not a positive integer.
  """
  @spec recovery_wait(term()) :: :unknown | {:retry_after, pos_integer(), non_neg_integer()} | :invalid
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

  defp ordinary_exhaustion(facts) do
    with {:ok, false} <- Facts.read(facts, :budget_only?),
         {:ok, false} <- Facts.read(facts, :dispatch_spent?),
         {:ok, :none} <- Facts.read(facts, :head_policy_error),
         {:ok, count} <- Facts.read(facts, :dispatch_count) do
      {:providers_exhausted,
       {:no_upstream_completed,
        if(count > 0, do: :upstream_attempts_exhausted, else: :admission_unavailable)}}
    else
      {:read, key} -> {:read, key}
      {:ok, {:some, _category}} -> {:providers_exhausted, {:held, :head_policy, :as_is}}
      {:ok, true} -> spent_exhaustion(facts)
    end
  end

  defp spent_exhaustion(%{budget_only?: true}),
    do: {:upstream_request_budget_exhausted, :budget_exhausted}

  defp spent_exhaustion(facts) do
    case dispatch_exhaustion(facts) do
      {:read, key} -> {:read, key}
      choice -> {:providers_exhausted, choice}
    end
  end

  defp ordinary_dispatch_exhaustion(facts) do
    with {:ok, :none} <- Facts.read(facts, :head_policy_error),
         {:ok, :none} <- Facts.read(facts, :last_attempt_error),
         {:ok, {:some, {code, category}}} <- Facts.read(facts, :last_attempt) do
      {:last_attempt_summary, code, category}
    else
      {:read, key} -> {:read, key}
      {:ok, :none} -> {:bounded, :dispatch_budget_exhausted}
      {:ok, {:some, category}} -> held_attempt_error(facts, category)
    end
  end

  defp held_attempt_error(%{head_policy_error: {:some, _}}, _category),
    do: {:held, :head_policy, :not_retriable}

  defp held_attempt_error(facts, :method_not_found) do
    case rejection_is_answer?(facts) do
      false -> {:bounded, :dispatch_budget_exhausted}
      true -> {:held, :last_attempt, :not_retriable}
      asked -> asked
    end
  end

  defp held_attempt_error(_facts, _category), do: {:held, :last_attempt, :not_retriable}
end
