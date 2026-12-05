defmodule LassoCore.RequestSurfaceTest do
  @moduledoc """
  Exact results of request transitions and the helpers the shell calls outside `step/2`.
  """
  use ExUnit.Case, async: true

  alias LassoCore.{Budget, Ending, Request}
  alias LassoCore.Request.Recovery
  require Ending
  require Recovery

  defp request,
    do:
      Request.new(
        Budget.new(100, {:replay_safe, :registry}, :none, "n"),
        "eth_getBalance",
        :unpinned
      )

  # request_context.ex:172-223 and execution_envelope.ex:63-95; `awaiting` starts the branch
  # protocol at the method check.
  test "a new request has attempted nothing" do
    budget = Budget.new(100, {:replay_safe, :registry}, :none, "n")

    assert Request.new(budget, "eth_getLogs", :pinned) === %{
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
             bypass_observed_limits: false,
             pin: :pinned,
             hold: :none,
             transaction: :none,
             log_read: true,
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
        bypass_observed_limits: true,
        retries: 2,
        awaiting: :pop,
        budget: %{request().budget | dispatch_count: 2, dispatch_limit: 3}
    }

    assert Request.enter_fallback_phase(request) === %{
             request
             | phase_attempt_count: 0,
               bypass_observed_limits: false,
               budget: %{request.budget | dispatch_limit: 5},
               awaiting: :select
           }
  end

  # request_pipeline.ex:807 and 2221 keep a reason that already stands.
  test "the first terminal reason stands" do
    assert Request.end_with(request(), :providers_exhausted).terminal_reason ==
             :providers_exhausted

    ended = %{request() | terminal_reason: :circuit_open}
    assert Request.end_with(ended, :providers_exhausted) === ended
  end

  test "missing-block recovery preserves the extra-send allowance and return margin" do
    state = request()

    attempt = %{
      ending: Ending.predispatch_failure(reason: :unavailable, elapsed_us: 0),
      error: :opaque,
      identity: :none,
      route: :none,
      disposition: :ok,
      answer: {:success, :null},
      recovery: :none,
      missing: :none
    }

    state = %{state | attempt: attempt}
    spent = %{state | budget: %{state.budget | extra_send: :spent}, awaiting: :check_missing}

    routes = [{"alternate", :http}]
    [peer] = routes

    head =
      Recovery.head(
        observations: [Recovery.observation(route: peer, fresh?: true, height: {:some, 100})],
        band: 0
      )

    evidence =
      {"eth_getBlockByNumber", :client, false, {:some, 100}, {:some, {head, {"original", :http}}}}

    assert {:await, _, [], {:decline_missing, :extra_send_spent}} =
             Request.step(spent, {:settled, :ordinary, evidence})

    recovery = %{
      state
      | awaiting: :read_recovery_clock,
        hold: :missing_block,
        attempt: %{attempt | missing: {100, routes}}
    }

    assert {:await, %{budget: %{deadline_us: 75_000, extra_send: :spent}}, [],
            {:recover, 100, ^routes}} =
             Request.step(recovery, {:recovery_clock, 50_000})

    assert {:await, _, [], {:decline_missing, :deadline_denied}} =
             Request.step(recovery, {:recovery_clock, 51_000})
  end

  test "a log range refusal is translated unless the request already holds a recovery answer" do
    original = {:typed, :invalid_params, {:some, -32_602}, :none}

    attempt = %{
      ending: Ending.response(kind: :application_error),
      identity: :none,
      route: :none,
      error: original,
      exhaustion: :default,
      disposition: :continue,
      details: %{category: :invalid_params},
      fallback_eligible: true,
      recovery: :none
    }

    state = %{request() | log_read: true, awaiting: :check_missing, attempt: attempt}

    assert {:await, translating, [:order_rest], :translate_range} =
             Request.step(state, {:settled, :ordinary, :none})

    refusal = {:typed, :capability_violation, {:some, -32_005}, {:some, :block_span}}

    assert {:await, %{attempt: %{error: ^refusal}}, [], {:fallback, :capability_refusal}} =
             Request.step(translating, {:range, {:capability_refusal, refusal}})

    assert {:await, %{attempt: %{exhaustion: :log_range_limit}}, [], {:fallback, :range_limit}} =
             Request.step(translating, {:range, {:range_limit, :upstream}})

    assert {:done, [], {_, {:follow, :range_terminal}}} =
             Request.step(translating, {:range, {:range_limit, :local}})

    non_range = %{state | attempt: %{attempt | details: %{category: :provider_error}}}

    assert {:await, _, [:order_rest], {:fallback, :plain}} =
             Request.step(non_range, {:settled, :ordinary, :none})

    alternate = %{state | hold: :null_recovery, attempt: %{attempt | error: :opaque}}

    assert {:await, %{attempted_channels: [%{category: :unknown, code: nil}]},
            [
              :note_failure,
              {:restore_original, :alternate_failed},
              {:retire_error, :null_recovery_discarded}
            ],
            :check_original_caller} =
             Request.step(alternate, {:settled, :ordinary, :none})
  end

  test "error choice uses the current dispatch count, last attempt and range advice" do
    state = request()
    spent = %{state | budget: %{state.budget | dispatch_count: state.budget.dispatch_limit}}
    prior = %{category: :timeout, code: -32_007}
    last = %{category: nil, code: false}
    spent = %{spent | attempted_channels: [prior, last]}
    facts = error_facts()
    summary = {:last_attempt_summary, :none, :none}

    assert {%{terminal_reason: :providers_exhausted}, ^summary, ^summary} =
             exhaustion(spent, facts, :candidates)

    advice = %{facts | range: {:typed, :invalid_params}}
    log_read = %{spent | log_read: true}
    replaced = {:replaced, summary, {:held, :log_range, :as_is}}
    assert {_, ^replaced, _} = exhaustion(log_read, advice, :dispatch)
    assert {_, ^summary, _} = exhaustion(spent, advice, :dispatch)
    assert {_, ^summary, _} = exhaustion(log_read, facts, :dispatch)

    assert {_, {:last_attempt_summary, {:some, -32_007}, {:some, :timeout}}, _} =
             exhaustion(%{spent | attempted_channels: [prior]}, facts, :dispatch)

    assert {_, {:bounded, :dispatch_budget_exhausted}, _} = exhaustion(state, facts, :dispatch)

    head = {:held, :head_policy, :as_is}
    assert {_, ^head, _} = exhaustion(state, %{facts | head: {:some, :timeout}}, :candidates)

    assert Request.error_advice(log_read, advice.range, summary) == replaced
    assert Request.error_advice(state, advice.range, summary) == summary
    assert {_, _, {:held, :given, :as_is}} = exhaustion(state, facts, :candidates)
    assert {_, _, {:held, :log_range, :as_is}} = exhaustion(state, advice, :candidates)
  end

  test "the final error can adopt an upstream rejection only with a public response" do
    state = request()
    attempt = %{category: :method_not_found, code: -32_601}
    state = %{state | attempted_channels: [attempt]}
    facts = %{error_facts() | last: {:some, :method_not_found}, terminal_response?: true}

    state = %{state | terminal_reason: :routing_configuration_changed}
    given = {:held, :given, :as_is}
    facts = %{facts | given: {:some, :provider_error}}

    assert {%{terminal_reason: :no_candidates}, ^given, ^given, {:held, :last_attempt, :as_is},
            true} =
             exhaustion_result(state, facts, :selection)

    assert {_, ^given, ^given, ^given, false} =
             exhaustion_result(state, %{facts | terminal_response?: false}, :selection)

    assert {_, ^given, ^given, ^given, false} =
             exhaustion_result(state, %{facts | given: {:some, :invalid_params}}, :selection)
  end

  test "range precedence applies before considering a whole upstream method rejection" do
    attempt = %{category: :method_not_found, code: -32_601}
    state = %{request() | attempted_channels: [attempt]}

    facts = %{
      error_facts()
      | last: {:some, :method_not_found},
        terminal_response?: true,
        range: {:typed, :invalid_params}
    }

    given = {:held, :given, :as_is}
    facts = %{facts | given: {:some, :provider_error}}

    assert {_, ^given, {:held, :log_range, :as_is}, ^given, false} =
             exhaustion_result(state, facts, :selection)

    assert {_, ^given, {:held, :log_range, :as_is}, {:held, :last_attempt, :as_is}, true} =
             exhaustion_result(state, %{facts | range: {:typed, :provider_error}}, :selection)
  end

  test "profile exhaustion preserves a captured transaction's dispatched error" do
    state = request()
    signed = %{state | budget: %{state.budget | execution_safety: :raw_transaction_broadcast}}

    facts = %{
      error_facts()
      | last: {:some, :invalid_params},
        captured?: true,
        terminal_response?: true
    }

    assert {_, _, {:held, :last_attempt, :as_is}} = exhaustion(signed, facts, :candidates)
    assert {_, _, {:held, :given, :as_is}} = exhaustion(state, facts, :candidates)

    refused = %{state | budget_refusals: [%{}]}

    assert {%{terminal_reason: :upstream_request_budget_exhausted}, :budget_exhausted, _} =
             exhaustion(refused, facts, :candidates)

    assert {%{terminal_reason: :providers_exhausted},
            {:no_upstream_completed, :admission_unavailable},
            _} =
             exhaustion(%{refused | non_budget_attempts: 1}, facts, :candidates)
  end

  test "terminal policy verdicts name the error the adapter should render" do
    assert Request.follow_error(:success_rejected) == {:held, :head_policy, :as_is}
    assert Request.follow_error(:terminal) == :owner_error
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

  test "dispatch exhaustion disposes of a held recovery answer before it asks for error facts" do
    state = %{request() | awaiting: :reserve, hold: :null_recovery}
    state = %{state | budget: %{state.budget | dispatch_count: state.budget.dispatch_limit}}

    assert {:await, %{hold: :none},
            [:abandon_receipt, {:release_answer, :held, :null_recovery_discarded}],
            {:prepare_exhaustion, :dispatch}} =
             Request.step(state, {:reservation, {"p", :http}, 0, :fallback_available})
  end

  test "dispatch applies the request's retirement to the previous error" do
    state = %{request() | awaiting: {:activate, 1_000}}
    signed = %{state | budget: %{state.budget | execution_safety: :raw_transaction_broadcast}}

    assert {:await, _, [], :send} = Request.step(signed, {:activated, :ok, :captured})
    assert {:await, _, [], :send} = Request.step(state, {:activated, :ok, :none})

    assert {:await, _, [{:retire_error, :retry_started}], :send} =
             Request.step(signed, {:activated, :ok, :uncaptured})

    assert {:await, _, [{:retire_error, :retry_started}], :send} =
             Request.step(state, {:activated, :ok, :captured})
  end

  test "a stale recovery activation returns its dispatch reservation and keeps the extra send spent" do
    budget = Budget.new(100, {:replay_safe, :registry}, :none, "stale")
    budget = %{budget | extra_send: :spent}
    {:ok, budget, _} = Budget.reserve_dispatch(budget, "peer", :http, 1_000, :no_fallback)

    request = %{
      Request.new(budget, "eth_getBalance", :unpinned)
      | awaiting: {:activate, 50_000},
        hold: :null_recovery
    }

    assert {:await, request, [:abandon_receipt], :walk_on} =
             Request.step(request, {:activated, {:stale, {"peer", :http}}})

    assert request.budget.dispatch_count == 0
    assert request.budget.dispatched_channels == []
    assert request.budget.extra_send == :spent
    assert request.hold == :null_recovery
  end

  test "a recorded success commits its credential before checking the answer" do
    attempt = %{
      identity: %{instance_id: "peer", transport: :http},
      ending: Ending.response(kind: :success),
      certainty: :dispatched,
      disposition: :continue,
      rejection: :none,
      details: :none,
      answer: :other,
      budget_effect: :keep
    }

    state = %{request() | awaiting: {:report, :no_probe}, attempt: attempt}

    report =
      {:reported,
       %{
         disposition: :ok,
         rejection: :none,
         refused_vendor_groups: [],
         historical: false,
         details: :none,
         answer: {:success, :other},
         refusal: :answered
       }}

    assert {:await, _, [{:commit, :credential_answered}], :check_missing} =
             Request.step(state, report)
  end

  test "the completion guard chooses the prepared error, cancellation or deadline" do
    state = %{request() | awaiting: :done}
    deadline = state.budget.deadline_us

    assert {^state, :render} = Request.completion_guard(state, {:waiting, deadline - 1})

    assert {%{terminal_reason: :deadline_exhausted}, {:close, :deadline_exhausted}} =
             Request.completion_guard(state, {:waiting, deadline})

    assert {%{terminal_reason: :caller_abandoned}, {:close, :caller_abandoned}} =
             Request.completion_guard(state, :gone)
  end

  test "a declined missing-block check serves a waiting caller or releases the answer once" do
    state = %{
      request()
      | hold: :missing_block,
        awaiting: {:decline_missing, :no_fresh_evidence},
        attempt: %{identity: :none, route: :none}
    }

    assert {:done, [], {%{hold: :none}, :serve_success}} =
             Request.step(state, {:missing_declined, :waiting})

    assert {:done, [{:release_answer, :qualified, :caller_abandoned}],
            {%{hold: :none}, {:stop, :caller_abandoned}}} =
             Request.step(state, {:missing_declined, :gone})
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

  defp exhaustion(request, facts, source) do
    {state, initial, profile, _choice, _adopt?} = exhaustion_result(request, facts, source)
    {state, initial, profile}
  end

  defp exhaustion_result(request, facts, source) do
    assert {:done, [], {state, {:exhausted, initial, profile, choice, adopt?}}} =
             Request.step(
               %{request | awaiting: {:prepare_exhaustion, source}},
               {:exhaustion_facts, facts}
             )

    {state, initial, profile, choice, adopt?}
  end

  defp error_facts do
    %{
      given: :none,
      head: :none,
      last: :none,
      range: :none,
      captured?: false,
      terminal_response?: false
    }
  end
end
