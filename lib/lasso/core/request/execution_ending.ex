defmodule Lasso.RPC.ExecutionEnding do
  @moduledoc """
  Reads an execution fact as the `LassoCore.Ending` record the core's rules take. The fact
  struct itself, its codec and its readers are unchanged.
  """

  require LassoCore.Ending
  alias Lasso.RPC.{AdmissionTerminal, AttemptTerminal, RequestTerminal}
  alias LassoCore.Ending

  @spec from_fact(term()) :: Ending.t()
  def from_fact(%AdmissionTerminal{reason: reason}), do: Ending.admission(reason: reason)

  def from_fact(%AttemptTerminal.PredispatchFailure{reason: reason, elapsed_us: elapsed_us}),
    do: Ending.predispatch_failure(reason: reason, elapsed_us: elapsed_us)

  def from_fact(%AttemptTerminal.Response{} = response) do
    Ending.response(
      kind: response.kind,
      error_code: option(response.error_code),
      error_category: option(response.error_category),
      execution_safety: safety(response.identity),
      io_duration_us: response.io_duration_us
    )
  end

  def from_fact(%AttemptTerminal.InvalidResponse{} = invalid) do
    Ending.invalid_response(
      execution_safety: safety(invalid.identity),
      io_duration_us: invalid.io_duration_us
    )
  end

  def from_fact(%AttemptTerminal.TransportFailure{} = failure) do
    Ending.transport_failure(
      dispatch_certainty: failure.dispatch_certainty,
      execution_safety: safety(failure.identity),
      io_duration_us:
        if(is_integer(failure.io_duration_us), do: {:some, failure.io_duration_us}, else: :none)
    )
  end

  def from_fact(%AttemptTerminal.Deadline{} = deadline) do
    Ending.deadline(
      dispatch_certainty: deadline.dispatch_certainty,
      execution_safety: safety(deadline.identity),
      censoring_boundary_us: deadline.censoring_boundary_us
    )
  end

  def from_fact(%AttemptTerminal.Cancelled{} = cancelled) do
    Ending.cancelled(
      dispatch_certainty: cancelled.dispatch_certainty,
      censoring_boundary_us: cancelled.censoring_boundary_us
    )
  end

  def from_fact(%RequestTerminal.UpstreamResponse{}), do: Ending.request(kind: :upstream_response)
  def from_fact(%RequestTerminal.LocalSuccess{}), do: Ending.request(kind: :local_success)
  def from_fact(%RequestTerminal.LocalFailure{}), do: Ending.request(kind: :local_failure)

  def from_fact(%RequestTerminal.Deadline{dispatch_certainty: certainty}),
    do: Ending.request(kind: :deadline, dispatch_certainty: {:some, certainty})

  def from_fact(%RequestTerminal.CallerAbandonment{dispatch_certainty: certainty}),
    do: Ending.request(kind: :caller_abandonment, dispatch_certainty: {:some, certainty})

  def from_fact(%RequestTerminal.UnsafeIndeterminateExhaustion{}),
    do: Ending.request(kind: :unsafe_indeterminate_exhaustion)

  def from_fact(%RequestTerminal.OrdinaryExhaustion{}),
    do: Ending.request(kind: :ordinary_exhaustion)

  def from_fact(%{dispatch_certainty: certainty}),
    do: Ending.unknown(dispatch_certainty: {:some, certainty})

  def from_fact(_fact), do: Ending.unknown()

  # Only the projection weighs an attempt's execution safety, and it reads the identity itself.
  defp safety(%{execution_safety: safety}), do: safety
  defp safety(_identity), do: nil

  defp option(nil), do: :none
  defp option(value), do: {:some, value}
end
