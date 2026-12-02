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

  @retry_after_cap_ms 600_000

  @doc """
  Who commits a rejected answer's terminal: a raw transaction broadcast commits its own
  answer once normalized; every other class reports it where the answer arrives.
  """
  @spec answer_owner(atom()) :: :normalized | :transport
  def answer_owner(:raw_transaction_broadcast), do: :normalized
  def answer_owner(_method_class), do: :transport

  @doc "Whether a send's error is an upstream answer: a rate limit or a server or client error."
  @spec upstream_answer?(term()) :: boolean()
  def upstream_answer?(kind), do: :lists.member(kind, [:rate_limit, :server_error, :client_error])

  @doc """
  The terminal a normalized rejection commits: an upstream error response in its category,
  with its retry hint capped at ten minutes.
  """
  @spec normalized_report(
          integer(),
          atom(),
          non_neg_integer(),
          {:some, non_neg_integer()} | :none
        ) ::
          report()
  def normalized_report(code, category, io_duration_us, retry_after) do
    fields = %{
      response_kind: :error,
      error_code: code,
      error_category: category,
      io_duration_us: io_duration_us
    }

    case retry_after do
      {:some, delay_ms} ->
        {:terminal, :response,
         Map.put(fields, :retry_after_ms, min(delay_ms, @retry_after_cap_ms))}

      :none ->
        {:terminal, :response, fields}
    end
  end

  @doc """
  The cutoff a request runs to, in microseconds on the request's clock: its own timeout from
  its start, or the attempt's cutoff when that comes first.
  """
  @spec request_deadline(integer(), non_neg_integer(), {:some, integer()} | :none) :: integer()
  def request_deadline(started_at_us, timeout_ms, :none), do: started_at_us + timeout_ms * 1_000

  def request_deadline(started_at_us, timeout_ms, {:some, attempt_deadline_us}),
    do: min(attempt_deadline_us, started_at_us + timeout_ms * 1_000)

  @doc "Whether a validated answer is in time: validation at or past the cutoff is too late."
  @spec arrival(integer(), integer()) :: :in_time | :expired
  def arrival(validated_at_us, deadline_us) do
    case validated_at_us < deadline_us do
      true -> :in_time
      false -> :expired
    end
  end

  @doc """
  What an answer validated too late releases and reports: its lease for the deadline, and a
  dispatched timeout.
  """
  @spec expired_answer() :: {atom(), report()}
  def expired_answer,
    do: {:deadline, {:terminal, :transport_failure, %{reason: :timeout, certainty: :dispatched}}}

  @doc """
  What a retained answer reports: a success, or an upstream error response in its control
  category.
  """
  @spec retained_report(:success | {:error, integer(), atom()}, non_neg_integer()) :: report()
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

  @doc """
  What an answer whose lease could not be kept releases and reports: a success failed its
  handoff, an error response was refused retention, and either is a local capacity refusal.
  """
  @spec refused_answer(:success | :error, non_neg_integer()) :: {atom(), report()}
  def refused_answer(:success, io_duration_us),
    do: {:handoff_failed, limit_report(io_duration_us)}

  def refused_answer(:error, io_duration_us),
    do: {:retention_refused, limit_report(io_duration_us)}

  @doc "What a body that is not a JSON-RPC response releases and reports."
  @spec invalid_answer(term(), non_neg_integer()) :: {atom(), report()}
  def invalid_answer(reason, io_duration_us) do
    {:invalid_response,
     {:terminal, :invalid_response, %{reason: reason, io_duration_us: io_duration_us}}}
  end
end
