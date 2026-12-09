defmodule LassoCore.Engine do
  @moduledoc """
  Pure execution of one request over the runner's candidate cursor.

  The runner resolves each `:next` at the live gate. It reports
  `{:predispatch, binding, {scope, reason}, retry_after_ms}` on a block, or
  `{:predispatch, :next, :no_candidate, nil}` when the cursor runs out.
  A wire result is `{:ok, route}`, `{:app_error, route}`,
  `{:failure, route, category}` or `:cancelled`. Success and definitive
  application errors are accepted results. The runner qualifies their arrival
  against the dispatch deadline before reporting them. An accepted result can
  settle even when the processing clock has already crossed that deadline.

  A read result can carry `{:rejected_stale, route, {:typed, :retry | :stop}}`,
  a missing-block answer with recovery evidence, or a failure with fallback
  eligibility and attached evidence. Typed retry rejections can answer exhaustion
  with the original retry flag when candidates run out and with retries disabled
  at the send cap. Untyped rejections retain no attempt error for exhaustion.
  A fallback binding can carry `{:steered, order, decision}`. A declined
  missing-block recovery finishes with `ending: {:recovery_declined, reason}`. A read
  whose every sent attempt answered method-not-found ends at the send cap with
  `ending: :method_rejected`.
  Range translation attaches `range_cap: pos_integer() | nil` to log failures.
  A read that never sent is reported as predispatch for a gate refusal or
  `attempt_refused`, or as a failure with `budget_effect: :release` when its
  error is the answer.
  A `{:next, action}` binding applies a cursor action before the runner pops the
  next candidate. An empty cursor reports `:passed_over` when it has deferred
  candidates available. The runner retains response bodies by attempt ID.

  A policy's `dispatched_error` sets how exhaustion answers the last dispatched
  error. `:replay_safe`, the default, clears its retry flag at the send cap;
  `:broadcast` keeps the upstream's flag there; `:captured_broadcast` also answers
  with it when candidates run out, unless a mixed method rejection decides.

  Error replies retain their attempt ID and the retry policy for rendering. The
  runner renders the chosen error from that attempt's original code and data.
  Local error replies name the reason the runner renders. A budget exhaustion
  carries the earliest absolute retry time in microseconds.

  A dispatch reserves a send. A predispatch report or a failure with
  `%{budget_effect: :release}` in its evidence returns that reservation. A
  sent failure with `budget_effect: :exclude` extends the allowance up to 16
  and keeps its send. A released failure retains its category and fallback
  eligibility. The finish's send count includes a reservation if cancellation wins the race with its report.

  Signed starts supply `%{signed_send: {method, hash, audience}}` as their first
  input map. The live gate for `{:signed_send, audience}` admits only routes
  allowed by that audience and never sends the payload twice per route.
  A `{:send_error, route, disposition, source, broadcast}` retains the error
  by attempt ID. The runner projects the shell's attempt facts into disposition
  (`:retry`, `:stop`, or `:indeterminate`), source (`:response` or `:transport`),
  and broadcast (`:possible` or `:rejected`). A transport of uncertain
  dispatch is a send error, and only a known unsent signed attempt is predispatch.

  A `:confirm` dispatch is a pinned `{:lookup, hash, audience}` read. The same
  live gate enforces the audience and the runner returns `{:lookup, answer}`
  with Confirmation's answer vocabulary (including `:failed` for cancellation),
  or a predispatch refusal.
  """

  alias LassoCore.Budget
  alias LassoCore.Request.{Confirmation, Recovery}

  @recovery_margin_us 25_000
  @range_priority 3
  @result_evidence %{
    missing_block: [:recovery],
    block_not_available: [:head_window, :exhaustion],
    log_failure: [:range_translation, :exhaustion],
    failure: [:exhaustion]
  }

  @doc "Evidence reads the runner attaches by result class."
  @spec result_evidence() :: %{atom() => [atom()]}
  def result_evidence, do: @result_evidence

  @type policy :: %{
          optional(:dispatched_error) => :replay_safe | :broadcast | :captured_broadcast,
          max_sends: non_neg_integer(),
          hedge_after_us: non_neg_integer() | :none,
          settle: :first_accepted
        }

  @spec new(policy(), %{deadline_us: integer()}) :: map()
  def new(
        %{settle: :first_accepted, max_sends: max_sends, hedge_after_us: hedge_after_us} = policy,
        %{deadline_us: deadline_us}
      ) do
    %{
      phase: :new,
      dispatched_error: Map.get(policy, :dispatched_error, :replay_safe),
      deadline_us: deadline_us,
      max_sends: max_sends,
      hedge_after_us: hedge_after_us,
      hedge_at: :none,
      pending: [],
      next_id: 1,
      sends: 0,
      binding: :next,
      original: :none,
      signed: :none,
      possible: [],
      terminal_send: :none,
      confirmation: :none,
      last_failure: :none,
      preferred_error: :none,
      head_policy_error: :none,
      method_rejected: :none,
      budget_retry_at_us: :none,
      stop_dispatch: :none
    }
  end

  @doc "Processes one event using the runner's clocks and returns commands in execution order."
  @spec step(map(), term(), integer(), integer()) :: {map(), list()}
  def step(%{phase: :done} = state, _event, _now_us, _now_ms), do: {state, []}

  def step(%{phase: :new} = state, {:start, %{signed_send: signed}, _, _}, now_us, _now_ms) do
    %{max_sends: cap} = state

    state = %{
      state
      | max_sends: min(cap, 3),
        hedge_after_us: :none
    }

    advance(%{state | phase: :running, signed: signed}, now_us)
  end

  def step(%{phase: :new, hedge_after_us: delay} = state, {:start, _, _, _}, now_us, _now_ms) do
    hedge_at = if delay == :none, do: :none, else: now_us + max(1, delay)
    advance(%{state | phase: :running, hedge_at: hedge_at}, now_us)
  end

  def step(%{pending: pending} = state, {:result, id, result}, now_us, _now_ms) do
    case :lists.search(fn {attempt, _role} -> attempt == id end, pending) do
      {:value, {^id, role}} ->
        remaining = :lists.filter(fn {attempt, _role} -> attempt != id end, pending)
        state = %{state | pending: remaining}
        record(state, id, role, result, now_us)

      false ->
        {state, []}
    end
  end

  def step(%{phase: :running} = state, :timeout, now_us, _now_ms),
    do: advance(state, now_us)

  def step(%{phase: :new} = state, :timeout, _now_us, _now_ms), do: {state, []}

  def step(state, {:abort, :caller_gone}, _now_us, _now_ms),
    do: finish(state, {:stopped, :caller_gone}, :caller)

  def step(state, {:abort, {:revoked, _} = reason}, _now_us, _now_ms),
    do: finish(state, {:stopped, reason}, :revoked)

  defp record(state, _id, :confirm, {:predispatch, _, _, _}, now_us),
    do: confirm(state, :unknown, false, now_us)

  defp record(%{signed: {_, hash, _}} = state, _id, :confirm, {:lookup, answer}, now_us),
    do: confirm(state, Confirmation.evidence(answer, hash), true, now_us)

  defp record(state, _id, _role, {:send_error, _, :indeterminate, _, _}, _now_us),
    do: finish(state, {:local, :indeterminate_dispatch}, :winner)

  defp record(state, id, _role, {:send_error, route, action, source, broadcast}, now_us) do
    %{possible: possible} = state
    possible = if broadcast == :possible, do: possible ++ [route], else: possible

    state = %{
      state
      | possible: possible,
        terminal_send: {route, source},
        last_failure: {:held, id, :as_is}
    }

    if action == :stop,
      do: settle(state, {:local, :no_candidate}, now_us),
      else: advance(state, now_us)
  end

  defp record(state, _id, _role, {:rejected_stale, _, :stop}, _now_us),
    do: finish(state, {:local, :head_policy}, :winner)

  defp record(state, _id, _role, {:rejected_stale, _, :retry}, now_us),
    do: advance(%{state | binding: {:next, :discard_passed_over}}, now_us)

  defp record(state, id, _role, {:rejected_stale, _, {:typed, :stop}}, _now_us),
    do: finish(state, {:held, id, :as_is}, :winner)

  defp record(state, id, _role, {:rejected_stale, _, {:typed, :retry}}, now_us) do
    state = %{state | head_policy_error: id, method_rejected: false}
    advance(%{state | binding: {:next, :discard_passed_over}}, now_us)
  end

  defp record(
         %{original: original} = state,
         _id,
         _role,
         {:missing_block, _, {:success, :null}, _},
         _now_us
       )
       when original != :none,
       do: finish(state, original, :winner)

  defp record(%{original: original} = state, id, _role, {:missing_block, _, _, _}, _now_us)
       when original != :none,
       do: finish(state, {:attempt, id}, :winner)

  defp record(state, id, _role, {:missing_block, _route, answer, evidence}, now_us) do
    case Recovery.assess_answer(answer, evidence) do
      {:recover, _height, routes} -> recover(state, id, routes, now_us)
      {:declined, reason} -> finish(state, {:attempt, id}, {:recovery_declined, reason})
      :ordinary -> finish(state, {:attempt, id}, :winner)
    end
  end

  defp record(
         state,
         id,
         role,
         {:failure, route, category, action, %{budget_effect: effect} = evidence},
         now_us
       )
       when effect in [:release, :exclude] do
    result = {:failure, route, category, action, %{evidence | budget_effect: :keep}}
    record(spend(state, effect), id, role, result, now_us)
  end

  defp record(%{original: original} = state, _id, _role, {:failure, _, _, _, _}, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  defp record(%{original: original} = state, _id, _role, {:failure, _, _}, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  defp record(%{original: original} = state, _id, _role, :cancelled, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  # A terminal failure answers with its own error. Range advice replaces it only at the deadline.
  defp record(state, id, _role, {:failure, _, category, :terminal, _}, _now_us),
    do: finish(state, terminal_error(hold_error(state, id, category)), :winner)

  defp record(
         state,
         id,
         _role,
         {:failure, _, category, :fallback, %{head_window: {method, heads}}},
         now_us
       ) do
    {order, decision} = Recovery.steer(method, heads)
    fallback(hold_error(state, id, category), {:steered, order, decision}, now_us)
  end

  defp record(state, id, _role, {:failure, _, category, :fallback, evidence}, now_us) do
    cap = if category == :log_range_limit and is_map(evidence), do: Map.get(evidence, :range_cap)
    fallback(hold_error(state, id, category, cap), [], now_us)
  end

  defp record(state, id, _role, {:ok, _route}, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  defp record(state, id, _role, {:app_error, _route}, _now_us),
    do: finish(state, {:held, id, :as_is}, :winner)

  defp record(state, id, _role, {:failure, _route, category}, now_us),
    do: advance(hold_error(state, id, category), now_us)

  defp record(state, id, _role, :cancelled, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  defp record(
         %{sends: 1, original: :none} = state,
         _id,
         _role,
         {:predispatch, _, :no_candidate, :passed_over},
         now_us
       ) do
    advance(%{state | sends: 0, binding: {:next, :retry_passed_over}}, now_us)
  end

  defp record(
         %{sends: sends} = state,
         _id,
         _role,
         {:predispatch, {:next, {:fallback, _}}, :no_candidate, nil},
         now_us
       ) do
    state = blocked(%{state | sends: sends - 1}, :fallback_exhausted, nil, now_us)
    advance(state, now_us)
  end

  defp record(%{sends: sends} = state, _id, role, {:predispatch, _, reason, retry_ms}, now_us) do
    state = blocked(%{state | sends: sends - 1}, reason, retry_ms, now_us)
    state = if role == :hedge, do: %{state | hedge_at: now_us}, else: state
    advance(state, now_us)
  end

  # Handles exactly :no_candidate, :request, :route and :quota; other scopes crash.
  defp blocked(state, reason, _retry_ms, _now_us)
       when reason in [:no_candidate, :fallback_exhausted],
       do: %{state | stop_dispatch: {:local, reason}}

  defp blocked(state, {:request, _} = reason, _retry_ms, _now_us),
    do: %{state | stop_dispatch: {:local, reason}}

  defp blocked(state, {:route, action}, _retry_ms, _now_us)
       when action in [:demote, :pass_over, :walk_on],
       do: %{state | binding: {:next, action}}

  # Non-quota attempt refusals rule out budget-only exhaustion. Candidate skips
  # never reach attempt reporting and leave the retry time alone.
  defp blocked(%{signed: :none} = state, {:route, {:attempt_refused, _}}, _retry_ms, _now_us),
    do: attempt_refused(state, :other)

  defp blocked(%{signed: :none, budget_retry_at_us: at} = state, {:quota, _}, retry_ms, now_us)
       when is_integer(retry_ms),
       do:
         attempt_refused(
           state,
           if(at == :other, do: at, else: min(at, now_us + retry_ms * 1_000))
         )

  defp blocked(state, {scope, _}, _retry_ms, _now_us) when scope in [:route, :quota], do: state

  # Fallback drops deferred routes. An unsent attempt also supersedes the last
  # terminal response without adding to the history of dispatched categories.
  defp attempt_refused(%{method_rejected: rejected} = state, retry_at) do
    rejected = if rejected == true, do: :none, else: rejected

    %{
      state
      | budget_retry_at_us: retry_at,
        binding: {:next, :discard_passed_over},
        method_rejected: rejected
    }
  end

  defp spend(%{sends: sends} = state, :release), do: %{state | sends: sends - 1}

  defp spend(%{max_sends: cap} = state, :exclude) do
    %{dispatch_limit: limit} = Budget.exclude_refused_dispatch(%{dispatch_limit: cap})
    %{state | max_sends: limit}
  end

  defp fallback(state, order, now_us),
    do: advance(%{state | binding: {:next, {:fallback, order}}}, now_us)

  defp recover(%{deadline_us: cutoff, sends: sends, max_sends: cap} = state, id, routes, now_us) do
    deadline = cutoff - @recovery_margin_us

    cond do
      sends >= cap ->
        finish(state, {:attempt, id}, {:recovery_declined, :dispatch_budget_denied})

      deadline - now_us < Budget.minimum_attempt_ms() * 1_000 ->
        finish(state, {:attempt, id}, {:recovery_declined, :deadline_denied})

      true ->
        state = %{state | original: {:attempt, id}, deadline_us: deadline}
        advance(%{state | binding: {:next, {:recover, routes}}}, now_us)
    end
  end

  defp advance(%{confirmation: {_, _, broadcasts, _}, deadline_us: deadline} = state, now_us)
       when now_us >= deadline,
       do: finish(state, rejection(state, :unknown, broadcasts), :deadline)

  defp advance(%{signed: signed, pending: [_], deadline_us: deadline} = state, now_us)
       when signed != :none and now_us >= deadline,
       do: finish(state, {:local, :indeterminate_dispatch}, :deadline)

  defp advance(%{signed: signed, pending: [], deadline_us: deadline} = state, now_us)
       when signed != :none and now_us >= deadline,
       do: settle(state, {:local, :deadline_exhausted}, now_us)

  defp advance(%{original: original, pending: [], stop_dispatch: {:local, _}} = state, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  defp advance(%{original: original, deadline_us: deadline} = state, now_us)
       when original != :none and now_us >= deadline,
       do: finish(state, original, :deadline)

  # A read fallback pops the cursor before applying the deadline gate, within the send cap.
  defp advance(
         %{
           pending: [],
           binding: {:next, {:fallback, _}},
           deadline_us: deadline,
           sends: cap,
           max_sends: cap
         } = state,
         now_us
       )
       when now_us >= deadline,
       do: settle(state, {:local, :dispatch_budget_exhausted}, now_us)

  defp advance(
         %{pending: [], binding: {:next, {:fallback, _}}, deadline_us: deadline} = state,
         now_us
       )
       when now_us >= deadline,
       do: dispatch(state, :retry, now_us)

  # A mixed method rejection walks on once more after fallback finds no candidate.
  defp advance(
         %{
           pending: [],
           stop_dispatch: {:local, :fallback_exhausted},
           last_failure: {_, :method_not_found},
           method_rejected: false,
           deadline_us: deadline,
           sends: sends,
           max_sends: cap
         } = state,
         now_us
       )
       when sends < cap and now_us >= deadline,
       do: finish(state, choose_error(state, :deadline_exhausted), :deadline)

  defp advance(
         %{pending: [], stop_dispatch: {:local, :fallback_exhausted}, sends: cap, max_sends: cap} =
           state,
         now_us
       ),
       do: settle(state, {:local, :dispatch_budget_exhausted}, now_us)

  defp advance(%{pending: [], stop_dispatch: {:local, :fallback_exhausted}} = state, now_us),
    do: settle(state, {:local, :fallback_exhausted}, now_us)

  defp advance(%{deadline_us: deadline} = state, now_us) when now_us >= deadline,
    do: finish(state, choose_error(state, :deadline_exhausted), :deadline)

  defp advance(%{pending: [], stop_dispatch: {:local, _} = stopped} = state, now_us),
    do: settle(state, stopped, now_us)

  defp advance(%{pending: [], sends: sends, max_sends: sends} = state, now_us),
    do: settle(state, {:local, :dispatch_budget_exhausted}, now_us)

  defp advance(%{pending: [], next_id: 1} = state, now_us),
    do: dispatch(state, :primary, now_us)

  defp advance(%{pending: []} = state, now_us), do: dispatch(state, :retry, now_us)

  defp advance(
         %{pending: [_], hedge_at: hedge_at, sends: sends, max_sends: cap, stop_dispatch: :none} =
           state,
         now_us
       )
       when hedge_at != :none and hedge_at <= now_us and sends < cap,
       do: dispatch(%{state | hedge_at: :none}, :hedge, now_us)

  defp advance(state, now_us), do: {state, wake(state, now_us)}

  defp dispatch(state, role, now_us) do
    %{sends: sends, binding: binding, signed: signed} = state
    state = %{state | sends: sends + 1, binding: :next}
    {state, command} = launch(state, role, binding, request_kind(signed))
    {state, [command | wake(state, now_us)]}
  end

  defp launch(
         %{next_id: id, pending: pending, deadline_us: deadline} = state,
         role,
         binding,
         kind
       ),
       do:
         {%{state | next_id: id + 1, pending: pending ++ [{id, role}]},
          {:dispatch, id, role, binding, kind, deadline}}

  defp request_kind(:none), do: :request
  defp request_kind({_, _, audience}), do: {:signed_send, audience}

  defp wake(%{deadline_us: deadline}, now_us) when now_us >= deadline, do: []

  defp wake(
         %{
           hedge_at: at,
           deadline_us: deadline,
           sends: sends,
           max_sends: cap,
           stop_dispatch: :none
         },
         now_us
       )
       when at != :none and sends < cap and at < deadline,
       do: [{:timer, min(deadline, max(now_us + 1, at))}]

  defp wake(%{deadline_us: deadline, hedge_after_us: delay}, _now_us) when delay != :none,
    do: [{:timer, deadline}]

  # An inline runner delivers its own deadline as a timeout.
  defp wake(_state, _now_us), do: []

  defp settle(
         %{signed: {:send_raw, hash, _}, terminal_send: {route, source}} = state,
         _local,
         now_us
       ) do
    %{possible: possible} = state
    broadcasts = Confirmation.broadcasts(possible, route)

    answered = if source == :response, do: [route], else: []

    case Confirmation.lookup_routes(answered, broadcasts) do
      :select ->
        finish(state, {:local, :indeterminate_dispatch}, :winner)

      {:routes, _} when hash == :none ->
        finish(state, rejection(state, :unknown, broadcasts), :winner)

      {:routes, routes} ->
        lookup(%{state | confirmation: {routes, :absent, broadcasts, false}}, now_us)
    end
  end

  defp settle(%{last_failure: {:held, _, _} = reply} = state, _local, _now_us),
    do: finish(state, reply, :winner)

  defp settle(state, {:local, reason}, _now_us),
    do: finish(state, choose_error(state, reason), {:settled, reason})

  defp hold_error(state, id, category, cap \\ nil) do
    priority = error_priority(category)
    %{preferred_error: preferred, method_rejected: rejected} = state

    preferred =
      case preferred do
        {rank, _, _} when rank > priority ->
          preferred

        {@range_priority, _, old_cap}
        when priority == @range_priority and
               (cap == nil or (is_integer(old_cap) and cap >= old_cap)) ->
          preferred

        _ when priority > 0 ->
          {priority, id, cap}

        _ ->
          :none
      end

    rejected = category == :method_not_found and rejected != false
    %{state | last_failure: {id, category}, preferred_error: preferred, method_rejected: rejected}
  end

  defp error_priority(category)
       when category in [
              :execution_revert,
              :invalid_params,
              :invalid_request,
              :parse_error,
              :client_error,
              :user_error
            ],
       do: 2

  defp error_priority(:log_range_limit), do: @range_priority

  defp error_priority(_category), do: 0

  defp terminal_error(%{last_failure: {id, _}}), do: {:held, id, :as_is}

  defp choose_error(_state, {:request, :caller_abandoned} = reason), do: {:local, reason}

  defp choose_error(%{preferred_error: {@range_priority, id, _}}, _reason),
    do: {:held, id, :as_is}

  defp choose_error(%{dispatched_error: :captured_broadcast} = state, reason)
       when reason in [:no_candidate, :fallback_exhausted, :dispatch_budget_exhausted] do
    case state do
      %{last_failure: {id, category}, method_rejected: rejected}
      when category != :method_not_found or rejected == true ->
        {:held, id, :as_is}

      _mixed ->
        choose_error(%{state | dispatched_error: :broadcast}, :no_candidate)
    end
  end

  defp choose_error(%{dispatched_error: :broadcast} = state, :dispatch_budget_exhausted) do
    case choose_error(%{state | dispatched_error: :replay_safe}, :dispatch_budget_exhausted) do
      {:held, id, :not_retriable} -> {:held, id, :as_is}
      reply -> reply
    end
  end

  defp choose_error(state, {:request, :deadline_exhausted}),
    do: choose_error(state, :deadline_exhausted)

  defp choose_error(%{head_policy_error: id}, reason)
       when id != :none and reason in [:no_candidate, :dispatch_budget_exhausted],
       do: {:held, id, if(reason == :no_candidate, do: :as_is, else: :not_retriable)}

  defp choose_error(%{preferred_error: {_, id, _}}, reason)
       when reason in [
              :no_candidate,
              :dispatch_budget_exhausted,
              :fallback_exhausted,
              :deadline_exhausted
            ],
       do: {:held, id, :as_is}

  defp choose_error(%{last_failure: {id, category}}, :dispatch_budget_exhausted)
       when category != :method_not_found,
       do: {:held, id, :not_retriable}

  defp choose_error(%{method_rejected: true, last_failure: {id, _}}, :dispatch_budget_exhausted),
    do: {:held, id, :not_retriable}

  defp choose_error(%{method_rejected: true, last_failure: {id, _}}, :no_candidate),
    do: {:held, id, :as_is}

  defp choose_error(%{last_failure: {id, category}}, :fallback_exhausted)
       when category != :method_not_found,
       do: {:held, id, :as_is}

  defp choose_error(state, :fallback_exhausted), do: choose_error(state, :no_candidate)

  defp choose_error(%{sends: 0, budget_retry_at_us: at}, :no_candidate) when is_integer(at),
    do: {:local, {:upstream_request_budget_exhausted, at}}

  defp choose_error(%{sends: 0}, :no_candidate), do: {:local, :admission_unavailable}
  defp choose_error(_state, :no_candidate), do: {:local, :upstream_attempts_exhausted}
  defp choose_error(_state, reason), do: {:local, reason}

  defp lookup(%{confirmation: {[], evidence, broadcasts, true}} = state, _now_us),
    do: finish(state, rejection(state, evidence, broadcasts), :winner)

  defp lookup(%{confirmation: {[], _, _, false}} = state, _now_us),
    do: finish(state, {:local, :indeterminate_dispatch}, :winner)

  defp lookup(%{confirmation: {_, _, broadcasts, _}, deadline_us: deadline} = state, now_us)
       when deadline - now_us < 1_000,
       do: finish(state, rejection(state, :unknown, broadcasts), :deadline)

  defp lookup(%{confirmation: {[route | rest], evidence, broadcasts, admitted}} = state, _now_us) do
    %{signed: {_, hash, audience}} = state
    state = %{state | confirmation: {rest, evidence, broadcasts, admitted}}
    {state, command} = launch(state, :confirm, {:route, route}, {:lookup, hash, audience})
    {state, [command]}
  end

  defp confirm(state, answer, sent, now_us) do
    %{confirmation: {routes, evidence, broadcasts, admitted}, signed: {_, hash, _}} = state

    case Confirmation.combine(evidence, answer) do
      {:halt, :found} ->
        finish(state, {:synthesized, hash}, :winner)

      {:cont, evidence} ->
        lookup(%{state | confirmation: {routes, evidence, broadcasts, admitted or sent}}, now_us)
    end
  end

  defp rejection(%{last_failure: reply}, evidence, broadcasts) do
    case Confirmation.verdict(evidence, broadcasts) do
      :indeterminate -> {:local, :indeterminate_dispatch}
      :rejected -> reply
    end
  end

  defp finish(%{pending: pending, sends: sends, method_rejected: rejected} = state, reply, reason) do
    {cancel, ending} =
      case {reason, reply} do
        {{:settled, :dispatch_budget_exhausted}, {:held, _, _}} when rejected == true ->
          {:winner, :method_rejected}

        {{:settled, _}, {:local, {:upstream_request_budget_exhausted, _}}} ->
          {:winner, :upstream_request_budget_exhausted}

        {{:settled, local}, _} ->
          {:winner, local}

        {{:recovery_declined, _} = ending, _} ->
          {:winner, ending}

        {other, _} ->
          {other, other}
      end

    cancels = :lists.map(fn {id, _role} -> {:cancel, id, cancel} end, pending)

    {%{state | phase: :done, pending: []},
     cancels ++ [{:finish, %{v: 1, reply: reply, sends: sends, ending: ending}}]}
  end
end
