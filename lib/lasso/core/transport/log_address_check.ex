defmodule Lasso.Core.Transport.LogAddressCheck do
  @moduledoc """
  Checks a successful `eth_getLogs` reply against the address filter its attempt sent, before
  the attempt accepts it.

  The reply's one validating decode already gathered the distinct `address` readings of the
  logs in its top-level `result` array, so the check costs a lookup per distinct address and
  never decodes the reply again. `LassoCore.LogAddress` decides what they mean. A foreign log
  turns the reply into an invalid response, which releases its lease and fails over like any
  other invalid answer. A reply the check cannot verify is kept and reported through
  telemetry.
  """

  alias Lasso.Core.Transport.UpstreamResponse.Validated
  alias Lasso.RPC.Response
  alias LassoCore.LogAddress

  @event [:lasso, :upstream, :log_address_check]

  @doc """
  How many distinct log addresses a reply's parse keeps for `filter`: one per address it
  admits, since an honest answer has no more, and none when nothing will be checked.
  """
  @spec limit(LogAddress.filter()) :: non_neg_integer()
  def limit({:only, allowed}), do: map_size(allowed)
  def limit(_filter), do: 0

  @doc """
  Turns a finalized success whose logs leave the filter into an invalid response. Any other
  validation passes through unchanged.
  """
  @spec check(term(), Validated.t(), LogAddress.filter(), map()) :: term()
  def check(validation, _validated, :any, _metadata), do: validation

  def check(
        {:ok, %Response.Success{}} = validation,
        %Validated{log_addresses: logs},
        filter,
        metadata
      ) do
    case LogAddress.verdict(filter, logs) do
      :clean ->
        validation

      :unverified ->
        emit(:unverified, metadata)
        validation

      :foreign ->
        emit(:foreign, metadata)
        {:invalid, :log_address_mismatch}
    end
  end

  def check(validation, _validated, _filter, _metadata), do: validation

  defp emit(outcome, metadata),
    do: :telemetry.execute(@event, %{count: 1}, Map.put(metadata, :outcome, outcome))
end
