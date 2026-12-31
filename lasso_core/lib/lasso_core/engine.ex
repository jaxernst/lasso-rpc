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
  a positive `max_sends`, `hedge_after_us` and an optional `dispatched_error`. The start
  event is `{:start, %{}, scope, beliefs}` and every dispatch is a `:request`. Any other
  policy or start fails its clause. With `hedge_after_us: :none` a request runs one attempt at
  a time, and the only `:timeout` is the runner's own deadline.

  A positive `hedge_after_us` puts `{:timer, at_us}` ahead of a dispatch that leaves two sends
  after it, if 100 ms would be left after the timer. If the attempt is still out when the runner
  delivers `:timeout`, the Engine dispatches one hedge for the request:
  `{:dispatch, id, :hedge, :peek, :request, deadline}`,
  counted in `sends`. `:peek` binds the candidate `LassoCore.Engine.Hedge.target/2` picks and
  leaves it in the runner's cursor. The first usable answer finishes the request and cancels
  the other attempt, which is then neither a failure nor a success for its route. A hedge that
  ends without one never ends the request. `LassoCore.Engine.Hedge.ended/1` says what becomes
  of it. `{:cancel, id, :ask_again}` drops the result and the cursor offers its route as before;
  `{:cancel, id, {:spent, routes}}` drops it, its route takes no other send and only `routes` may
  go next. Any other result is kept, and when the walk next needs a candidate the Engine takes
  it up as that try with `{:take, id}` instead of sending again; the runner then reports the full
  result under the same ID. A walk whose own attempt failed waits for a hedge that is still out.
  Missing-block recovery sends as it would alone, so a hedge that is still out is first called
  back with `{:recall, id}`: the runner stops it and reports how it ended. An answer it already
  had finishes the request; anything else is dropped with `:ask_again` before the recovery goes.
  Once a request has looked for a hedge, a recovery that gives no answer ends in a retryable
  error, not the original. A recovery that finds null too confirms the original, unless the hedge
  was rate limited.
  A `{:cancel, id, reason}` for a kept result, or for an answer another replaced, releases it.

  A `settle: {:log_quorum, settings}` policy settles a numeric `eth_getLogs` range of at least
  three blocks, named by `{:start, %{log_range: {from, to}}, scope, beliefs}`, through two
  distinct operators. The lane is the serial walk above, unchanged. Beside its first dispatch
  the Engine reserves one send outside the lane's `max_sends` and dispatches the peer:
  `{:dispatch, id, :quorum, :peer, :request, deadline}`. The runner resolves `:peer` and
  reports an accepted answer as `{:ok, route, %{log_check: {:matched, blocks}, operator: operator}}`:
  its block digests travel only inside a filter check that matched, so an answer that was not
  checked carries none and reads as unreadable, and one that failed the check is a failure. A
  lane answer that missing-block recovery may replace carries the same facts as a fifth element,
  `{:missing_block, route, answer, evidence, facts}`, and recovery runs as it does alone; the
  answer settled is the one recovery serves, with the ending it would have had. A cancelled lane
  attempt is never an answer to settle: the lane ends with the reply it would have had alone,
  unless it restores an original answer, which is still settled. A peer refused before sending
  returns its reservation. `LassoCore.Engine.Quorum` decides settlement from the held answers, and a
  difference sends one proof, `{:dispatch, id, :evidence, :none, {:log_proof, blocks}, until}`,
  which spends no send and reports `{:log_proof, %{lane: [verdict], peer: [verdict]}}`. A wait
  emits `{:timer, at_us}`, which replaces any earlier timer; the runner delivers `:timeout` at
  the earlier of the timer and the deadline. The finish adds `log_quorum: verdict`; at the
  finish the shell releases every accepted answer except the one the reply names.
  """

  alias LassoCore.Budget
  alias LassoCore.Engine.{Hedge, Quorum}
  alias LassoCore.Request.Recovery

  @recovery_margin_us 25_000

  # What a hedge's timer leaves, so that a missing-block recovery can still start: 25 ms for the
  # runner to find a provider, during which it handles no answer, the least time in which a recovery
  # is sent, and 25 ms for a late timer or a search that runs over. The recovery may not finish.
  @hedge_room_us 25_000 + @recovery_margin_us + Budget.minimum_attempt_ms() * 1_000 + 25_000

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
          max_sends: pos_integer(),
          hedge_after_us: :none | pos_integer(),
          settle: :first_accepted | {:log_quorum, Quorum.settings()}
        }

  @spec new(policy(), %{deadline_us: integer()}) :: map()
  def new(%{settle: {:log_quorum, settings}, hedge_after_us: :none} = policy, clock) do
    state = new(%{policy | settle: :first_accepted}, clock)

    %{state | quorum: Quorum.new(settings)}
    |> Map.put(:lane_facts, %{})
    |> Map.put(:timer_at, :none)
    |> Map.put(:now_us, 0)
  end

  def new(
        %{settle: :first_accepted, max_sends: max_sends, hedge_after_us: wait} = policy,
        %{deadline_us: deadline_us}
      )
      when is_integer(max_sends) and max_sends > 0 and
             (wait == :none or (is_integer(wait) and wait > 0)) do
    %{
      phase: :new,
      dispatched_error: Map.get(policy, :dispatched_error, :replay_safe),
      deadline_us: deadline_us,
      max_sends: max_sends,
      hedge_after_us: wait,
      kept: [],
      hedge: :none,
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
      stop_dispatch: :none,
      quorum: :none,
      side: [],
      reserved: 0
    }
  end

  @doc "Processes one event using the runner's clocks and returns commands in execution order."
  @spec step(map(), term(), integer(), integer()) :: {map(), list()}
  def step(%{phase: :done} = state, _event, _now_us, _now_ms), do: {state, []}

  def step(
        %{phase: :new, quorum: %{} = quorum} = state,
        {:start, %{log_range: {from, to}}, _, _},
        now_us,
        _now_ms
      )
      when is_integer(from) and is_integer(to) and from >= 0 and to - from >= 2 do
    quorum = Quorum.start(quorum, {from, to})

    case advance(%{state | phase: :running, quorum: quorum, now_us: now_us}, now_us) do
      {%{phase: :running} = state, commands} -> dispatch_peer(state, commands)
      done -> done
    end
  end

  def step(%{phase: :new, quorum: :none} = state, {:start, request, _, _}, now_us, _now_ms)
      when request == %{},
      do: advance(%{state | phase: :running}, now_us)

  def step(%{quorum: %{}, pending: [id]} = state, {:result, id, result}, now_us, _now_ms),
    do: record(%{state | pending: [], now_us: now_us}, id, result, now_us)

  def step(%{pending: [id]} = state, {:result, id, result}, now_us, _now_ms),
    do: record(%{state | pending: []}, id, result, now_us)

  def step(%{side: [{id, :hedge}]} = state, {:result, id, result}, now_us, _now_ms),
    do: hedged(%{state | side: []}, id, result, now_us)

  def step(%{phase: :running, quorum: %{}} = state, {:result, id, result}, now_us, _now_ms),
    do: side_result(state, id, result, now_us)

  def step(
        %{phase: :running, quorum: %{lane: :open}, deadline_us: deadline} = state,
        :timeout,
        now_us,
        _now_ms
      )
      when now_us >= deadline,
      do: advance(%{state | now_us: now_us}, now_us)

  # A timeout consumes the timer, early or not; a wait still open asks for it again.
  def step(%{phase: :running, quorum: %{}} = state, :timeout, now_us, _now_ms),
    do: settle_quorum(%{state | now_us: now_us, timer_at: :none}, now_us)

  def step(
        %{phase: :running, hedge_after_us: wait, deadline_us: deadline} = state,
        :timeout,
        now_us,
        _now_ms
      )
      when is_integer(wait) and now_us < deadline,
      do: hedge(state)

  # Without a timer the runner delivers a timeout only at or after the deadline.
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

  # Under quorum a lane answer that recovery may replace keeps its facts for settlement.
  defp record(
         %{quorum: %{}, lane_facts: known} = state,
         id,
         {:missing_block, route, answer, evidence, facts},
         now
       ),
       do:
         record(
           %{state | lane_facts: Map.put(known, id, facts)},
           id,
           {:missing_block, route, answer, evidence},
           now
         )

  defp record(
         %{original: original} = state,
         _id,
         {:missing_block, _, {:success, :null}, _},
         _now_us
       )
       when original != :none,
       do: finish(confirmed(state), original, :winner)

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

  # Under quorum an accepted lane answer goes to settlement before the request finishes.
  defp record(%{quorum: %{}} = state, id, {:ok, _route, facts}, now_us),
    do: conclude(state, answer(id, facts), now_us)

  defp record(%{quorum: %{}} = state, id, {:ok, _route}, now_us),
    do: conclude(state, answer(id, %{}), now_us)

  defp record(state, id, {:ok, _route}, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  # A cancelled attempt is never an answer to compare, so the lane ends as it would alone.
  defp record(%{quorum: %{lane: :open}} = state, id, :cancelled, _now_us),
    do: unanswered(state, {:attempt, id}, :winner)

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

  defp recover(
         %{deadline_us: cutoff, sends: sends, max_sends: cap, kept: kept, hedge: hedge} = state,
         id,
         routes,
         now_us
       ) do
    deadline = cutoff - @recovery_margin_us
    state = %{state | original: {:attempt, id}}

    cond do
      sends >= cap ->
        # After a spent hedge the last send went to a route known to have the block.
        state = if hedge == :spent, do: confirmed(state), else: state
        finish(state, {:attempt, id}, {:recovery_declined, :dispatch_budget_denied})

      deadline - now_us < Budget.minimum_attempt_ms() * 1_000 ->
        finish(state, {:attempt, id}, {:recovery_declined, :deadline_denied})

      true ->
        cancels = :lists.map(fn kept_id -> {:cancel, kept_id, :winner} end, kept)
        state = %{state | deadline_us: deadline, kept: []}
        {state, commands} = advance(%{state | binding: {:next, {:recover, routes}}}, now_us)
        {state, cancels ++ commands}
    end
  end

  # Two routes gave the null. A rate-limited hedge's route may still have the block.
  defp confirmed(%{hedge: :limited} = state), do: state
  defp confirmed(state), do: %{state | hedge: :none}

  # A hedge has less time left than the recovery is given, so the recovery never waits for it.
  defp advance(%{pending: [], side: [{id, :hedge}], original: original} = state, _now_us)
       when original != :none,
       do: {state, [{:recall, id}]}

  defp advance(%{pending: [], side: [{_id, :hedge}]} = state, _now_us), do: {state, []}

  defp advance(%{pending: [], kept: [id]} = state, _now_us),
    do: {%{state | pending: [id], kept: [], binding: :next}, [{:take, id}]}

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

  defp advance(%{pending: [], next_id: 1} = state, now_us),
    do: dispatch(state, :primary, now_us)

  defp advance(%{pending: []} = state, now_us), do: dispatch(state, :retry, now_us)

  defp dispatch(
         %{next_id: id, sends: sends, binding: binding, deadline_us: deadline} = state,
         role,
         now_us
       ) do
    state = %{state | next_id: id + 1, pending: [id], sends: sends + 1, binding: :next}
    {state, hedge_timer(state, now_us) ++ [{:dispatch, id, role, binding, :request, deadline}]}
  end

  # A hedge leaves a send and the time to use it, and only a request still walking takes one.
  defp hedge_timer(
         %{hedge_after_us: wait, original: :none, sends: sends, max_sends: max, deadline_us: at},
         now_us
       )
       when is_integer(wait) and sends + 1 < max and now_us + wait + @hedge_room_us <= at,
       do: [{:timer, now_us + wait}]

  defp hedge_timer(_state, _now_us), do: []

  defp hedge(%{original: :none, pending: [_], sends: sends, max_sends: max} = state)
       when sends + 1 < max do
    %{deadline_us: deadline} = state
    state = %{state | hedge_after_us: :none, hedge: :looked, sends: sends + 1}
    {state, command} = dispatch_side(state, :hedge, :peek, :request, deadline)
    {state, [command]}
  end

  defp hedge(state), do: {state, []}

  # A recalled hedge that had answered replaces the null that was to be recovered.
  defp hedged(%{original: {:attempt, null}} = state, id, {:ok, _route}, _now_us),
    do: finish(%{state | kept: [null]}, {:attempt, id}, :winner)

  defp hedged(state, id, {:ok, _route}, _now_us), do: finish(state, {:attempt, id}, :winner)

  defp hedged(%{pending: pending, sends: sends, original: original} = state, id, result, now_us) do
    state = if released?(result), do: %{state | sends: sends - 1}, else: state
    limited? = match?({:failure, _, :rate_limit, _, _}, result)
    state = if limited?, do: %{state | hedge: :limited}, else: state
    ended = if original == :none, do: Hedge.ended(result), else: :ask_again

    {state, cancels} =
      case ended do
        :keep -> {%{state | kept: [id]}, []}
        {:spent, _} = reason -> {unsteered(%{state | hedge: :spent}), [{:cancel, id, reason}]}
        reason -> {state, [{:cancel, id, reason}]}
      end

    {state, commands} = if pending == [], do: advance(state, now_us), else: {state, []}
    {state, cancels ++ commands}
  end

  # An order made before the walk was left only its named routes would bring the others back.
  defp unsteered(%{binding: {:next, {:fallback, {:steered, _, _}}}} = state),
    do: %{state | binding: {:next, {:fallback, []}}}

  defp unsteered(state), do: state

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
               (cap == nil or (is_integer(old_cap) and cap <= old_cap)) ->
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

  # Under quorum the lane's own end goes to settlement first; the caller leaving ends everything.
  defp finish(%{quorum: %{lane: :open}, now_us: now_us} = state, {:attempt, id} = reply, reason)
       when reason not in [:caller, :revoked] do
    {_cancel, ending} = ending(state, reply, reason)
    facts = Map.get(Map.get(state, :lane_facts), id, %{})
    conclude(state, answer(id, facts), ending, now_us)
  end

  defp finish(%{quorum: %{lane: :open}} = state, reply, reason)
       when reason not in [:caller, :revoked],
       do: unanswered(state, reply, reason)

  # Looking for a hedge, or its rate limit, may have cost the recovery the block.
  defp finish(%{hedge: hedge, original: {:attempt, id} = reply} = state, reply, reason)
       when hedge != :none do
    {cancel, ending} = ending(state, reply, reason)

    {state, commands} =
      close(state, {:local, :upstream_attempts_exhausted}, cancel, ending, :none)

    {state, [{:cancel, id, :winner} | commands]}
  end

  defp finish(state, reply, reason) do
    {cancel, ending} = ending(state, reply, reason)
    close(state, reply, cancel, ending, :none)
  end

  # A lane that ends without an answer to compare goes to settlement with its own reply.
  defp unanswered(%{now_us: now_us, sends: sends} = state, reply, reason) do
    {cancel, ending} = ending(state, reply, reason)
    failed = %{reply: reply, cancel: cancel, ending: ending, sent: sends > 0}
    conclude(state, {:failed, failed}, ending, now_us)
  end

  defp ending(%{method_rejected: rejected}, reply, reason) do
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
  end

  # The only finish. It cancels every other attempt and counts the peer's reservation.
  defp close(state, reply, cancel, ending, verdict) do
    %{sends: sends, reserved: reserved, quorum: quorum} = state
    {state, cancels} = cancel_others(state, cancel)
    outcome = %{v: 1, reply: reply, sends: sends + reserved, ending: ending}
    outcome = if quorum == :none, do: outcome, else: Map.put(outcome, :log_quorum, verdict)

    {%{state | phase: :done}, cancels ++ [{:finish, outcome}]}
  end

  defp cancel_others(%{pending: pending, side: side, kept: kept} = state, reason) do
    ids = pending ++ :lists.map(fn {id, _role} -> id end, side) ++ kept

    {%{state | pending: [], side: [], kept: []},
     :lists.map(fn id -> {:cancel, id, reason} end, ids)}
  end

  defp dispatch_peer(%{deadline_us: deadline, quorum: quorum} = state, commands) do
    state = %{state | reserved: 1, quorum: Quorum.peer(quorum, :pending)}
    {state, peer} = dispatch_side(state, :quorum, :peer, :request, deadline)
    {state, commands ++ [peer]}
  end

  defp dispatch_side(%{next_id: id, side: side} = state, role, binding, wire, deadline) do
    {%{state | next_id: id + 1, side: side ++ [{id, role}]},
     {:dispatch, id, role, binding, wire, deadline}}
  end

  defp side_result(%{side: side, quorum: quorum} = state, id, result, now_us) do
    {:value, {_, role}} = :lists.search(fn {side_id, _role} -> side_id == id end, side)
    side = :lists.filter(fn {side_id, _role} -> side_id != id end, side)
    state = %{state | side: side, now_us: now_us}

    case role do
      :quorum ->
        state = %{state | reserved: if(released?(result), do: 0, else: 1)}
        settle_quorum(%{state | quorum: Quorum.peer(quorum, peer(id, result))}, now_us)

      :evidence ->
        settle_quorum(%{state | quorum: Quorum.proven(quorum, result)}, now_us)
    end
  end

  defp released?({:predispatch, _, _, _}), do: true
  defp released?({:failure, _, _, _, %{budget_effect: :release}}), do: true
  defp released?(_result), do: false

  defp peer(id, {:ok, _route, facts}), do: answer(id, facts)
  defp peer(id, {:ok, _route}), do: answer(id, %{})
  defp peer(_id, {:predispatch, _, reason, _}), do: {:unavailable, {:peer_refused, reason}}
  defp peer(_id, {:failure, _, :log_range_limit, _, _}), do: {:unavailable, :peer_range}
  defp peer(id, {:failure, _, _, _, _}), do: {:failed, id}
  defp peer(_id, _no_answer), do: {:unavailable, :peer_no_answer}

  defp answer(id, facts) do
    blocks =
      case facts do
        %{log_check: {:matched, blocks}} -> blocks
        _unchecked -> :unreadable
      end

    operator =
      case facts do
        %{operator: operator} when operator != nil -> operator
        _unnamed -> :unknown
      end

    {:answer, id, blocks, operator}
  end

  defp conclude(
         %{quorum: quorum, deadline_us: deadline} = state,
         lane,
         ending \\ :winner,
         now_us
       ),
       do:
         settle_quorum(
           %{state | quorum: Quorum.lane(quorum, lane, ending, now_us, deadline)},
           now_us
         )

  defp settle_quorum(%{quorum: quorum, deadline_us: deadline} = state, now_us) do
    {quorum, action} = Quorum.decide(quorum, now_us, deadline)
    act(%{state | quorum: quorum}, action)
  end

  defp act(state, :hold), do: {state, []}
  defp act(%{timer_at: at} = state, {:hold, at}), do: {state, []}
  defp act(state, {:hold, at}), do: {%{state | timer_at: at}, [{:timer, at}]}

  defp act(state, {:prove, blocks, until}) do
    {state, proof} = dispatch_side(state, :evidence, :none, {:log_proof, blocks}, until)
    {state, timer} = act(state, {:hold, until})
    {state, [proof | timer]}
  end

  defp act(state, {:finish, reply, cancel, ending, verdict}),
    do: close(state, reply, cancel, ending, verdict)
end
