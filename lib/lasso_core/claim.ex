defmodule LassoCore.Claim do
  @moduledoc """
  Request-local policy for auditing an upstream request-fault claim.

  Classification is a claim; a peer outcome is an observation. The shell supplies the
  attempt's ending, the error's retained resolution, whether the request was prepared, the
  operator's override policy and each route's known vendor group; no address or credential
  crosses into these rules.
  """

  require Record
  require LassoCore.Ending
  alias LassoCore.Ending

  @claim_categories [:invalid_request, :parse_error, :invalid_params, :client_error]

  Record.defrecord(:facts, [
    :ending,
    :resolution,
    :prepared?,
    :override_prohibits_failover?
  ])

  @type resolution :: {:some, {atom(), atom()}} | :none
  @type facts ::
          record(:facts,
            ending: Ending.t(),
            resolution: resolution(),
            prepared?: boolean(),
            override_prohibits_failover?: boolean()
          )

  @doc "The audit mode a configured value selects: only `:off` and `:on` are honoured."
  @spec mode(term()) :: :off | :on
  def mode(value) when value in [:off, :on], do: value
  def mode(_value), do: :off

  @doc """
  Assesses a canonical upstream response without granting physical-send permission. The
  resolution is the error's `{baseline_path, category}`, or `:none` when it has none.
  """
  @spec assess(facts()) :: atom()
  def assess(
        facts(
          ending:
            Ending.response(kind: :application_error, error_code: code, execution_safety: safety),
          resolution: resolution
        ) = facts
      ) do
    case resolution do
      {:some, {baseline_path, category}} ->
        cond do
          baseline_path == :data_selector -> :structural_revert
          code == {:some, 3} -> :execution_code
          category == :local_capacity_rejection -> :local_safety
          safety != :replay_safe -> :unsafe_execution
          not facts(facts, :prepared?) -> :unproven_envelope
          facts(facts, :override_prohibits_failover?) -> :operator_policy
          category == :execution_revert -> :message_revert_shadow_only
          category in @claim_categories -> :eligible_claim
          true -> :ordinary_policy
        end

      :none ->
        :missing_resolution
    end
  end

  def assess(_facts), do: :not_application_claim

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

  defp certainty(Ending.transport_failure(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.deadline(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.cancelled(dispatch_certainty: certainty)), do: {:some, certainty}
  defp certainty(Ending.request(dispatch_certainty: certainty)), do: certainty
  defp certainty(_ending), do: :none
end
