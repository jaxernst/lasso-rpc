defmodule Lasso.Test.Harness.DifferentialBudgetGridTest do
  @moduledoc """
  Evaluates the request budget's clock rules on a fixed grid of clock readings.

  A real run cannot give two builds the same clock readings, so the time an attempt is
  allotted, the floor below which no attempt starts and the admission cutoff are compared
  here instead: every reading from the deadline itself to the whole timeout before it, for
  each kind of method, with and without a fallback route, for a first and a second send.
  """
  use ExUnit.Case, async: false
  alias Lasso.RPC.ExecutionEnvelope
  alias Lasso.Test.Differential.Recorder

  @moduletag :differential

  @signed "0x02f86c827a6980843b9aca00843b9aca0082520894" <>
            String.duplicate("11", 20) <>
            "8080c001a0" <> String.duplicate("11", 32) <> "a0" <> String.duplicate("22", 32)

  @methods [
    {"eth_getBalance", []},
    {"eth_sendRawTransaction", [@signed]},
    {"lasso_fixtureMethod", []},
    {"lasso_fixtureSubmit", [@signed]}
  ]

  @timeout_ms 1_000

  test "budget rules over every clock reading" do
    for {method, params} <- @methods do
      envelope =
        ExecutionEnvelope.new("grid", method, @timeout_ms, started_at_us: 0, params: params)

      {:ok, sent, _} = ExecutionEnvelope.reserve_dispatch(envelope, "first", :http, 0, true)

      for remaining_ms <- 0..@timeout_ms, offset_us <- [0, 1, 999] do
        now_us = envelope.deadline_us - remaining_ms * 1_000 - offset_us

        Recorder.value(
          {method, remaining_ms, offset_us,
           %{
             remaining: ExecutionEnvelope.remaining_ms(envelope, now_us),
             admit: admit(ExecutionEnvelope.admit_candidate(envelope, now_us)),
             first: reserve(envelope, now_us),
             second: reserve(sent, now_us)
           }}
        )
      end
    end
  end

  defp admit({:ok, envelope}), do: {:ok, envelope.candidate_admission_count}
  defp admit(error), do: error

  defp reserve(envelope, now_us) do
    for fallback? <- [true, false] do
      case ExecutionEnvelope.reserve_dispatch(envelope, "next", :http, now_us, fallback?) do
        {:ok, reserved, attempt_ms} -> {:ok, attempt_ms, reserved.dispatch_count}
        error -> error
      end
    end
  end
end
