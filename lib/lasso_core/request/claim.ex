defmodule LassoCore.Request.Claim do
  @moduledoc """
  Request-local policy for auditing an upstream request-fault claim.

  Classification is a claim; a peer outcome is an observation. The shell supplies the
  attempt's ending, the error's retained resolution, whether the request was prepared, the
  operator's override policy and each route's known vendor group; no address or credential
  crosses into these rules.
  """

  require LassoCore.Ending
  alias LassoCore.Ending

  @claim_categories [:invalid_request, :parse_error, :invalid_params, :client_error]

  @doc "The audit mode a configured value selects: only `:off` and `:on` are honoured."
  @spec mode(term()) :: :off | :on
  def mode(value) when value in [:off, :on], do: value
  def mode(_value), do: :off

  @doc """
  Assesses a canonical upstream response without granting physical-send permission, from the
  attempt's response kind, the error's retained `{baseline_path, category}` resolution (or
  `:none`), its code, the execution safety, whether the request was prepared and whether the
  operator's override prohibits failover.
  """
  @spec assess(atom(), {:some, {atom(), atom()}} | :none, term(), atom(), boolean(), boolean()) ::
          atom()
  def assess(:application_error, resolution, code, safety, prepared?, prohibited?),
    do: resolved_claim(resolution, code, safety, prepared?, prohibited?)

  def assess(_kind, _resolution, _code, _safety, _prepared?, _prohibited?),
    do: :not_application_claim

  defp resolved_claim(
         {:some, {:data_selector, _category}},
         _code,
         _safety,
         _prepared?,
         _prohibited?
       ),
       do: :structural_revert

  defp resolved_claim({:some, _resolution}, code, _safety, _prepared?, _prohibited?)
       when code == 3,
       do: :execution_code

  defp resolved_claim(
         {:some, {_path, :local_capacity_rejection}},
         _code,
         _safety,
         _prepared?,
         _prohibited?
       ),
       do: :local_safety

  defp resolved_claim({:some, _resolution}, _code, safety, _prepared?, _prohibited?)
       when safety != :replay_safe,
       do: :unsafe_execution

  defp resolved_claim({:some, _resolution}, _code, _safety, false, _prohibited?),
    do: :unproven_envelope

  defp resolved_claim({:some, _resolution}, _code, _safety, true, true), do: :operator_policy

  defp resolved_claim({:some, {_path, category}}, _code, _safety, true, false),
    do: category_claim(category)

  defp resolved_claim(:none, _code, _safety, _prepared?, _prohibited?), do: :missing_resolution

  defp category_claim(:execution_revert), do: :message_revert_shadow_only
  defp category_claim(category) when category in @claim_categories, do: :eligible_claim
  defp category_claim(_category), do: :ordinary_policy

  @doc "Assesses the attempt's retained error and request inputs."
  @spec assess(Ending.t(), map() | :none, {:prepared | :unprepared, boolean()}) :: atom()
  def assess(
        Ending.response(kind: :application_error, error_code: code, execution_safety: safety),
        error,
        {preparation, prohibited?}
      ) do
    assess(
      :application_error,
      resolution(error),
      error_code(code),
      safety,
      preparation == :prepared,
      prohibited?
    )
  end

  def assess(_ending, _error, _inputs), do: :not_application_claim

  defp error_code({:some, code}), do: code
  defp error_code(:none), do: :none

  defp resolution(%{resolution: %{baseline_path: path, category: category}}),
    do: {:some, {path, category}}

  defp resolution(_error), do: :none

  @doc "How a peer's vendor relates to the original's. Unknown vendors prove nothing."
  @spec vendor_relation({:some, atom()} | :none, {:some, atom()} | :none) ::
          :unknown | :same_known | :different_known
  def vendor_relation({:some, vendor}, {:some, vendor}), do: :same_known
  def vendor_relation({:some, _original}, {:some, _peer}), do: :different_known
  def vendor_relation(_original, _peer), do: :unknown

  @doc "What an attempt's ending shows about the send, for the census."
  @spec attempt_kind(Ending.t()) ::
          :response | :not_dispatched | :dispatched_failure | :indeterminate
  def attempt_kind(Ending.response()), do: :response
  def attempt_kind(ending), do: certainty_kind(ending)

  @doc "The audit decision a peer's attempt records."
  @spec peer_result(Ending.t()) :: :applied | :peer_not_dispatched | :peer_dispatch_indeterminate
  def peer_result(ending) do
    case attempt_kind(ending) do
      kind when kind in [:response, :dispatched_failure] -> :applied
      :not_dispatched -> :peer_not_dispatched
      :indeterminate -> :peer_dispatch_indeterminate
    end
  end

  @doc """
  How a failed audit settles: a local terminal (the caller left, the deadline passed, the
  request was cancelled or refused locally) answers instead of the held original; otherwise
  the original claim is returned as inconclusive.
  """
  @spec settlement(atom() | nil, atom()) :: :local_terminal | :inconclusive
  def settlement(terminal_reason, error_category) do
    if terminal_reason in [:caller_abandoned, :deadline_exhausted] or
         error_category in [:cancelled, :local_capacity_rejection],
       do: :local_terminal,
       else: :inconclusive
  end

  defp certainty_kind(Ending.predispatch_failure()), do: :not_dispatched
  defp certainty_kind(ending), do: certainty_kind(ending, certainty(ending))

  defp certainty_kind(_ending, {:some, :not_dispatched}), do: :not_dispatched
  defp certainty_kind(_ending, {:some, :dispatched}), do: :dispatched_failure
  defp certainty_kind(_ending, _certainty), do: :indeterminate

  @spec certainty(Ending.t()) :: {:some, Ending.dispatch_certainty()} | :none
  defp certainty(Ending.transport_failure(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.deadline(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.cancelled(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.request(dispatch_certainty: certainty)), do: certainty
  defp certainty(Ending.unknown(dispatch_certainty: certainty)), do: certainty
  defp certainty(_ending), do: :none
end
