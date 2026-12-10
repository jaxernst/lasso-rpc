defmodule Lasso.RPC.ProviderKnowledge.BracketRetentionTest do
  use ExUnit.Case, async: true

  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Learners.SpanBracket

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

  test "a merge after overflow follows the span newest window" do
    now = System.system_time(:millisecond) - 1_000
    query = {:span_limit, :logs}

    initial = [{1, :success, 200}, {2, :failure, 150}, {3, :failure, 150}]
    shallow = for at <- 4..129, do: {at, :success, 130 - at}
    window = span(now, initial ++ shallow)
    covering = span(now, [{130, :success, 126}])

    # Main's newest window drops the early success, then one of the two
    # failures when the later success is merged.
    assert [%{value: 150}] = SpanBracket.hints(window, query)
    assert SpanBracket.hints(SpanBracket.merge(window, covering), query) == []
    assert SpanBracket.hints(SpanBracket.merge(covering, window), query) == []
  end

  test "expired successes do not crowd out a new span limit" do
    now = System.system_time(:millisecond) - 1_000
    ttl = :timer.hours(24)
    query = {:span_limit, :logs}

    old = for at <- 1..127, do: {at - ttl - 500, :success, 300 - at}
    shallow = for index <- 1..130, do: {-ttl - 200 + div(index * (ttl + 200), 130), :success, 1}
    failures = [{1, :failure, 100}, {2, :failure, 100}]
    flood = for at <- 3..130, do: {at, :success, 1}

    state = span(now, old ++ shallow ++ failures ++ flood)

    assert [%{value: 100}] = SpanBracket.hints(state, query)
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
