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

  alias LassoCore.LogAddress

  @event [:lasso, :upstream, :log_address_check]

  @doc """
  How many distinct addresses an honest reply can have. The parser keeps one extra
  to expose a mismatch. A limit of zero disables gathering addresses.
  """
  @spec limit(LogAddress.filter()) :: non_neg_integer()
  def limit({:only, allowed}), do: map_size(allowed)
  def limit(_filter), do: 0

  @doc """
  Turns a finalized success whose logs leave the filter into an invalid response. Any other
  validation passes through unchanged.
  """
  @spec check(term(), LogAddress.logs(), LogAddress.filter(), map()) :: term()
  def check(validation, _logs, :any, _metadata), do: validation

  def check({:ok, _response} = validation, logs, filter, metadata) do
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

  def check(validation, _logs, _filter, _metadata), do: validation

  defp emit(outcome, metadata),
    do: :telemetry.execute(@event, %{count: 1}, Map.put(metadata, :outcome, outcome))
end
