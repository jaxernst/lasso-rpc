defmodule LassoCore.Ending do
  @moduledoc """
  How an admission, an attempt or a request ended, as the core's rules read it.

  Each record carries the fields a core rule reads; the shell's terminal structs keep their
  full content and wire encodings. Optional fields are `{:some, value}` or `:none`.
  """

  require Record

  Record.defrecord(:admission, [:reason])
  Record.defrecord(:predispatch_failure, [:reason, :elapsed_us])

  Record.defrecord(:response, [
    :kind,
    :error_code,
    :error_category,
    :execution_safety,
    :io_duration_us
  ])

  Record.defrecord(:invalid_response, [:execution_safety, :io_duration_us])

  Record.defrecord(:transport_failure, [
    :dispatch_certainty,
    :execution_safety,
    :io_duration_us
  ])

  Record.defrecord(:deadline, [:dispatch_certainty, :execution_safety, :censoring_boundary_us])
  Record.defrecord(:cancelled, [:dispatch_certainty, :censoring_boundary_us])
  Record.defrecord(:request, [:kind, dispatch_certainty: :none])
  Record.defrecord(:unknown, dispatch_certainty: :none)

  @type dispatch_certainty :: :dispatched | :indeterminate | :not_dispatched
  @type request_kind ::
          :upstream_response
          | :local_success
          | :local_failure
          | :deadline
          | :caller_abandonment
          | :unsafe_indeterminate_exhaustion
          | :ordinary_exhaustion
  @type t ::
          record(:admission, reason: atom())
          | record(:predispatch_failure, reason: atom(), elapsed_us: non_neg_integer())
          | record(:response,
              kind: :success | :application_error,
              error_code: {:some, integer()} | :none,
              error_category: {:some, atom()} | :none,
              execution_safety: atom(),
              io_duration_us: non_neg_integer()
            )
          | record(:invalid_response, execution_safety: atom(), io_duration_us: non_neg_integer())
          | record(:transport_failure,
              dispatch_certainty: dispatch_certainty(),
              execution_safety: atom(),
              io_duration_us: {:some, non_neg_integer()} | :none
            )
          | record(:deadline,
              dispatch_certainty: dispatch_certainty(),
              execution_safety: atom(),
              censoring_boundary_us: non_neg_integer()
            )
          | record(:cancelled,
              dispatch_certainty: dispatch_certainty(),
              censoring_boundary_us: non_neg_integer()
            )
          | record(:request,
              kind: request_kind(),
              dispatch_certainty: {:some, dispatch_certainty()} | :none
            )
          | record(:unknown, dispatch_certainty: {:some, atom()} | :none)

  @doc "The attempt's upstream time in milliseconds, or 0 when it has none."
  @spec latency_ms(t()) :: number()
  def latency_ms(response(io_duration_us: us)), do: us / 1_000
  def latency_ms(invalid_response(io_duration_us: us)), do: us / 1_000
  def latency_ms(predispatch_failure(elapsed_us: us)), do: us / 1_000
  def latency_ms(transport_failure(io_duration_us: {:some, us})), do: us / 1_000
  def latency_ms(deadline(censoring_boundary_us: us)), do: us / 1_000
  def latency_ms(cancelled(censoring_boundary_us: us)), do: us / 1_000
  def latency_ms(_ending), do: 0

  @doc "Whether the ending proves the request bytes never left Lasso."
  @spec authoritative_not_dispatched?(t()) :: boolean()
  def authoritative_not_dispatched?(predispatch_failure()), do: true

  def authoritative_not_dispatched?(transport_failure(dispatch_certainty: :not_dispatched)),
    do: true

  def authoritative_not_dispatched?(deadline(dispatch_certainty: :not_dispatched)), do: true
  def authoritative_not_dispatched?(cancelled(dispatch_certainty: :not_dispatched)), do: true

  def authoritative_not_dispatched?(request(dispatch_certainty: {:some, :not_dispatched})),
    do: true

  def authoritative_not_dispatched?(unknown(dispatch_certainty: {:some, :not_dispatched})),
    do: true

  def authoritative_not_dispatched?(_ending), do: false

  @doc """
  Whether a signed-transaction send's ending leaves its broadcast to the rejection it matched.
  A refusal, a success or a method-not-found answer did not broadcast; an invalid response, a
  timeout, a dispatched transport failure or another error may have.
  """
  @spec rejection_decides?(t()) :: boolean()
  def rejection_decides?(ending) do
    cond do
      authoritative_not_dispatched?(ending) -> false
      match?(response(kind: :success), ending) -> false
      match?(response(error_code: {:some, -32_601}), ending) -> false
      true -> true
    end
  end

  @doc """
  Whether a rejection leaves the send possibly broadcast: the rule the attempt's error matched
  is unclassified, or the attempt had no error value to match.
  """
  @spec unrecognized_rejection?({:some, atom()} | :none) :: boolean()
  def unrecognized_rejection?({:some, reason}), do: reason == :other
  def unrecognized_rejection?(:none), do: true

  @doc """
  The reason and latency of an attempt that did not succeed. A result of another shape is
  reported as unexpected, with its kind.
  """
  @spec owner_error(term(), number()) :: {term(), number()}
  def owner_error({:error, reason, _io_ms}, latency_ms), do: {reason, latency_ms}
  def owner_error({:error, reason}, latency_ms), do: {reason, latency_ms}

  def owner_error(other, latency_ms),
    do: {{:unexpected_attempt_result, result_kind(other)}, latency_ms}

  @doc """
  Whether a routed signed-transaction request keeps its last dispatched error as the answer
  when routing is exhausted.
  """
  @spec policy_dispatched_error?(boolean(), atom(), boolean()) :: boolean()
  def policy_dispatched_error?(captured_route?, execution_safety, last_error?),
    do: captured_route? and execution_safety == :raw_transaction_broadcast and last_error?

  defp result_kind({:ok, _value}), do: :success
  defp result_kind({:ok, _value, _latency}), do: :success
  defp result_kind({:error, _reason}), do: :error
  defp result_kind({:error, _reason, _latency}), do: :error
  defp result_kind(_other), do: :unknown
end
