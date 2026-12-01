defmodule LassoCore.PossibleBroadcastTest do
  @moduledoc """
  What the stock HTTP adapter reports for an `eth_sendRawTransaction` answer Lasso does not
  keep, and whether that send keeps its route for the confirmation lookup. Both limits commit
  the same response fact; the error the pipeline sees differs by limit.
  """
  use ExUnit.Case, async: true

  alias Lasso.Core.Support.{ErrorNormalizer, TransactionOutcome}
  alias Lasso.RPC.{AttemptIdentity, AttemptTerminal, ExecutionEnding, Facts}
  alias LassoCore.Ending

  # Committed by the adapter's stream limit (finch.ex) and by HTTP's retention refusal
  # (http.ex) alike.
  @fact struct(AttemptTerminal.Response,
          identity:
            struct(AttemptIdentity,
              request_id: "pin",
              attempt_id: "pin",
              execution_safety: :raw_transaction_broadcast
            ),
          kind: :application_error,
          error_code: -32_005,
          error_category: :local_capacity_rejection,
          io_duration_us: 10
        )

  test "a send over the stream limit keeps its route; one refused retention drops it" do
    opts = [provider_id: "pin", context: :transport, transport: :http]

    # HTTP normalizes a raw send's adapter error through `TransactionOutcome.transport_error`;
    # the retention refusal is normalized after the response was validated.
    stream = TransactionOutcome.transport_error({:response_limit, :response_too_large}, opts)
    handoff = ErrorNormalizer.normalize({:response_limit, :response_byte_capacity}, opts)

    assert verdict(stream) == {-32_004, :other, true, true}
    assert verdict(handoff) == {-32_005, :capacity, false, false}
  end

  defp verdict(error) do
    reason = TransactionOutcome.reason(error)
    ending = ExecutionEnding.from_fact(@fact)

    keeps? =
      Facts.ask(&Ending.possible_broadcast?(ending, &1), fn :rejection, _ -> {:some, reason} end)

    {error.code, reason, keeps?, error.retriable?}
  end
end
