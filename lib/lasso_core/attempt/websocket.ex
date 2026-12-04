defmodule LassoCore.Attempt.Websocket do
  @moduledoc """
  What a WebSocket attempt's wire facts mean: what a refused or failed send proved about
  dispatch, what a lost reply reports, and how long a send may wait for its connection.
  """

  alias LassoCore.Attempt.Reply

  @not_dispatched [
    :deadline,
    :owner_down,
    :cancelled,
    :stale_generation,
    :stale_connection,
    :invalid_latch,
    :capacity,
    :not_connected,
    :duplicate_transport_id,
    :invalid_transport_id
  ]

  @doc """
  What a send that failed reports: a refusal the connection gave before writing is a failure
  before dispatch, and any other may have left.
  """
  @spec send_failure(term()) :: Reply.report()
  def send_failure(reason) do
    case certainty(reason) do
      :not_dispatched ->
        {:predispatch, reason(reason)}

      certainty ->
        {:terminal, :transport_failure, %{reason: reason(reason), certainty: certainty}}
    end
  end

  defp certainty({:upstream_request_budget_exhausted, _detail}), do: :not_dispatched

  defp certainty(reason) do
    case :lists.member(reason, @not_dispatched) do
      true -> :not_dispatched
      false -> :indeterminate
    end
  end

  defp reason(:deadline), do: :deadline
  defp reason(:owner_down), do: :cancelled
  defp reason(:cancelled), do: :cancelled
  defp reason(:stale_generation), do: :stale_connection
  defp reason(:stale_connection), do: :stale_connection
  defp reason(:not_connected), do: :not_connected
  defp reason(_reason), do: :send_error

  @doc """
  What a reply lost before it arrived reports: a timeout or a dropped connection, at the
  certainty the send had reached.
  """
  @spec lost_report(:timeout | :disconnected, :indeterminate | :dispatched) :: Reply.report()
  def lost_report(:timeout, certainty),
    do: {:terminal, :transport_failure, %{reason: :timeout, certainty: certainty}}

  def lost_report(:disconnected, certainty),
    do: {:terminal, :transport_failure, %{reason: :connection_error, certainty: certainty}}

  @doc "How long a send may wait for its connection: the time left, rounded up to whole milliseconds."
  @spec call_timeout_ms(non_neg_integer()) :: non_neg_integer()
  def call_timeout_ms(remaining_us), do: div(remaining_us + 999, 1_000)
end
