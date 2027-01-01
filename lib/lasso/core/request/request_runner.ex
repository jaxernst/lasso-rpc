defmodule Lasso.RPC.RequestRunner do
  @moduledoc false
  require Logger
  require LassoCore.Ending

  alias Lasso.Config.MethodPolicy
  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.RPC.{
    Channel,
    ExecutionEnding,
    LogEvidence,
    LogGap,
    MissingBlock,
    NullRecovery,
    ProviderCapacity,
    ReadStepBack,
    RequestContext,
    RoutingPlan,
    SignedSend,
    StaleHedge
  }

  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Capacity
  alias LassoCore.{Budget, Classify, Ending, Engine, Request}

  # Log evidence verdicts that hold an answer while the request's other candidates are tried. A
  # malformed answer has a row the proof cannot read in blocks it has already proven.
  @held [
    :sources_disagree,
    :transaction_hash_mismatch,
    :malformed_answer
  ]

  # The held verdicts on which two upstreams disagree, so that only evidence from another operator
  # than the alternate's can show it complete.
  @disputed [:sources_disagree, :transaction_hash_mismatch]

  # An answer held because upstreams disagree about a block, the one hold with two sides of
  # evidence.
  @contested {:unverified, :sources_disagree}

  # An answer with no row in a numbered block that evidence, or an alternate, has logs for. Either
  # may be from another branch, so the request ends in the dispute error without another candidate.
  @omitted {:unverified, :omitted}

  # Verdicts on an answer that holds every log the evidence has, so a held answer gives way to it.
  @complete [:matched, {:unverified, :beyond_receipts}, {:unverified, :bloom_only}]

  # Matches that are reported unverified because no other operator named a numbered block or the
  # transactions of the rows, or the answering upstream did not name a block its rows leave out,
  # and are served as matches.
  @unnamed [{:unverified, :own_evidence}, {:unverified, :unnamed}]

  # An answer with rows past its block's last receipt, which the receipts can neither prove nor
  # convict.
  @beyond {:unverified, :beyond_receipts}

  def run(walk) do
    case Shell.prepare(walk) do
      {:continue, walk} ->
        {selected, walk} = Shell.select_channels(walk)
        selected(selected, walk)

      finished ->
        finished
    end
  end

  defp selected({:selected, :some, :ok}, %{source: {_, remaining}, ctx: ctx} = walk) do
    ctx = RequestContext.mark_upstream_start(ctx)

    policy = %{
      max_sends: ctx.request.budget.dispatch_limit,
      hedge_after_us: :none,
      settle: :first_accepted,
      dispatched_error: SignedSend.dispatched_error(ctx)
    }

    engine = Engine.new(policy, %{deadline_us: RequestContext.deadline_us(ctx)})

    state = %{
      walk: %{walk | ctx: ctx},
      engine: engine,
      attempts: %{},
      capacity_adapter: ProviderCapacity.configured(),
      fallback: nil,
      recovery: nil,
      recovery_evidence: nil,
      evidence: nil,
      held_logs: nil,
      bypass?: false,
      hung: []
    }

    result = step(state, {:start, %{}, [], %{}})
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp selected(observation, walk), do: Shell.finish(observation, walk)

  defp step(state, event) do
    now = System.monotonic_time(:microsecond)
    {engine, commands} = Engine.step(state.engine, event, now, div(now, 1_000))
    execute_commands(commands, %{state | engine: engine})
  end

  defp execute_commands([command], state), do: execute(command, state)

  # The owner has already completed the attempt whose result the guard suppressed.
  defp execute_commands([{:cancel, _, _}, {:finish, _} = command], state) do
    execute(command, state)
  end

  defp execute({:dispatch, id, _, {:next, {:recover, routes}} = binding, :request, cap}, state) do
    %{walk: %{ctx: %{request: request} = ctx}} = state
    budget = Budget.cap_deadline(request.budget, cap - ctx.started_at_us)

    state = %{
      request(state, %{request | budget: budget})
      | recovery: {id, :alternate_unavailable},
        recovery_evidence: ctx.log_evidence
    }

    case Shell.recover_missing(routes, state.walk) do
      {:ok, walk} ->
        candidate(skipped(%{state | walk: walk}), id, binding)

      {:refused, refusal, walk} ->
        :ok = LogEvidence.close(state.evidence)
        walk = Shell.effect({:release_answer, :held, :profile_not_found}, walk)
        Shell.finish({:capture_refused, refusal}, walk)

      {:unavailable, walk} ->
        refuse(%{state | walk: walk}, id, binding, :no_candidate)
    end
  end

  defp execute({:dispatch, id, _, {:next, {:fallback, _}} = binding, :request, _}, state),
    do: candidate(action(state, binding), id, binding)

  defp execute({:dispatch, id, _, binding, :request, _}, %{walk: walk} = state) do
    case Shell.caller_and_deadline(walk.ctx, walk.guard) do
      :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
      :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
      :ok -> candidate(action(state, binding), id, binding)
    end
  end

  defp execute({:finish, %{reply: reply, sends: sends, ending: ending}}, %{walk: walk} = state) do
    :ok = LogEvidence.close(state.evidence)
    dispatches = RequestContext.dispatch_count(walk.ctx)

    if dispatches != sends do
      metadata = %{method: walk.ctx.method, engine_sends: sends, ledger_dispatches: dispatches}

      Logger.error(
        "Request runner send count differs from dispatch ledger",
        Map.to_list(metadata)
      )

      :telemetry.execute([:lasso, :rpc, :runner_send_mismatch], %{count: 1}, metadata)
    end

    finish(reply, ending, state)
  end

  defp action(%{walk: walk} = state, {:next, :demote}),
    do: %{state | walk: Shell.effect(:demote, walk)}

  defp action(%{walk: walk} = state, {:next, :pass_over}),
    do: %{state | walk: %{walk | passed_over: walk.passed_over ++ [walk.channel]}}

  defp action(%{walk: walk} = state, {:next, action})
       when action in [:walk_on, :discard_passed_over],
       do: %{state | walk: %{walk | passed_over: []}}

  defp action(%{walk: walk} = state, {:next, :retry_passed_over}),
    do: %{state | bypass?: true, walk: Shell.effect(:retry_passed_over, walk)}

  defp action(%{walk: walk} = state, {:next, {:fallback, {:steered, order, decision}}}) do
    walk = Shell.effect({:steer_missing, order, decision}, walk)
    %{state | walk: %{walk | source: Shell.fallback_source(walk)}}
  end

  defp action(state, _binding), do: state

  # A second question goes only to a provider of the current configuration, so after a reload since
  # the providers for it were found nobody is asked. Missing-block recovery may still run.
  defp candidate(%{held_logs: %{gap: _}, walk: %{source: [_ | _]} = walk} = state, id, binding) do
    if Shell.capture_current?(walk.ctx),
      do: take(state, id, binding),
      else: take(%{state | walk: %{walk | source: [], passed_over: []}}, id, binding)
  end

  defp candidate(state, id, binding), do: take(state, id, binding)

  defp take(%{walk: walk} = state, id, binding) do
    case Shell.take_candidate(walk.source, walk.ctx, walk.guard, walk.passed_over) do
      {%Channel{} = channel, rest, ctx, held} ->
        ctx = if is_nil(state.fallback), do: ctx, else: moved_on(ctx, state)

        state = %{
          state
          | walk: %{
              walk
              | ctx: ctx,
                channel: channel,
                source: rest,
                rest: rest,
                passed_over: held
            },
            fallback: nil
        }

        case Shell.caller_and_deadline(ctx, walk.guard) do
          :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
          :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
          :ok -> gate(state, id, binding)
        end

      {nil, {:capture_refused, refusal}, ctx, _held} ->
        case Shell.caller_and_deadline(ctx, walk.guard) do
          :ok ->
            :ok = LogEvidence.close(state.evidence)
            walk = %{walk | ctx: fallback_noted(ctx, state)}
            {walk, _attempts} = retire_runner_error(walk, state.attempts)
            walk = let_go(%{state | walk: walk}, :profile_not_found)
            Shell.finish({:capture_refused, refusal}, walk)

          closed ->
            refuse(%{state | walk: %{walk | ctx: ctx}}, id, binding, {:request, closed})
        end

      {nil, {:capture_closed, reason}, ctx, _held} ->
        refuse(%{state | walk: %{walk | ctx: ctx}}, id, binding, {:request, reason})

      {nil, rest, ctx, held} ->
        state = %{state | walk: %{walk | ctx: ctx, source: rest, passed_over: held}}
        retry = if held == [], do: nil, else: :passed_over
        refuse(state, id, binding, :no_candidate, retry)
    end
  end

  defp gate(%{walk: %{ctx: ctx, channel: channel, rest: rest}} = state, id, binding) do
    if ctx.opts.provider_override == nil and is_list(rest) and
         Shell.learned_method_refused?(ctx, channel) and
         not Enum.all?(rest, &Shell.learned_method_refused?(ctx, &1)) do
      refuse(state, id, binding, {:route, :demote})
    else
      case Budget.admit_candidate(ctx.request.budget, RequestContext.since_start_us(ctx)) do
        {:ok, budget} -> validate(request(state, %{ctx.request | budget: budget}), id, binding)
        {:error, reason} -> refuse(state, id, binding, {:request, reason})
      end
    end
  end

  defp validate(%{walk: walk} = state, id, binding) do
    case Shell.admit(walk, state.bypass?) do
      {:ok, walk} ->
        reserve(%{state | walk: walk}, id, binding)

      {:rejected, :observed} ->
        refuse(skipped(state), id, binding, {:route, :pass_over})

      {:rejected, :declared} ->
        refuse(skipped(state), id, binding, {:route, :declared})

      {:error, reason} ->
        refuse(skipped(state, breaker_reason(reason)), id, binding, {:route, :walk_on})
    end
  end

  defp breaker_reason(:half_open_busy), do: :circuit_open
  defp breaker_reason(:admission_timeout), do: :breaker_admission_timeout
  defp breaker_reason(:admission_unavailable), do: :breaker_unavailable
  defp breaker_reason(:unidentified), do: nil
  defp breaker_reason(reason), do: reason

  defp reserve(%{walk: %{ctx: ctx} = walk} = state, id, binding) do
    with {:ok, {instance, transport}, now, fallback} <- Shell.reservation(walk),
         {:ok, budget, timeout} <-
           Budget.reserve_dispatch(ctx.request.budget, instance, transport, now, fallback),
         {:ok, lease} <- Shell.dispatch_capacity(state.capacity_adapter, walk) do
      state = request(state, %{ctx.request | budget: budget})
      activate(state, id, binding, Budget.attempt_deadline_us(budget, now, timeout), lease)
    else
      {:error, :chain_identity_rejected = reason} ->
        walk = Shell.effect(:log_identity_rejection, Shell.effect(:abandon_receipt, walk))
        refuse(skipped(%{state | walk: walk}, reason), id, binding, {:route, :walk_on})

      {:deny, _retry, _reason} ->
        walk = Shell.effect(:abandon_receipt, walk)

        refuse(
          skipped(%{state | walk: walk}, :provider_capacity),
          id,
          binding,
          {:route, :walk_on}
        )

      {:error, reason} ->
        state = %{state | walk: Shell.effect(:abandon_receipt, walk)}
        scope = if reason == :duplicate_dispatch, do: {:route, :walk_on}, else: {:request, reason}
        refuse(state, id, binding, scope)
    end
  end

  defp activate(state, id, binding, deadline, lease) do
    case prepare_send(state, deadline, lease) do
      {:ok, prepared} ->
        send_attempt(prepared, id, binding, lease)

      {:error, walk} ->
        refused = release(%{state | walk: Shell.effect(:abandon_receipt, walk)})
        refuse(skipped(refused, :breaker_receipt_stale), id, binding, {:route, :walk_on})
    end
  end

  defp prepare_send(state, deadline, lease) do
    case Shell.activate(deadline, state.walk) do
      {:ok, walk} ->
        {walk, attempts} = retire_runner_error(walk, state.attempts)
        {:ok, %{state | walk: walk, attempts: attempts}}

      {:error, _walk} = refused ->
        ProviderCapacity.release(lease)
        refused
    end
  catch
    kind, reason ->
      ProviderCapacity.release(lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Hold only the retired walk across the send so earlier response bytes can be collected.
  defp dispatch(walk, lease) do
    Shell.send_candidate(walk)
  after
    ProviderCapacity.release(lease)
  end

  defp send_attempt(state, id, binding, lease) do
    %{walk: walk} = state = state |> start_evidence() |> ask_once()
    {observed, report, walk} = dispatch(walk, lease)
    ctx = RequestContext.runner_report(walk.ctx, observed.certainty, report.refused_vendor_groups)

    ctx =
      if SignedSend.possible_broadcast?(ctx, observed, report.details),
        do: RequestContext.runner_broadcast(ctx, observed.identity),
        else: ctx

    credential =
      if match?(Ending.response(kind: :success), observed.ending),
        do: :credential_answered,
        else: :no_credential_answer

    walk = Shell.effect({:commit_attempt, credential}, %{walk | ctx: ctx})

    state =
      if Shell.cut_short?(walk.attempt.outcome.fact, ctx),
        do: state,
        else: note_hang(state, observed.ending)

    {recovery, walk} =
      if MissingBlock.applies?(walk.ctx, walk.attempt.outcome),
        do: Shell.numeric_missing(walk),
        else: {nil, walk}

    result(%{state | walk: walk}, id, binding, observed, Map.put(report, :recovery, recovery))
  end

  # The first logs attempt settles whether the request is checked and at what level.
  defp start_evidence(%{evidence: nil, walk: walk} = state) do
    walk = %{walk | ctx: LogEvidence.decide(walk.ctx)}
    %{state | evidence: LogEvidence.start(nil, walk), walk: walk}
  end

  defp start_evidence(state), do: state

  # A `light` check sends one second question. A candidate refused before its send gives way to the
  # next, and none follows a send. The provider asked comes from a list, which names no candidates.
  defp ask_once(%{held_logs: %{gap: _}} = state) do
    %{walk: walk} = state = last(state)
    put_in(state.walk.ctx, Shell.track_materialized_candidate(walk.ctx, walk.channel))
  end

  defp ask_once(state), do: state

  defp result(%{walk: walk} = state, id, binding, observed, report) do
    route = observed.route

    cond do
      Ending.authoritative_not_dispatched?(observed.ending) and
          not match?(Ending.deadline(), observed.ending) ->
        state = recovered(release(state), :alternate_failed)
        ctx = note_failure(walk.ctx, walk.attempt)
        state = %{state | walk: %{state.walk | ctx: %{ctx | request: state.walk.ctx.request}}}

        case report.refusal do
          {:refused, delay, elapsed} ->
            ctx = RequestContext.runner_refusal(state.walk.ctx, walk.channel, delay, elapsed)

            refuse(
              %{state | walk: %{state.walk | ctx: ctx}},
              id,
              binding,
              {:quota, :upstream_request_budget_exhausted},
              delay
            )

          _ ->
            refuse(state, id, binding, {:route, {:attempt_refused, :unsent}})
        end

      report.disposition in [:retry, :error] ->
        rejected(state, id, observed, report)

      report.disposition == :ok ->
        case verify_logs(state, report) do
          {:contradicted, reason, state} -> contradicted(state, id, observed, reason)
          {:gap, state} -> contradicted(hold(state, id), id, observed, :missing)
          {:ask, gap, others} -> ask(state, id, observed, report, gap, others)
          {:unproven, state} -> unproven(state, id, route, observed)
          {state, report} -> accepted(state, id, route, observed, report)
        end

      true ->
        {attempt, translation} = failure(walk, observed, report.details)
        refused? = history_refusal?(walk.ctx, observed, report.details)

        {state, evidence} =
          if match?(Ending.deadline(dispatch_certainty: :not_dispatched), observed.ending) do
            {release(state), %{budget_effect: :release}}
          else
            state = record_failure(state, observed, attempt, translation)
            failure_evidence(state, observed, refused? and is_nil(state.held_logs))
          end

        ordered = Shell.effect(:order_rest, %{walk | ctx: state.walk.ctx})
        {steer, ordered} = Shell.missing_steer(ordered, attempt.kind, report.recovery, observed)
        walk = if steer == %{}, do: state.walk, else: ordered

        state = %{
          state
          | attempts: Map.put(state.attempts, id, attempt),
            fallback: if(attempt.kind == :fallback, do: id),
            walk: %{walk | source: fallback_source(ordered, refused?), passed_over: []}
        }

        state = alternate_failed(state, attempt)
        evidence = evidence |> Map.merge(translation) |> Map.merge(steer)
        report_failure(state, id, route, attempt, evidence)
    end
  end

  defp accepted(%{walk: walk} = state, id, route, observed, report) do
    state = count_hangs(state)
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, walk.attempt)}

    # A head-policy or alternate answer is held until the caller is known to still be waiting.
    if (walk.ctx.head_policy || state.recovery || state.held_logs) &&
         Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned do
      walk =
        if state.held_logs,
          do: dropped(state.walk, :qualified, :caller_abandoned),
          else: Shell.effect({:release_answer, :qualified, :caller_abandoned}, state.walk)

      step(%{state | walk: walk}, {:abort, :caller_gone})
    else
      result =
        if report.recovery,
          do: {:missing_block, route, report.answer, report.recovery},
          else: {:ok, route}

      step(alternate_null(state, report.answer), {:result, id, result})
    end
  end

  # At `light`, an answer that looks short beside the headers Lasso holds is held while one other
  # provider is asked for the same logs, unless missing-block recovery can ask about the gap already.
  defp verify_logs(%{evidence: :light, held_logs: nil, walk: walk} = state, report) do
    with {:ask, gap} <- LogGap.first(walk),
         [_ | _] = others <- others(state, report, gap) do
      {:ask, gap, others}
    else
      {:serve, finding} ->
        :ok = LogGap.report(finding, walk, nil)
        {put_in(state.walk.ctx.log_evidence, finding), report}
    end
  end

  defp verify_logs(%{evidence: :light, held_logs: held, walk: walk} = state, report) do
    case LogGap.second(held.gap, walk) do
      {:second, finding} ->
        {put_in(state.walk.ctx.log_evidence, finding), %{report | recovery: nil}}

      {:first, finding} ->
        {:contradicted, finding.reason, put_in(state.held_logs.finding, finding)}
    end
  end

  # A logs answer is judged against its block evidence before the request accepts it. A matched
  # answer needs no missing-block recovery; a contradicted one fails over. An answer with no row in
  # a numbered block whose evidence has logs for it ends the request in the dispute error; as an
  # alternate it is only refused. An answer that names other transaction hashes, or with a row the
  # proof cannot read, is held while the request's other candidates are tried, unless it has no row
  # in a numbered block whose evidence has not come. An alternate whose rows name another block at a
  # height where the held answer has none ends the request in the dispute error too, backed or
  # not: those logs may be an abandoned block's. Otherwise the held answer gives way to an
  # alternate that matches the evidence or holds every log it has, or that was not checked, but
  # never to one that repeats a key in a row, or whose transaction hashes had no list to compare,
  # even when its verdict names other rows, unless it backs a disputed block. Once any header in
  # the request has named another block, only evidence from another operator than the alternate's
  # can show it complete. An answer whose blocks upstreams disagree about, and whose contents
  # their receipts prove, is served unverified once another operator backs its blocks, through a
  # header or, as an alternate, through rows that name each of them; otherwise it is held. An
  # answer with rows past the last receipt is held the same way, and gives way only to an
  # alternate that matches the same blocks, whoever supplied their evidence, since it is bound to
  # their hashes; an alternate with such rows too ends the search, and the original is served.
  # During a missing-block recovery, an alternate that contradicts the evidence, or is missing the
  # same logs, gives way to the held original.
  defp verify_logs(
         %{evidence: plan, walk: %{ctx: %{method: "eth_getLogs"}} = walk} = state,
         report
       )
       when plan not in [nil, :off] do
    {finding, plan} = LogEvidence.check(plan, walk)
    state = %{state | evidence: plan, walk: %{walk | ctx: %{walk.ctx | log_evidence: finding}}}

    {disagreed?, trusted?} = trust(finding, plan, state.held_logs)
    backed? = match?(%{backed: true}, plan)
    conflict? = conflict?(state.held_logs, plan)

    serving = if finding.verdict in @unnamed, do: :matched, else: finding.verdict

    case {state.held_logs, state.recovery, serving} do
      {%{}, _, @contested} when conflict? ->
        state = put_in(state.held_logs.finding.verdict, @omitted)
        refused(last(state), @contested)

      {%{finding: %{verdict: @beyond} = held}, _, _} ->
        past(held, serving, finding, state, report)

      {%{}, _recovery, {:unverified, :disabled}} ->
        {state, %{report | recovery: nil}}

      {%{}, _, @contested} when backed? ->
        {state, %{report | recovery: nil}}

      {%{}, _, found} when found in @complete and trusted? ->
        replaced(state, report, disagreed?)

      {%{}, _recovery, verdict} ->
        refused(state, verdict)

      {nil, {_, _}, {:contradicted, _reason}} ->
        {:unproven, state}

      {nil, {_, _}, {:unverified, reason}} when reason in [:omitted | @held] ->
        {:unproven, state}

      {nil, {_, _}, _verdict} ->
        {state, report}

      {nil, nil, {:contradicted, reason}} ->
        {:contradicted, reason, state}

      {nil, nil, :matched} ->
        {state, %{report | recovery: nil}}

      {nil, nil, @contested} when backed? ->
        {state, %{report | recovery: nil}}

      {nil, nil, @omitted} ->
        {:gap, last(state)}

      {nil, nil, {:unverified, reason} = verdict} when reason in @held or verdict == @beyond ->
        {:gap, if(List.keymember?(plan.silent, nil, 1), do: last(state), else: state)}

      {nil, nil, _unverified} ->
        {state, report}
    end
  end

  defp verify_logs(state, report), do: {state, report}

  # The providers that may be asked about a gap, or the first answer's finding when none will be.
  defp others(%{walk: walk} = state, report, %{finding: finding} = gap) do
    if state.recovery || recovers?(walk, report) do
      {:serve, %{finding | reason: :recovery}}
    else
      with [] <- Shell.ready_candidates(walk, gap.until_us, &LogGap.may_answer?(gap, &1)),
           do: {:serve, %{finding | reason: :no_candidate}}
    end
  end

  # Whether missing-block recovery would ask about this answer, unless its pick is known to be
  # unable to take the request now. Its routes come from block heights alone, so one may not serve
  # logs.
  defp recovers?(walk, report) do
    case Request.Recovery.assess_answer(report.answer, report.recovery) do
      {:recover, _height, routes} -> not Shell.recovery_blocked?(routes, walk)
      _stands -> false
    end
  end

  # Whether any header disagreed in the request, and whether a complete finding may then replace
  # the held answer: on another operator's evidence, or whenever nothing disagreed, and never with
  # a repeated key or transaction hashes that had no list to compare.
  defp trust(finding, plan, held) do
    disagreed? =
      match?(%{finding: %{verdict: {:unverified, reason}}} when reason in @disputed, held) or
        match?(%{disagreed: true}, plan)

    unproven? = match?(%{unproven_rows?: true}, plan)
    {disagreed?, not unproven? and (finding.basis == :independent or not disagreed?)}
  end

  # Whether the checked answer has a row in a numbered block where the held one has none.
  defp conflict?(%{silent: silent}, %{silent: checked}),
    do: Enum.any?(silent, fn {selector, _hash} -> not List.keymember?(checked, selector, 0) end)

  defp conflict?(_held, _plan), do: false

  # No candidate is left, so the walk ends with the held original.
  defp last(state), do: put_in(state.walk.rest, [])

  # An alternate that replaces an answer upstreams disagree about, or that is served while any
  # header in the request named another block, settles nothing about which block is on the chain,
  # so it is served unverified.
  defp replaced(
         %{walk: %{ctx: %{log_evidence: %{verdict: :matched} = finding}}} = state,
         report,
         true
       ),
       do:
         {put_in(state.walk.ctx.log_evidence, %{finding | verdict: @contested}),
          %{report | recovery: nil}}

  defp replaced(state, report, _disagreed?), do: {state, %{report | recovery: nil}}

  defp refused(state, :matched), do: {:contradicted, :sources_disagree, state}
  defp refused(state, {_tag, reason}), do: {:contradicted, reason, state}

  # A match on the held answer's blocks lacks its rows past their last receipt, which may be logs
  # the chain keeps outside its receipts, so it is served unverified.
  defp past(%{blocks: blocks}, :matched, %{blocks: blocks} = finding, state, report) do
    state = put_in(state.walk.ctx.log_evidence, %{finding | verdict: @beyond})
    {state, %{report | recovery: nil}}
  end

  defp past(_held, @beyond, _finding, state, _report),
    do: {:contradicted, :beyond_receipts, last(state)}

  defp past(_held, :matched, _finding, state, _report),
    do: {:contradicted, :sources_disagree, state}

  defp past(_held, {_tag, reason}, _finding, state, _report), do: {:contradicted, reason, state}

  # The original answer stays unreleased, with its finding, until an alternate replaces it or
  # the request ends and serves it.
  defp hold(%{walk: walk} = state, id) do
    held = %{
      id: id,
      attempt: walk.attempt,
      finding: walk.ctx.log_evidence,
      silent: state.evidence.silent
    }

    %{state | held_logs: held}
  end

  # The answer waits, unreleased, for one other provider's, within the wait a check may add. The
  # question is a check of this answer, so like an evidence read it needs a closed circuit and
  # reports nothing to it: the short wait may end a send the provider would have answered.
  defp ask(%{walk: %{ctx: ctx} = walk} = state, id, observed, report, gap, others) do
    unasked = {state, observed, report}
    held = %{id: id, attempt: walk.attempt, finding: gap.finding, gap: gap, unasked: unasked}
    budget = Budget.cap_deadline(ctx.request.budget, gap.until_us - ctx.started_at_us)
    opts = %{ctx.opts | observation_activity: :log_evidence}
    ctx = %{ctx | opts: opts, request: %{ctx.request | budget: budget}}
    state = %{state | held_logs: held, walk: %{walk | ctx: ctx, rest: others}}
    contradicted(state, id, observed, gap.finding.reason)
  end

  # The alternate is released and the engine restores the held original, as for a null one.
  defp unproven(state, id, route, observed) do
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, state.walk.attempt)}
    walk = dropped(state.walk, :qualified, :log_recovery_unproven)
    state = recovered(%{state | walk: walk}, :alternate_unproven)
    step(state, {:result, id, {:missing_block, route, {:success, :null}, :none}})
  end

  # A contradicted answer is released and retried like a typed head-policy rejection, so it keeps
  # the request's pins, deadline and send budget, and exhaustion answers with its error. A held
  # original is retried the same way but kept, and counts as an answered attempt, as does a second
  # answer `light` passes over, which nothing shows wrong.
  defp contradicted(state, id, observed, reason) do
    held? = match?(%{id: ^id}, state.held_logs)

    walk =
      if held?,
        do: state.walk,
        else: dropped(state.walk, :attempt, :log_evidence_contradicted)

    error = LogEvidence.contradiction_error(walk.channel, reason)
    attempt = %{walk.attempt | outcome: %{walk.attempt.outcome | result: nil}}
    attempt = Map.merge(attempt, %{error: error, kind: :head_rejected})
    ctx = %{walk.ctx | last_attempt_error: %{error | transport: walk.attempt.channel.transport}}

    # A left-out block and a passed over second answer end the request, so no retry follows.
    passed_over? = state.evidence == :light and not held?
    omitted? = match?(%{finding: %{verdict: @omitted}}, state.held_logs)
    retry = if omitted? or passed_over?, do: 0, else: 1
    ctx = %{ctx | request: %{ctx.request | retries: ctx.request.retries + retry}}
    walk = %{walk | ctx: ctx, source: walk.rest, passed_over: []}
    state = %{state | walk: walk, attempts: Map.put(state.attempts, id, attempt)}

    summary =
      if held? or passed_over?,
        do: %{outcome: :success, category: nil, code: nil},
        else: %{
          outcome: :error,
          category: :provider_error,
          code: -32_000,
          exhaustion_category: :provider_error
        }

    step(
      record(state, observed, summary),
      {:result, id, {:rejected_stale, observed.route, {:typed, :retry}}}
    )
  end

  # An answer the caller doesn't get is released and its time counted. Serving one counts its own.
  defp dropped(walk, kind, reason) do
    walk = Shell.effect({:release_answer, kind, reason}, walk)
    Shell.effect(:note_alternate_latency, walk)
  end

  # Drops a held logs answer when the caller gets something else.
  defp let_go(%{held_logs: %{attempt: original}, walk: walk}, reason),
    do: %{dropped(%{walk | attempt: original}, :qualified, reason) | attempt: walk.attempt}

  defp let_go(%{walk: walk}, _reason), do: walk

  # A stale head retries with its typed error held for exhaustion; a publication refusal stops.
  defp rejected(state, id, observed, report) do
    walk = Shell.effect({:release_answer, :attempt, :head_policy_rejected}, state.walk)
    {_, error} = walk.attempt.decision
    attempt = %{walk.attempt | outcome: %{walk.attempt.outcome | result: nil}}
    attempt = Map.merge(attempt, %{error: error, kind: :head_rejected})

    {walk, disposition, summary} =
      if report.disposition == :retry do
        ctx = policy_rejected(walk)
        ctx = %{ctx | request: %{ctx.request | retries: ctx.request.retries + 1}}
        {category, code} = Request.attempt_error_summary(report.rejection)

        {%{walk | ctx: ctx, source: walk.rest, passed_over: []}, :retry,
         %{outcome: :error, category: category, code: code, exhaustion_category: category}}
      else
        {walk, :stop, %{outcome: :success, category: nil, code: nil}}
      end

    state = %{state | walk: walk, attempts: Map.put(state.attempts, id, attempt)}

    step(
      record(state, observed, summary),
      {:result, id, {:rejected_stale, observed.route, {:typed, disposition}}}
    )
  end

  defp policy_rejected(%{attempt: %{channel: channel} = attempt, ctx: ctx}) do
    %{outcome: %{fact: fact}, decision: {:retry, error}} = attempt
    latency_ms = fact |> ExecutionEnding.from_fact() |> Ending.latency_ms()
    error = JError.from(error, provider_id: channel.provider_id, transport: channel.transport)
    %{RequestContext.add_upstream_latency(ctx, latency_ms) | last_attempt_error: error}
  end

  defp failure(%{attempt: attempt} = walk, observed, details) do
    indeterminate? = SignedSend.indeterminate?(walk.ctx, observed, details)

    {attempt, error, kind, evidence} =
      case Shell.translate_failure(walk, indeterminate?, details) do
        {:indeterminate_send, error} ->
          {attempt, error, :terminal, %{}}

        {:ok, :local, error} ->
          {attempt, error, :terminal, %{}}

        {:ok, :upstream, %{data: advice} = error} ->
          {attempt, error, :fallback, %{range_cap: Map.get(advice, :max_block_range)}}

        {:capability_refusal, error} ->
          attempt = %{
            attempt
            | outcome: %{attempt.outcome | result: {:error, error}},
              translation: {:capability_refusal, error}
          }

          {attempt, error, :fallback, %{}}

        {:not_range_limit, error} ->
          {attempt, error, failure_kind(walk.ctx, observed), %{}}
      end

    {Map.merge(attempt, %{error: error, kind: kind}), evidence}
  end

  defp history_refusal?(
         %{request: %{budget: %{execution_safety: :replay_safe}}} = ctx,
         %{ending: Ending.response(kind: :application_error)},
         %{} = details
       ) do
    exact? = Classify.exact_history_refusal?(details)
    (exact? or broad_history?(ctx.method, details)) and Shell.prunable_history_read?(ctx, exact?)
  end

  defp history_refusal?(_ctx, _observed, _details), do: false

  # Logs reads accept only exact client refusals; broad wording would free range limits.
  defp broad_history?("eth_getLogs", _details), do: false
  defp broad_history?(_method, details), do: Classify.constraint_kind(details) == :archival

  defp fallback_source(walk, true), do: Shell.history_fallback_source(walk)
  defp fallback_source(walk, false), do: Shell.fallback_source(walk)

  # A history refusal spends no send, unless a logs answer is already held for the caller.
  defp failure_evidence(state, _observed, true), do: excluded(state)

  defp failure_evidence(%{walk: %{ctx: ctx}} = state, %{ending: ending}, false) do
    if SignedSend.refused?(ctx, ending), do: excluded(state), else: {state, %{}}
  end

  defp excluded(%{walk: %{ctx: %{request: request}}} = state),
    do:
      {request(state, %{request | budget: Budget.exclude_refused_dispatch(request.budget)}),
       %{budget_effect: :exclude}}

  defp failure_kind(ctx, observed) do
    cond do
      RequestContext.classified_by(ctx) == :default and
          match?(
            Ending.response(kind: :application_error, error_code: {:some, -32_601}),
            observed.ending
          ) ->
        :guarded

      observed.fallback_eligible ->
        :fallback

      true ->
        :terminal
    end
  end

  defp report_failure(%{walk: walk} = state, id, route, %{kind: :guarded} = attempt, evidence) do
    ctx =
      walk.ctx
      |> note_failure(attempt)
      |> RequestContext.set_executed_channel(attempt.channel)

    {ctx, openness} = Shell.error_openness(attempt.error, ctx, walk.guard)
    state = %{state | walk: %{walk | ctx: ctx}}

    event =
      case openness do
        :render -> {:result, id, {:failure, route, attempt.error.category, :terminal, evidence}}
        {:close, :caller_abandoned} -> {:abort, :caller_gone}
        {:close, :deadline_exhausted} -> :timeout
      end

    step(state, event)
  end

  defp report_failure(state, id, route, attempt, evidence),
    do:
      step(
        state,
        {:result, id, {:failure, route, attempt.error.category, attempt.kind, evidence}}
      )

  defp record_failure(state, observed, attempt, translation) do
    {category, code} =
      case attempt.translation do
        {:capability_refusal, error} -> {error.category, error.code}
        _ -> Request.attempt_error_summary(observed.error)
      end

    record(state, observed, %{
      outcome: :error,
      category: category,
      code: code,
      exhaustion_category:
        if(Map.has_key?(translation, :range_cap), do: :log_range_limit, else: category)
    })
  end

  # On client reads routed by priority, where the profile tries hung providers last, any answer
  # shows the route isn't hung on the method. A timeout suggests it is, unless the attempt got
  # less than half the method's time: a slow answer needs longer than the little a late try is
  # left.
  defp note_hang(
         %{walk: %{ctx: %{opts: %{strategy: :priority, request_origin: :client}} = ctx} = walk} =
           state,
         ending
       ) do
    route = {walk.channel.instance_id, walk.channel.transport}

    cond do
      not hung_last?(ctx) or RequestContext.execution_safety(ctx) != :replay_safe ->
        state

      match?(Ending.response(), ending) ->
        ReadStepBack.answered(route, ctx.method)
        state

      match?(Ending.deadline(dispatch_certainty: :dispatched), ending) and
          Ending.latency_ms(ending) * 2 >=
            MethodPolicy.timeout_for(ctx.method, ctx.opts.profile, ctx.chain_id) ->
        began = ReadStepBack.now() - trunc(Ending.latency_ms(ending))
        %{state | hung: [{route, began} | state.hung]}

      true ->
        state
    end
  end

  defp note_hang(state, _ending), do: state

  defp hung_last?(%{routing_capture: {:ok, _snapshot, %RoutingPlan{} = plan}}),
    do: plan.try_hung_providers_last

  defp hung_last?(_ctx), do: false

  # Hangs count once per read, when another route returns a result for it.
  defp count_hangs(%{walk: %{ctx: ctx}, hung: hung} = state) do
    Enum.each(hung, fn {route, began} -> ReadStepBack.hung(route, ctx.method, began) end)
    %{state | hung: []}
  end

  defp record(%{walk: walk} = state, observed, attempt),
    do: %{state | walk: %{walk | ctx: RequestContext.runner_attempt(walk.ctx, observed, attempt)}}

  defp moved_on(ctx, state) do
    ctx = fallback_noted(ctx, state)
    %{ctx | request: %{ctx.request | retries: ctx.request.retries + 1}}
  end

  # The last provider's failure is noted once the request moves on from it or ends.
  defp fallback_noted(ctx, %{fallback: nil}), do: ctx

  defp fallback_noted(ctx, %{fallback: id, attempts: attempts}),
    do: note_failure(ctx, Map.fetch!(attempts, id))

  defp note_failure(ctx, attempt), do: Shell.note_failure(ctx, attempt)

  defp skipped(%{walk: %{ctx: %{request: request}}} = state, reason \\ nil),
    do:
      request(state, %{
        request
        | retries: request.retries + 1,
          terminal_reason: reason || request.terminal_reason
      })

  defp release(%{walk: %{ctx: %{request: request}, channel: channel}} = state),
    do:
      request(state, %{
        request
        | budget: Budget.release_dispatch(request.budget, channel.instance_id, channel.transport)
      })

  defp request(%{walk: %{ctx: ctx} = walk} = state, request),
    do: %{state | walk: %{walk | ctx: %{ctx | request: request}}}

  defp refuse(state, id, binding, reason, retry \\ nil) do
    state =
      case reason do
        {:request, :caller_abandoned} -> recovered(state, :caller_gone)
        {:request, _} -> recovered(state, :alternate_failed)
        _ -> state
      end

    step(state, {:result, id, {:predispatch, binding, reason, retry}})
  end

  # The alternate's outcome names the decision that restores the held null.
  defp recovered(%{recovery: {id, _}} = state, decision), do: %{state | recovery: {id, decision}}
  defp recovered(state, _decision), do: state

  defp alternate_null(%{recovery: {_, _}, walk: walk} = state, {:success, :null}) do
    walk = dropped(walk, :qualified, :null_recovery_alternate_null)
    recovered(%{state | walk: walk}, :alternate_null)
  end

  defp alternate_null(state, _answer), do: state

  defp alternate_failed(%{recovery: {_, _}, walk: walk} = state, attempt),
    do:
      recovered(
        %{state | walk: %{walk | ctx: note_failure(walk.ctx, attempt)}},
        :alternate_failed
      )

  # A final error ends the request with the held logs answer, so nothing later notes it.
  defp alternate_failed(%{held_logs: %{}, walk: walk} = state, %{kind: :terminal} = attempt),
    do: %{state | walk: %{walk | ctx: note_failure(walk.ctx, attempt)}}

  defp alternate_failed(state, _attempt), do: state

  # A held logs answer is released when an alternate that matched the evidence, or that `light`
  # chose, replaces it. However else the request ends, a live caller gets it unverified, or, under
  # `full`, the dispute error when upstreams still disagree about its block.
  defp finish({:attempt, id}, ending, %{held_logs: %{}} = state) do
    :ok = report_question(state, state.walk.ctx.log_evidence)
    state = %{state | held_logs: nil, walk: let_go(state, :log_gap_replaced)}
    finish({:attempt, id}, ending, state)
  end

  defp finish(reply, ending, %{held_logs: %{gap: gap, id: id} = held, walk: walk} = state) do
    %{attempt: original, finding: finding, unasked: {first, observed, report}} = held

    asked? =
      RequestContext.dispatch_count(walk.ctx) > RequestContext.dispatch_count(first.walk.ctx)

    finding = if asked?, do: finding, else: %{finding | reason: :no_candidate}
    :ok = LogGap.report(finding, first.walk, if(asked?, do: gap.asked_us))

    if asked? or reply == {:stopped, :caller_gone} or caller_gone?(walk) do
      # The request ends as the first answer's, whatever became of the question.
      ctx =
        RequestContext.record_terminal_attempt(walk.ctx, original.channel, original.outcome.fact)

      held = %{id: id, attempt: original, finding: finding}
      finish(reply, ending, %{state | held_logs: held, walk: %{walk | ctx: ctx}})
    else
      # Nobody was sent the question, so the first answer goes on as if none could be asked, and
      # missing-block recovery may still run. A refused attempt keeps the id it was reported under.
      first = put_in(first.walk.ctx.log_evidence, finding)
      admitted = RequestContext.candidate_admission_count(walk.ctx)
      first = put_in(first.walk.ctx.request.budget.candidate_admission_count, admitted)
      accepted(first, id, observed.route, observed, report)
    end
  end

  defp finish(reply, _ending, %{held_logs: %{attempt: original, finding: finding}} = state) do
    ctx = fallback_noted(state.walk.ctx, state)
    walk = %{state.walk | attempt: original, ctx: %{ctx | log_evidence: finding}}
    walk = Shell.effect({:retire_error, :log_alternate_discarded}, walk)

    cond do
      reply == {:stopped, :caller_gone} or caller_gone?(walk) ->
        walk = dropped(walk, :qualified, :caller_abandoned)
        Shell.finish({:stop, :caller_abandoned}, walk)

      LassoCore.LogEvidence.held(finding, LassoCore.LogEvidence.on_dispute()) == :error ->
        disputed(reply, walk)

      true ->
        # The request ends as the held answer's attempt, not its alternate's.
        %{channel: channel, outcome: %{fact: fact}} = original
        ctx = RequestContext.record_terminal_attempt(walk.ctx, channel, fact)
        Shell.finish(:serve_success, %{walk | ctx: ctx})
    end
  end

  defp finish({:attempt, id}, _, %{recovery: {id, _}, walk: walk, attempts: attempts}) do
    walk = Shell.effect({:release_answer, :held, :null_recovery_replaced}, walk)
    Shell.finish(:alternate_replaced, %{walk | attempt: Map.fetch!(attempts, id)})
  end

  # The original is served with its own log evidence finding, not an alternate's.
  defp finish({:attempt, _}, _, %{recovery: {_, decision}, walk: walk} = state),
    do: restore(decision, put_in(walk.ctx.log_evidence, state.recovery_evidence))

  defp finish({:stopped, :caller_gone}, _, %{recovery: {_, _}, walk: walk}),
    do: restore(:caller_gone, walk)

  defp finish(reply, ending, %{recovery: {_, _}, walk: walk} = state) do
    walk = Shell.effect({:release_answer, :held, :null_recovery_discarded}, walk)
    finish(reply, ending, %{state | recovery: nil, walk: walk})
  end

  defp finish({:attempt, id}, {:recovery_declined, reason}, %{walk: walk, attempts: attempts}),
    do: decline(reason, %{walk | attempt: Map.fetch!(attempts, id)})

  defp finish({:attempt, id}, _, %{walk: walk, attempts: attempts}),
    do: Shell.finish(:serve_success, %{walk | attempt: Map.fetch!(attempts, id)})

  defp finish({:held, id, retry}, ending, %{walk: walk, attempts: attempts, fallback: fallback}) do
    ctx =
      if fallback && fallback != id,
        do: note_failure(walk.ctx, Map.fetch!(attempts, fallback)),
        else: walk.ctx

    attempt = Map.fetch!(attempts, id)
    last? = id == Enum.max(Map.keys(attempts))
    {ending, ctx} = cap_ending(attempt, ending, last?, %{walk | ctx: ctx})
    finish_held(attempt, retry, ending, ctx, fallback == id)
  end

  defp finish({:stopped, :caller_gone}, _, %{walk: walk}),
    do: Shell.finish({:stop, :caller_abandoned}, walk)

  defp finish({:local, reason}, _, %{walk: walk} = state) do
    ctx = fallback_noted(walk.ctx, state)
    walk = %{walk | ctx: ctx}

    case reason do
      {:request, :caller_abandoned} ->
        Shell.finish({:stop, :caller_abandoned}, walk)

      {:request, reason} ->
        bounded(reason, ctx)

      reason when reason in [:deadline_exhausted, :dispatch_budget_exhausted] ->
        bounded(reason, ctx)

      {:upstream_request_budget_exhausted, at} ->
        %{ctx: ctx} = Shell.effect(:log_exhaustion, walk)
        ctx = RequestContext.put_terminal_reason(ctx, :upstream_request_budget_exhausted)
        retry_in = div(at - System.monotonic_time(:microsecond), 1_000)
        Shell.finish({:render, {:budget_retry_in, retry_in}}, %{ctx: ctx})

      reason when reason in [:admission_unavailable, :upstream_attempts_exhausted] ->
        %{ctx: ctx} = Shell.effect(:log_exhaustion, walk)
        cause = RequestContext.terminal_reason(ctx) || :providers_exhausted
        ctx = RequestContext.put_terminal_reason(ctx, cause)
        Shell.finish({:render, {:no_upstream_completed, reason}}, %{ctx: ctx})
    end
  end

  defp finish_held(
         %{kind: :fallback, error: %{category: :log_range_limit}} = attempt,
         :as_is,
         ending,
         ctx,
         fallback?
       )
       when ending != :winner do
    ctx = if fallback?, do: note_failure(ctx, attempt), else: ctx

    {reason, fact} =
      case ending do
        :fallback_exhausted -> {:providers_exhausted, served_fact(ctx)}
        :no_candidate -> {:providers_exhausted, nil}
        :deadline -> {:deadline_exhausted, nil}
        {:request, reason} -> {reason, nil}
        reason -> {reason, nil}
      end

    ctx =
      ctx
      |> RequestContext.put_terminal_reason(reason)
      |> RequestContext.set_executed_channel(attempt.channel)
      |> RequestContext.record_public_response_attempt(fact)

    Shell.finish({:render, attempt.error}, %{ctx: ctx})
  end

  defp finish_held(%{kind: :head_rejected, error: error}, retry, ending, ctx, _) do
    ctx =
      case ending do
        :winner ->
          ctx

        :dispatch_budget_exhausted ->
          RequestContext.put_terminal_reason(ctx, ending)

        _exhausted ->
          %{ctx: ctx} = Shell.effect(:log_exhaustion, %{ctx: ctx})
          cause = RequestContext.terminal_reason(ctx) || :providers_exhausted
          RequestContext.put_terminal_reason(ctx, cause)
      end

    Shell.finish({:return_local_error, retry}, %{ctx: ctx, local: error})
  end

  defp finish_held(%{kind: :guarded} = attempt, :as_is, :winner, ctx, false) do
    ctx = RequestContext.record_public_response_attempt(ctx, attempt.outcome.fact)
    Shell.finish({:render, attempt.error}, %{ctx: ctx})
  end

  # A walk every upstream rejected answers with the last rejection as the public response.
  defp finish_held(attempt, retry, :method_rejected, ctx, fallback?) do
    {:error, error, ctx} = finish_held(attempt, retry, :dispatch_budget_exhausted, ctx, fallback?)
    {:error, error, RequestContext.adopt_terminal_response(ctx)}
  end

  defp finish_held(attempt, retry, ending, ctx, fallback?) do
    ctx = if fallback? or ending == :winner, do: note_failure(ctx, attempt), else: ctx

    ctx =
      if ending == :dispatch_budget_exhausted,
        do: RequestContext.put_terminal_reason(ctx, ending),
        else: ctx

    fallback? = fallback? and ending != :dispatch_budget_exhausted
    Shell.finish({:held, attempt, retry, fallback?}, %{ctx: ctx})
  end

  # Counts the question whose answer is served.
  defp report_question(%{held_logs: %{gap: gap, attempt: first}, walk: walk}, finding),
    do: LogGap.report(finding, %{walk | channel: first.channel}, gap.asked_us)

  defp report_question(_state, _finding), do: :ok

  defp disputed(reply, walk) do
    walk = dropped(walk, :qualified, :log_dispute)
    %{ctx: ctx} = Shell.effect(:log_exhaustion, walk)
    cause = RequestContext.terminal_reason(ctx) || :providers_exhausted
    ctx = RequestContext.put_terminal_reason(ctx, cause)
    ctx = %{ctx | log_evidence: Map.put(ctx.log_evidence, :dispute, true)}

    retry =
      case reply do
        {:held, _id, retry} -> retry
        _other -> :as_is
      end

    :ok = LogEvidence.disputed(walk.attempt.channel, ctx.chain_id)
    error = LogEvidence.dispute_error(walk.attempt.channel)
    Shell.finish({:return_local_error, retry}, %{ctx: ctx, local: error})
  end

  # The held original is served after its alternate, unless the caller has left.
  defp restore(:caller_gone, walk), do: abandon(walk)

  defp restore(decision, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, decision)
    walk = Shell.effect({:retire_error, :null_recovery_discarded}, walk)
    if caller_gone?(walk), do: abandon(walk), else: Shell.finish(:serve_original, walk)
  end

  # A declined recovery is written first, then the answer is served only if its caller outlived the write.
  defp decline(decision, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, decision)

    if caller_gone?(walk) do
      walk = Shell.effect({:release_answer, :qualified, :caller_abandoned}, walk)
      Shell.finish({:stop, :caller_abandoned}, walk)
    else
      Shell.finish(:serve_success, walk)
    end
  end

  defp caller_gone?(walk),
    do: Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned

  defp abandon(walk) do
    walk = Shell.effect({:release_answer, :held, :caller_abandoned}, walk)
    Shell.finish({:stop, :caller_abandoned}, walk)
  end

  # A stale last send at the cap ends as candidate exhaustion when its retry would pop nothing.
  defp cap_ending(%{kind: :head_rejected}, :dispatch_budget_exhausted = ending, true, walk) do
    case Shell.take_candidate(walk.source, walk.ctx, walk.guard, walk.passed_over) do
      {nil, _, ctx, _held} -> {:no_candidate, ctx}
      _candidate -> {ending, walk.ctx}
    end
  end

  defp cap_ending(_attempt, ending, _last?, walk), do: {ending, walk.ctx}

  # A mixed method-not-found ends as candidate exhaustion, with no upstream response served.
  defp served_fact(ctx) do
    case List.last(RequestContext.attempted_channels(ctx)) do
      %{category: :method_not_found} -> nil
      _ -> ctx.terminal_attempt_fact
    end
  end

  defp bounded(reason, ctx) do
    ctx = RequestContext.put_terminal_reason(ctx, reason)
    Shell.finish({:render, {:bounded, reason}}, %{ctx: ctx})
  end

  # Once a retry starts, the error it supersedes and the attempts holding its capacity let go of
  # that capacity.
  defp retire_runner_error(
         %{ctx: %{last_attempt_error: %JError{capacity_lease: lease}}} = walk,
         attempts
       )
       when not is_nil(lease) do
    attempts =
      Map.new(attempts, fn
        {id, %{error: %JError{} = error, outcome: outcome} = attempt} = entry ->
          if Capacity.lease(outcome) == lease,
            do:
              {id,
               %{
                 attempt
                 | error: %{error | capacity_lease: nil, raw_response: nil},
                   outcome: %{outcome | result: nil}
               }},
            else: entry

        other ->
          other
      end)

    {Shell.effect({:retire_error, :retry_started}, walk), attempts}
  end

  defp retire_runner_error(walk, attempts), do: {walk, attempts}
end
