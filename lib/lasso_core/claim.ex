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

  @type facts :: %{optional(atom()) => term()}

  @doc "The audit mode a configured value selects: only `:off` and `:on` are honoured."
  @spec mode(term()) :: :off | :on
  def mode(value) when value in [:off, :on], do: value
  def mode(_value), do: :off

  @doc """
  Assesses a canonical upstream response without granting physical-send permission.

  The rule asks for each fact as it reaches it: while it needs one `facts` lacks, it answers
  `{:read, key}`, and the shell adds that fact and asks again. Keys: `:response_kind` (the
  attempt's response kind, or `:none` when it ended without one), `:resolution` (the error's
  `{baseline_path, category}`, or `:none`), `:error_code`, `:execution_safety`, `:prepared?`
  and `:override_prohibits_failover?`.
  """
  @spec assess(facts()) :: atom() | {:read, atom()}
  def assess(facts) do
    case read(facts, :response_kind) do
      {:ok, :application_error} -> resolved_claim(facts)
      {:ok, _kind} -> :not_application_claim
      asked -> asked
    end
  end

  defp resolved_claim(facts) do
    case read(facts, :resolution) do
      {:ok, {:some, {:data_selector, _category}}} -> :structural_revert
      {:ok, {:some, {_path, category}}} -> code_claim(facts, category)
      {:ok, :none} -> :missing_resolution
      asked -> asked
    end
  end

  defp code_claim(facts, category) do
    case read(facts, :error_code) do
      {:ok, code} when code == 3 -> :execution_code
      {:ok, _code} when category == :local_capacity_rejection -> :local_safety
      {:ok, _code} -> safety_claim(facts, category)
      asked -> asked
    end
  end

  defp safety_claim(facts, category) do
    case read(facts, :execution_safety) do
      {:ok, :replay_safe} -> prepared_claim(facts, category)
      {:ok, _safety} -> :unsafe_execution
      asked -> asked
    end
  end

  defp prepared_claim(facts, category) do
    case read(facts, :prepared?) do
      {:ok, true} -> policy_claim(facts, category)
      {:ok, false} -> :unproven_envelope
      asked -> asked
    end
  end

  defp policy_claim(facts, category) do
    case read(facts, :override_prohibits_failover?) do
      {:ok, true} -> :operator_policy
      {:ok, false} -> category_claim(category)
      asked -> asked
    end
  end

  defp category_claim(:execution_revert), do: :message_revert_shadow_only
  defp category_claim(category) when category in @claim_categories, do: :eligible_claim
  defp category_claim(_category), do: :ordinary_policy

  defp read(facts, key) do
    case facts do
      %{^key => value} -> {:ok, value}
      _missing -> {:read, key}
    end
  end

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
