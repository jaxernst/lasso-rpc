defmodule LassoCore.RequestSurfaceTest do
  @moduledoc """
  Exact results of the request decisions the shell calls.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Budget, Ending, Request}
  alias LassoCore.Request.ErrorChoice
  require Ending

  defp request,
    do: Request.new(Budget.new(100, {:replay_safe, :registry}, :none, "n"), "eth_getBalance")

  test "a new request has attempted nothing" do
    budget = Budget.new(100, {:replay_safe, :registry}, :none, "n")

    assert Request.new(budget, "eth_getLogs") === %{
             budget: budget,
             attempted_instance_transports: %{},
             retries: 0,
             attempted_channels: [],
             possible_broadcasts: [],
             budget_refusals: [],
             budget_retry_at_ms: nil,
             refused_vendor_groups: [],
             terminal_reason: nil,
             request_dispatch_certainty: :not_dispatched,
             log_read: true
           }

    refute Request.new(budget, "eth_getBalance").log_read
  end

  test "a log read's range advice replaces the error it would answer with" do
    summary = {:last_attempt_summary, :none, :none}
    replaced = {:replaced, summary, {:held, :log_range, :as_is}}
    log_read = %{request() | log_read: true}

    assert Request.error_advice(log_read, {:typed, :invalid_params}, summary) == replaced
    assert Request.error_advice(log_read, :none, summary) == summary
    assert Request.error_advice(request(), {:typed, :invalid_params}, summary) == summary
  end

  test "an owner ending uses a supplied error before its own failure reason" do
    assert Request.owner_terminal(
             true,
             true,
             Ending.deadline(
               dispatch_certainty: :dispatched,
               execution_safety: :replay_safe,
               censoring_boundary_us: 1
             )
           ) == :given

    assert Request.owner_terminal(
             false,
             true,
             Ending.deadline(
               dispatch_certainty: :dispatched,
               execution_safety: :replay_safe,
               censoring_boundary_us: 1
             )
           ) ==
             :indeterminate_dispatch

    assert Request.owner_terminal(
             false,
             false,
             Ending.deadline(
               dispatch_certainty: :dispatched,
               execution_safety: :replay_safe,
               censoring_boundary_us: 1
             )
           ) ==
             :attempt_timeout
  end

  test "the completion guard chooses the prepared error, cancellation or deadline" do
    state = request()
    deadline = state.budget.deadline_us

    assert {^state, :render} = Request.completion_guard(state, {:waiting, deadline - 1})

    assert {%{terminal_reason: :deadline_exhausted}, {:close, :deadline_exhausted}} =
             Request.completion_guard(state, {:waiting, deadline})

    assert {%{terminal_reason: :caller_abandoned}, {:close, :caller_abandoned}} =
             Request.completion_guard(state, :gone)
  end

  # request_pipeline.ex:2346-2349: past the deadline every error but a cancellation becomes
  # deadline advice.
  test "only a non-cancellation past the deadline becomes deadline advice" do
    assert Request.deadline_advice?(:deadline_exhausted, :server_error)
    assert Request.deadline_advice?(:deadline_exhausted, nil)
    refute Request.deadline_advice?(:deadline_exhausted, :cancelled)
    refute Request.deadline_advice?(:providers_exhausted, :server_error)
    refute Request.deadline_advice?(nil, :cancelled)
  end

  # request_pipeline.ex:2300-2341: without a guard an error renders; with one, a request ended
  # for its caller or a cancellation closes for the caller, and otherwise openness decides.
  test "an error renders or closes as its caller's openness says" do
    open = request()
    abandoned = %{open | terminal_reason: :caller_abandoned}
    exhausted = %{open | terminal_reason: :providers_exhausted}

    assert Request.error_openness(:unchecked, abandoned, :cancelled) == {abandoned, :render}

    assert Request.error_openness(:checked, abandoned, :server_error) ==
             {abandoned, {:close, :caller_abandoned}}

    assert Request.error_openness(:checked, exhausted, :cancelled) ==
             {abandoned, {:close, :caller_abandoned}}

    assert Request.error_openness(:checked, exhausted, :server_error) == {exhausted, :ask}
    assert Request.error_openness(:checked, open, :server_error) == {open, :ask}
  end

  # request_pipeline.ex:471-540: a captured channel serves only a system request; a pin fails
  # over only when asked to.
  test "a request's channels come from its capture, a selection or its pin" do
    assert Request.source(:system, :some, :some, true) == :captured
    assert Request.source(:system, :some, :none, false) == :captured
    assert Request.source(:client, :some, :none, true) == :selection
    assert Request.source(:system, :none, :none, true) == :selection
    assert Request.source(:client, :some, :some, true) == {:pinned, :with_failover}
    assert Request.source(:system, :none, :some, true) == {:pinned, :with_failover}
    assert Request.source(:client, :none, :some, false) == {:pinned, :alone}
  end

  test "an attempt's error is recorded under its category and integer code" do
    assert Request.attempt_error_summary({:typed, :timeout, {:some, -32_007}, :none}) ===
             {:timeout, -32_007}

    assert Request.attempt_error_summary({:typed, :timeout, :none, :none}) === {:unknown, nil}
    assert Request.attempt_error_summary({:untyped, :closed}) === {:closed, nil}
    assert Request.attempt_error_summary(:opaque) === {:unknown, nil}
  end

  test "only a captured signed send with a dispatched error keeps it" do
    assert Request.policy_dispatched_error?(true, :raw_transaction_broadcast, true)
    refute Request.policy_dispatched_error?(false, :raw_transaction_broadcast, true)
    refute Request.policy_dispatched_error?(true, :replay_safe, true)
    refute Request.policy_dispatched_error?(true, :raw_transaction_broadcast, false)
  end

  test "a local error's category follows the choice that made it" do
    assert ErrorChoice.local_category(:budget_exhausted) == :local_capacity_rejection

    assert ErrorChoice.local_category({:last_attempt_summary, :none, {:some, :timeout}}) ==
             :timeout

    assert ErrorChoice.local_category({:last_attempt_summary, :none, :none}) == :provider_error

    assert ErrorChoice.local_category({:no_upstream_completed, :admission_unavailable}) ==
             :provider_error
  end

  test "range advice that already replaced an error is not replaced again" do
    summary = {:last_attempt_summary, :none, :none}
    replaced = {:replaced, summary, {:held, :log_range, :as_is}}
    assert ErrorChoice.advice(%{log_range_advice?: true}, replaced) == replaced
  end
end
