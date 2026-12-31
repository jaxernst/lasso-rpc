defmodule LassoCore.Attempt.Reply do
  @moduledoc """
  What a received reply means to its attempt on any transport: the cutoff a request runs to,
  whether a reply came in time, and what a kept, refused, late or unreadable reply reports.
  """

  @type report ::
          {:predispatch, atom()}
          | {:terminal, :response | :transport_failure | :invalid_response, map()}

  @doc """
  The cutoff a request runs to, in microseconds on the request's clock: its own timeout from
  its start, or the attempt's cutoff when that comes first.
  """
  @spec request_deadline(integer(), non_neg_integer(), {:some, integer()} | :none) :: integer()
  def request_deadline(started_at_us, timeout_ms, :none), do: started_at_us + timeout_ms * 1_000

  def request_deadline(started_at_us, timeout_ms, {:some, attempt_deadline_us}),
    do: min(attempt_deadline_us, started_at_us + timeout_ms * 1_000)

  @doc "Whether a stamp is in time: one at or past the cutoff has expired."
  @spec before_cutoff(integer(), integer()) :: :in_time | :expired
  def before_cutoff(at_us, cutoff_us) do
    case at_us < cutoff_us do
      true -> :in_time
      false -> :expired
    end
  end

  @doc "What a reply that arrived too late reports: a dispatched timeout."
  @spec late_report() :: report()
  def late_report,
    do: {:terminal, :transport_failure, %{reason: :timeout, certainty: :dispatched}}

  @doc """
  What a kept reply reports: a success, or an upstream error response in its control category,
  with the wait a capacity refusal asks for.
  """
  @spec retained_report(:success | tuple(), non_neg_integer()) :: report()
  def retained_report(:success, io_duration_us),
    do: {:terminal, :response, %{response_kind: :success, io_duration_us: io_duration_us}}

  def retained_report({:error, code, category}, io_duration_us) do
    {:terminal, :response,
     %{
       response_kind: :error,
       error_code: code,
       error_category: category,
       io_duration_us: io_duration_us
     }}
  end

  def retained_report({:error, code, category, nil}, io_duration_us),
    do: retained_report({:error, code, category}, io_duration_us)

  def retained_report({:error, code, category, retry_after_ms}, io_duration_us) do
    {:terminal, :response, fields} = retained_report({:error, code, category}, io_duration_us)
    {:terminal, :response, Map.put(fields, :retry_after_ms, retry_after_ms)}
  end

  @doc "What a reply over its capacity limit reports: a local capacity refusal."
  @spec limit_report(non_neg_integer()) :: report()
  def limit_report(io_duration_us) do
    {:terminal, :response,
     %{
       response_kind: :error,
       error_code: -32_005,
       error_category: :local_capacity_rejection,
       io_duration_us: io_duration_us
     }}
  end

  @doc "What a body that is not a JSON-RPC response reports."
  @spec invalid_report(term(), non_neg_integer()) :: report()
  def invalid_report(reason, io_duration_us),
    do: {:terminal, :invalid_response, %{reason: reason, io_duration_us: io_duration_us}}
end
