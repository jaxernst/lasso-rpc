defmodule LassoCore.Request.ErrorChoice do
  @moduledoc """
  Which error a request answers with when it does not answer with an upstream success, and
  which request ending that answer records.

  A choice names where the answer comes from and how Lasso shapes it:

  - `{:held, source, retry}`: an error the request already holds, answered as it is or with
    its retry flag cleared, and with whatever response bytes it retains. `source` is
    `:head_policy`, `:log_range` or `:given`, the error the caller of the
    rule passed in.
  - `{:bounded, reason}`, `:budget_exhausted`, `{:last_attempt_summary, code, category}` and
    `{:no_upstream_completed, reason}`: an error Lasso makes, with no upstream bytes.
  - `{:replaced, made, answer}`: Lasso makes the error `made` and then answers with the choice
    `answer` instead, as a log read's range advice replaces any other error.

  The shell renders a choice's wording and bytes.
  """

  @type category :: atom()
  @type held_source :: :head_policy | :log_range | :given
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
  @spec advice(%{log_range_advice?: boolean()}, choice()) :: choice()
  def advice(_errors, {:replaced, _made, {:held, :log_range, _retry}} = choice), do: choice

  def advice(%{log_range_advice?: true}, choice),
    do: {:replaced, choice, {:held, :log_range, :as_is}}

  def advice(_errors, choice), do: choice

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
  milliseconds with its seconds rounded up, so the stated wait is never shorter than the real
  one, or a wait that is not a positive integer.
  """
  @spec recovery_wait(term()) ::
          :unknown | {:retry_after, pos_integer(), non_neg_integer()} | :invalid
  def recovery_wait(nil), do: :unknown

  def recovery_wait(wait_ms) when is_integer(wait_ms) and wait_ms > 0,
    do: {:retry_after, wait_ms, div(wait_ms + 999, 1_000)}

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
end
