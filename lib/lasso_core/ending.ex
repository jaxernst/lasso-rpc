defmodule LassoCore.Ending do
  @moduledoc """
  How an admission, an attempt or a request ended, as the core's rules read it.

  Each record carries the fields a core rule reads; the shell's terminal structs keep their
  full content and wire encodings. Optional fields are `{:some, value}` or `:none`.
  """

  require Record

  Record.defrecord(:admission, [:reason])
  Record.defrecord(:predispatch_failure, [:reason, :elapsed_us])

  Record.defrecord(:response, [
    :kind,
    :error_code,
    :error_category,
    :execution_safety,
    :io_duration_us
  ])

  Record.defrecord(:invalid_response, [:execution_safety, :io_duration_us])

  Record.defrecord(:transport_failure, [
    :dispatch_certainty,
    :execution_safety,
    :io_duration_us
  ])

  Record.defrecord(:deadline, [:dispatch_certainty, :execution_safety, :censoring_boundary_us])
  Record.defrecord(:cancelled, [:dispatch_certainty, :censoring_boundary_us])
  Record.defrecord(:request, [:kind, dispatch_certainty: :none])

  @type dispatch_certainty :: :dispatched | :indeterminate | :not_dispatched
  @type request_kind ::
          :upstream_response
          | :local_success
          | :local_failure
          | :deadline
          | :caller_abandonment
          | :unsafe_indeterminate_exhaustion
          | :ordinary_exhaustion
  @type t ::
          record(:admission, reason: atom())
          | record(:predispatch_failure, reason: atom(), elapsed_us: non_neg_integer())
          | record(:response,
              kind: :success | :application_error,
              error_code: {:some, integer()} | :none,
              error_category: {:some, atom()} | :none,
              execution_safety: atom(),
              io_duration_us: non_neg_integer()
            )
          | record(:invalid_response, execution_safety: atom(), io_duration_us: non_neg_integer())
          | record(:transport_failure,
              dispatch_certainty: dispatch_certainty(),
              execution_safety: atom(),
              io_duration_us: {:some, non_neg_integer()} | :none
            )
          | record(:deadline,
              dispatch_certainty: dispatch_certainty(),
              execution_safety: atom(),
              censoring_boundary_us: non_neg_integer()
            )
          | record(:cancelled,
              dispatch_certainty: dispatch_certainty(),
              censoring_boundary_us: non_neg_integer()
            )
          | record(:request,
              kind: request_kind(),
              dispatch_certainty: {:some, dispatch_certainty()} | :none
            )
          | :unknown
end
