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

  A read result can carry a stale rejection, a missing-block answer with recovery
  evidence, or a failure with fallback eligibility and attached evidence.
  A `{:next, action}` binding applies a cursor action before the runner pops the
  next candidate. An empty cursor reports `:passed_over` when it has deferred
  candidates available. The runner retains response bodies by attempt ID.

  A dispatch reserves a send until a predispatch report returns it. The
  finish's send count includes a reservation if cancellation wins the race
  with its gate report.
  """

  alias LassoCore.{Budget, Request.Recovery}

  @recovery_margin_us 25_000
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
          max_sends: non_neg_integer(),
          hedge_after_us: non_neg_integer() | :none,
          settle: :first_accepted
        }

  @spec new(policy(), %{deadline_us: integer()}) :: map()
  def new(
        %{settle: :first_accepted, max_sends: max_sends, hedge_after_us: hedge_after_us},
        %{deadline_us: deadline_us}
      ) do
    %{
      phase: :new,
      deadline_us: deadline_us,
      max_sends: max_sends,
      hedge_after_us: hedge_after_us,
      hedge_at: :none,
      pending: [],
      next_id: 1,
      sends: 0,
      binding: :next,
      original: :none,
      last_failure: :none,
      stop_dispatch: :none,
      blocked: :no_candidate
    }
  end

  @doc "Processes one event using the runner's clocks and returns commands in execution order."
  @spec step(map(), term(), integer(), integer()) :: {map(), list()}
  def step(%{phase: :done} = state, _event, _now_us, _now_ms), do: {state, []}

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

  defp record(state, _id, _role, {:rejected_stale, _, :stop}, _now_us),
    do: finish(state, {:local, :head_policy}, :winner)

  defp record(state, _id, _role, {:rejected_stale, _, :retry}, now_us),
    do: advance(%{state | binding: {:next, :discard_passed_over}}, now_us)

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
      _ -> finish(state, {:attempt, id}, :winner)
    end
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

  defp record(state, id, _role, {:failure, _, _, :terminal, _}, _now_us),
    do: finish(state, {:attempt, id}, :winner)

  defp record(
         state,
         id,
         _role,
         {:failure, _, _, :fallback, %{head_window: {method, heads}}},
         now_us
       ) do
    {order, _decision} = Recovery.steer(method, heads)
    fallback(state, id, order, now_us)
  end

  defp record(state, id, _role, {:failure, _, _, :fallback, _}, now_us),
    do: fallback(state, id, [], now_us)

  defp record(state, id, _role, {kind, _route}, _now_us)
       when kind in [:ok, :app_error],
       do: finish(state, {:attempt, id}, :winner)

  defp record(state, id, _role, {:failure, _route, _category}, now_us),
    do: advance(%{state | last_failure: {:attempt, id}}, now_us)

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

  defp record(%{sends: sends} = state, _id, role, {:predispatch, _, reason, _}, now_us) do
    state = blocked(%{state | sends: sends - 1}, reason)
    state = if role == :hedge, do: %{state | hedge_at: now_us}, else: state
    advance(state, now_us)
  end

  # Handles exactly :no_candidate, :request, :route and :quota; other scopes crash.
  defp blocked(state, :no_candidate), do: %{state | stop_dispatch: {:local, :no_candidate}}
  defp blocked(state, {:request, _} = reason), do: %{state | stop_dispatch: {:local, reason}}

  defp blocked(state, {:route, action}) when action in [:demote, :pass_over, :walk_on],
    do: %{state | binding: {:next, action}}

  defp blocked(state, {scope, _} = reason) when scope in [:route, :quota],
    do: %{state | blocked: reason}

  defp fallback(state, id, order, now_us) do
    state = %{state | last_failure: {:attempt, id}, binding: {:next, {:fallback, order}}}
    advance(state, now_us)
  end

  defp recover(%{deadline_us: cutoff, sends: sends, max_sends: cap} = state, id, routes, now_us) do
    deadline = cutoff - @recovery_margin_us

    if sends < cap and deadline - now_us >= Budget.minimum_attempt_ms() * 1_000 do
      state = %{state | original: {:attempt, id}, deadline_us: deadline}
      advance(%{state | binding: {:next, {:recover, routes}}}, now_us)
    else
      finish(state, {:attempt, id}, :winner)
    end
  end

  defp advance(%{original: original, pending: [], stop_dispatch: {:local, _}} = state, _now_us)
       when original != :none,
       do: finish(state, original, :winner)

  defp advance(%{original: original, deadline_us: deadline} = state, now_us)
       when original != :none and now_us >= deadline,
       do: finish(state, original, :deadline)

  defp advance(%{deadline_us: deadline} = state, now_us) when now_us >= deadline,
    do: finish(state, {:local, :deadline_exhausted}, :deadline)

  defp advance(%{pending: [], stop_dispatch: {:local, _} = stopped} = state, _now_us),
    do: finish(state, terminal_reply(state, stopped), :winner)

  defp advance(%{pending: [], sends: sends, max_sends: sends, blocked: reason} = state, _now_us),
    do: finish(state, terminal_reply(state, {:local, reason}), :winner)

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

  defp dispatch(
         %{next_id: id, pending: pending, sends: sends, deadline_us: deadline, binding: binding} =
           state,
         role,
         now_us
       ) do
    state = %{
      state
      | next_id: id + 1,
        pending: pending ++ [{id, role}],
        sends: sends + 1,
        binding: :next
    }

    {state, [{:dispatch, id, role, binding, :request, deadline} | wake(state, now_us)]}
  end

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

  defp terminal_reply(%{last_failure: :none}, local), do: local
  defp terminal_reply(%{last_failure: failure}, _local), do: failure

  defp finish(%{pending: pending, sends: sends} = state, reply, reason) do
    cancels = :lists.map(fn {id, _role} -> {:cancel, id, reason} end, pending)

    {%{state | phase: :done, pending: []},
     cancels ++ [{:finish, %{v: 1, reply: reply, sends: sends}}]}
  end
end
