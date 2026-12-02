defmodule LassoCore.Attempt.Http do
  @moduledoc """
  What an HTTP attempt's wire facts mean: how a status reads, what an unsuccessful answer
  reports to the attempt and returns, which received bodies keep their capacity lease, and
  what a send that failed or never started proved about dispatch.
  """

  @type certainty :: :not_dispatched | :indeterminate | :dispatched
  @type report ::
          {:predispatch, atom()} | {:terminal, :response | :transport_failure, map()}

  @doc """
  How a status reads before its body is looked at: a spent allowance or a rate limit, a
  success, or an answer whose body decides.
  """
  @spec status(integer()) :: :rate_limited | :success | :check_body
  def status(status) when status in [402, 429], do: :rate_limited
  def status(status) when status >= 200 and status <= 299, do: :success
  def status(_status), do: :check_body

  @doc """
  An unsuccessful answer whose body is not a JSON-RPC error: a request timeout or a server
  status is a server error, anything else a client error.
  """
  @spec failed_status(integer()) :: :server_error | :client_error
  def failed_status(408), do: :server_error
  def failed_status(status) when status >= 500, do: :server_error
  def failed_status(_status), do: :client_error

  @doc """
  Whether an unsuccessful answer reports to the attempt here: a raw transaction broadcast
  commits its own answer after normalization.
  """
  @spec reports_failure?(atom()) :: boolean()
  def reports_failure?(:raw_transaction_broadcast), do: false
  def reports_failure?(_method_class), do: true

  @doc """
  What an unsuccessful answer reports to the attempt: a rate limit is an upstream error
  response with its retry hint, a 406 a capability refusal, and any other a dispatched
  transport failure.
  """
  @spec failed_report(tuple(), non_neg_integer()) :: report()
  def failed_report({:rate_limit, retry_after}, io_duration_us) do
    fields = %{
      response_kind: :error,
      error_code: -32_005,
      error_category: :rate_limit,
      io_duration_us: io_duration_us
    }

    case retry_after do
      {:some, retry_after_ms} ->
        {:terminal, :response, Map.put(fields, :retry_after_ms, retry_after_ms)}

      :none ->
        {:terminal, :response, fields}
    end
  end

  def failed_report({:client_error, 406}, io_duration_us) do
    {:terminal, :response,
     %{
       response_kind: :error,
       error_code: -32_006,
       error_category: :capability_violation,
       io_duration_us: io_duration_us
     }}
  end

  def failed_report({reason, _status}, _io_duration_us)
      when reason in [:server_error, :client_error],
      do: {:terminal, :transport_failure, %{reason: reason, certainty: :dispatched}}

  @doc """
  Which received body keeps its capacity lease: none outside a tracked attempt, and an
  authentication refusal keeps its status beside the lease.
  """
  @spec retention(:tracked | :untracked, integer()) :: :plain | :leased | :leased_with_status
  def retention(:untracked, _status), do: :plain
  def retention(:tracked, status) when status in [401, 403], do: :leased_with_status
  def retention(:tracked, _status), do: :leased

  @doc "What a body over its capacity limit reports: a local capacity refusal."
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

  @doc """
  The certainty a failed send proves: a confirmation proves it left, a start may have, and
  no start proves nothing left only while the dispatch tracker is healthy.
  """
  @spec certainty(:confirmed | :started | :not_started, boolean()) :: certainty()
  def certainty(:confirmed, _tracker_healthy), do: :dispatched
  def certainty(:started, _tracker_healthy), do: :indeterminate
  def certainty(:not_started, true), do: :not_dispatched
  def certainty(:not_started, false), do: :indeterminate

  @doc """
  Why a connection error before any send failed to dispatch: a refused, reset, closed,
  unresolved or timed out connection failed to connect; anything else was local.
  """
  @spec connect_reason(term()) :: :connect_failure | :local
  def connect_reason(reason)
      when reason in [:timeout, :econnrefused, :econnreset, :closed, :nxdomain],
      do: :connect_failure

  def connect_reason(_reason), do: :local

  @doc """
  What a failed send reports: a pool failure when nothing left, otherwise a transport
  failure at the proven certainty with the reason the wire error gives.
  """
  @spec failure_report(certainty(), {:transport_error, term()} | :http_error | :other) :: report()
  def failure_report(:not_dispatched, _error), do: {:predispatch, :pool_unavailable}

  def failure_report(certainty, error),
    do: {:terminal, :transport_failure, %{reason: transport_reason(error), certainty: certainty}}

  defp transport_reason({:transport_error, :timeout}), do: :timeout
  defp transport_reason({:transport_error, :nxdomain}), do: :dns
  defp transport_reason({:transport_error, :closed}), do: :closed
  defp transport_reason(:http_error), do: :protocol
  defp transport_reason(_error), do: :connection

  @doc """
  The error a send that raised or threw returns: a local pool refusal when nothing left,
  otherwise a network error.
  """
  @spec crash_error(:raised | :caught, certainty()) :: tuple()
  def crash_error(:raised, :not_dispatched),
    do: {:local_capacity_rejection, :pool_checkout_timeout}

  def crash_error(:caught, :not_dispatched), do: {:local_capacity_rejection, :pool_unavailable}
  def crash_error(_crash, _certainty), do: {:network_error, "Request failed"}

  @doc """
  What a send refused at its start reports and returns: an exhausted request budget is a
  local refusal, a passed cutoff a deadline refusal, and a gone owner a cancelled dispatch.
  """
  @spec start_refusal(term()) :: {atom(), term()}
  def start_refusal({:upstream_request_budget_exhausted, _detail} = reason), do: {:local, reason}

  def start_refusal(:deadline_expired),
    do: {:deadline, {:local_capacity_rejection, :deadline}}

  def start_refusal(:owner_down), do: {:local, {:local_capacity_rejection, :dispatch_cancelled}}
end
