defmodule Lasso.RPC.ProviderKnowledge.BracketRetentionTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Learners.{HistoricalDepth, SpanBracket}

  test "merge grouping retains the span recovery across a shallow flood" do
    now = System.system_time(:millisecond) - 1_000
    query = {:span_limit, :logs}

    failures = span(now, [{1, :failure, 100}, {2, :failure, 101}])
    recovery = span(now, [{3, :success, 101}])
    flood = span(now, for(at <- 4..131, do: {at, :success, 1}))

    left = SpanBracket.merge(SpanBracket.merge(failures, recovery), flood)
    right = SpanBracket.merge(failures, SpanBracket.merge(recovery, flood))

    assert left == right
    assert SpanBracket.hints(left, query) == []

    still_failing = SpanBracket.merge(failures, flood)
    assert [%{value: 101}] = SpanBracket.hints(still_failing, query)
  end

  test "a merge after overflow follows the historical newest window" do
    now = System.system_time(:millisecond) - 1_000
    query = {:historical_depth, :state}

    initial = [
      {1, :success, 200, {200, 200}},
      {2, :failure, 150, {150, 150}},
      {3, :failure, 150, {150, 150}}
    ]

    shallow = for age <- 1..126, do: {age + 3, :success, age, {age, age}}
    window = historical(now, initial ++ shallow)
    covering = historical(now, [{130, :success, 126, {1, 126}}])

    # Main's newest window drops the early success, then one of the two
    # failures when the covering success is merged.
    assert [%{value: 150}] = HistoricalDepth.hints(window, query)
    assert HistoricalDepth.hints(HistoricalDepth.merge(window, covering), query) == []
    assert HistoricalDepth.hints(HistoricalDepth.merge(covering, window), query) == []
  end

  defp span(now, rows) do
    initial = SpanBracket.init({"provider", :client_logs, :logs})

    Enum.reduce(rows, initial, fn {at, result, value}, state ->
      evidence =
        observation(now, at, result, %{
          method: "eth_getLogs",
          shape: {:logs_span, :number, 0},
          shape_value: value,
          constraint_kind: :block_range
        })

      SpanBracket.observe(state, evidence)
    end)
  end

  defp historical(now, rows) do
    initial = HistoricalDepth.init({"provider", :client_state, :state})

    Enum.reduce(rows, initial, fn {at, result, age, height}, state ->
      evidence =
        observation(now, at, result, %{
          method: "eth_getBalance",
          historical_resource: :state,
          historical_age: age,
          historical_height: height,
          constraint_kind: :archival
        })

      HistoricalDepth.observe(state, evidence)
    end)
  end

  defp observation(now, at, result, attributes) do
    shared = %{
      epoch: 0,
      observed_at_ms: now + at,
      request_nonce: Integer.to_string(at),
      outcome: if(result == :success, do: :success, else: :application_error),
      qualification: :accepted,
      result_verification: :non_empty
    }

    struct(Evidence, Map.merge(shared, attributes))
  end
end
