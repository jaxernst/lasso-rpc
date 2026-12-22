defmodule LassoCore.Engine do
  @moduledoc """
  Pure execution of one request over the runner's candidate cursor.

  The runner resolves each `:next` at the live gate. It reports
  `{:predispatch, binding, {scope, reason}, retry_after_ms}` on a block, or
  `{:predispatch, :next, :no_candidate, nil}` when the cursor runs out.
  A wire result is `{:ok, route}`,
  `{:failure, route, category, :fallback | :terminal, evidence}` or
  `:cancelled`. Success is an accepted result, and a definitive application error
  arrives as a terminal failure.
  The runner qualifies their arrival against the dispatch deadline before
  reporting them. An accepted result can settle even when the processing clock
  has already crossed that deadline.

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

  The start policy is what the request runner sends: `settle: :first_accepted`,
  a positive `max_sends`, `hedge: :none | :budgeted` and optional
  `dispatched_error` and `hedge_send` keys. The start event is
  `{:start, %{}, scope, beliefs}` and every dispatch is a `:request`. Any other
  policy or start fails its clause. The `:timer` command stays in the
  vocabulary; the runner delivers its own deadline as `:timeout`.

  A `:budgeted` policy sends at most one hedge, while the first attempt is the
  only one pending: the runner delivers `:timeout` at that attempt's hedge point,
  and with no stop, a send left and time left the Engine dispatches a `:hedge`.
  The hedge goes to the candidate the serial walk would send to next and leaves
  it there, so the walk stays the serial walk's. An accepted result from the
  hedge finishes the request whenever it lands. Any other result waits: when the
  serial walk reaches the hedge's candidate, the runner reports that dispatch as
  `{:predispatch, binding, {:route, :hedge}, nil}`, and the Engine takes the
  hedge as the walk's attempt there, still in flight or with its waiting result.
  A hedge that found the block missing leaves nothing to take, so the walk sends
  to its candidate again. Every other decision is the serial walk's. A hedge
  refused before it sends returns its send and is not tried again.

  `hedge_send: :spare` lets the hedge add one send to `max_sends`, whether or not
  it is sent, so the serial walk keeps every send when the hedge is not taken.
  """

  alias LassoCore.Budget
  alias LassoCore.Request.Recovery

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
          optional(:hedge_send) => :within_cap | :spare,
          max_sends: pos_integer(),
          hedge: :none | :budgeted,
          settle: :first_accepted
        }

  @spec new(policy(), %{deadline_us: integer()}) :: map()
  def new(
        %{settle: :first_accepted, max_sends: max_sends, hedge: hedge} = policy,
        %{deadline_us: deadline_us}
      )
      when is_integer(max_sends) and max_sends > 0 and hedge in [:none, :budgeted] do
    %{
      phase: :new,
      dispatched_error: Map.get(policy, :dispatched_error, :replay_safe),
      hedge: hedge,
      hedge_send: hedge_send(Map.get(policy, :hedge_send, :within_cap)),
      hedged: false,
      hedge_id: :none,
      hedge_result: :none,
      deadline_us: deadline_us,
      max_sends: max_sends,
      pending: [],
      next_id: 1,
      sends: 0,
      binding: :next,
      original: :none,
      last_failure: :none,
      preferred_error: :none,
      head_policy_error: :none,
      method_rejected: :none,
      budget_retry_at_us: :none,
      stop_dispatch: :none
    }
  end

  defp hedge_send(send) when send in [:within_cap, :spare], do: send

  @doc "Processes one event using the runner's clocks and returns commands in execution order."
  @spec step(map(), term(), integer(), integer()) :: {map(), list()}
  def step(%{phase: :done} = state, _event, _now_us, _now_ms), do: {state, []}

  def step(%{phase: :new} = state, {:start, request, _, _}, now_us, _now_ms)
      when request == %{},
      do: advance(%{state | phase: :running}, now_us)

  def step(%{hedge_id: id} = state, {:result, id, result}, now_us, _now_ms),
    do: hedged(state, id, result, now_us)

  def step(%{pending: [id]} = state, {:result, id, result}, now_us, _now_ms),
    do: record(%{state | pending: []}, id, result, now_us)

  # A timeout before the deadline is the first attempt's hedge point.
  def step(%{phase: :running, deadline_us: deadline} = state, :timeout, now_us, _now_ms)
      when now_us < deadline do
    if hedge?(state), do: hedge(state), else: {state, []}
  end

  def step(%{phase: :running} = state, :timeout, now_us, _now_ms),
    do: advance(state, now_us)

  def step(state, {:abort, :caller_gone}, _now_us, _now_ms),
    do: finish(state, {:stopped, :caller_gone}, :caller)

  def step(state, {:abort, {:revoked, _} = reason}, _now_us, _now_ms),
    do: finish(state, {:stopped, reason}, :revoked)

  defp record(state, _id, {:rejected_stale, _, :stop}, _now_us),
    do: finish(state, {:local, :head_policy}, :winner)

  defp record(state, _id, {:rejected_stale, _, :retry}, now_us),
    do: advance(%{state | binding: {:next, :discard_passed_over}}, now_us)

  defp record(state, id, {:rejected_stale, _, {:typed, :stop}}, _now_us),
    do: finish(state, {:held, id, :as_is}, :winner)

  defp record(state, id, {:rejected_stale, _, {:typed, :retry}}, now_us) do
    state = %{state | head_policy_error: id, method_rejected: false}
    advance(%{state | binding: {:next, :discard_passed_over}}, now_us)
  end

  defp record(
         %{original: original} = state,
         _id,
         {:missing_block, _, {:success, :null}, _},
         _now_us
       )
       when original != :none,
       do: finish(state, original, :winner)

  defp record(%{original: original} = state, id, {:missing_block, _, _, _}, _now_us)
       when original != :none,
       do: finish(state, {:attempt, id}, :winner)

  defp record(state, id, {:missing_block, _route, answer, evidence}, now_us) do
    case Recovery.assess_answer(answer, evidence) do
      {:recover, _height, routes} -> recover(state, id, routes, now_us)
      {:declined, reason} -> finish(state, {:attempt, id}, {:recovery_declined, reason})
      :ordinary -> finish(state, {:attempt, id}, :winner)
    end
  end

  defp record(
         state,
         id,
         {:failure, route, category, action, %{budget_effect: effect} = evidence},
         now_us
       )
       when effect in [:release, :exclude] do
    result = {:failure, route, category, action, %{evidence | budget_effect: :keep}}
    record(spend(state, effect), id, result, now_us)
  end

  defp record(%{original: original} = state, _id, {:failure, _, _, _, _}, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  defp record(%{original: original} = state, _id, :cancelled, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  # A terminal failure answers with its own error. Range advice replaces it only at the deadline.
  defp record(state, id, {:failure, _, category, :terminal, _}, _now_us),
    do: finish(state, terminal_error(hold_error(state, id, category)), :winner)

  defp record(
         state,
         id,
         {:failure, _, category, :fallback, %{head_window: {method, heads}}},
         now_us
       ) do
    {order, decision} = Recovery.steer(method, heads)
    fallback(hold_error(state, id, category), {:steered, order, decision}, now_us)
  end

  defp record(state, id, {:failure, _, category, :fallback, evidence}, now_us) do
    cap = if category == :log_range_limit, do: Map.get(evidence, :range_cap)
    fallback(hold_error(state, id, category, cap), [], now_us)
  end

  defp record(state, id, {:ok, _route}, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  defp record(state, id, :cancelled, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  defp record(
         %{sends: 1, original: :none} = state,
         _id,
         {:predispatch, _, :no_candidate, :passed_over},
         now_us
       ) do
    advance(%{state | sends: 0, binding: {:next, :retry_passed_over}}, now_us)
  end

  defp record(
         %{sends: sends} = state,
         _id,
         {:predispatch, {:next, {:fallback, _}}, :no_candidate, nil},
         now_us
       ) do
    state = blocked(%{state | sends: sends - 1}, :fallback_exhausted, nil, now_us)
    advance(state, now_us)
  end

  defp record(
         %{hedge_id: hedge, hedge_result: waiting, sends: sends} = state,
         _id,
         {:predispatch, _, {:route, :hedge}, nil},
         now_us
       ) do
    state = %{state | sends: sends - 1, hedge_id: :none, hedge_result: :none}

    case waiting do
      :running -> {%{state | pending: [hedge]}, []}
      {:waiting, result} -> record(state, hedge, result, now_us)
    end
  end

  defp record(%{sends: sends} = state, _id, {:predispatch, _, reason, retry_ms}, now_us) do
    state = blocked(%{state | sends: sends - 1}, reason, retry_ms, now_us)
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
  defp blocked(state, {:route, {:attempt_refused, _}}, _retry_ms, _now_us),
    do: attempt_refused(state, :other)

  defp blocked(%{budget_retry_at_us: at} = state, {:quota, _}, retry_ms, now_us)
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
       do: settle(state, {:local, :dispatch_budget_exhausted})

  defp advance(
         %{pending: [], binding: {:next, {:fallback, _}}, deadline_us: deadline} = state,
         now_us
       )
       when now_us >= deadline,
       do: dispatch(state, :retry)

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
         _now_us
       ),
       do: settle(state, {:local, :dispatch_budget_exhausted})

  defp advance(%{pending: [], stop_dispatch: {:local, :fallback_exhausted}} = state, _now_us),
    do: settle(state, {:local, :fallback_exhausted})

  defp advance(%{deadline_us: deadline} = state, now_us) when now_us >= deadline,
    do: finish(state, choose_error(state, :deadline_exhausted), :deadline)

  defp advance(%{pending: [], stop_dispatch: {:local, _} = stopped} = state, _now_us),
    do: settle(state, stopped)

  defp advance(%{pending: [], sends: sends, max_sends: sends} = state, _now_us),
    do: settle(state, {:local, :dispatch_budget_exhausted})

  defp advance(%{pending: [], next_id: 1} = state, _now_us),
    do: dispatch(state, :primary)

  defp advance(%{pending: []} = state, _now_us), do: dispatch(state, :retry)

  defp dispatch(
         %{next_id: id, sends: sends, binding: binding, deadline_us: deadline} = state,
         role
       ) do
    state = %{state | next_id: id + 1, pending: [id], sends: sends + 1, binding: :next}
    {state, [{:dispatch, id, role, binding, :request, deadline}]}
  end

  # Only the request's first sent attempt hedges, once.
  defp hedge?(%{hedge: :budgeted, hedged: false, pending: [_], sends: 1} = state) do
    %{original: original, stop_dispatch: stop, max_sends: cap} = state
    original == :none and stop == :none and cap > 1
  end

  defp hedge?(_state), do: false

  defp hedge(%{next_id: id, sends: sends, deadline_us: deadline} = state) do
    %{hedge_send: send, max_sends: max} = state
    cap = if send == :spare, do: spare(max), else: max
    state = %{state | next_id: id + 1, sends: sends + 1, max_sends: cap, hedged: true}
    state = %{state | hedge_id: id, hedge_result: :running}
    {state, [{:dispatch, id, :hedge, :next, :request, deadline}]}
  end

  defp spare(cap) do
    %{dispatch_limit: limit} = Budget.spare_hedge_send(%{dispatch_limit: cap})
    limit
  end

  # An accepted answer from the hedge settles the request, and an answer checked against the
  # block settles it as the walk's would, unless it asks for a recovery, which waits for the
  # first attempt to end. A hedge that never sent returns its send, and one that found the block
  # missing leaves the walk to ask its candidate again; any other result waits for the walk to
  # reach the hedge's candidate.
  defp hedged(state, id, {:ok, _route}, _now_us), do: finish(state, {:attempt, id}, :winner)

  defp hedged(state, id, {:missing_block, _route, answer, evidence} = result, now_us) do
    case Recovery.assess_answer(answer, evidence) do
      {:recover, _height, _routes} -> {%{state | hedge_result: {:waiting, result}}, []}
      _settles -> record(%{state | hedge_id: :none, hedge_result: :none}, id, result, now_us)
    end
  end

  defp hedged(%{sends: sends} = state, _id, {:predispatch, _, _, _}, _now_us),
    do: {%{state | sends: sends - 1, hedge_id: :none, hedge_result: :none}, []}

  defp hedged(
         %{sends: sends} = state,
         _id,
         {:failure, _, _, _, %{budget_effect: :release}},
         _now_us
       ),
       do: {%{state | sends: sends - 1, hedge_id: :none, hedge_result: :none}, []}

  defp hedged(state, _id, {:failure, _, _, :fallback, %{head_window: _}}, _now_us),
    do: {%{state | hedge_id: :none, hedge_result: :none}, []}

  defp hedged(state, _id, :cancelled, _now_us),
    do: {%{state | hedge_id: :none, hedge_result: :none}, []}

  defp hedged(state, _id, result, _now_us),
    do: {%{state | hedge_result: {:waiting, result}}, []}

  defp settle(state, {:local, reason}),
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

  # A profile rule can make a shared instance's error definitive for that profile
  # while the shared classification still allows fallback.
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

    %{hedge_id: hedge_id, hedge_result: hedge_result} = state
    hedge = if hedge_result == :running, do: [hedge_id], else: []
    ids = :lists.sort(fn left, right -> left <= right end, pending ++ hedge)
    cancels = :lists.map(fn id -> {:cancel, id, cancel} end, ids)

    {%{state | phase: :done, pending: []},
     cancels ++ [{:finish, %{v: 1, reply: reply, sends: sends, ending: ending}}]}
  end
end
