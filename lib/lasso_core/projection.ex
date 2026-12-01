defmodule LassoCore.Projection do
  @moduledoc """
  The versioned policy projection of an ending: whether another candidate may be tried, what
  the request should do next, the breaker effect, how the evidence qualifies and the
  diagnostic name.
  """

  require Record
  require LassoCore.Ending
  alias LassoCore.Ending

  @version 1

  Record.defrecord(:projection, [
    :version,
    :fallback_eligible,
    :recommended_action,
    :breaker_effect,
    :evidence_qualification,
    :diagnostic
  ])

  @type t ::
          record(:projection,
            version: pos_integer(),
            fallback_eligible: boolean(),
            recommended_action: atom(),
            breaker_effect: atom(),
            evidence_qualification: atom(),
            diagnostic: atom()
          )

  @spec version() :: pos_integer()
  def version, do: @version

  @doc """
  The projection of `ending` under policy `version`, or `:unsupported` when the version or
  the ending has none.
  """
  @spec project(Ending.t(), term()) :: t() | :unsupported
  def project(Ending.admission(reason: reason), 1) do
    fallback? =
      reason in [
        :circuit_open,
        :admission_unavailable,
        :local_capacity,
        :unsupported_transport
      ]

    build(
      fallback?,
      if(fallback?, do: :try_next_candidate, else: :finish_request),
      :none,
      admission_evidence(reason),
      :admission_rejected
    )
  end

  def project(Ending.predispatch_failure(reason: :connect_failure), 1),
    do: build(true, :try_next_candidate, :failure, :reliability_failure, :predispatch_failure)

  def project(Ending.predispatch_failure(), 1),
    do: build(true, :try_next_candidate, :none, :neutral, :predispatch_failure)

  def project(Ending.response(kind: :success), 1),
    do: build(false, :return_response, :success, :usable_success, :upstream_success)

  def project(
        Ending.response(
          kind: :application_error,
          error_category: category,
          execution_safety: safety
        ),
        1
      ) do
    application_error_projection(option_value(category), safety)
  end

  def project(Ending.invalid_response(execution_safety: safety), 1),
    do: retryable_projection(safety, :failure, :reliability_failure, :invalid_response)

  def project(
        Ending.transport_failure(dispatch_certainty: certainty, execution_safety: safety),
        1
      ) do
    breaker = if certainty == :dispatched, do: :failure, else: :none
    evidence = if certainty == :dispatched, do: :reliability_failure, else: :neutral
    retryable_projection(safety, certainty, breaker, evidence, :transport_failure)
  end

  def project(Ending.deadline(dispatch_certainty: certainty, execution_safety: safety), 1) do
    breaker = if certainty == :dispatched, do: :failure, else: :none
    retryable_projection(safety, certainty, breaker, :censored, :deadline)
  end

  def project(Ending.cancelled(), 1),
    do: build(false, :finish_request, :none, :censored, :cancelled)

  def project(Ending.request(kind: kind), 1) when kind in [:upstream_response, :local_success],
    do: build(false, :return_response, :none, :neutral, :request_returned)

  def project(Ending.request(kind: :local_failure), 1),
    do: build(false, :return_local_error, :none, :neutral, :local_failure)

  def project(Ending.request(kind: :deadline), 1),
    do: build(false, :return_deadline, :none, :neutral, :request_deadline)

  def project(Ending.request(kind: :caller_abandonment), 1),
    do: build(false, :drop_response, :none, :neutral, :caller_abandoned)

  def project(Ending.request(kind: :unsafe_indeterminate_exhaustion), 1),
    do: build(false, :return_indeterminate_error, :none, :neutral, :unsafe_indeterminate)

  def project(Ending.request(kind: :ordinary_exhaustion), 1),
    do: build(false, :return_exhaustion_error, :none, :neutral, :ordinary_exhaustion)

  def project(_ending, _version), do: :unsupported

  @doc "Whether the projection of `ending` weighs the attempt's execution safety."
  @spec weighs_safety?(Ending.t()) :: boolean()
  def weighs_safety?(Ending.response(kind: kind)), do: kind == :application_error
  def weighs_safety?(Ending.invalid_response()), do: true
  def weighs_safety?(Ending.transport_failure()), do: true
  def weighs_safety?(Ending.deadline()), do: true
  def weighs_safety?(_ending), do: false

  @doc "Qualifies an upstream success's usability without changing the committed ending."
  @spec qualify(t(), :accepted | :policy_rejected) :: t()
  def qualify(projection() = projection, :accepted), do: projection

  def qualify(projection(diagnostic: :upstream_success), :policy_rejected),
    do: build(false, :finish_request, :none, :neutral, :policy_rejected)

  defp retryable_projection(safety, breaker, evidence, diagnostic),
    do: retryable_projection(safety, :dispatched, breaker, evidence, diagnostic)

  defp retryable_projection(safety, certainty, breaker, evidence, diagnostic) do
    fallback? =
      certainty == :not_dispatched or safety in [:replay_safe, :raw_transaction_broadcast]

    build(
      fallback?,
      if(fallback?, do: :try_next_candidate, else: :finish_unsafe_indeterminate),
      breaker,
      evidence,
      diagnostic
    )
  end

  defp admission_evidence(:local_capacity), do: :capacity_signal
  defp admission_evidence(:unsupported_transport), do: :capability_signal
  defp admission_evidence(_reason), do: :neutral

  defp build(fallback?, action, breaker, evidence, diagnostic) do
    projection(
      version: @version,
      fallback_eligible: fallback?,
      recommended_action: action,
      breaker_effect: breaker,
      evidence_qualification: evidence,
      diagnostic: diagnostic
    )
  end

  defp option_value({:some, value}), do: value
  defp option_value(:none), do: nil

  defp application_error_projection(:deterministic, _safety),
    do: build(false, :return_response, :none, :application_response, :deterministic_error)

  defp application_error_projection(:ambiguous, safety)
       when safety in [:replay_safe, :raw_transaction_broadcast],
       do: build(true, :try_next_candidate, :none, :neutral, :ambiguous_application_error)

  defp application_error_projection(:ambiguous, _safety),
    do: build(false, :return_response, :none, :neutral, :ambiguous_application_error)

  defp application_error_projection(:quota, _safety),
    do: build(true, :try_next_candidate, :none, :capacity_signal, :upstream_quota)

  defp application_error_projection(:capability, _safety),
    do: build(true, :try_next_candidate, :none, :capability_signal, :capability_rejection)

  defp application_error_projection(:provider_failure, safety),
    do:
      retryable_projection(
        safety,
        :dispatched,
        :failure,
        :reliability_failure,
        :provider_application_failure
      )

  defp application_error_projection(:local_safety, _safety),
    do: build(false, :return_response, :none, :neutral, :local_safety_rejection)
end
