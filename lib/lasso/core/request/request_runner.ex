defmodule Lasso.RPC.RequestRunner do
  @moduledoc false
  require Logger
  require LassoCore.Ending

  alias Lasso.BlockPublication.Admission
  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.RPC.{
    Channel,
    ExecutionEnding,
    MissingBlock,
    NullRecovery,
    RequestContext,
    SignedSend,
    StaleHedge
  }

  alias Lasso.RPC.RequestPipeline, as: Shell
  alias LassoCore.{Budget, Classify, Ending, Engine, MethodKind, Request}

  def run(%{ctx: ctx, guard: guard} = walk) do
    with false <- MethodKind.disallowed?(ctx.method),
         ctx = Shell.capture_routing(ctx),
         {:route, :ok, _} <- {:route, Shell.caller_and_deadline(ctx, guard), ctx},
         {:payload, {:ok, prepared}, _} <- {:payload, Shell.prepare_request(ctx), ctx},
         ctx = RequestContext.set_prepared_request(ctx, prepared),
         {:prepared, :ok, _} <- {:prepared, Shell.caller_and_deadline(ctx, guard), ctx},
         {:pin, :ok, _} <- {:pin, Shell.provider_override(ctx.opts, ctx), ctx},
         {:declared, :serves, _} <- {:declared, Shell.declared_refusal(ctx, ctx.opts), ctx},
         {:continue, ctx} <- Admission.choose(ctx, guard),
         {:admitted, :ok, _} <- {:admitted, Shell.caller_and_deadline(ctx, guard), ctx} do
      {selected, walk} =
        Shell.select_channels(Shell.build_channel_source(ctx.opts), %{walk | ctx: ctx})

      selected(selected, walk)
    else
      true ->
        Shell.finish(:refuse_method, walk)

      {:payload, {:error, reason}, ctx} ->
        Shell.finish(:refuse_payload, %{walk | ctx: ctx, local: reason})

      {:pin, :missing, ctx} ->
        Shell.finish({:refuse_pin, Shell.pin_refusal_for(ctx)}, %{walk | ctx: ctx})

      {:declared, {_refusal, error}, ctx} ->
        ctx = RequestContext.put_terminal_reason(ctx, :no_candidates)
        Shell.finish(:return_local_error, %{walk | ctx: ctx, local: error})

      {:ok, result, ctx} ->
        case Shell.caller_and_deadline(ctx, guard) do
          :ok -> Shell.finish(:serve_local, %{walk | ctx: ctx, local: result})
          closed -> Shell.finish({:stop, closed}, %{walk | ctx: ctx})
        end

      {tag, closed, ctx}
      when tag in [:route, :prepared, :admitted, :error] and
             closed in [:caller_abandoned, :deadline_exhausted] ->
        Shell.finish({:stop, closed}, %{walk | ctx: ctx})

      {:error, error, ctx} ->
        Shell.finish(:return_local_error, %{walk | ctx: ctx, local: error})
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
      fallback: nil,
      recovery: nil,
      bypass?: false
    }

    result = step(state, {:start, %{}, [], %{}})
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp selected(observation, walk), do: Shell.finish_unselected(observation, walk)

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
      | recovery: {id, :alternate_unavailable}
    }

    case Shell.recover_missing(routes, state.walk) do
      {:ok, walk} -> candidate(skipped(%{state | walk: walk}), id, binding)
      {:unavailable, walk} -> refuse(%{state | walk: walk}, id, binding, :no_candidate)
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
    do: %{state | walk: Shell.demote(walk)}

  defp action(%{walk: walk} = state, {:next, :pass_over}),
    do: %{state | walk: %{walk | passed_over: walk.passed_over ++ [walk.channel]}}

  defp action(%{walk: walk} = state, {:next, action})
       when action in [:walk_on, :discard_passed_over],
       do: %{state | walk: %{walk | passed_over: []}}

  defp action(%{walk: walk} = state, {:next, :retry_passed_over}),
    do: %{state | bypass?: true, walk: Shell.retry_passed_over(walk)}

  defp action(%{walk: walk} = state, {:next, {:fallback, {:steered, order, decision}}}) do
    walk = Shell.effect({:steer_missing, order, decision}, walk)
    %{state | walk: %{walk | source: Shell.fall_back(:source, walk)}}
  end

  defp action(state, _binding), do: state

  defp candidate(%{walk: walk} = state, id, binding) do
    case pop(walk.source, walk.ctx) do
      {%Channel{} = channel, rest, ctx, _} ->
        ctx = if is_nil(state.fallback), do: ctx, else: moved_on(ctx, state)

        state = %{
          state
          | walk: %{walk | ctx: ctx, channel: channel, source: rest, rest: rest},
            fallback: nil
        }

        case Shell.caller_and_deadline(ctx, walk.guard) do
          :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
          :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
          :ok -> gate(state, id, binding)
        end

      {nil, _, ctx, ending} ->
        state = %{state | walk: %{walk | ctx: popped_none(ctx, ending)}}
        retry = if walk.passed_over == [], do: nil, else: :passed_over
        refuse(state, id, binding, :no_candidate, retry)
    end
  end

  defp pop({channel, rest}, ctx),
    do: {channel, rest, Shell.track_materialized_candidate(ctx, channel), :done}

  defp pop(source, ctx) do
    case Shell.next_candidate(source, ctx) do
      {%Channel{} = channel, rest, ctx, ending} when not is_list(source) ->
        {channel, rest, Shell.track_materialized_candidate(ctx, channel), ending}

      result ->
        result
    end
  end

  defp popped_none(ctx, :stale),
    do: RequestContext.put_terminal_reason(ctx, :routing_configuration_changed)

  defp popped_none(ctx, :done), do: ctx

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
    case Shell.validate_candidate(walk, state.bypass?) do
      :ok -> admit(state, id, binding)
      {:rejected, :observed} -> refuse(skipped(state), id, binding, {:route, :pass_over})
      {:rejected, :declared} -> refuse(skipped(state), id, binding, {:route, :declared})
    end
  end

  defp admit(state, id, binding) do
    case Shell.admit_breaker(state.walk) do
      {:ok, walk} ->
        reserve(%{state | walk: walk}, id, binding)

      {:error, reason} ->
        refuse(skipped(state, breaker_reason(reason)), id, binding, {:route, :walk_on})
    end
  end

  defp breaker_reason(:half_open_busy), do: :circuit_open
  defp breaker_reason(:admission_timeout), do: :breaker_admission_timeout
  defp breaker_reason(:admission_unavailable), do: :breaker_unavailable
  defp breaker_reason(:unidentified), do: nil
  defp breaker_reason(reason), do: reason

  defp reserve(%{walk: %{ctx: ctx, channel: channel} = walk} = state, id, binding) do
    with :ok <- Shell.check_chain_identity(channel, ctx),
         {{instance, transport}, now, fallback} = Shell.reservation(walk),
         {:ok, budget, timeout} <-
           Budget.reserve_dispatch(ctx.request.budget, instance, transport, now, fallback) do
      state = request(state, %{ctx.request | budget: budget})
      activate(state, id, binding, Budget.attempt_deadline_us(budget, now, timeout))
    else
      {:error, :chain_identity_rejected = reason} ->
        walk = Shell.effect(:log_identity_rejection, Shell.effect(:abandon_receipt, walk))
        refuse(skipped(%{state | walk: walk}, reason), id, binding, {:route, :walk_on})

      {:error, reason} ->
        state = %{state | walk: Shell.effect(:abandon_receipt, walk)}
        scope = if reason == :duplicate_dispatch, do: {:route, :walk_on}, else: {:request, reason}
        refuse(state, id, binding, scope)
    end
  end

  defp activate(state, id, binding, deadline) do
    case Shell.activate(deadline, state.walk) do
      # Retiring here keeps the unretired attempts out of send_attempt's frame during the send.
      {:ok, walk} ->
        {walk, attempts} = Shell.retire_runner_error(walk, state.attempts)
        send_attempt(%{state | walk: walk, attempts: attempts}, id, binding)

      {:error, walk} ->
        state = release(%{state | walk: Shell.effect(:abandon_receipt, walk)})
        refuse(skipped(state, :breaker_receipt_stale), id, binding, {:route, :walk_on})
    end
  end

  defp send_attempt(%{walk: walk} = state, id, binding) do
    {observed, walk} = Shell.send_candidate(walk)

    probe =
      if observed.breaker_effect == :failure and
           (observed.timed_out or match?(Ending.deadline(), observed.ending)),
         do: :probe,
         else: :no_probe

    {report, walk} = Shell.report(probe, walk)

    ctx = RequestContext.runner_report(walk.ctx, observed.certainty, report.refused_vendor_groups)

    ctx =
      if SignedSend.possible_broadcast?(ctx, observed, report.details),
        do: RequestContext.runner_broadcast(ctx, observed.identity),
        else: ctx

    credential =
      if match?(Ending.response(kind: :success), observed.ending),
        do: :credential_answered,
        else: :no_credential_answer

    walk = Shell.commit_attempt(%{walk | ctx: ctx}, credential)

    {recovery, walk} =
      if MissingBlock.height(walk.ctx), do: Shell.numeric_missing(walk), else: {nil, walk}

    result(%{state | walk: walk}, id, binding, observed, Map.put(report, :recovery, recovery))
  end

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

      true ->
        {attempt, translation} = failure(walk, observed, report.details)

        {state, evidence} =
          if match?(Ending.deadline(dispatch_certainty: :not_dispatched), observed.ending) do
            {release(state), %{budget_effect: :release}}
          else
            state = record_failure(state, observed, attempt, translation)
            failure_evidence(state, observed, report.details)
          end

        ordered = Shell.effect(:order_rest, %{walk | ctx: state.walk.ctx})
        {steer, ordered} = Shell.missing_steer(ordered, attempt.kind, report.recovery, observed)
        walk = if steer == %{}, do: state.walk, else: ordered

        state = %{
          state
          | attempts: Map.put(state.attempts, id, attempt),
            fallback: if(attempt.kind == :fallback, do: id),
            walk: %{walk | source: Shell.fall_back(:source, ordered), passed_over: []}
        }

        state = alternate_failed(state, attempt)
        evidence = evidence |> Map.merge(translation) |> Map.merge(steer)
        report_failure(state, id, route, attempt, evidence)
    end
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
    translation =
      if SignedSend.indeterminate?(walk.ctx, observed),
        do: :indeterminate_send,
        else: Shell.range_translation(walk, details)

    {attempt, error, kind, evidence} =
      case translation do
        :indeterminate_send ->
          {attempt, Shell.indeterminate_send_error(attempt.outcome, walk.channel), :terminal, %{}}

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

        :not_range_limit ->
          {attempt, Shell.owner_terminal_error(attempt.outcome, walk.channel),
           failure_kind(walk.ctx, observed), %{}}
      end

    {Map.merge(attempt, %{error: error, kind: kind}), evidence}
  end

  defp failure_evidence(
         %{walk: %{ctx: %{request: %{budget: %{execution_safety: :replay_safe}}} = ctx}} = state,
         %{ending: Ending.response(kind: :application_error)},
         %{} = details
       ) do
    if Classify.constraint_kind(details) == :archival and Shell.historical_state_read?(ctx),
      do: excluded(state),
      else: {state, %{}}
  end

  defp failure_evidence(%{walk: %{ctx: ctx}} = state, %{ending: ending}, _details) do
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

  defp note_failure(ctx, attempt) do
    {reason, _} = Shell.owner_error(attempt.outcome)
    Shell.note_failure(ctx, attempt.channel, attempt.outcome.fact, reason)
  end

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

  defp finish({:attempt, id}, _, %{recovery: {id, _}, walk: walk, attempts: attempts}) do
    walk = Shell.effect({:release_answer, :held, :null_recovery_replaced}, walk)
    Shell.finish(:alternate_replaced, %{walk | attempt: Map.fetch!(attempts, id)})
  end

  defp finish({:attempt, _}, _, %{recovery: {_, decision}, walk: walk}),
    do: restore(decision, walk)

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

  defp finish({:local, reason}, _, %{walk: walk, attempts: attempts, fallback: fallback}) do
    ctx = if fallback, do: note_failure(walk.ctx, Map.fetch!(attempts, fallback)), else: walk.ctx
    walk = %{walk | ctx: ctx}

    case reason do
      {:request, :caller_abandoned} ->
        Shell.finish({:stop, :caller_abandoned}, walk)

      {:request, reason} ->
        bounded(reason, ctx)

      reason when reason in [:deadline_exhausted, :dispatch_budget_exhausted] ->
        bounded(reason, ctx)

      {:upstream_request_budget_exhausted, at} ->
        {ctx, _} = Shell.prepare_exhaustion(:candidates, walk)
        ctx = RequestContext.put_terminal_reason(ctx, :upstream_request_budget_exhausted)

        Shell.render_runner_error(
          Shell.budget_error(div(at - System.monotonic_time(:microsecond), 1_000)),
          ctx
        )

      reason when reason in [:admission_unavailable, :upstream_attempts_exhausted] ->
        {ctx, _} = Shell.prepare_exhaustion(:candidates, walk)
        cause = RequestContext.terminal_reason(ctx) || :providers_exhausted
        ctx = RequestContext.put_terminal_reason(ctx, cause)

        Shell.render_runner_error(
          Shell.render_error({:no_upstream_completed, reason}, ctx, nil),
          ctx
        )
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
      |> Shell.record_public_response_attempt(fact)

    Shell.render_runner_error(attempt.error, ctx)
  end

  defp finish_held(%{kind: :head_rejected, error: error}, retry, ending, ctx, _) do
    ctx =
      case ending do
        :winner ->
          ctx

        :dispatch_budget_exhausted ->
          RequestContext.put_terminal_reason(ctx, ending)

        _exhausted ->
          {ctx, _} = Shell.prepare_exhaustion(:candidates, %{ctx: ctx})
          cause = RequestContext.terminal_reason(ctx) || :providers_exhausted
          RequestContext.put_terminal_reason(ctx, cause)
      end

    Shell.finish(:return_local_error, %{ctx: ctx, local: Shell.retry_flag(error, retry)})
  end

  defp finish_held(%{kind: :guarded} = attempt, :as_is, :winner, ctx, false) do
    ctx = Shell.record_public_response_attempt(ctx, attempt.outcome.fact)
    Shell.render_runner_error(attempt.error, ctx)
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

    Shell.render_held(attempt, retry, ctx, fallback? and ending != :dispatch_budget_exhausted)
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
    case pop(walk.source, walk.ctx) do
      {nil, _, ctx, popped} -> {:no_candidate, popped_none(ctx, popped)}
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
    Shell.render_runner_error(Shell.render_error({:bounded, reason}, ctx, nil), ctx)
  end
end
