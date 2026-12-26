defmodule Lasso.RPC.RequestRunner do
  @moduledoc false
  require Logger
  require LassoCore.Ending

  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.RPC.{
    Channel,
    ExecutionEnding,
    LogEvidence,
    LogQuorum,
    MissingBlock,
    NullRecovery,
    ProviderCapacity,
    RequestContext,
    SignedSend,
    SplitWindow,
    StaleHedge
  }

  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Selection.SiblingLast
  alias Lasso.RPC.Response.Capacity
  alias LassoCore.{Budget, Classify, Ending, Engine, Request}

  # Log evidence verdicts that hold an answer while the request's other candidates are tried. A
  # malformed answer has a row the proof cannot read in blocks it has already proven.
  @held [
    :unconfirmed,
    :unreached,
    :sources_disagree,
    :transaction_hash_mismatch,
    :malformed_answer
  ]

  # The held verdicts on which two upstreams disagree, or whose own header did not come, so that
  # only evidence from another operator than the alternate's can show it complete. An answer held
  # because its upstream has not reached the block is not among them.
  @disputed [:sources_disagree, :transaction_hash_mismatch, :unconfirmed]

  # An answer held because upstreams disagree about a block, the one hold with two sides of
  # evidence.
  @contested {:unverified, :sources_disagree}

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
    range = LogQuorum.engaged(ctx)
    ctx = if range, do: LogQuorum.digest_on_read(ctx), else: ctx

    policy = %{
      max_sends: ctx.request.budget.dispatch_limit,
      hedge_after_us: :none,
      settle: if(range, do: {:log_quorum, LogQuorum.settings()}, else: :first_accepted),
      dispatched_error: SignedSend.dispatched_error(ctx)
    }

    engine = Engine.new(policy, %{deadline_us: RequestContext.deadline_us(ctx)})

    state = %{
      walk: %{walk | ctx: ctx},
      engine: engine,
      quorum: if(range, do: %{peer: :none, lane: nil, timer: :none}),
      watcher: if(LogQuorum.observed?(ctx), do: :pending),
      attempts: %{},
      capacity_adapter: ProviderCapacity.configured(),
      fallback: nil,
      recovery: nil,
      recovery_evidence: nil,
      evidence: nil,
      held_logs: nil,
      bypass?: false,
      wait_at: nil,
      spare: nil,
      crowded?: false,
      waiting?: false
    }

    result = step(state, {:start, if(range, do: %{log_range: range}, else: %{}), [], %{}})
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp selected(observation, walk), do: Shell.finish(observation, walk)

  defp step(state, event) do
    {state, waiting} = read_peer(state, event)
    now = System.monotonic_time(:microsecond)

    {engine, commands} =
      Enum.reduce(waiting ++ [event], {state.engine, []}, fn event, {engine, _held} ->
        Engine.step(engine, event, now, div(now, 1_000))
      end)

    execute_commands(commands, %{state | engine: engine})
  end

  # A peer report already waiting reaches the Engine before the lane's result, so a lane that
  # fails late is settled against the peer's answer instead of a pending peer. While the lane is
  # open the Engine only holds on a peer result, so it leaves nothing to run.
  defp read_peer(
         %{
           engine: %{quorum: %{lane: :open}},
           quorum: %{peer: {:running, id, %{ref: ref, monitor: monitor} = peer}}
         } = state,
         {:result, lane, _result}
       )
       when lane != id do
    receive do
      {^ref, outcome} ->
        Process.demonitor(monitor, [:flush])
        {state, peer_event} = peer_report(state, id, peer, outcome)
        {state, [peer_event]}
    after
      0 -> {state, []}
    end
  end

  defp read_peer(state, _event), do: {state, []}

  defp execute_commands(commands, %{quorum: %{}} = state), do: quorum(commands, state)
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

    result = finish(reply, ending, state)
    :ok = LogQuorum.served(state.watcher, served(reply, result, state.attempts))
    result
  end

  defp served({:attempt, id}, {:ok, _answer, _ctx}, attempts), do: Map.get(attempts, id)
  defp served(_reply, _result, _attempts), do: nil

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

        state = start_peer(state)

        case Shell.caller_and_deadline(ctx, walk.guard) do
          :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
          :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
          :ok -> gate(state, id, binding)
        end

      {nil, {:capture_refused, refusal}, ctx, _held} ->
        case Shell.caller_and_deadline(ctx, walk.guard) do
          :ok ->
            {walk, _attempts} = retire_runner_error(%{walk | ctx: ctx}, state.attempts)
            Shell.finish({:capture_refused, refusal}, walk)

          closed ->
            refuse(%{state | walk: %{walk | ctx: ctx}}, id, binding, {:request, closed})
        end

      {nil, {:capture_closed, reason}, ctx, _held} ->
        refuse(%{state | walk: %{walk | ctx: ctx}}, id, binding, {:request, reason})

      {nil, rest, ctx, held} when is_struct(state.spare, Channel) and not state.crowded? ->
        channel = state.spare
        walk = %{walk | ctx: ctx, channel: channel, source: rest, rest: rest}
        walk = %{walk | passed_over: List.delete(held, channel)}
        wait(%{state | walk: walk, spare: :taken}, id, binding)

      {nil, rest, ctx, held} when state.wait_at != nil and not state.waiting? ->
        channel = state.wait_at
        walk = %{walk | ctx: ctx, channel: channel, source: rest, rest: rest}
        walk = %{walk | passed_over: List.delete(held, channel)}
        wait(%{state | walk: walk, waiting?: true}, id, binding)

      {nil, rest, ctx, held} ->
        state = %{state | walk: %{walk | ctx: ctx, source: rest, passed_over: held}}
        retry = if held == [], do: nil, else: :passed_over
        refuse(state, id, binding, :no_candidate, retry)
    end
  end

  # A split read's piece that found no free place anywhere its walk could go waits for one at
  # the first provider it was routed to.
  defp wait(%{walk: walk} = state, id, binding) do
    case Shell.caller_and_deadline(walk.ctx, walk.guard) do
      :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
      :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
      :ok -> gate(state, id, binding)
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
         {:ok, lease} <- Shell.dispatch_capacity(state.capacity_adapter, walk),
         {:ok, hold} <- place(state, lease) do
      if state.wait_at != nil and not state.waiting?, do: count_send(ctx.opts, 3)
      state = request(state, %{ctx.request | budget: budget})
      activate(state, id, binding, Budget.attempt_deadline_us(budget, now, timeout), hold)
    else
      :full ->
        walk = Shell.effect(:abandon_receipt, walk)
        crowded? = state.crowded? or state.wait_at != nil
        state = %{state | walk: walk, wait_at: state.wait_at || walk.channel, crowded?: crowded?}
        refuse(state, id, binding, {:route, :pass_over})

      :peer_operator ->
        walk = Shell.effect(:abandon_receipt, walk)
        refuse(%{state | walk: walk, spare: walk.channel}, id, binding, {:route, :pass_over})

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

  # A piece of a split read sends only from one of its provider's shared places. A piece that
  # finds them all taken passes over to the next candidate its walk offers, so it moves only to
  # a provider its failover could reach and leaves nothing against the first. When the walk has
  # no candidate left the piece goes back to the first provider and waits there for a place
  # until just before its deadline. The newest piece, pinned to the provider of its headers,
  # always waits. Running out while waiting ends the piece as a local time-out that sent
  # nothing. A moving piece of a compared read passes over a provider of its comparison's
  # operator. It goes there only when the walk offers no provider of another operator, even a
  # full one, and the answer is then served as not compared.
  defp place(
         %{walk: %{ctx: %{method: "eth_getLogs", opts: %{split_count: count}}}} = state,
         lease
       )
       when count != nil do
    %{walk: %{ctx: ctx, channel: channel}} = state
    key = {ctx.chain_id, channel.instance_id}

    entered =
      cond do
        state.wait_at != nil and not state.waiting? and state.spare == nil and
            peer_operator?(state, channel) ->
          :peer_operator

        state.waiting? or state.bypass? or ctx.opts.provider_override != nil ->
          SplitWindow.enter(
            key,
            RequestContext.deadline_us(ctx) - Budget.minimum_attempt_ms() * 1_000
          )

        true ->
          SplitWindow.try_enter(key)
      end

    case entered do
      {:ok, place} ->
        {:ok, {lease, place}}

      :timeout ->
        ProviderCapacity.release(lease)
        {:error, :deadline_exhausted}

      passed ->
        ProviderCapacity.release(lease)
        passed
    end
  end

  defp place(_state, lease), do: {:ok, {lease, nil}}

  defp peer_operator?(%{quorum: %{peer: peer}}, channel) do
    case peer_channel(peer) do
      %Channel{} = peer ->
        operator = SiblingLast.operator(peer)
        operator != nil and operator == SiblingLast.operator(channel)

      nil ->
        false
    end
  end

  defp peer_operator?(_state, _channel), do: false

  defp peer_channel({:running, _id, %{walk: %{channel: channel}}}), do: channel

  defp peer_channel({kind, _id, %Channel{} = channel}) when kind in [:cut, :lost, :settled],
    do: channel

  defp peer_channel(_peer), do: nil

  defp let_go({lease, place}) do
    ProviderCapacity.release(lease)
    if place, do: SplitWindow.leave(place)
    :ok
  end

  defp activate(state, id, binding, deadline, hold) do
    case prepare_send(state, deadline, hold) do
      {:ok, prepared} ->
        send_attempt(prepared, id, binding, hold)

      {:error, walk} ->
        refused = release(%{state | walk: Shell.effect(:abandon_receipt, walk)})
        refuse(skipped(refused, :breaker_receipt_stale), id, binding, {:route, :walk_on})
    end
  end

  defp prepare_send(state, deadline, hold) do
    case Shell.activate(deadline, state.walk) do
      {:ok, walk} ->
        {walk, attempts} = retire_runner_error(walk, state.attempts)
        {:ok, %{state | walk: walk, attempts: attempts}}

      {:error, _walk} = refused ->
        let_go(hold)
        refused
    end
  catch
    kind, reason ->
      let_go(hold)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Hold only the retired walk across the send so earlier response bytes can be collected.
  defp dispatch(walk, hold) do
    count_send(walk.ctx.opts, 1)
    Shell.send_candidate(walk)
  after
    let_go(hold)
  end

  defp send_attempt(state, id, binding, hold) do
    %{walk: walk} = state = state |> watch() |> start_evidence()
    head = state.quorum && LogQuorum.sent_head(walk.ctx.chain_id, walk.channel)
    {observed, report, walk} = dispatch(walk, hold)
    report = Map.put(report, :sent_head, head)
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
      if MissingBlock.height(walk.ctx), do: Shell.numeric_missing(walk), else: {nil, walk}

    result(%{state | walk: walk}, id, binding, observed, Map.put(report, :recovery, recovery))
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
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, walk.attempt)}

    # A head-policy or alternate answer is held until the caller is known to still be waiting.
    if (walk.ctx.head_policy || state.recovery) &&
         Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned do
      walk = Shell.effect({:release_answer, :qualified, :caller_abandoned}, state.walk)
      step(%{state | walk: walk}, {:abort, :caller_gone})
    else
      facts = state.quorum && LogQuorum.facts(walk.attempt, Map.get(report, :sent_head))
      state = if state.quorum, do: put_in(state.quorum.lane, id), else: state

      result =
        case {report.recovery, facts} do
          {nil, nil} -> {:ok, route}
          {nil, facts} -> {:ok, route, facts}
          {recovery, nil} -> {:missing_block, route, report.answer, recovery}
          {recovery, facts} -> {:missing_block, route, report.answer, recovery, facts}
        end

      step(alternate_null(state, report.answer), {:result, id, result})
    end
  end

  # A logs answer is judged against its block evidence before the request accepts it. A matched
  # answer needs no missing-block recovery; a contradicted one fails over. An answer whose own
  # header did not confirm the evidence's block, that names other transaction hashes, or with a
  # row the proof cannot read, is held while the request's other candidates are tried. It gives
  # way to an alternate that matches the evidence or holds every log it has, or that was not
  # checked. Once any header in the request has named another block, or the held answer's own
  # header disagreed or did not come, only evidence from another operator than the alternate's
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

    serving = if finding.verdict in @unnamed, do: :matched, else: finding.verdict

    case {state.held_logs, state.recovery, serving} do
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

      {nil, {_, _}, {:unverified, reason}} when reason in @held ->
        {:unproven, state}

      {nil, {_, _}, _verdict} ->
        {state, report}

      {nil, nil, {:contradicted, reason}} ->
        {:contradicted, reason, state}

      {nil, nil, :matched} ->
        {state, %{report | recovery: nil}}

      {nil, nil, @contested} when backed? ->
        {state, %{report | recovery: nil}}

      {nil, nil, @contested} ->
        {:gap, state}

      {nil, nil, {:unverified, reason}} when reason in @held ->
        {:gap, state}

      {nil, nil, @beyond} ->
        {:gap, state}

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

  # An alternate that replaces an answer whose own header named another block or never came, or
  # that is served while any header in the request named another block, settles nothing about
  # which block is on the chain, so it is served unverified.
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

  # No candidate is left, so the walk ends and the held original is served.
  defp past(_held, @beyond, _finding, state, _report),
    do: {:contradicted, :beyond_receipts, put_in(state.walk.rest, [])}

  defp past(_held, :matched, _finding, state, _report),
    do: {:contradicted, :sources_disagree, state}

  defp past(_held, {_tag, reason}, _finding, state, _report), do: {:contradicted, reason, state}

  # The original answer stays unreleased, with its finding, until an alternate replaces it or
  # the request ends and serves it.
  defp hold(%{walk: walk} = state, id),
    do: %{state | held_logs: %{id: id, attempt: walk.attempt, finding: walk.ctx.log_evidence}}

  # The alternate is released and the engine restores the held original, as for a null one.
  defp unproven(state, id, route, observed) do
    state = record(state, observed, %{outcome: :success, category: nil, code: nil})
    state = %{state | attempts: Map.put(state.attempts, id, state.walk.attempt)}
    walk = Shell.effect({:release_answer, :qualified, :log_recovery_unproven}, state.walk)
    walk = Shell.effect(:note_alternate_latency, walk)
    state = recovered(%{state | walk: walk}, :alternate_unproven)
    step(state, {:result, id, {:missing_block, route, {:success, :null}, :none}})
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

    ctx = %{ctx | request: %{ctx.request | retries: ctx.request.retries + 1}}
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

    {Map.merge(attempt, %{error: error, kind: kind}), Map.merge(evidence, refusal(error))}
  end

  # A refusal of the range's width or of its result's size, named for the Engine's error choice.
  defp refusal(%{category: :capability_violation} = error) do
    claim = if error.resolution, do: error.resolution.constraint_claim

    if claim in [:block_span, :result_volume] or Classify.result_size_refusal?(error.message),
      do: %{refusal: true},
      else: %{}
  end

  defp refusal(_error), do: %{}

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

  defp refuse(state, id, binding, reason, retry \\ nil) do
    state = peer_unsent(state, :lane_unsent)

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

  defp discard_recovery(reply, ending, %{walk: walk} = state) do
    walk = Shell.effect({:release_answer, :held, :null_recovery_discarded}, walk)
    finish(reply, ending, %{state | recovery: nil, walk: walk})
  end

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

  # A compared range may serve its peer's answer over a held one the recovery could not replace.
  defp finish(
         {:attempt, id} = reply,
         ending,
         %{recovery: {alternate, _}, quorum: %{peer: {_tag, id, _peer}}} = state
       )
       when alternate != id,
       do: discard_recovery(reply, ending, state)

  # The original is served with its own log evidence finding, not an alternate's.
  defp finish({:attempt, _}, _, %{recovery: {_, decision}, walk: walk} = state),
    do: restore(decision, put_in(walk.ctx.log_evidence, state.recovery_evidence))

  defp finish({:stopped, :caller_gone}, _, %{recovery: {_, _}, walk: walk}),
    do: restore(:caller_gone, walk)

  defp finish(reply, ending, %{recovery: {_, _}} = state),
    do: discard_recovery(reply, ending, state)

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

  defp finish({:local, :log_disputed}, _, %{walk: walk}) do
    %{ctx: ctx} = Shell.effect(:log_exhaustion, walk)

    ctx =
      RequestContext.put_terminal_reason(
        ctx,
        RequestContext.terminal_reason(ctx) || :providers_exhausted
      )

    :ok = LogEvidence.disputed(walk.channel, ctx.chain_id)
    Shell.finish({:return_local_error, :as_is}, %{ctx: ctx, local: LogQuorum.dispute_error()})
  end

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

  # Under quorum the Engine also dispatches a peer beside the lane's first attempt, a proof and
  # timers. The lane's attempts run inline as above; the peer's transport runs in a helper whose
  # report waits in the mailbox until the runner reads it after the lane's answer, at a timer
  # or at the deadline. The peer's effects all run here, in event order.
  defp quorum(
         [{:dispatch, _, :primary, _, _, _} = lane, {:dispatch, id, :quorum, :peer, _, _}],
         state
       ),
       do: execute(lane, put_in(state.quorum.peer, {:due, id}))

  defp quorum([{:dispatch, id, :evidence, :none, {:log_proof, blocks}, until} | timer], state) do
    state =
      Enum.reduce(timer, state, fn {:timer, at}, state -> put_in(state.quorum.timer, at) end)

    step(state, {:result, id, prove(state, blocks, until)})
  end

  defp quorum([{:timer, at}], state), do: await(put_in(state.quorum.timer, at))

  defp quorum([], %{quorum: %{peer: {:refusing, id, reason}}} = state),
    do: put_in(state.quorum.peer, {:refused, id, reason})

  defp quorum([], state), do: await(state)
  defp quorum([{:dispatch, _, _, _, :request, _} = lane], state), do: execute(lane, state)

  defp quorum(commands, state) do
    {[{:finish, %{reply: reply, log_quorum: verdict}} = finish], cancels} =
      Enum.split_with(commands, &match?({:finish, _}, &1))

    state = Enum.reduce(cancels, state, &cancel/2)
    state = release_unserved(state, reply)

    outcome = LogQuorum.outcome(verdict, state.engine.quorum, state.quorum)
    :ok = LogQuorum.report_outcome(state.walk.ctx.chain_id, outcome)
    ctx = %{state.walk.ctx | log_quorum: outcome}

    execute(finish, %{state | walk: %{state.walk | ctx: ctx}})
  end

  defp cancel({:cancel, id, _reason}, %{quorum: %{peer: {:running, id, peer}}} = state) do
    :ok = LogQuorum.stop_peer(peer)
    put_in(state.quorum.peer, {:cut, id, peer.walk.channel})
  end

  defp cancel(_cancel, state), do: state

  # Every accepted answer the reply does not name is let go once, and so are the error bytes of
  # every attempt, lane or peer, whose error is not the reply.
  defp release_unserved(%{attempts: attempts, walk: walk, quorum: quorum} = state, reply) do
    served =
      case reply do
        {:attempt, id} -> id
        {:held, id, _retry} -> id
        _other -> nil
      end

    for id <- [quorum.lane, peer_id(quorum.peer)],
        id != nil and id != served,
        %{decision: {:ok, _}} = attempt <- [Map.get(attempts, id)] do
      Shell.effect({:release_answer, :qualified, :log_quorum_unserved}, %{walk | attempt: attempt})
    end

    for {id, %{error: %{}, outcome: outcome}} <- attempts,
        id != served,
        do: Capacity.release(outcome, :log_quorum_unserved)

    # A served error that is not the request's last one, such as the peer's, holds bytes the
    # reply's render never sees, as a lane error a later retry retired would not.
    current = Capacity.lease(walk.ctx.last_attempt_error)

    for %{error: %{}, outcome: outcome} <- [Map.get(attempts, served)],
        Capacity.lease(outcome) != current,
        do: Capacity.release(outcome, :translated_or_replaced)

    state
  end

  defp peer_id({_tag, id, _peer}), do: id
  defp peer_id(_peer), do: nil

  defp start_peer(%{quorum: %{peer: {:due, id}}, walk: walk} = state) do
    case LogQuorum.start_peer(walk, state.capacity_adapter) do
      {:ok, peer, ctx} ->
        %{put_in(state.quorum.peer, {:running, id, peer}) | walk: %{walk | ctx: ctx}}

      {:refused, reason, _ctx} ->
        peer_refused(state, id, reason)
    end
  end

  defp start_peer(state), do: state

  # A peer the lane never reached a candidate for is refused first, so its reservation returns.
  defp peer_unsent(%{quorum: %{peer: {:due, id}}} = state, reason),
    do: peer_refused(state, id, reason)

  defp peer_unsent(state, _reason), do: state

  # The Engine answers a peer refused before its send with no command, and the lane goes on.
  defp peer_refused(state, id, reason) do
    state = put_in(state.quorum.peer, {:refusing, id, reason})
    step(state, {:result, id, {:predispatch, :peer, reason, nil}})
  end

  defp await(%{quorum: %{peer: {:running, id, %{ref: ref, monitor: monitor} = peer}}} = state) do
    receive do
      {^ref, outcome} ->
        Process.demonitor(monitor, [:flush])
        peer_answered(state, id, peer, outcome)

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :ok = LogQuorum.lose_peer(peer)
        state = put_in(state.quorum.peer, {:lost, id, peer.walk.channel})
        step(state, {:result, id, {:failure, nil, :network_error, :fallback, %{}}})
    after
      wait_ms(state) -> timeout(state)
    end
  end

  defp await(state) do
    Process.sleep(wait_ms(state))
    timeout(state)
  end

  defp wait_ms(%{quorum: %{timer: timer}, walk: %{ctx: ctx}}) do
    until = min(timer, RequestContext.deadline_us(ctx))
    max(div(until - System.monotonic_time(:microsecond) + 999, 1_000), 0)
  end

  defp timeout(%{walk: walk} = state) do
    state = put_in(state.quorum.timer, :none)

    if Shell.caller_and_deadline(walk.ctx, walk.guard) == :caller_abandoned,
      do: step(state, {:abort, :caller_gone}),
      else: step(state, :timeout)
  end

  defp peer_answered(state, id, peer, outcome) do
    {state, event} = peer_report(state, id, peer, outcome)
    step(state, event)
  end

  defp peer_report(%{walk: walk} = state, id, peer, outcome) do
    {observed, report, peer_walk} = LogQuorum.settle_peer(outcome, peer, walk.ctx)
    state = %{state | walk: %{walk | ctx: peer_walk.ctx}}
    state = put_in(state.quorum.peer, {:settled, id, peer_walk.channel})

    cond do
      report.disposition == :ok ->
        state = record(state, observed, %{outcome: :success, category: nil, code: nil})
        state = %{state | attempts: Map.put(state.attempts, id, peer_walk.attempt)}
        facts = LogQuorum.facts(peer_walk.attempt, peer.sent_head)
        {state, {:result, id, {:ok, observed.route, facts}}}

      Ending.authoritative_not_dispatched?(observed.ending) ->
        %{channel: channel} = peer_walk

        budget =
          Budget.release_peer_dispatch(
            state.walk.ctx.request.budget,
            channel.instance_id,
            channel.transport
          )

        state = request(state, %{state.walk.ctx.request | budget: budget})

        {state, {:result, id, {:predispatch, :peer, {:route, {:attempt_refused, :unsent}}, nil}}}

      true ->
        {attempt, translation} = failure(peer_walk, observed, report.details)
        state = record_failure(state, observed, attempt, translation)
        state = %{state | attempts: Map.put(state.attempts, id, attempt)}

        {state,
         {:result, id, {:failure, observed.route, attempt.error.category, :fallback, translation}}}
    end
  end

  # The proof reads the answers the Engine compared, which recovery may have restored.
  defp prove(
         %{
           engine: %{quorum: %{lane: {:answer, lane, _, _, _}, peer: {:answer, peer, _, _, _}}},
           attempts: attempts,
           walk: walk
         },
         blocks,
         until
       ) do
    sides =
      for {side, id} <- [lane: lane, peer: peer], into: %{} do
        %{channel: channel, decision: {:ok, answer}} = Map.fetch!(attempts, id)
        {side, {channel, answer.raw_bytes}}
      end

    LogEvidence.prove(walk.ctx, sides, hd(walk.ctx.params), blocks, until)
  end

  # The comparison's watcher starts beside the lane's first send and is never waited for.
  defp watch(%{watcher: :pending, walk: walk} = state),
    do: %{state | watcher: LogQuorum.watch(walk, state.capacity_adapter)}

  defp watch(state), do: state

  defp count_send(%{split_count: counters}, index) when counters != nil,
    do: :counters.add(counters, index, 1)

  defp count_send(_opts, _index), do: :ok
end
