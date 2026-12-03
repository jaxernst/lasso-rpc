defmodule LassoCore.RequestSurfaceTest do
  @moduledoc """
  Exact results of the request functions the shell calls outside `step/2`. Each expected value
  comes from the base request path at `cba13f54a` named above its test, not from the
  machine.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Budget, Request}

  @route {"p", :http}

  defp request, do: Request.new(Budget.new(100, {:replay_safe, :registry}, :none, "n"))

  # request_context.ex:172-223 and execution_envelope.ex:63-95; `awaiting` starts the branch
  # protocol at the method check.
  test "a new request has attempted nothing" do
    budget = Budget.new(100, {:replay_safe, :registry}, :none, "n")

    assert Request.new(budget) === %{
             budget: budget,
             attempted_instance_transports: %{},
             phase_attempt_count: 0,
             retries: 0,
             repeated_error_categories: %{},
             attempted_channels: [],
             possible_broadcasts: [],
             budget_refusals: [],
             budget_retry_at_ms: nil,
             non_budget_attempts: 0,
             refused_vendor_groups: [],
             terminal_reason: nil,
             request_dispatch_certainty: :not_dispatched,
             bypass_param_limits: false,
             pin: :unpinned,
             recovering: false,
             transaction: :none,
             attempt: :none,
             awaiting: :start
           }
  end

  # request_context.ex:278-289 and execution_envelope.ex:125-133: a fallback phase counts its
  # attempts from zero, drops the parameter bypass and lets a replay-safe request send three
  # more times. The phase starts at selection.
  test "a fallback phase counts afresh and widens the replay-safe dispatch limit" do
    request = %{
      request()
      | phase_attempt_count: 4,
        bypass_param_limits: true,
        retries: 2,
        awaiting: :pop,
        budget: %{request().budget | dispatch_count: 2, dispatch_limit: 3}
    }

    assert Request.enter_fallback_phase(request) === %{
             request
             | phase_attempt_count: 0,
               bypass_param_limits: false,
               budget: %{request.budget | dispatch_limit: 5},
               awaiting: :select
           }
  end

  # request_context.ex:540-562.
  test "retries and error categories count one at a time" do
    request = request() |> Request.increment_retries() |> Request.increment_retries()
    assert request.retries == 2

    counted =
      request
      |> Request.track_error_category(:rate_limit)
      |> Request.track_error_category(:rate_limit)
      |> Request.track_error_category(:server_error)

    assert counted.repeated_error_categories == %{rate_limit: 2, server_error: 1}
    assert Request.error_category_count(counted, :rate_limit) == 2
    assert Request.error_category_count(counted, :timeout) == 0
  end

  # request_context.ex:633-692: an attempt is appended after the earlier ones and counts in the
  # phase; an upstream without a stable instance counts without being marked attempted.
  test "attempts are recorded in order and counted in the phase" do
    first = %{channel: :first}
    second = %{channel: :second}

    request =
      request()
      |> Request.record_attempt({:some, @route}, first)
      |> Request.record_attempt(:none, second)

    assert request.attempted_channels == [first, second]
    assert request.attempted_instance_transports == %{@route => true}
    assert request.phase_attempt_count == 2
    assert Request.attempted?(request, @route)
    refute Request.attempted?(request, {"p", :ws})

    marked = request() |> Request.mark_attempted({:some, @route}) |> Request.mark_attempted(:none)
    assert marked.attempted_instance_transports == %{@route => true}
    assert marked.phase_attempt_count == 2
    assert marked.attempted_channels == []
  end

  # request_pipeline.ex:807 and 2221 keep a reason that already stands.
  test "the first terminal reason stands" do
    assert Request.end_with(request(), :providers_exhausted).terminal_reason ==
             :providers_exhausted

    ended = %{request() | terminal_reason: :circuit_open}
    assert Request.end_with(ended, :providers_exhausted) === ended
  end

  # request_pipeline.ex:2300-2311: an unchecked finish takes the claim audit's guard while the
  # audit is pending or checking a peer.
  test "an unchecked finish borrows a pending or peer audit's guard" do
    assert Request.finish_guard(:unchecked, :pending) == :audit
    assert Request.finish_guard(:unchecked, :peer) == :audit
    assert Request.finish_guard(:unchecked, :none) == :given
    assert Request.finish_guard(:unchecked, :settled) == :given
    assert Request.finish_guard(:given, :pending) == :given
    assert Request.finish_guard(:given, :peer) == :given
  end

  # request_pipeline.ex:2278-2297: a raw broadcast through a captured route keeps its error when
  # a retry starts; otherwise a held original is summarized and any other error discarded.
  test "a retired error is kept, summarized or discarded as base retires it" do
    holds = %{claim_holds: false, recovery_holds: false}

    assert Request.retirement(:captured, :broadcast, :untyped, :retry_started, %{}) == :keep
    assert Request.retirement(:uncaptured, :other, :untyped, :exhausted, %{}) == :keep
    assert Request.retirement(:captured, :broadcast, :typed, :retry_started, %{}) == :keep

    assert Request.retirement(:captured, :broadcast, :typed, :exhausted, %{}) ==
             {:read, :claim_holds}

    assert Request.retirement(:uncaptured, :broadcast, :typed, :retry_started, %{}) ==
             {:read, :claim_holds}

    assert Request.retirement(:captured, :other, :typed, :retry_started, %{}) ==
             {:read, :claim_holds}

    assert Request.retirement(:uncaptured, :other, :typed, :exhausted, %{
             holds
             | claim_holds: true
           }) ==
             :summarize

    assert Request.retirement(:uncaptured, :other, :typed, :exhausted, %{claim_holds: false}) ==
             {:read, :recovery_holds}

    assert Request.retirement(:uncaptured, :other, :typed, :exhausted, %{
             holds
             | recovery_holds: true
           }) == :summarize

    assert Request.retirement(:uncaptured, :other, :typed, :exhausted, holds) == :discard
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
    open = %{request_open: :ok}

    assert Request.error_openness(:unchecked, :caller_abandoned, :cancelled, %{}) == :render

    assert Request.error_openness(:checked, :caller_abandoned, :server_error, open) ==
             {:close, :caller_abandoned}

    assert Request.error_openness(:checked, :providers_exhausted, :cancelled, open) ==
             {:close, :caller_abandoned}

    assert Request.error_openness(:checked, :providers_exhausted, :server_error, %{}) ==
             {:read, :request_open}

    assert Request.error_openness(:checked, nil, :server_error, open) == :render

    assert Request.error_openness(:checked, nil, :server_error, %{
             request_open: :caller_abandoned
           }) == {:close, :caller_abandoned}

    assert Request.error_openness(:checked, nil, :server_error, %{
             request_open: :deadline_exhausted
           }) == {:close, :deadline_exhausted}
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
end
