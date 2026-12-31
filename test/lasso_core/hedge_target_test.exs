defmodule LassoCore.HedgeTargetTest do
  use ExUnit.Case, async: true

  import LassoCore.Request.Recovery, only: [head: 1, observation: 1]
  alias LassoCore.Engine.Hedge

  @ready %{enabled: true, resting: false, circuit: :closed, serves: true, head: 100, span: :any}

  test "the hedge goes to the first candidate that may take it" do
    for {why, facts} <- [
          {"opted out", %{enabled: false}},
          {"resting", %{resting: true}},
          {"open circuit", %{circuit: :open}},
          {"half-open circuit", %{circuit: :half_open}},
          {"would refuse the request", %{serves: false}},
          {"behind the head it needs", %{head: 99}},
          {"unknown head", %{head: nil}},
          {"range over its span", %{span: {{:some, 10}, {:ok, 1}, {:ok, 12}}}},
          {"no known span", %{span: {:none, {:ok, 1}, {:ok, 2}}}}
        ] do
      passed_over = Map.merge(@ready, facts)
      assert Hedge.target([b: passed_over, c: @ready], 100) == {:ok, :c}, why
      assert Hedge.target([b: passed_over], 100) == :none, why
    end

    assert Hedge.target([b: @ready, c: @ready], 100) == {:ok, :b}
    assert Hedge.target([], :any) == :none
  end

  test "a read that needs no head takes any, and one with an unknown need takes none" do
    assert Hedge.target([b: %{@ready | head: nil}], :any) == {:ok, :b}
    assert Hedge.target([b: @ready], :unknown) == :none
  end

  test "a logs range that fits the span can be hedged" do
    span = {{:some, 1_000}, {:ok, 1}, {:ok, 1_000}}
    assert Hedge.target([b: %{@ready | span: span}], :any) == {:ok, :b}
  end

  test "an ended hedge leaves its route a turn, spends it or is kept as it" do
    failure = &{:failure, :b, &1, :fallback, %{alternative: &2}}

    head =
      head(
        observations: [observation(route: {:c, :http}, fresh?: true, height: {:some, 100})],
        band: 2
      )

    known = {"eth_getBlockByNumber", :client, false, {:some, 100}, {:some, {head, {:b, :http}}}}
    unknown = put_elem(known, 4, :none)
    answer = &{:missing_block, :b, {:success, &1}, &2, %{alternative: &3}}

    for {result, ended} <- [
          {{:predispatch, :peek, :no_candidate, nil}, :ask_again},
          {{:failure, :b, :server_error, :fallback,
            %{alternative: true, budget_effect: :release}}, :ask_again},
          {failure.(:block_not_available, false), :ask_again},
          {failure.(:rate_limit, false), :ask_again},
          {failure.(:timeout, false), :ask_again},
          {failure.(:block_not_available, true), :keep},
          {failure.(:rate_limit, true), :keep},
          {failure.(:timeout, true), :keep},
          {failure.(:server_error, false), :keep},
          {failure.(:execution_revert, false), :keep},
          {answer.(:null, known, true), {:spent, [{:c, :http}]}},
          {answer.(:null, known, false), :ask_again},
          {answer.(:null, unknown, true), :ask_again},
          {answer.(:null, :none, true), :ask_again},
          {answer.(:empty_array, :none, true), :keep},
          {{:rejected_stale, :b, {:typed, :retry}}, :keep}
        ],
        do: assert(Hedge.ended(result) == ended, inspect(result))
  end
end
