defmodule Lasso.Core.Transport.LogFilterCheck do
  @moduledoc """
  Checks a successful `eth_getLogs` reply against the filter its attempt sent, before the
  attempt accepts it.

  The reply's one validating decode already folded its rows into a bounded summary, so the
  check never decodes the reply again. `LassoCore.LogFilter` decides what the summary means. A
  row that breaks a constraint turns the reply into an invalid response, which releases its
  lease and fails over like any other invalid answer. Every kept `eth_getLogs` reply carries
  its verdict in `log_filter_check`, so a refused attempt never lends a verdict to the reply
  that is served.
  """

  alias LassoCore.LogFilter

  @event [:lasso, :upstream, :log_filter_check]

  @doc """
  Turns a finalized success with a row outside the filter into an invalid response and stamps
  any other `eth_getLogs` success with its verdict. A mismatch, and a reply value that left a
  checkable constraint unchecked, emit telemetry. Any other validation passes through
  unchanged.
  """
  @spec check(term(), LogFilter.summary(), LogFilter.filter(), map()) :: term()
  def check(validation, _rows, :none, _metadata), do: validation

  def check({:ok, success}, rows, filter, metadata) do
    case LogFilter.judge(filter, rows) do
      {:mismatch, constraint} ->
        emit(:mismatch, Map.put(metadata, :constraint, constraint))
        {:invalid, :log_filter_mismatch}

      {verdict, unread} ->
        if unread, do: emit(:unverified, metadata)
        {:ok, %{success | log_filter_check: verdict}}
    end
  end

  def check(validation, _rows, _filter, _metadata), do: validation

  defp emit(outcome, metadata),
    do: :telemetry.execute(@event, %{count: 1}, Map.put(metadata, :outcome, outcome))
end
