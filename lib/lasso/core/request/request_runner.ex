defmodule Lasso.RPC.RequestRunner do
  @moduledoc false
  require Logger
  require LassoCore.Ending

  alias Lasso.Core.Request.RequestOwner
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Observability.Tracing

  alias Lasso.RPC.{
    Channel,
    ExecutionEnding,
    HedgePolicy,
    LogEvidence,
    MissingBlock,
    NullRecovery,
    ProviderCapacity,
    RequestContext,
    SignedSend,
    StaleHedge
  }

  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Capacity
  alias LassoCore.{Budget, Classify, Ending, Engine, Request}
  alias LassoCore.Request.Recovery

  # What the walk holds for its current attempt, and the parts of its context that go with it.
  # The rest of a walk belongs to the request, whichever attempt it is on.
  @attempt [:channel, :receipt, :identity, :attempt_deadline_us, :attempt]
  @attempt_ctx [:prepared_request, :head_policy, :selected_provider, :circuit_breaker_state]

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

  # Matches that are reported unverified because no other operator named a numbered block, or the
  # answering upstream did not name one its rows leave out, and are served as matches.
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
      hedge_after_us: HedgePolicy.after_us(ctx),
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
      # A request that may have a second attempt out waits for its attempts here: `trap` is then
      # the caller's exit flag, `lane` the walk while a second attempt is being prepared, `peeked`
      # the ended second attempts, and `covered` the time its attempts have accounted for.
      trap: nil,
      timer: :infinity,
      running: %{},
      peeked: %{},
      lane: nil,
      covered: nil
    }

    start = {:start, %{}, [], %{}}

    result =
      if policy.hedge_after_us == :none,
        do: step(state, start),
        else: RequestOwner.trapping(&step(%{state | trap: &1}, start))

    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp selected(observation, walk), do: Shell.finish(observation, walk)

  defp step(state, event) do
    now = System.monotonic_time(:microsecond)
    {engine, commands} = Engine.step(state.engine, event, now, div(now, 1_000))
    execute_commands(commands, %{state | engine: engine})
  end

  defp execute_commands([], state), do: wait(state)

  defp execute_commands([{:timer, at_us} | rest], state),
    do: execute_commands(rest, %{state | timer: at_us})

  defp execute_commands([{:cancel, id, reason} | rest], state),
    do: execute_commands(rest, cancel(state, id, reason))

  defp execute_commands([command], state), do: execute(command, state)

  # Waits for the attempts that are out, or for the Engine's timer.
  defp wait(%{walk: walk} = state) do
    if caller_gone?(walk) do
      step(state, {:abort, :caller_gone})
    else
      case RequestOwner.await(owners(state), state.timer) do
        :wake ->
          step(%{state | timer: :infinity}, :timeout)

        {id, outcome} ->
          {attempt, running} = Map.pop!(state.running, id)
          ended(%{state | running: running}, id, attempt, outcome)
      end
    end
  end

  defp owners(%{running: running}),
    do: Map.new(running, fn {id, %{owner: owner}} -> {id, owner} end)

  defp execute({:dispatch, id, _, {:next, {:recover, routes}} = binding, :request, cap}, state) do
    %{walk: %{ctx: %{request: request} = ctx}} = state
    budget = Budget.cap_deadline(request.budget, cap - ctx.started_at_us)

    %{walk: walk} =
      state = %{
        request(state, %{request | budget: budget})
        | recovery: {id, :alternate_unavailable},
          recovery_evidence: ctx.log_evidence
      }

    case Shell.recover_missing(routes, walk) do
      {:ok, walk} ->
        candidate(skipped(%{state | walk: walk}), id, binding)

      {:refused, refusal, walk} ->
        :ok = LogEvidence.close(state.evidence)
        walk = Shell.effect({:release_answer, :held, :profile_not_found}, walk)
        Shell.finish({:capture_refused, refusal}, walk)

      {:unavailable, %{ctx: ctx}} ->
        refuse(%{state | walk: %{walk | ctx: ctx}}, id, binding, :no_candidate)
    end
  end

  defp execute({:dispatch, id, _, {:next, {:fallback, _}} = binding, :request, _}, state),
    do: candidate(action(state, binding), id, binding)

  defp execute({:dispatch, id, _, :peek, :request, _}, %{walk: walk} = state) do
    case Shell.peek_candidate(walk) do
      {:ok, channel} ->
        gate(%{state | walk: %{walk | channel: channel}, lane: walk}, id, :peek)

      :none ->
        step(state, {:result, id, {:predispatch, :peek, :no_candidate, nil}})
    end
  end

  # The ended second attempt becomes the walk's own, and is reported in full.
  defp execute({:take, id}, state) do
    {{observed, report, walk}, peeked} = Map.pop!(state.peeked, id)
    state = superseded(%{state | peeked: peeked})
    walk = focus(state.walk, walk)
    sent(%{state | walk: %{walk | rest: walk.source}}, id, :next, observed, report)
  end

  # A reply that had already arrived is reported. Anything else is cancelled, a queued timeout too.
  defp execute({:recall, id}, state) do
    {attempt, running} = Map.pop!(state.running, id)
    outcome = RequestOwner.stop(owners(state), id, :superseded)
    ended(%{state | running: running}, id, attempt, outcome)
  end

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

  defp candidate(%{walk: walk} = state, id, binding) do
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
            {walk, _attempts} = retire_runner_error(%{walk | ctx: ctx}, state.attempts)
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
         fallback = if(binding == :peek, do: :fallback_available, else: fallback),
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
    %{walk: walk} = state = start_evidence(state)

    if state.trap == nil do
      {observed, report, walk} = dispatch(walk, lease)
      sent(%{state | walk: walk}, id, binding, observed, report)
    else
      start_attempt(state, id, binding, lease)
    end
  end

  defp start_attempt(%{walk: walk, lane: lane} = state, id, binding, lease) do
    {started, span} = start_candidate(walk, state.trap, lease)
    attempt = %{binding: binding, lease: lease, span: span, walk: walk}

    state =
      if binding == :peek do
        budget = walk.ctx.request.budget
        request(%{state | walk: lane, lane: nil}, %{lane.ctx.request | budget: budget})
      else
        state
      end

    case started do
      {:running, owner} -> wait(put_in(state.running[id], Map.put(attempt, :owner, owner)))
      {:ended, outcome} -> ended(state, id, attempt, outcome)
    end
  end

  defp start_candidate(walk, trap, lease) do
    Shell.start_candidate(walk, trap)
  catch
    kind, reason ->
      ProviderCapacity.release(lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp ended(state, id, attempt, outcome) do
    {state, observed, report, walk} = settle(state, attempt, outcome)

    if attempt.binding == :peek,
      do: peeked(state, id, walk, observed, report),
      else: sent(%{state | walk: walk}, id, attempt.binding, observed, report)
  end

  defp settle(state, %{lease: lease, span: span, walk: walk}, outcome) do
    ProviderCapacity.release(lease)
    :ok = Tracing.end_attempt(outcome, span)
    state = overlapped(state, outcome.fact |> ExecutionEnding.from_fact() |> Ending.latency_ms())
    {observed, report, walk} = Shell.report_candidate(focus(state.walk, walk), outcome)
    {state, observed, report, walk}
  end

  # Each attempt adds its own time to the request's upstream time, so the time two of them were
  # out together comes off once.
  defp overlapped(%{walk: walk} = state, took_ms) do
    now_ms = System.monotonic_time(:microsecond) / 1_000
    from_ms = now_ms - took_ms
    {first_ms, last_ms} = state.covered || {from_ms, from_ms}
    twice_ms = last_ms - max(first_ms, from_ms)
    state = %{state | covered: {min(first_ms, from_ms), now_ms}}

    if twice_ms > 0,
      do: put_in(state.walk.ctx, RequestContext.add_upstream_latency(walk.ctx, -twice_ms)),
      else: state
  end

  defp focus(walk, attempt) do
    ctx = Map.merge(walk.ctx, Map.take(attempt.ctx, @attempt_ctx))
    walk |> Map.merge(Map.take(attempt, @attempt)) |> Map.put(:ctx, ctx)
  end

  # A second attempt's usable answer serves the request at once. Anything else is held for the
  # Engine to take or cancel, and the walk keeps what it learned about the block.
  defp peeked(state, id, walk, observed, report) do
    {judged, full} = committed(%{state | walk: walk}, observed, report)

    case judge(judged, full) do
      {:serve, judged, full} ->
        accepted(superseded(judged), id, observed.route, observed, full)

      {:hold, judged} ->
        state = put_in(state.walk.ctx.missing_block, judged.walk.ctx.missing_block)
        peeked = Map.put(state.peeked, id, {observed, report, walk})
        state = %{state | evidence: judged.evidence, peeked: peeked}
        ready? = &Shell.third_ready?(state.walk, walk.channel, &1)
        step(state, {:result, id, outline(observed, full, ready?)})
    end
  end

  defp judge(state, %{disposition: :ok, answer: answer, recovery: recovery} = report)
       when answer != {:success, :null} do
    with true <- recovery == nil or Recovery.assess_answer(answer, recovery) == :ordinary,
         {%{} = state, report} <- verify_logs(state, report) do
      {:serve, state, %{report | recovery: nil}}
    else
      false -> {:hold, state}
      {:contradicted, _reason, state} -> {:hold, state}
      {_gap, state} -> {:hold, state}
    end
  end

  defp judge(state, _report), do: {:hold, state}

  # What the Engine needs to choose between taking a held result and dropping it. An answer that
  # evidence contradicts has an alternative only on the routes the evidence names.
  defp outline(%{route: route} = observed, report, ready?) do
    cond do
      Ending.authoritative_not_dispatched?(observed.ending) ->
        {:predispatch, :peek, :unsent, nil}

      report.disposition == :ok ->
        evidence = report.recovery || :none

        routes =
          case Recovery.assess_answer(report.answer, evidence) do
            {:recover, _height, routes} -> routes
            _answer -> :any
          end

        {:missing_block, route, report.answer, evidence, %{alternative: ready?.(routes)}}

      report.disposition in [:retry, :error] ->
        {:rejected_stale, route, {:typed, :retry}}

      true ->
        category =
          if observed.timed_out or match?(Ending.deadline(), observed.ending),
            do: :timeout,
            else: elem(Request.attempt_error_summary(observed.error), 0)

        {:failure, route, category, :fallback, %{alternative: ready?.(:any)}}
    end
  end

  defp cancel(%{running: running, peeked: peeked, attempts: attempts} = state, id, reason) do
    case {running, peeked} do
      {%{^id => attempt}, _} ->
        stopped = if reason == :winner, do: :superseded, else: :caller_abandoned
        outcome = RequestOwner.stop(owners(state), id, stopped)
        state = %{state | running: Map.delete(running, id)}
        {state, observed, _report, walk} = settle(state, attempt, outcome)
        dropped(state, observed, walk)

      {_, %{^id => {observed, _report, walk}}} ->
        state = %{state | peeked: Map.delete(peeked, id)}

        state =
          case reason do
            {:spent, routes} -> closed(state, observed.route, routes)
            _ -> reopened(state, walk, observed)
          end

        unsent? = Ending.authoritative_not_dispatched?(observed.ending)
        if unsent?, do: discard(state, walk), else: dropped(state, observed, walk)

      # The walk's own answer, which a second attempt's replaced.
      _ when reason == :winner and state.recovery == nil and is_map_key(attempts, id) ->
        walk = %{state.walk | attempt: Map.fetch!(attempts, id)}
        walk = Shell.effect({:release_answer, :qualified, :superseded}, walk)
        %{state | walk: Shell.effect(:note_alternate_latency, walk)}

      # An attempt that has already been reported has nothing left to cancel.
      _ ->
        state
    end
  end

  defp closed(state, {:some, route}, routes) do
    state = put_in(state.walk.ctx.request.attempted_instance_transports[route], true)
    %{state | walk: Shell.narrow(state.walk, routes)}
  end

  # The route of a dropped second attempt can be sent to again. One that was sent keeps its count.
  defp reopened(%{walk: %{ctx: %{request: request}}} = state, %{channel: channel}, observed) do
    released = Budget.release_dispatch(request.budget, channel.instance_id, channel.transport)

    count =
      if Ending.authoritative_not_dispatched?(observed.ending),
        do: released.dispatch_count,
        else: request.budget.dispatch_count

    request(state, %{request | budget: %{released | dispatch_count: count}})
  end

  # A dropped attempt is listed ahead of the last one, whose outcome is the request's.
  defp dropped(state, observed, walk) do
    %{walk: %{ctx: ctx}} = state = discard(state, walk)
    ctx = RequestContext.add_upstream_latency(ctx, Ending.latency_ms(observed.ending))

    {outcome, {category, code}} =
      cond do
        match?(Ending.cancelled(), observed.ending) -> {:cancelled, {nil, nil}}
        match?({:ok, _, _}, walk.attempt.outcome.result) -> {:success, {nil, nil}}
        true -> {:error, Request.attempt_error_summary(observed.error)}
      end

    entry = %{outcome: outcome, category: category, code: code, channel: observed.identity}
    listed = List.insert_at(ctx.request.attempted_channels, -2, entry)
    put_in(state.walk.ctx, %{ctx | request: %{ctx.request | attempted_channels: listed}})
  end

  # Lets go of a dropped answer, or of its error as `moved_on/2` does.
  defp discard(state, %{attempt: %{outcome: %{result: result}} = attempt} = walk) do
    unless match?({:ok, _, _}, result), do: note_failure(walk.ctx, attempt)
    RequestContext.release_lease(state.walk.ctx, result, :superseded)
    state
  end

  defp superseded(%{fallback: nil} = state), do: state

  defp superseded(%{walk: walk} = state),
    do: %{state | fallback: nil, walk: %{walk | ctx: moved_on(walk.ctx, state)}}

  defp sent(state, id, binding, observed, report) do
    {state, report} = committed(state, observed, report)
    result(state, id, binding, observed, report)
  end

  defp committed(%{walk: walk} = state, observed, report) do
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

    {recovery, walk} =
      if MissingBlock.applies?(walk.ctx, walk.attempt.outcome),
        do: Shell.numeric_missing(walk),
        else: {nil, walk}

    {%{state | walk: walk}, Map.put(report, :recovery, recovery)}
  end

  # The first logs attempt settles whether the request is checked and at what level.
  defp start_evidence(%{evidence: nil, walk: walk} = state) do
    case LogEvidence.start(nil, walk) do
      unchecked when unchecked in [nil, :off] ->
        %{state | evidence: unchecked}

      plan ->
        walk = put_in(walk.ctx.verify_logs, LogEvidence.level(walk.ctx))
        %{state | evidence: plan, walk: walk}
    end
  end

  defp start_evidence(state), do: state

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
          {:unproven, state} -> unproven(state, id, observed)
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
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, walk.attempt)}

    # A head-policy or alternate answer is held until the caller is known to still be waiting.
    if (walk.ctx.head_policy || state.recovery) &&
         Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned do
      walk = Shell.effect({:release_answer, :qualified, :caller_abandoned}, state.walk)
      step(%{state | walk: walk}, {:abort, :caller_gone})
    else
      result =
        if report.recovery,
          do: {:missing_block, route, report.answer, report.recovery},
          else: {:ok, route}

      step(alternate_null(state, report.answer), {:result, id, result})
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
  # alternate that matches the evidence or holds every log it has, or that was not checked. Once
  # any header in the request has named another block, only evidence from another operator than
  # the alternate's can show it complete. An answer whose blocks upstreams disagree about, and
  # whose contents their receipts prove, is served unverified once another operator backs its
  # blocks, through a header or, as an alternate, through rows that name each of them; otherwise
  # it is held. An answer with rows past the last receipt is held the same way, and gives way only
  # to an alternate that matches the same blocks, whoever supplied their evidence, since it is
  # bound to their hashes; an alternate with such rows too ends the search, and the original is
  # served.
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

  # Whether any header disagreed in the request, and whether a complete finding may then replace
  # the held answer: on another operator's evidence, or whenever nothing disagreed.
  defp trust(finding, plan, held) do
    disagreed? =
      match?(%{finding: %{verdict: {:unverified, reason}}} when reason in @disputed, held) or
        match?(%{disagreed: true}, plan)

    {disagreed?, finding.basis == :independent or not disagreed?}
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

  # The evidence rejected the alternate, so it is released and says nothing about the original.
  defp unproven(state, id, observed) do
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, state.walk.attempt)}
    walk = Shell.effect({:release_answer, :qualified, :log_recovery_unproven}, state.walk)
    walk = Shell.effect(:note_alternate_latency, walk)
    state = recovered(%{state | walk: walk}, :alternate_unproven)
    step(state, {:result, id, :cancelled})
  end

  # A contradicted answer is released and retried like a typed head-policy rejection, so it keeps
  # the request's pins, deadline and send budget, and exhaustion answers with its error. A held
  # original is retried the same way but kept, and counts as an answered attempt.
  defp contradicted(state, id, observed, reason) do
    held? = match?(%{id: ^id}, state.held_logs)

    walk =
      if held?,
        do: state.walk,
        else: Shell.effect({:release_answer, :attempt, :log_evidence_contradicted}, state.walk)

    error = LogEvidence.contradiction_error(walk.channel, reason)
    attempt = %{walk.attempt | outcome: %{walk.attempt.outcome | result: nil}}
    attempt = Map.merge(attempt, %{error: error, kind: :head_rejected})
    %{outcome: %{fact: fact}, channel: channel} = walk.attempt
    latency_ms = fact |> ExecutionEnding.from_fact() |> Ending.latency_ms()

    ctx = %{
      RequestContext.add_upstream_latency(walk.ctx, latency_ms)
      | last_attempt_error: %{error | transport: channel.transport}
    }

    # A left-out block ends the request, so no retry follows.
    retry = if match?(%{finding: %{verdict: @omitted}}, state.held_logs), do: 0, else: 1
    ctx = %{ctx | request: %{ctx.request | retries: ctx.request.retries + retry}}
    walk = %{walk | ctx: ctx, source: walk.rest, passed_over: []}
    state = %{state | walk: walk, attempts: Map.put(state.attempts, id, attempt)}

    summary =
      if held?,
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

  defp record(%{walk: walk} = state, observed, attempt),
    do: %{state | walk: %{walk | ctx: RequestContext.runner_attempt(walk.ctx, observed, attempt)}}

  defp moved_on(ctx, state) do
    ctx = note_failure(ctx, Map.fetch!(state.attempts, state.fallback))
    %{ctx | request: %{ctx.request | retries: ctx.request.retries + 1}}
  end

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

  defp refuse(state, id, binding, reason, retry \\ nil)

  defp refuse(%{lane: lane} = state, id, :peek, reason, _retry),
    do: step(%{state | walk: lane, lane: nil}, {:result, id, {:predispatch, :peek, reason, nil}})

  defp refuse(state, id, binding, reason, retry) do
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
    walk = Shell.effect({:release_answer, :qualified, :null_recovery_alternate_null}, walk)
    recovered(%{state | walk: Shell.effect(:note_alternate_latency, walk)}, :alternate_null)
  end

  defp alternate_null(state, _answer), do: state

  defp alternate_failed(%{recovery: {_, _}, walk: walk} = state, attempt),
    do:
      recovered(
        %{state | walk: %{walk | ctx: note_failure(walk.ctx, attempt)}},
        :alternate_failed
      )

  defp alternate_failed(state, _attempt), do: state

  # Once the read has looked for a hedge. The alternate's failure has been noted, so it is no
  # fallback here.
  defp finish({:local, :upstream_attempts_exhausted} = reply, _, %{recovery: {_, why}} = state)
       when why != :caller_gone do
    :ok = NullRecovery.decision(state.walk.ctx, why)

    if caller_gone?(state.walk) do
      abandon(Shell.effect({:retire_error, :null_recovery_discarded}, state.walk))
    else
      walk = Shell.effect({:release_answer, :held, :null_recovery_discarded}, state.walk)
      finish(reply, :winner, %{state | recovery: nil, fallback: nil, walk: walk})
    end
  end

  defp finish({:local, :upstream_attempts_exhausted}, _, %{recovery: {_, _}, walk: walk}),
    do: restore(:caller_gone, walk)

  # A held logs answer is released when an alternate that matched the evidence replaces it.
  # However else the request ends, a live caller gets it unverified, or the dispute error when
  # upstreams still disagree about its block.
  defp finish({:attempt, id}, ending, %{held_logs: %{attempt: original}, walk: walk} = state) do
    released =
      Shell.effect({:release_answer, :qualified, :log_gap_replaced}, %{walk | attempt: original})

    state = %{state | held_logs: nil, walk: %{released | attempt: walk.attempt}}
    finish({:attempt, id}, ending, state)
  end

  defp finish(reply, _ending, %{held_logs: %{attempt: original, finding: finding}, walk: walk}) do
    walk = %{walk | attempt: original, ctx: %{walk.ctx | log_evidence: finding}}

    cond do
      reply == {:stopped, :caller_gone} or caller_gone?(walk) ->
        walk = Shell.effect({:release_answer, :qualified, :caller_abandoned}, walk)
        Shell.finish({:stop, :caller_abandoned}, walk)

      LassoCore.LogEvidence.held(finding, LassoCore.LogEvidence.on_dispute()) == :error ->
        disputed(reply, walk)

      true ->
        Shell.finish(:serve_success, walk)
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

  defp finish({:local, reason}, ending, %{walk: walk, attempts: attempts, fallback: fallback}) do
    ctx = if fallback, do: note_failure(walk.ctx, Map.fetch!(attempts, fallback)), else: walk.ctx
    walk = %{walk | ctx: ctx}

    reason =
      if null_dropped?(reason, ending) and caller_gone?(walk),
        do: {:request, :caller_abandoned},
        else: reason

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

  defp disputed(reply, walk) do
    walk = Shell.effect({:release_answer, :qualified, :log_dispute}, walk)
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

  # Whether the read gave up a null it was to recover. A walk that only ran out of providers ends
  # with the reason it settled for.
  defp null_dropped?(:upstream_attempts_exhausted, {:recovery_declined, _}), do: true
  defp null_dropped?(:upstream_attempts_exhausted, ending), do: ending in [:winner, :deadline]
  defp null_dropped?(_reason, _ending), do: false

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
