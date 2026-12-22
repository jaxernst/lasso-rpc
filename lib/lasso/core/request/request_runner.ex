defmodule Lasso.RPC.RequestRunner do
  @moduledoc false
  require Logger
  require LassoCore.Ending

  alias Lasso.Core.Request.RequestOwner
  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.RPC.{
    Channel,
    ExecutionEnding,
    MissingBlock,
    NullRecovery,
    ProviderCapacity,
    RequestContext,
    SignedSend,
    StaleHedge
  }

  alias Lasso.RPC.RequestPipeline, as: Shell
  alias Lasso.RPC.Response.Capacity
  alias LassoCore.{Analysis, Budget, Classify, Ending, Engine, Request}

  @attempt_fields [:channel, :receipt, :identity, :attempt_deadline_us, :attempt]
  @attempt_context [:selected_provider, :circuit_breaker_state]
  @race {__MODULE__, :race}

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
      hedge: hedge_policy(ctx),
      hedge_send: hedge_send(ctx),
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
      bypass?: false,
      runs: %{},
      hedge: nil,
      peek: nil,
      return: nil,
      last_completed: nil,
      trap: nil
    }

    result = race(state)
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp selected(observation, walk), do: Shell.finish(observation, walk)

  # Shell code that raises mid-race still stops every racing attempt and restores exit trapping.
  defp race(state) do
    step(state, {:start, %{}, [], %{}})
  after
    abandon_race(Process.delete(@race))
  end

  defp abandon_race(nil), do: :ok

  defp abandon_race({trap, runs}) do
    Enum.each(runs, fn {_id, run} ->
      outcome = Shell.ended_candidate(run.span, RequestOwner.stop(run.owned, :superseded))
      ProviderCapacity.release(run.lease)
      Capacity.release(outcome.result, :hedge_lost)
      Shell.effect(:release_receipt, run.fields)
    end)

    Process.flag(:trap_exit, trap)
  end

  # Only client reads hedge, and only while no head policy holds their answer. Log and trace
  # reads stay serial at any block selector, as do reads whose missing block the runner recovers
  # by holding the answer. A state read at a block number reports a missing block as an error,
  # which steers the next send instead of holding an answer, so it can hedge. Its hedge adds one
  # send, so the serial walk keeps every send when the hedge is not taken.
  @pinned_state_reads ~w(eth_call eth_getBalance eth_getTransactionCount eth_getCode
                         eth_getStorageAt)

  defp hedge_policy(
         %{
           opts: %{request_origin: :client},
           request: %{budget: %{execution_safety: :replay_safe}}
         } = ctx
       ) do
    if is_nil(ctx.head_policy) and races?(ctx), do: :budgeted, else: :none
  end

  defp hedge_policy(_ctx), do: :none

  defp hedge_send(ctx) do
    if ctx.method in @pinned_state_reads and MissingBlock.height(ctx) != nil,
      do: :spare,
      else: :within_cap
  end

  defp races?(ctx) do
    cond do
      Analysis.resource(ctx.method) in [:logs, :traces] -> false
      ctx.method in @pinned_state_reads -> true
      true -> is_nil(MissingBlock.height(ctx))
    end
  end

  # A hedge refused before it sends leaves the walk as it found it.
  defp step(%{peek: {id, source, passed_over}, walk: walk} = state, {:result, id, _} = event),
    do:
      step(%{state | peek: nil, walk: %{walk | source: source, passed_over: passed_over}}, event)

  defp step(state, event) do
    now = System.monotonic_time(:microsecond)
    {engine, commands} = Engine.step(state.engine, event, now, div(now, 1_000))
    execute_commands(commands, dispatch_limit(%{state | engine: engine}))
  end

  # The request may dispatch as many sends as the Engine's cap allows, a hedge's spare included.
  defp dispatch_limit(%{engine: %{max_sends: cap}, walk: %{ctx: %{request: request}}} = state),
    do: request(state, %{request | budget: %{request.budget | dispatch_limit: cap}})

  defp execute_commands([], %{runs: runs} = state) when map_size(runs) > 0, do: await(state)

  # A cancel names an attempt still racing, or one the runner already completed.
  defp execute_commands([{:cancel, id, reason} | commands], state),
    do: execute_commands(commands, cancel_run(state, id, reason))

  defp execute_commands([command], state), do: execute(command, state)

  defp execute(
         {:dispatch, id, role, {:next, {:recover, routes}} = binding, :request, cap},
         state
       ) do
    %{walk: %{ctx: %{request: request} = ctx}} = state
    budget = Budget.cap_deadline(request.budget, cap - ctx.started_at_us)

    state = %{
      request(state, %{request | budget: budget})
      | recovery: {id, :alternate_unavailable}
    }

    case Shell.recover_missing(routes, state.walk) do
      {:ok, walk} ->
        candidate(skipped(%{state | walk: walk}), id, role, binding)

      {:refused, refusal, walk} ->
        walk = Shell.effect({:release_answer, :held, :profile_not_found}, walk)
        Shell.finish({:capture_refused, refusal}, walk)

      {:unavailable, walk} ->
        refuse(%{state | walk: walk}, id, binding, :no_candidate)
    end
  end

  defp execute({:dispatch, id, role, {:next, {:fallback, _}} = binding, :request, _}, state),
    do: candidate(action(state, binding), id, role, binding)

  defp execute({:dispatch, id, role, binding, :request, _}, %{walk: walk} = state) do
    case Shell.caller_and_deadline(walk.ctx, walk.guard) do
      :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
      :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
      :ok -> candidate(action(state, binding), id, role, binding)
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

  defp candidate(%{walk: walk} = state, id, :hedge, binding) do
    state = %{state | peek: {id, walk.source, walk.passed_over}}
    take(state, id, :hedge, binding)
  end

  defp candidate(state, id, role, binding), do: take(state, id, role, binding)

  # The hedge pops what the serial walk would pop now, and the walk is restored after it.
  defp take(%{walk: walk} = state, id, role, binding) do
    case Shell.take_candidate(walk.source, walk.ctx, walk.guard, walk.passed_over) do
      {%Channel{} = channel, rest, ctx, held} ->
        cond do
          role == :hedge and racing?(state, channel) ->
            walk = %{walk | ctx: ctx, source: rest, passed_over: held}
            refuse(%{state | walk: walk}, id, binding, {:route, :instance_racing})

          role != :hedge and held_hedge?(state, channel) ->
            walk = %{walk | ctx: ctx, source: rest, passed_over: held}
            take_hedge(%{state | walk: walk}, id, binding)

          true ->
            state = ask_again(state, channel)
            sent_candidate(state, id, role, binding, {channel, rest, ctx, held})
        end

      other ->
        no_channel(state, id, binding, other)
    end
  end

  defp sent_candidate(%{walk: walk} = state, id, role, binding, {channel, rest, ctx, held}) do
    ctx = if is_nil(state.fallback), do: ctx, else: moved_on(ctx, state)
    walk = %{walk | ctx: ctx, channel: channel, source: rest, passed_over: held}
    state = %{state | walk: walk, fallback: nil}

    case Shell.caller_and_deadline(ctx, walk.guard) do
      :caller_abandoned -> refuse(state, id, binding, {:request, :caller_abandoned})
      :deadline_exhausted -> refuse(state, id, binding, {:request, :deadline_exhausted})
      :ok -> gate(state, id, role, binding)
    end
  end

  defp no_channel(%{walk: walk} = state, id, binding, result) do
    case result do
      {nil, {:capture_refused, refusal}, ctx, _held} ->
        case Shell.caller_and_deadline(ctx, walk.guard) do
          :ok ->
            state = stop_runs(%{state | walk: %{walk | ctx: ctx}})
            {walk, _attempts} = retire_runner_error(state.walk, state.attempts)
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

  # The serial walk reaches the hedge's candidate while the hedge is in flight or holds a result
  # other than a missing block, and takes the hedge as its attempt there.
  defp held_hedge?(%{hedge: %{route: route, state: state}}, channel)
       when state in [:running, :ended],
       do: route(channel) == route

  defp held_hedge?(_state, _channel), do: false

  defp take_hedge(%{hedge: hedge, walk: %{ctx: ctx} = walk} = state, id, binding) do
    ctx = if is_nil(state.fallback), do: ctx, else: moved_on(ctx, state)
    ctx = attempted(ctx, hedge.route)
    fallback = if fallback_result?(state, hedge), do: hedge.id

    state = %{
      state
      | walk: %{walk | ctx: ctx},
        hedge: %{hedge | state: :taken},
        fallback: fallback
    }

    step(state, {:result, id, {:predispatch, binding, {:route, :hedge}, nil}})
  end

  defp fallback_result?(%{attempts: attempts}, %{id: id, state: :ended}),
    do: match?(%{kind: :fallback}, Map.get(attempts, id))

  defp fallback_result?(_state, _hedge), do: false

  # After a hedge found the block missing, the serial walk sends to its candidate again, and the
  # budget admits that one repeat send.
  defp ask_again(%{hedge: %{route: route, state: :ask_again} = hedge} = state, channel) do
    if route(channel) == route,
      do: %{state | hedge: %{hedge | state: :taken}, return: route},
      else: state
  end

  defp ask_again(state, _channel), do: state

  defp route(%Channel{instance_id: instance, transport: transport}), do: {instance, transport}

  # A route the hedge tried stays in the walk until the serial walk reaches it.
  defp unattempted(%{request: request} = ctx, route) do
    routes = Map.delete(request.attempted_instance_transports, route)
    %{ctx | request: %{request | attempted_instance_transports: routes}}
  end

  defp attempted(%{request: request} = ctx, route) do
    routes = Map.put(request.attempted_instance_transports, route, true)
    %{ctx | request: %{request | attempted_instance_transports: routes}}
  end

  # A send the hedge cannot make is dropped; the walk keeps the candidate for the serial walk.
  defp wait(state, _channel, id, binding),
    do: refuse(state, id, binding, {:route, :refused_beside})

  # A hedge goes to another upstream instance, whatever its transport.
  defp racing?(%{runs: runs}, %Channel{instance_id: instance}),
    do: Enum.any?(runs, fn {_id, run} -> run.fields.channel.instance_id == instance end)

  defp gate(%{walk: %{ctx: ctx, channel: channel, source: rest}} = state, id, role, binding) do
    if ctx.opts.provider_override == nil and is_list(rest) and
         Shell.learned_method_refused?(ctx, channel) and
         not Enum.all?(rest, &Shell.learned_method_refused?(ctx, &1)) do
      refuse(state, id, binding, {:route, :demote})
    else
      case Budget.admit_candidate(ctx.request.budget, RequestContext.since_start_us(ctx)) do
        {:ok, budget} ->
          validate(request(state, %{ctx.request | budget: budget}), id, role, binding)

        {:error, reason} ->
          refuse(state, id, binding, {:request, reason})
      end
    end
  end

  defp validate(%{walk: walk} = state, id, role, binding) do
    beside? = role == :hedge

    case Shell.admit(walk, state.bypass?) do
      {:ok, walk} ->
        reserve(%{state | walk: walk}, id, role, binding)

      {:rejected, :observed} ->
        refuse(skipped(state), id, binding, {:route, :pass_over})

      {:rejected, :declared} ->
        refuse(skipped(state), id, binding, {:route, :declared})

      {:error, _reason} when beside? ->
        wait(state, walk.channel, id, binding)

      {:error, reason} ->
        refuse(skipped(state, breaker_reason(reason)), id, binding, {:route, :walk_on})
    end
  end

  defp breaker_reason(:half_open_busy), do: :circuit_open
  defp breaker_reason(:admission_timeout), do: :breaker_admission_timeout
  defp breaker_reason(:admission_unavailable), do: :breaker_unavailable
  defp breaker_reason(:unidentified), do: nil
  defp breaker_reason(reason), do: reason

  defp reserve(%{walk: %{ctx: ctx} = walk, return: return} = state, id, role, binding) do
    beside? = role == :hedge

    with {:ok, route, now, fallback} <- Shell.reservation(walk),
         {:ok, budget, timeout} <- reserve_send(ctx.request.budget, route, now, fallback, return),
         {:ok, lease} <- Shell.dispatch_capacity(state.capacity_adapter, walk) do
      state = request(state, %{ctx.request | budget: budget})
      hedge_at = hedge_at(state, budget, timeout, fallback, now)
      deadline = Budget.attempt_deadline_us(budget, now, timeout)
      activate(state, id, role, binding, {deadline, hedge_at}, lease)
    else
      {:deny, _retry, _reason} when beside? ->
        wait(%{state | walk: Shell.effect(:abandon_receipt, walk)}, walk.channel, id, binding)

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

  defp reserve_send(budget, {instance, transport} = route, now, fallback, route),
    do: Budget.reserve_return(budget, instance, transport, now, fallback)

  defp reserve_send(budget, {instance, transport}, now, fallback, _return),
    do: Budget.reserve_dispatch(budget, instance, transport, now, fallback)

  defp hedge_at(%{engine: %{hedge: :budgeted}, walk: walk}, budget, timeout, fallback, now) do
    case Budget.hedge_after_ms(budget, timeout, fallback, Shell.route_latency(walk)) do
      {:some, after_ms} -> walk.ctx.started_at_us + now + after_ms * 1_000
      :none -> :none
    end
  end

  defp hedge_at(_state, _budget, _timeout, _fallback, _now), do: :none

  defp activate(state, id, role, binding, {deadline, hedge_at}, lease) do
    case prepare_send(state, deadline, lease) do
      {:ok, prepared} ->
        send_attempt(prepared, id, role, binding, lease, hedge_at)

      {:error, walk} ->
        refused = release(%{state | walk: Shell.effect(:abandon_receipt, walk)})

        if role == :hedge,
          do: wait(refused, walk.channel, id, binding),
          else: refuse(skipped(refused, :breaker_receipt_stale), id, binding, {:route, :walk_on})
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

  defp send_attempt(%{walk: walk, runs: runs} = state, id, role, binding, lease, :none)
       when map_size(runs) == 0 do
    {observed, report, walk} = dispatch(walk, lease)
    sent(%{state | walk: walk}, id, binding, observed, Map.put(report, :role, role))
  end

  defp send_attempt(%{walk: walk} = state, id, role, binding, lease, hedge_at) do
    state = trap(state)
    state = runs(hedge_sent(state, id, role), state.runs)

    run = %{
      lease: lease,
      role: role,
      binding: binding,
      hedge_at: hedge_at,
      fields: Map.take(walk, @attempt_fields),
      context: Map.take(walk.ctx, @attempt_context)
    }

    case start_candidate(walk, lease) do
      {:running, owned, span} ->
        run = Map.merge(run, %{owned: owned, span: span})
        await(runs(state, Map.put(state.runs, id, run)))

      {:ended, outcome} ->
        completed(state, id, run, outcome)
    end
  end

  # The hedge leaves its candidate next in the walk, where the serial walk reaches it.
  defp hedge_sent(%{peek: {id, source, passed_over}, walk: walk} = state, id, :hedge) do
    hedge = %{id: id, route: route(walk.channel), state: :running}
    %{state | peek: nil, hedge: hedge, walk: %{walk | source: source, passed_over: passed_over}}
  end

  defp hedge_sent(state, _id, _role), do: state

  defp start_candidate(walk, lease) do
    Shell.start_candidate(walk)
  catch
    kind, reason ->
      ProviderCapacity.release(lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # One attempt in flight hedges at its hedge point; every racing attempt reports when it ends.
  # While attempts race, a linked shutdown abandons the request like a departed caller.
  defp await(%{runs: runs} = state) do
    owned = Map.new(runs, fn {id, run} -> {id, run.owned} end)

    case RequestOwner.await(owned, hedge_at(runs), state.trap) do
      {:ended, id, outcome} ->
        {run, runs} = Map.pop!(runs, id)
        completed(runs(state, runs), id, run, Shell.ended_candidate(run.span, outcome))

      :caller_gone ->
        step(state, {:abort, :caller_gone})

      :timeout ->
        [{id, run}] = Map.to_list(runs)
        step(%{state | runs: %{id => %{run | hedge_at: :none}}}, :timeout)
    end
  end

  defp hedge_at(runs) when map_size(runs) == 1 do
    case Map.values(runs) do
      [%{hedge_at: :none}] -> :infinity
      [%{hedge_at: at}] -> at
    end
  end

  defp hedge_at(_runs), do: :infinity

  defp completed(state, id, run, outcome) do
    ProviderCapacity.release(run.lease)
    {observed, report, walk} = Shell.complete_candidate(attempt_walk(state.walk, run), outcome)
    state = untrap(%{state | walk: walk, last_completed: id})
    sent(state, id, run.binding, observed, Map.put(report, :role, run.role))
  end

  # An attempt sent before the one that settled the request was overtaken and records a
  # deadline at this moment; a later one, or any at the caller's exit, is cancelled. One whose
  # completion was already queued keeps it. Its response bytes are released, since the request
  # is served by another attempt or by no one.
  defp cancel_run(state, id, reason) do
    case Map.pop(state.runs, id) do
      {nil, _runs} ->
        state

      {run, runs} ->
        state = runs(state, runs)
        stop = stop_reason(reason, id, state.last_completed)
        outcome = stop_run(run, stop)
        Capacity.release(outcome.result, :hedge_lost)

        {observed, _report, walk} =
          Shell.complete_candidate(attempt_walk(state.walk, run), outcome)

        :ok = probe_overtaken(stop, observed, walk)
        entry = Map.merge(raced_entry(observed, stop), role(run.role))
        position = if reason == :winner, do: :before_last, else: :last
        ctx = RequestContext.runner_raced(state.walk.ctx, observed, entry, position)
        untrap(%{state | walk: %{state.walk | ctx: ctx}})
    end
  end

  defp stop_run(run, stop) do
    Shell.ended_candidate(run.span, RequestOwner.stop(run.owned, stop))
  after
    ProviderCapacity.release(run.lease)
  end

  # An attempt cut short by a faster one gives its breaker nothing but asks for the probe its
  # timeout would have, so a provider that stopped answering still leaves the rotation once its
  # probes time out, while a slow one that answers them stays.
  defp probe_overtaken(
         :overtaken,
         %{breaker_effect: :none, ending: Ending.deadline(dispatch_certainty: :dispatched)},
         walk
       ) do
    _walk = Shell.effect(:request_probe, walk)
    :ok
  end

  defp probe_overtaken(_stop, _observed, _walk), do: :ok

  defp raced_entry(%{ending: Ending.response(kind: :success)}, _stop),
    do: %{outcome: :success, category: nil, code: nil}

  defp raced_entry(%{ending: Ending.response()} = observed, _stop) do
    {category, code} = Request.attempt_error_summary(observed.error)
    %{outcome: :error, category: category, code: code}
  end

  defp raced_entry(_observed, stop), do: %{outcome: stop, category: nil, code: nil}

  defp stop_runs(%{runs: runs} = state),
    do: Enum.reduce(Map.keys(runs), state, &cancel_run(&2, &1, :revoked))

  defp stop_reason(:caller, _id, _settled) do
    if RequestOwner.shutdown_requested?(), do: :owner_shutdown, else: :caller_abandoned
  end

  defp stop_reason(:revoked, _id, _settled), do: :superseded
  defp stop_reason(:deadline, _id, _settled), do: :overtaken
  defp stop_reason(:winner, id, settled) when is_integer(settled) and id < settled, do: :overtaken
  defp stop_reason(:winner, _id, _settled), do: :superseded

  defp role(:hedge), do: %{role: :hedge}
  defp role(_role), do: %{}

  # Racing attempts run in linked transport tasks, so exits are trapped from the first race
  # until the last racing attempt ends.
  defp trap(%{trap: nil} = state), do: %{state | trap: Process.flag(:trap_exit, true)}
  defp trap(state), do: state

  defp runs(state, runs) do
    Process.put(@race, {state.trap, runs})
    %{state | runs: runs}
  end

  defp untrap(%{runs: runs, trap: trap} = state) when map_size(runs) == 0 and is_boolean(trap) do
    Process.delete(@race)
    Process.flag(:trap_exit, trap)
    unless trap, do: propagate_exits()
    %{state | trap: nil}
  end

  defp untrap(state), do: state

  # A linked exit that arrived while exits were trapped takes effect once the race is over.
  defp propagate_exits do
    receive do
      {:EXIT, _pid, :normal} -> propagate_exits()
      {:EXIT, _pid, reason} -> exit(reason)
    after
      0 -> :ok
    end
  end

  defp attempt_walk(%{ctx: ctx} = walk, %{fields: fields, context: context}),
    do: Map.merge(%{walk | ctx: Map.merge(ctx, context)}, fields)

  defp sent(%{walk: walk} = state, id, binding, observed, report) do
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

  defp result(%{walk: walk} = state, id, binding, observed, report) do
    route = observed.route

    cond do
      Ending.authoritative_not_dispatched?(observed.ending) and
          not match?(Ending.deadline(), observed.ending) ->
        state = recovered(release(state), :alternate_failed)
        ctx = note_failure(walk.ctx, walk.attempt)
        state = %{state | walk: %{state.walk | ctx: %{ctx | request: state.walk.ctx.request}}}
        beside? = running_hedge?(state, id)
        state = if beside?, do: %{state | hedge: %{state.hedge | state: :dropped}}, else: state

        case report.refusal do
          {:refused, delay, elapsed} when beside? ->
            ctx = RequestContext.runner_refusal(state.walk.ctx, walk.channel, delay, elapsed)
            wait(%{state | walk: %{state.walk | ctx: ctx}}, walk.channel, id, binding)

          {:refused, delay, elapsed} ->
            ctx = RequestContext.runner_refusal(state.walk.ctx, walk.channel, delay, elapsed)

            refuse(
              %{state | walk: %{state.walk | ctx: ctx}},
              id,
              binding,
              {:quota, :upstream_request_budget_exhausted},
              delay
            )

          _refusal when beside? ->
            wait(state, walk.channel, id, binding)

          _refusal ->
            refuse(state, id, binding, {:route, {:attempt_refused, :unsent}})
        end

      report.disposition in [:retry, :error] ->
        rejected(state, id, observed, report)

      report.disposition == :ok ->
        success = %{outcome: :success, category: nil, code: nil}
        state = record(state, report.role, observed, success)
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

      running_hedge?(state, id) ->
        hedge_failed(state, id, observed, report)

      true ->
        {attempt, translation} = failure(walk, observed, report.details)
        refused? = history_refusal?(walk.ctx, observed, report.details)

        {state, evidence} =
          if match?(Ending.deadline(dispatch_certainty: :not_dispatched), observed.ending) do
            {release(state), %{budget_effect: :release}}
          else
            state = record_failure(state, report.role, observed, attempt, translation)
            failure_evidence(state, observed, refused?)
          end

        ordered = Shell.effect(:order_source, %{walk | ctx: state.walk.ctx})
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

  defp running_hedge?(%{hedge: %{id: id, state: :running}}, id), do: true
  defp running_hedge?(_state, _id), do: false

  # A failed hedge leaves the walk as the serial walk has it. One that found the block missing
  # leaves its candidate to be asked again; any other failure waits for the serial walk to reach
  # its candidate.
  defp hedge_failed(%{walk: walk, hedge: hedge} = state, id, observed, report) do
    {attempt, translation} = failure(walk, observed, report.details)

    {state, evidence, next} =
      if match?(Ending.deadline(dispatch_certainty: :not_dispatched), observed.ending) do
        {release(state), %{budget_effect: :release}, :dropped}
      else
        state = record_failure(state, :hedge, observed, attempt, translation)
        {state, evidence} = failure_evidence(state, observed, false)
        ordered = Shell.effect(:order_source, %{walk | ctx: state.walk.ctx})
        {steer, _ordered} = Shell.missing_steer(ordered, attempt.kind, report.recovery, observed)
        {state, Map.merge(evidence, steer), if(steer == %{}, do: :ended, else: :ask_again)}
      end

    ctx = unattempted(state.walk.ctx, hedge.route)
    kind = if attempt.kind == :guarded, do: :terminal, else: attempt.kind
    evidence = Map.merge(evidence, translation)

    state = %{
      state
      | walk: %{state.walk | ctx: ctx},
        attempts: Map.put(state.attempts, id, attempt),
        hedge: %{hedge | state: next}
    }

    step(state, {:result, id, {:failure, observed.route, attempt.error.category, kind, evidence}})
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

        {%{walk | ctx: ctx, passed_over: []}, :retry,
         %{outcome: :error, category: category, code: code, exhaustion_category: category}}
      else
        {walk, :stop, %{outcome: :success, category: nil, code: nil}}
      end

    state = %{state | walk: walk, attempts: Map.put(state.attempts, id, attempt)}

    step(
      record(state, report.role, observed, summary),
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
    indeterminate? = SignedSend.indeterminate?(walk.ctx, observed)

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
       ),
       do: Shell.prunable_history_read?(ctx) and history_wording?(ctx.method, details)

  defp history_refusal?(_ctx, _observed, _details), do: false

  # Logs reads accept only exact client refusals; broad wording would free range limits.
  defp history_wording?("eth_getLogs", details), do: Classify.logs_history_refusal?(details)

  defp history_wording?(_method, details), do: Classify.constraint_kind(details) == :archival

  defp fallback_source(walk, true), do: Shell.history_fallback_source(walk)
  defp fallback_source(walk, false), do: Shell.fallback_source(walk)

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

  defp record_failure(state, role, observed, attempt, translation) do
    {category, code} =
      case attempt.translation do
        {:capability_refusal, error} -> {error.category, error.code}
        _ -> Request.attempt_error_summary(observed.error)
      end

    record(state, role, observed, %{
      outcome: :error,
      category: category,
      code: code,
      exhaustion_category:
        if(Map.has_key?(translation, :range_cap), do: :log_range_limit, else: category)
    })
  end

  defp record(%{walk: walk} = state, role, observed, attempt) do
    attempt = Map.merge(attempt, role(role))
    %{state | walk: %{walk | ctx: RequestContext.runner_attempt(walk.ctx, observed, attempt)}}
  end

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
