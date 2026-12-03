defmodule Lasso.RPC.RequestPipeline do
  @moduledoc """
  Orchestrates RPC request execution with provider selection, retries, and failover.

  This module provides a unified pipeline for executing JSON-RPC requests across
  multiple providers and transports (HTTP/WebSocket). Key features:

  - Single execution path for both normal routing and provider overrides
  - Automatic failover on retriable errors
  - Circuit breaker integration per provider/transport
  - Full observability via RequestContext

  ## Return Type Contract

  All functions return 3-tuples:
  - `{:ok, result, ctx}` - Success with result and updated context
  - `{:error, %JError{}, ctx}` - Failure with typed error and updated context

  The executed channel is stored in `ctx.executed_channel` for observability,
  """

  require Logger

  alias Lasso.Config.{ChainConfig, MethodConstraints}
  alias Lasso.Core.Request.{ExecutionScope, RequestOwner, TransactionConfirmation}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.AdmissionReceipt
  alias Lasso.Core.Support.{ClaimAudit, CredentialHealth, LogRangeLimit, TransactionOutcome}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{CandidateListing, ChainIdentity, ProbeCoordinator}

  alias Lasso.RPC.{
    AttemptIdentity,
    AttemptProjection,
    AttemptTerminal,
    BoundedIdentifier,
    Channel,
    ExecutionEnding,
    ExecutionEnvelope,
    ExecutionProjector,
    Facts,
    HeadPolicy,
    MissingBlock,
    NullRecovery,
    PreparedRequest,
    ProviderKnowledge,
    RequestAnalysis,
    RequestContext,
    RequestProjection,
    RequestTerminal,
    RoutingPlan,
    Selection,
    Selection.CandidateCursor,
    Selection.Exhaustion,
    Selection.SiblingLast,
    StaleHedge
  }

  alias Lasso.RPC.ProviderKnowledge.Decision, as: LearningDecision

  alias Lasso.RPC.ProviderKnowledge.ShadowAgreement

  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.RequestOptions
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.RoutingEvidence.Workload
  alias LassoCore.{Budget, Ending, ErrorChoice, Request}

  require LassoCore.ErrorChoice

  # Type definitions
  @type chain_id :: pos_integer()
  @type method :: String.t()
  @type params :: list() | map()
  @type result :: {:ok, any(), RequestContext.t()} | {:error, JError.t(), RequestContext.t()}

  # A channel source is a function that returns channels to try
  @type candidates :: [Channel.t()] | CandidateCursor.t()
  @type selection_source :: candidates() | {:unavailable, map()}
  @type channel_source :: (RequestContext.t() -> selection_source())

  # Configuration
  @max_channel_candidates 10

  # Reasons a channel was skipped before dispatch; requests ending on one report admission_unavailable.
  @admission_causes [
    :chain_identity_rejected,
    :breaker_receipt_stale,
    :breaker_admission_timeout,
    :breaker_unavailable,
    :circuit_open
  ]

  @doc """
  Execute an RPC request using transport-agnostic channels.

  This is the main entry point for request execution. It handles:
  - Provider selection (or override)
  - Automatic failover on retriable errors
  - Circuit breaker integration
  - Full observability tracking

  ## Options

  Takes a `RequestOptions` struct with:
  - `strategy` - Routing strategy (:fastest, :load_balanced, :balanced_fast, :priority)
  - `provider_override` - Force specific provider (optional)
  - `transport` - Transport preference (:http, :ws, :both)
  - `failover_on_override` - Retry on other providers if override fails
  - `timeout_ms` - Total request-envelope timeout in milliseconds
  - `request_id` - Request tracing ID (optional)
  - `request_context` - Pre-created RequestContext (optional)

  ## Examples

      {:ok, result, ctx} = execute_via_channels(
        1,
        "eth_blockNumber",
        [],
        %RequestOptions{strategy: :fastest}
      )
      # ctx.executed_channel contains the channel that succeeded

      {:error, %JError{}, ctx} = execute_via_channels(
        1,
        "eth_call",
        [],
        %RequestOptions{provider_override: "failing_provider"}
      )
  """

  @spec execute_via_channels(chain_id(), method(), params(), RequestOptions.t()) :: result()
  def execute_via_channels(chain_id, method, params, %RequestOptions{} = opts)
      when is_integer(chain_id) and chain_id > 0 do
    execute_owned(ExecutionScope.local(self()), chain_id, method, params, opts)
  end

  @doc "Executes a request inside an explicitly owned and caller-guarded scope."
  @spec execute_owned(
          ExecutionScope.t(),
          chain_id(),
          method(),
          params(),
          RequestOptions.t()
        ) :: result()
  def execute_owned(
        execution_scope,
        chain_id,
        method,
        params,
        %RequestOptions{} = opts
      )
      when is_integer(chain_id) and chain_id > 0 do
    caller_guard = ExecutionScope.open(execution_scope)

    try do
      Lasso.Observability.Tracing.request(chain_id, method, opts, fn ->
        execute_owned_request(execution_scope, caller_guard, chain_id, method, params, opts)
      end)
    after
      ExecutionScope.close(caller_guard)
    end
  end

  defp execute_owned_request(execution_scope, caller_guard, chain_id, method, params, opts) do
    ctx = initialize_context(chain_id, method, params, opts)
    ctx = %{ctx | block_facts: RequestAnalysis.block_facts(method, params)}

    rpc_request = build_rpc_request(method, params, ctx, opts)

    ctx =
      RequestContext.initialize_execution(
        ctx,
        rpc_request,
        opts.timeout_ms,
        opts,
        ExecutionScope.deadline_us(execution_scope)
      )

    preparation = %{
      ctx: ctx,
      guard: caller_guard,
      rpc_request: rpc_request,
      chain_id: chain_id,
      opts: opts
    }

    {:method, method_allowance(method)}
    |> prepare(ctx.request, preparation)
    |> TransactionConfirmation.confirm(
      execution_scope,
      caller_guard,
      &execute_owned/5,
      &request_projection_route/1,
      &transaction_route_channel/2
    )
    |> finalize_request_terminal()
  end

  defp transaction_route_channel(ctx, route) do
    get_provider_channels(
      route.provider_id,
      route.transport,
      RequestContext.deadline_us(ctx),
      ctx.routing_capture
    )
    |> List.first()
  end

  # The request machine decides each step of preparation; the shell performs its command and
  # answers with what it observed. The machine's state joins the context once preparation ends.
  defp prepare(observation, request, preparation) do
    {request, [command]} = Request.step(request, observation)
    perform(command, request, preparation)
  end

  defp perform(:initialize_head, request, %{ctx: ctx} = preparation),
    do: prepare(:head_initialized, request, %{preparation | ctx: HeadPolicy.initialize(ctx)})

  defp perform(:capture_route, request, %{ctx: ctx, guard: caller_guard} = preparation) do
    ctx = capture_routing(ctx)

    prepare({:route_captured, request_openness(ctx, caller_guard)}, request, %{
      preparation
      | ctx: ctx
    })
  end

  defp perform(:prepare_payload, request, %{ctx: ctx, guard: caller_guard} = preparation) do
    case prepare_request(request, preparation.rpc_request) do
      {:ok, prepared_request} ->
        ctx = RequestContext.set_prepared_request(ctx, prepared_request)

        prepare(
          {:payload, :ok, request_openness(ctx, caller_guard)},
          request,
          %{preparation | ctx: ctx}
        )

      {:error, reason} ->
        prepare({:payload, :invalid}, request, Map.put(preparation, :invalid_payload, reason))
    end
  end

  defp perform(:check_override, request, %{ctx: ctx, opts: opts} = preparation) do
    case provider_override(opts, ctx) do
      :ok ->
        prepare({:override, :ok, pin(opts)}, request, preparation)

      :missing ->
        scope = pin_scope(ctx.routing_capture, opts.provider_override)
        prepare({:override, :missing, scope}, request, preparation)
    end
  end

  defp perform(:check_local, request, %{ctx: ctx, guard: caller_guard} = preparation) do
    case Lasso.BlockPublication.Admission.choose(%{ctx | request: request}, caller_guard) do
      {:continue, ctx} ->
        prepare({:local, :continue, request_openness(ctx, caller_guard)}, request, %{
          preparation
          | ctx: ctx
        })

      {:ok, result, ctx} ->
        preparation = Map.put(%{preparation | ctx: ctx}, :local, result)
        prepare({:local, :served, request_openness(ctx, caller_guard)}, request, preparation)

      {:error, closed, ctx} when closed in [:caller_abandoned, :deadline_exhausted] ->
        prepare({:local, :closed, closed}, request, %{preparation | ctx: ctx})

      {:error, error, ctx} ->
        prepare({:local, :error}, request, Map.put(%{preparation | ctx: ctx}, :local, error))
    end
  end

  defp perform(:serve_local, request, %{ctx: ctx, local: result}) do
    ctx =
      %{ctx | request: request, selection_reason: "served_locally"}
      |> RequestContext.add_upstream_latency(0)
      |> RequestContext.record_success(result)

    {:ok, result, ctx}
  end

  defp perform(:return_local_error, request, %{ctx: ctx, local: error}),
    do: finalize_error(error, %{ctx | request: request})

  defp perform(:select, request, %{ctx: ctx, opts: opts, guard: caller_guard}),
    do: select(build_channel_source(opts), %{ctx | request: request}, caller_guard)

  defp perform(:refuse_method, request, %{ctx: ctx}),
    do: finalize_error(product_policy_error(), %{ctx | request: request})

  defp perform(:refuse_payload, request, %{ctx: ctx, invalid_payload: reason}),
    do: finalize_prepare_error(reason, %{ctx | request: request})

  defp perform({:refuse_pin, refusal}, request, %{ctx: ctx} = preparation),
    do: finalize_error(pin_error(refusal, preparation), %{ctx | request: request})

  defp perform({:close, :caller_abandoned}, request, %{ctx: ctx}),
    do: finalize_caller_abandoned(%{ctx | request: request})

  defp perform({:bounded, reason}, request, %{ctx: ctx}),
    do: finalize_bounded_error(%{ctx | request: request}, reason)

  defp method_allowance(method),
    do: if(MethodConstraints.disallowed?(method), do: :disallowed, else: :allowed)

  defp pin(%RequestOptions{provider_override: nil}), do: :unpinned
  defp pin(%RequestOptions{}), do: :pinned

  # The request is narrowed once, as soon as it is classified, to the providers its route lets
  # it reach; every later selection, pin, lookup and retry hint reads that view.
  defp capture_routing(
         %{routing_capture: nil, request: %{budget: %{execution_safety: class}}} = ctx
       ) do
    capture =
      ctx.routing_profile
      |> Selection.capture(ctx.chain_id)
      |> Selection.route(ctx.method, class)

    %{ctx | routing_capture: capture}
  end

  defp capture_routing(ctx), do: ctx

  defp pin_scope({:ok, _snapshot, %{route: %{mode: :only} = route}}, provider_id),
    do: {:only_route, if(provider_id in route.providers, do: :member, else: :outside)}

  defp pin_scope({:ok, _snapshot, %{routing: routing}}, provider_id),
    do:
      {:shared_route,
       if(ChainConfig.Routing.reserved?(routing, provider_id), do: :reserved, else: :open)}

  defp pin_scope(_capture, _provider_id), do: :uncaptured

  defp pin_error(refusal, %{ctx: ctx, chain_id: chain_id, opts: opts}) do
    provider_id = opts.provider_override
    data = %{provider_id: provider_id, chain_id: chain_id, profile: opts.profile}

    {message, data} =
      case refusal do
        :outside_route ->
          {:ok, _snapshot, plan} = ctx.routing_capture
          route = RoutingPlan.route_metadata(plan)

          {"Provider '#{provider_id}' is outside the #{route.key} route on chain #{chain_id}",
           Map.merge(data, %{reason: "pin_outside_route", route: route})}

        :reserved ->
          {"Provider '#{provider_id}' is reserved for the routes that name it on chain #{chain_id}",
           Map.put(data, :reason, "provider_reserved")}

        :not_found ->
          {"Provider '#{provider_id}' not found", data}
      end

    JError.new(-32_602, message, category: :invalid_params, retriable?: false, data: data)
  end

  defp routing_selection_options(ctx), do: [captured_selection: ctx.routing_capture]

  defp product_policy_error do
    JError.new(-32_601, "Method not supported by proxy",
      category: :method_not_found,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  defp provider_override(
         %RequestOptions{captured_channel: channel, request_origin: :system},
         _ctx
       )
       when not is_nil(channel),
       do: :ok

  defp provider_override(%RequestOptions{provider_override: nil}, _ctx), do: :ok

  defp provider_override(%RequestOptions{provider_override: provider_id}, ctx) do
    case Selection.provider(ctx.routing_capture, provider_id) do
      {:ok, _snapshot, _provider, _instance} -> :ok
      {:error, _} -> :missing
    end
  end

  @spec select(channel_source(), RequestContext.t(), ExecutionScope.CallerGuard.t() | nil) ::
          result()
  defp select(channel_source, ctx, caller_guard) do
    ctx = if ctx.request_start_ms, do: ctx, else: RequestContext.mark_request_start(ctx)

    # Facts belong to one selection phase. Only this phase's cursor may supply
    # them, so list, override and unavailable phases carry none.
    ctx = %{ctx | request_facts: nil}

    # Get channels from the source
    ctx = RequestContext.mark_selection_start(ctx)

    source = get_channels_from_source(channel_source, ctx)

    candidates =
      case source do
        {:unavailable, _} -> []
        candidates -> candidates
      end

    {selected, remaining, candidate_labels, ctx, ending} = prepare_candidates(candidates, ctx)

    ctx =
      RequestContext.mark_selection_end(ctx,
        candidates: ctx.candidate_providers ++ candidate_labels,
        selected: selected
      )

    walk(
      {:selected, found(selected, ending), request_openness(ctx, caller_guard)},
      new_walk({selected, remaining}, ctx, caller_guard, source)
    )
  end

  @spec get_channels_from_source(channel_source(), RequestContext.t()) :: selection_source()
  defp get_channels_from_source(channel_source, ctx), do: channel_source.(ctx)

  defp retain_learning_decision(existing, decision),
    do: LearningDecision.retain(existing, decision)

  # Builds a function that returns channels to try. Params are read from the RequestContext the
  # function receives rather than captured here.
  @spec build_channel_source(RequestOptions.t()) :: channel_source()
  defp build_channel_source(%RequestOptions{} = opts) do
    opts.request_origin
    |> Request.source(
      presence(opts.captured_channel),
      presence(opts.provider_override),
      opts.failover_on_override not in [nil, false]
    )
    |> channel_source(opts)
  end

  defp channel_source(:captured, %RequestOptions{captured_channel: channel}) do
    fn _ctx ->
      case channel do
        %Channel{} -> [channel]
        {:unavailable, _} = unavailable -> unavailable
      end
    end
  end

  defp channel_source(:selection, %RequestOptions{profile: profile} = opts) do
    fn %RequestContext{chain_id: chain_id} = ctx ->
      {method, params} = HeadPolicy.selection_request(ctx)

      Selection.select_channel_candidates(
        profile,
        chain_id,
        method,
        routing_selection_options(ctx) ++
          captured_block_options(ctx) ++
          HeadPolicy.selection_options(ctx) ++
          [
            strategy: opts.strategy,
            transport: opts.transport || :both,
            limit: @max_channel_candidates,
            attempted_instances:
              Enum.map(Map.keys(ctx.request.attempted_instance_transports), &elem(&1, 0)),
            params: params,
            request_origin: opts.request_origin,
            deadline_us: RequestContext.deadline_us(ctx)
          ]
      )
    end
  end

  defp channel_source(
         {:pinned, failover},
         %RequestOptions{provider_override: provider_id, profile: profile} = opts
       ) do
    fn %RequestContext{chain_id: chain_id} = ctx ->
      {method, params} = HeadPolicy.selection_request(ctx)
      deadline_us = RequestContext.deadline_us(ctx)

      primary_channels =
        get_provider_channels(
          provider_id,
          opts.transport,
          deadline_us,
          ctx.routing_capture
        )

      case failover do
        :with_failover ->
          failover_channels =
            Selection.select_channels(
              profile,
              chain_id,
              method,
              routing_selection_options(ctx) ++
                captured_block_options(ctx) ++
                [
                  strategy: opts.strategy,
                  transport: :both,
                  exclude: [provider_id],
                  request_origin: opts.request_origin,
                  limit: @max_channel_candidates,
                  attempted_instances:
                    Enum.map(Map.keys(ctx.request.attempted_instance_transports), &elem(&1, 0)),
                  deadline_us: deadline_us,
                  params: params
                ]
            )

          primary_channels ++ failover_channels

        :alone ->
          primary_channels
      end
    end
  end

  # Continuity may select for a different block; its phase captures its own facts.
  defp captured_block_options(%RequestContext{head_policy: nil, block_facts: facts}),
    do: [block_facts: facts]

  defp captured_block_options(_ctx), do: []

  defp presence(nil), do: :none
  defp presence(_value), do: :some

  defp found(%Channel{}, _ending), do: :some
  defp found(nil, :done), do: :none
  defp found(nil, :stale), do: :stale

  defp new_walk(source, ctx, caller_guard, selection) do
    %{
      source: source,
      selection: selection,
      ctx: ctx,
      passed_over: [],
      guard: caller_guard,
      channel: nil,
      rest: nil,
      receipt: nil,
      identity: nil,
      attempt_deadline_us: nil,
      attempt: nil,
      original: nil
    }
  end

  # The request machine decides each turn of the walk; the shell performs its commands in order
  # and answers with what it observed.
  defp walk(observation, %{ctx: ctx} = walk) do
    {request, commands} = Request.step(ctx.request, observation)
    run(commands, %{walk | ctx: %{ctx | request: request}})
  end

  defp run([:abandon_receipt | commands], walk) do
    abandon_unclaimed(walk.receipt)
    run(commands, walk)
  end

  defp run([command], walk), do: walk_command(command, walk)

  defp next(%{ctx: ctx, guard: caller_guard} = walk),
    do: walk({:next, request_openness(ctx, caller_guard)}, walk)

  # What follows an attempt is decided by the request's event rules, which ask for facts.
  defp decide(event, %{ctx: ctx} = walk) do
    {{request, command}, facts} =
      Facts.collect(&Request.step(ctx.request, event, &1), &walk_fact(&1, &2, walk))

    walk_command(command, %{
      walk
      | ctx: %{ctx | request: request},
        rest: ordered_rest(facts, walk)
    })
  end

  # The rest the walk continues with is the one ordered when the core asked for it.
  defp ordered_rest(%{ordered_rest: rest}, _walk), do: rest
  defp ordered_rest(_facts, %{rest: rest}), do: rest

  defp walk_fact(:request_open, _facts, %{ctx: ctx, guard: caller_guard}),
    do: request_openness(ctx, caller_guard)

  defp walk_fact(:now_us, _facts, %{ctx: ctx}), do: RequestContext.since_start_us(ctx)
  defp walk_fact(:ordered_rest, _facts, %{rest: rest, ctx: ctx}), do: order_siblings(rest, ctx)

  defp walk_fact(:caller_open?, _facts, %{guard: caller_guard}),
    do: ExecutionScope.caller_alive?(caller_guard) and not RequestOwner.shutdown_requested?()

  defp walk_fact(key, _facts, %{attempt: attempt, ctx: ctx}), do: attempt_fact(key, attempt, ctx)

  defp walk_command(:start_upstream, %{source: {_channel, remaining}, ctx: ctx} = walk) do
    result = next(%{walk | ctx: RequestContext.mark_upstream_start(ctx)})
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp walk_command(:no_channels, %{selection: candidates, source: {nil, remaining}} = walk) do
    handle_no_channels(
      walk.ctx,
      selection_exhaustion_reason(candidates),
      exhausted_selection(remaining, candidates)
    )
  end

  defp walk_command({:selection_bounded, picked}, %{selection: candidates} = walk) do
    %{source: {_selected, remaining}, ctx: ctx} = walk
    result = finalize_bounded_error(ctx, :deadline_exhausted)
    log_selection_deadline(picked, result, ctx, exhausted_selection(remaining, candidates))
    result
  end

  defp walk_command(:pop, walk), do: pop(walk)

  defp walk_command({:close, :caller_abandoned}, %{ctx: ctx}),
    do: finalize_caller_abandoned(ctx)

  defp walk_command(:retry_passed_over, %{ctx: ctx, passed_over: passed_over} = walk) do
    Logger.warning("All channels rejected by parameter limits, attempting anyway",
      chain_id: ctx.chain_id,
      method: ctx.method,
      request_id: ctx.request_id,
      candidates: length(passed_over)
    )

    next(%{walk | source: passed_over, passed_over: []})
  end

  defp walk_command(:exhaust, %{ctx: ctx}), do: exhausted(ctx)

  defp walk_command(:check_refusal, %{ctx: ctx, channel: channel} = walk),
    do: walk({:refused, learned_method_refused?(ctx, channel)}, walk)

  defp walk_command(:check_rest_refusal, %{ctx: ctx, rest: rest} = walk),
    do: walk({:rest_refused, Enum.all?(rest, &learned_method_refused?(ctx, &1))}, walk)

  defp walk_command(:admit_candidate, %{ctx: ctx} = walk),
    do: walk({:admission_clock, RequestContext.since_start_us(ctx)}, walk)

  # A learned-refused channel moves behind the rest as their last resort, and is
  # tried in its turn once only learned-refused channels remain.
  defp walk_command(:demote, %{ctx: ctx, channel: channel, rest: rest} = walk) do
    Lasso.RPC.ProviderKnowledge.AppliedEffects.record_exclusion(channel.profile, %{
      route: {channel.instance_id, channel.transport},
      kind: :method_refusal,
      dimension: Lasso.RPC.BoundedIdentifier.encode(ctx.method)
    })

    next(%{walk | source: rest ++ [channel]})
  end

  defp walk_command(:validate_params, %{ctx: ctx, channel: channel} = walk) do
    %{"method" => method, "params" => params} = ctx.rpc_request

    case AdapterFilter.validate_params(channel, method, params) do
      :ok ->
        walk({:params, :ok}, walk)

      {:error, reason} ->
        Logger.debug("Parameters invalid for channel, skipping",
          channel: Channel.to_string(channel),
          method: method,
          reason: inspect(reason)
        )

        walk({:params, :rejected}, walk)
    end
  end

  defp walk_command(:pass_over, %{channel: channel, rest: rest} = walk),
    do: next(%{walk | source: rest, passed_over: walk.passed_over ++ [channel]})

  defp walk_command(:walk_on, %{rest: rest} = walk),
    do: next(%{walk | source: rest, passed_over: []})

  defp walk_command(:admit_breaker, %{channel: %Channel{instance_id: instance_id}} = walk)
       when is_binary(instance_id) do
    %{channel: channel, ctx: ctx} = walk

    case CircuitBreaker.admit({instance_id, channel.transport}, RequestContext.deadline_us(ctx)) do
      {:ok, receipt} ->
        walk({:breaker, :admitted}, %{walk | receipt: receipt})

      {:error, reason} ->
        report_breaker_rejection(channel, ctx, reason)
        walk({:breaker, {:rejected, reason}}, walk)
    end
  end

  defp walk_command(:admit_breaker, %{channel: channel, ctx: ctx} = walk) do
    Logger.error("Channel has no stable upstream instance identity",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )

    walk({:breaker, :unidentified}, walk)
  end

  defp walk_command(:check_identity, %{channel: channel, ctx: ctx} = walk) do
    case check_chain_identity(channel, ctx) do
      :ok ->
        walk({:identity, :ok}, walk)

      {:error, :chain_identity_rejected} ->
        Logger.warning("HTTP provider chain identity rejected, skipping",
          instance_id: channel.instance_id,
          request_id: ctx.request_id
        )

        walk({:identity, :rejected}, walk)
    end
  end

  defp walk_command(:reserve, %{channel: channel, ctx: ctx, rest: rest} = walk) do
    reserved_at_us = RequestContext.since_start_us(ctx)
    route = {channel.instance_id, channel.transport}
    walk({:reservation, route, reserved_at_us, fallback_channel_available?(rest, ctx)}, walk)
  end

  defp walk_command({:activate, deadline_us}, %{channel: channel, ctx: ctx} = walk) do
    receipt = walk.receipt
    cb_state = if receipt.kind == :half_open, do: :half_open, else: :closed

    ctx =
      HeadPolicy.prepare_attempt(%{
        ctx
        | selected_provider: %{id: channel.provider_id, protocol: channel.transport},
          circuit_breaker_state: cb_state
      })

    walk = %{
      walk
      | ctx: ctx,
        identity: attempt_identity(channel, channel.instance_id, ctx, receipt),
        attempt_deadline_us: ctx.started_at_us + deadline_us
    }

    case CircuitBreaker.activate_attempt(receipt, self()) do
      :ok ->
        walk({:activated, :ok}, walk)

      {:error, :stale} ->
        walk({:activated, {:stale, {channel.instance_id, channel.transport}}}, walk)
    end
  end

  defp walk_command(:send, %{channel: channel, ctx: ctx} = walk) do
    {ctx, outcome, decision} =
      run_owned_attempt(
        channel,
        ctx,
        walk.receipt,
        walk.identity,
        ctx.prepared_request,
        walk.attempt_deadline_us,
        walk.guard
      )

    head =
      if MissingBlock.candidate?(ctx, outcome),
        do: MissingBlock.capture(ctx, channel, walk.rest)

    ctx = MissingBlock.observe(ctx, channel, outcome, head)

    attempt = %{
      outcome: outcome,
      channel: channel,
      decision: decision,
      head: head,
      exhaustion_category: nil
    }

    decide(
      {:attempt_ended, ExecutionEnding.from_fact(outcome.fact)},
      %{walk | ctx: ctx, attempt: attempt}
    )
  end

  defp walk_command({:follow, verdict}, walk), do: follow_attempt(verdict, walk)
  defp walk_command(:claim_peer, walk), do: claim_peer(walk)

  defp walk_command({:claim_denied, denied}, %{attempt: attempt, ctx: ctx} = walk) do
    :ok = ClaimAudit.decision(ctx, denied)
    handle_owner_terminal(attempt.outcome, attempt.channel, ctx, nil, walk.guard)
  end

  defp walk_command({:fallback, kind}, walk), do: fall_back(kind, walk)

  # Recovery keeps its original-null terminal. An explained failure says why the alternate's
  # request-fault claim cannot spend a second exploratory send.
  defp walk_command({:alternate_failed, explained}, %{attempt: attempt, ctx: ctx} = walk) do
    %{outcome: outcome, channel: channel} = attempt
    {reason, _latency_ms} = owner_error(outcome)
    explain_alternate_failure(explained, ctx)
    ctx = record_owner_failure(ctx, channel, outcome.fact, reason)
    return_original(:alternate_failed, %{walk | ctx: ctx})
  end

  defp walk_command({:return_original, decision}, walk), do: return_original(decision, walk)

  defp walk_command(:serve_original, %{original: original, ctx: ctx}) do
    ctx =
      ctx
      |> RequestContext.set_executed_channel(original.original_channel)
      |> Map.put(:effective_profile, original.original_channel.profile)
      |> RequestContext.mark_upstream_end()
      |> Map.put(:public_response_attempt, original.original_fact)

    case original.original do
      %Success{} = response -> {:ok, response, RequestContext.record_success(ctx, response)}
      %JError{} = error -> finalize_error(error, ctx)
    end
  end

  defp walk_command(:abandon_original, %{original: original, ctx: ctx}) do
    ctx
    |> RequestContext.release_lease(original.original, :caller_abandoned)
    |> finalize_caller_abandoned()
  end

  defp walk_command(:alternate_null, %{attempt: attempt, ctx: ctx} = walk) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel} = attempt

    ctx =
      ctx
      |> RequestContext.release_lease(result, :null_recovery_alternate_null)
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_success(channel)

    return_original(:alternate_null, %{walk | ctx: ctx})
  end

  defp walk_command(:alternate_replaced, %{attempt: attempt, ctx: ctx}) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel} = attempt
    ctx = RequestContext.release_lease(ctx, ctx.null_recovery.original, :null_recovery_replaced)
    :ok = NullRecovery.decision(ctx, :replaced)
    handle_success(result, fact_latency_ms(fact), channel, %{ctx | null_recovery: nil})
  end

  defp walk_command(:assess_missing, %{attempt: attempt, ctx: ctx} = walk) do
    %{decision: {:ok, result}, channel: channel, head: head} = attempt
    decide({:missing, NullRecovery.assess(ctx, channel, result, head)}, walk)
  end

  defp walk_command(:serve_success, %{attempt: attempt, ctx: ctx}) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel} = attempt
    handle_success(result, fact_latency_ms(fact), channel, ctx)
  end

  defp walk_command({:recover, height, routes}, %{attempt: attempt, ctx: ctx} = walk) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel} = attempt

    ctx = %{
      ctx
      | null_recovery: %NullRecovery.State{
          height: height,
          original: result,
          original_channel: channel,
          original_fact: ctx.terminal_attempt_fact,
          caller_guard: walk.guard
        }
    }

    cursor = cap_recovery_cursor(walk.rest, RequestContext.envelope(ctx))
    ctx = record_missing_attempt(ctx, channel, fact, result)

    case alternate(cursor, ctx, routes) do
      {%Channel{} = alternate, _rest, ctx} ->
        :ok = NullRecovery.decision(ctx, :proposed)

        next(%{
          walk
          | ctx: RequestContext.increment_retries(ctx),
            source: {alternate, []},
            passed_over: []
        })

      {nil, _rest, ctx} ->
        return_original(:alternate_unavailable, %{walk | ctx: ctx})
    end
  end

  defp walk_command({:decline_missing, reason}, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, reason)
    decide(:missing_declined, walk)
  end

  defp walk_command(:finish_missing, %{attempt: attempt, ctx: ctx, guard: caller_guard}) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel} = attempt

    case result do
      %JError{} = error ->
        ctx =
          ctx
          |> record_owner_failure(channel, fact, error)
          |> record_public_response_attempt(fact)
          |> RequestContext.set_executed_channel(channel)

        finalize_error(error, ctx, caller_guard)

      %Success{} ->
        handle_success(result, fact_latency_ms(fact), channel, ctx)
    end
  end

  defp walk_command({:missing_closed, :caller_abandoned}, %{attempt: attempt, ctx: ctx}) do
    %{decision: {:ok, result}} = attempt

    ctx
    |> RequestContext.release_lease(result, :caller_abandoned)
    |> finalize_caller_abandoned()
  end

  defp walk_command({:missing_closed, :deadline_exhausted}, %{attempt: attempt, ctx: ctx}) do
    %{decision: {:ok, result}} = attempt

    ctx
    |> RequestContext.release_lease(result, :deadline_exhausted)
    |> finalize_bounded_error(:deadline_exhausted)
  end

  defp walk_command({:fallback_ended, recorded, next}, %{attempt: attempt, ctx: ctx} = walk),
    do: fallback_ended(next, %{walk | ctx: fallback_recorded(recorded, ctx, attempt)})

  defp walk_command(:exhaust_dispatch, %{ctx: ctx}),
    do: finalize_profile_exhaustion(ctx, dispatch_exhaustion_error(ctx))

  defp walk_command({:bounded, reason}, %{ctx: ctx}), do: finalize_bounded_error(ctx, reason)

  defp exhausted_selection(%CandidateCursor{} = cursor, _candidates), do: cursor
  defp exhausted_selection(_remaining, candidates), do: candidates

  defp log_selection_deadline(:none, {:error, _, %{selected_provider: nil}}, ctx, source),
    do: Exhaustion.log_failure(ctx, source, :deadline_exhausted)

  defp log_selection_deadline(_picked, _result, _ctx, _source), do: :ok

  defp pop(%{source: {%Channel{} = channel, rest}, ctx: ctx} = walk),
    do: popped(channel, rest, track_materialized_candidate(ctx, channel), walk)

  defp pop(%{source: %CandidateCursor{} = cursor, ctx: ctx} = walk) do
    case next_candidate(cursor, ctx) do
      {%Channel{} = channel, rest, ctx, _ending} ->
        popped(channel, rest, track_materialized_candidate(ctx, channel), walk)

      {nil, _remaining, ctx, ending} ->
        walk({:popped_none, passed_over(walk.passed_over), ending}, %{walk | ctx: ctx})
    end
  end

  defp pop(%{source: [], passed_over: passed_over} = walk),
    do: walk({:popped_none, passed_over(passed_over), :done}, walk)

  defp pop(%{source: [%Channel{} = channel | rest], ctx: ctx} = walk),
    do: popped(channel, rest, ctx, walk)

  defp popped(channel, rest, ctx, walk),
    do: walk({:popped, listing(rest)}, %{walk | channel: channel, rest: rest, ctx: ctx})

  defp listing(rest) when is_list(rest), do: :listed
  defp listing(_rest), do: :cursor

  defp passed_over([]), do: :none
  defp passed_over([_ | _]), do: :some

  defp learned_method_refused?(ctx, channel) do
    Lasso.RPC.ProviderKnowledge.Effects.method_refusal(
      channel,
      ctx.method,
      Workload.for_request(ctx.opts.request_origin, ctx.method)
    ) != nil
  end

  defp order_siblings(source, %{request: %{refused_vendor_groups: []}}), do: source

  defp order_siblings(source, %{request: %{budget: budget}})
       when budget.dispatch_limit - budget.dispatch_count < 2,
       do: source

  defp order_siblings(%CandidateCursor{} = cursor, %{request: %{refused_vendor_groups: groups}}),
    do: CandidateCursor.sibling_last(cursor, groups)

  defp order_siblings(source, _groups), do: source

  defp prepare_candidates(channels, ctx) when is_list(channels) do
    channels = deduplicate_attempted_instances(channels, ctx)
    {selected, remaining, ctx, ending} = next_candidate(channels, ctx)

    labels =
      Enum.map(channels, &"#{&1.provider_id}:#{&1.transport}")

    {selected, remaining, labels, ctx, ending}
  end

  defp prepare_candidates(%CandidateCursor{} = cursor, ctx) do
    cursor = order_siblings(cursor, ctx)
    {selected, remaining, ctx, ending} = next_candidate(cursor, ctx)

    labels =
      case {cursor.candidate_labels, selected} do
        {[_ | _] = candidate_labels, _selected} ->
          candidate_labels

        {[], %Channel{} = channel} ->
          ["#{channel.provider_id}:#{channel.transport}"]

        {[], nil} ->
          []
      end

    {selected, remaining, labels, ctx, ending}
  end

  defp pop_candidate(source, ctx) do
    case next_candidate(source, ctx) do
      {nil, remaining, ctx, :stale} ->
        {nil, remaining, RequestContext.put_terminal_reason(ctx, :routing_configuration_changed)}

      {selected, remaining, ctx, _ending} ->
        {selected, remaining, ctx}
    end
  end

  # A cursor ends `:stale` when the routing configuration it was built from changed.
  defp next_candidate([%Channel{} = channel | rest], ctx), do: {channel, rest, ctx, :done}
  defp next_candidate([], ctx), do: {nil, [], ctx, :done}

  defp next_candidate(%CandidateCursor{} = cursor, ctx) do
    {cursor, ctx} = capture_cursor_decisions(cursor, ctx)

    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, remaining} ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)

        if RequestContext.attempted_instance?(ctx, channel.instance_id, channel.transport) do
          next_candidate(remaining, ctx)
        else
          {channel, remaining, ctx, :done}
        end

      {ending, remaining} when ending in [:done, :stale] ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)
        {nil, remaining, ctx, ending}
    end
  end

  # Each selection phase records the facts and head reference it used, so every
  # dispatch from that phase, including a delayed retry, evaluates the same
  # reference. A head-policy acquisition selects and dispatches a rewritten head
  # request rather than the client's selector, so it records no client facts.
  defp capture_cursor_decisions(cursor, ctx) do
    {decisions, cursor} = CandidateCursor.take_learning_decisions(cursor)
    {proposals, cursor} = CandidateCursor.take_shadow_proposals(cursor)
    ctx = ShadowAgreement.prepare(ctx, %{shadow_proposals: proposals})

    {cursor,
     %{
       ctx
       | learning_decision: retain_learning_decision(ctx.learning_decision, decisions),
         request_facts: if(is_nil(ctx.head_policy), do: CandidateCursor.request_facts(cursor))
     }}
  end

  defp track_materialized_candidate(ctx, channel) do
    label = "#{channel.provider_id}:#{channel.transport}"

    if label in ctx.candidate_providers do
      ctx
    else
      %{ctx | candidate_providers: ctx.candidate_providers ++ [label]}
    end
  end

  defp exhausted(ctx) do
    log_exhaustion(ctx)

    {reason, jerr} = exhaustion_error(ctx)

    finalize_profile_exhaustion(end_with(ctx, reason), jerr)
  end

  defp exhaustion_error(ctx) do
    {reason, choice} = choose_error(&ErrorChoice.exhaustion/1, ctx)
    {reason, render_error(choice, ctx, nil)}
  end

  defp check_chain_identity(%Channel{transport: :http}, %{
         method: "eth_chainId",
         opts: %RequestOptions{
           request_origin: :system,
           observation_activity: :diagnostic_identity
         }
       }),
       do: :ok

  defp check_chain_identity(channel, _ctx),
    do: ChainIdentity.check(channel.instance_id, channel.transport)

  defp fallback_channel_available?(%CandidateCursor{} = cursor, _ctx),
    do: CandidateCursor.pending?(cursor)

  defp fallback_channel_available?([], _ctx), do: false

  # Without an override a learned-refused channel is only a last resort, so it
  # reserves no time.
  defp fallback_channel_available?(candidates, %{opts: %{provider_override: nil}} = ctx),
    do: Enum.any?(candidates, &(not learned_method_refused?(ctx, &1)))

  defp fallback_channel_available?(_candidates, _ctx), do: true

  defp run_owned_attempt(
         channel,
         ctx,
         receipt,
         identity,
         prepared_request,
         attempt_deadline_us,
         caller_guard
       ) do
    timeout_ms =
      Budget.wait_ms(attempt_deadline_us - ctx.started_at_us, RequestContext.since_start_us(ctx))

    knowledge_dispatch =
      case channel.learning_subject do
        %{id: subject} ->
          target = {identity.profile, identity.chain_id, subject}

          {Lasso.RPC.ProviderKnowledge.Persistence.adapter().epoch(target),
           System.system_time(:millisecond)}

        _ ->
          nil
      end

    ctx = ctx |> retire_last_error(:retry_started) |> ClaimAudit.record_peer(channel)

    outcome =
      Lasso.Observability.Tracing.attempt(channel, ctx, fn ->
        RequestOwner.execute(
          identity,
          attempt_deadline_us,
          build_transport_task(channel, prepared_request, timeout_ms, ctx.opts)
          |> Lasso.BlockSync.ClientObservation.wrap(
            prepared_request,
            identity,
            ctx.opts.request_origin
          ),
          caller_guard_options(caller_guard)
        )
      end)

    ctx = RequestContext.hold_lease(ctx, outcome.result)

    attempt = %{
      outcome: outcome,
      ending: ExecutionEnding.from_fact(outcome.fact),
      channel: channel,
      receipt: receipt,
      identity: identity,
      knowledge_dispatch: knowledge_dispatch
    }

    {ctx, %{decision: decision}} =
      Enum.reduce(Request.attempt_steps(), {ctx, attempt}, &attempt_step/2)

    {ctx, outcome, decision}
  end

  defp attempt_step(:retire_dispatched_error, {ctx, attempt}) do
    if Request.retires_dispatched_error?(policy_dispatched_error(ctx) != nil, attempt.ending),
      do: {retire_last_error(ctx, :retry_dispatched), attempt},
      else: {ctx, attempt}
  end

  defp attempt_step(:qualify, {ctx, %{outcome: outcome} = attempt}) do
    {decision, ctx} = qualify_response(outcome, ctx, attempt.channel)
    qualification = Request.qualification(elem(decision, 0))
    projection = ExecutionProjector.qualify(outcome.projection, qualification)

    {ctx,
     Map.merge(attempt, %{
       decision: decision,
       qualification: qualification,
       projection: projection
     })}
  end

  defp attempt_step(:breaker_report, {ctx, attempt}) do
    _control_result =
      CircuitBreaker.report_canonical(attempt.receipt, attempt.outcome.fact, attempt.projection)

    {ctx, attempt}
  end

  # A shared circuit ignores request timeouts, because one says only that a provider was slower
  # than this attempt's share of one request's budget. A timed-out attempt asks for a probe
  # instead, whose own fixed budget decides whether the provider answers.
  defp attempt_step(:probe_request, {ctx, %{channel: channel} = attempt}) do
    probe? =
      Facts.ask(&Request.probe?(attempt.ending, attempt.projection.breaker_effect, &1), fn
        :timed_out?, _ ->
          match?(%AttemptTerminal.TransportFailure{reason: :timeout}, attempt.outcome.fact)
      end)

    if probe?, do: :ok = ProbeCoordinator.probe_soon(channel.chain_id, channel.instance_id)
    {ctx, attempt}
  end

  defp attempt_step(:attempt_projection, {ctx, %{channel: channel} = attempt}) do
    _projection_result =
      AttemptProjection.process(
        AttemptProjection.new(
          attempt.outcome.fact,
          channel.provider_id,
          ctx.method,
          attempt.qualification
        ),
        Lasso.ExecutionProjectionDispatcher,
        channel.instance_id
      )

    {ctx, attempt}
  end

  defp attempt_step(:evidence_options, {ctx, attempt}) do
    options = transaction_evidence_options(attempt.channel, ctx, attempt.outcome)

    options =
      case attempt.knowledge_dispatch do
        {epoch, dispatched_at_ms} -> [epoch: epoch, dispatched_at_ms: dispatched_at_ms] ++ options
        nil -> options
      end

    {ctx, Map.put(attempt, :knowledge_options, options)}
  end

  defp attempt_step(:sibling_mark, {ctx, attempt}) do
    {SiblingLast.mark(ctx, attempt.outcome, attempt.channel, attempt.knowledge_options), attempt}
  end

  defp attempt_step(:knowledge_record, {ctx, attempt}) do
    _knowledge_result =
      ProviderKnowledge.record_attempt(
        attempt.channel,
        ctx,
        attempt.outcome.fact,
        attempt.qualification,
        attempt.knowledge_options
      )

    {ctx, attempt}
  end

  defp attempt_step(:shadow_observation, {ctx, attempt}) do
    ctx =
      ShadowAgreement.observe(
        ctx,
        attempt.channel,
        attempt.outcome,
        attempt.qualification,
        attempt.knowledge_options
      )

    {ctx, attempt}
  end

  defp attempt_step(:learning_observation, {ctx, attempt}) do
    observation =
      LearningDecision.observe(
        ctx.attempt_observation,
        attempt.outcome.fact,
        attempt.qualification
      )

    {%{ctx | attempt_observation: observation}, attempt}
  end

  defp attempt_step(:attempt_commit, {ctx, attempt}) do
    ctx =
      commit_attempt_context(
        ctx,
        attempt.channel,
        attempt.identity.upstream_instance_id,
        attempt.outcome
      )

    {%{ctx | terminal_attempt_projection: attempt.projection}, attempt}
  end

  defp attempt_step(:census, {ctx, attempt}) do
    :ok = ClaimAudit.census(attempt.outcome, ctx, attempt.channel)
    {ctx, attempt}
  end

  defp transaction_evidence_options(_channel, %{method: "eth_sendRawTransaction"}, _outcome),
    do: []

  defp transaction_evidence_options(channel, ctx, outcome),
    do: Lasso.RPC.ProviderKnowledge.Constraint.evidence_options(channel, ctx, outcome)

  @doc false
  @spec build_transport_task(Channel.t(), PreparedRequest.t(), timeout()) :: (-> term())
  def build_transport_task(
        %Channel{} = channel,
        %PreparedRequest{} = prepared_request,
        timeout_ms
      )
      when is_integer(timeout_ms) do
    fn -> Channel.request(channel, prepared_request, timeout_ms) end
  end

  defp build_transport_task(
         %Channel{} = channel,
         prepared_request,
         timeout_ms,
         %{request_origin: :system, observation_activity: activity}
       )
       when activity in [:head, :diagnostic_head, :diagnostic_identity, :revalidation] do
    fn ->
      Channel.request(channel, prepared_request, timeout_ms, observation_activity: activity)
    end
  end

  defp build_transport_task(channel, prepared_request, timeout_ms, _opts),
    do: build_transport_task(channel, prepared_request, timeout_ms)

  defp abandon_unclaimed(%AdmissionReceipt{kind: :half_open} = receipt),
    do: CircuitBreaker.abandon_unclaimed(receipt, self())

  defp abandon_unclaimed(%AdmissionReceipt{}), do: :ok

  defp report_breaker_rejection(channel, ctx, reason)
       when reason in [:circuit_open, :half_open_busy],
       do: log_circuit_open(channel, ctx)

  defp report_breaker_rejection(channel, ctx, :admission_timeout) do
    Logger.warning("Circuit breaker admission timeout",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )
  end

  defp report_breaker_rejection(channel, ctx, :admission_unavailable) do
    Logger.warning("Circuit breaker admission unavailable",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )

    :telemetry.execute([:lasso, :circuit_breaker, :admission_unavailable], %{count: 1}, %{
      chain_id: channel.chain_id,
      provider_id: channel.provider_id,
      transport: channel.transport
    })
  end

  defp attempt_identity(channel, instance_id, ctx, receipt) do
    envelope = ctx.request.budget

    AttemptIdentity.new_runtime(%{
      request_id: ctx.request_id,
      attempt_id: "#{envelope.execution_nonce}:#{envelope.candidate_admission_count}",
      profile: ctx.routing_profile || ctx.opts.profile,
      subject_token: nil,
      chain_id: ctx.chain_id,
      upstream_instance_id: instance_id,
      transport: channel.transport,
      route_generation: channel.route_generation,
      circuit_scope: :broad,
      circuit_epoch: receipt.epoch,
      execution_safety: envelope.execution_safety,
      classified_by: envelope.classified_by,
      routing_intent: Atom.to_string(ctx.opts.strategy),
      workload_key: origin_workload_key(ctx),
      request_budget_ms: envelope.original_timeout_ms,
      candidate_admission_count: envelope.candidate_admission_count,
      dispatch_count: envelope.dispatch_count
    })
  end

  defp commit_attempt_context(ctx, channel, instance_id, outcome) do
    if match?(%AttemptTerminal.Response{kind: :success}, outcome.fact),
      do: CredentialHealth.observe_success(instance_id)

    certainty =
      strongest_certainty(ctx.request.request_dispatch_certainty, fact_certainty(outcome.fact))

    budget = ctx.request.budget

    budget =
      cond do
        authoritative_not_dispatched?(outcome.fact) ->
          Budget.release_dispatch(budget, instance_id, channel.transport)

        ctx.method == "eth_sendRawTransaction" and
            match?(
              %AttemptTerminal.Response{kind: :application_error, error_code: -32_601},
              outcome.fact
            ) ->
          Budget.exclude_refused_dispatch(budget)

        budget.execution_safety == :raw_transaction_broadcast and
          budget.classified_by == :registry and
            match?(
              %AttemptTerminal.Response{kind: :application_error, error_category: :quota},
              outcome.fact
            ) ->
          Budget.exclude_refused_dispatch(budget)

        pruned_state_refusal?(ctx, outcome) ->
          Budget.exclude_refused_dispatch(budget)

        true ->
          budget
      end

    ctx = RequestContext.record_terminal_attempt(ctx, channel, outcome.fact)

    ctx =
      if possible_broadcast?(ctx, outcome),
        do: RequestContext.record_possible_broadcast(ctx, channel),
        else: ctx

    ctx = record_budget_outcome(ctx, channel, outcome)

    %{
      RequestContext.update_request(
        ctx,
        &%{&1 | budget: budget, request_dispatch_certainty: certainty, terminal_reason: nil}
      )
      | terminal_attempt_projection: outcome.projection
    }
  end

  defp possible_broadcast?(%{method: "eth_sendRawTransaction"}, %{fact: fact} = outcome) do
    ending = ExecutionEnding.from_fact(fact)
    Facts.ask(&Ending.possible_broadcast?(ending, &1), fn :rejection, _ -> rejection(outcome) end)
  end

  defp possible_broadcast?(_ctx, _outcome), do: false

  defp rejection(outcome) do
    case owner_error(outcome) do
      {%JError{} = error, _latency_ms} -> {:some, TransactionOutcome.reason(error)}
      _ -> :none
    end
  end

  defp record_budget_outcome(ctx, _channel, %{result: {:ok, _result, _latency}}), do: ctx

  defp record_budget_outcome(ctx, channel, outcome) do
    case owner_error(outcome) do
      {%JError{data: %{reason: :upstream_request_budget_exhausted, retry_after_ms: delay}}, _} ->
        refusal = %{
          provider_id: channel.provider_id,
          transport: channel.transport,
          reason: :upstream_request_budget_exhausted,
          retry_after_ms: delay
        }

        retry_at = RequestContext.elapsed_ms(ctx) + delay

        RequestContext.update_request(
          ctx,
          &%{
            &1
            | budget_refusals: &1.budget_refusals ++ [refusal],
              budget_retry_at_ms: min(&1.budget_retry_at_ms || retry_at, retry_at)
          }
        )

      _ ->
        RequestContext.update_request(
          ctx,
          &%{&1 | non_budget_attempts: &1.non_budget_attempts + 1}
        )
    end
  end

  # A recognized pruned-state answer to a read of a past block executed nothing
  # and names why, so the read walks past full nodes to an archive within the
  # admission cap. History reads keep spending the budget.
  defp pruned_state_refusal?(ctx, outcome) do
    Facts.ask(&Ending.pruned_state_refusal?/1, fn
      :execution_safety, _ -> ctx.request.budget.execution_safety
      :historical_read?, _ -> historical_state_read?(ctx)
      :pruned_state?, _ -> Lasso.RPC.ProviderKnowledge.Constraint.pruned_state?(outcome)
    end)
  end

  # A block hash names a block that already exists. Any other selector counts
  # when its lowest fixed block is below the phase's accepted head.
  defp historical_state_read?(%{block_facts: %{resource: resource} = facts} = ctx)
       when resource in [:state, :proofs, :traces] do
    match?(%{block: {:hash, _}}, facts) or
      Lasso.RPC.RequestFacts.before_reference?(ctx.request_facts)
  end

  defp historical_state_read?(_ctx), do: false

  defp qualify_response(
         %{fact: %AttemptTerminal.Response{kind: :success}, result: {:ok, result, _io_ms}},
         ctx,
         channel
       ) do
    {disposition, value, ctx} = HeadPolicy.accept(result, ctx, channel.instance_id)
    {{disposition, value}, ctx}
  end

  defp qualify_response(_outcome, ctx, _channel), do: {{:continue, nil}, ctx}

  defp attempt_fact(:sync_send?, _attempt, ctx), do: ctx.method == "eth_sendRawTransactionSync"

  defp attempt_fact(:timed_out?, %{outcome: outcome}, _ctx),
    do: match?(%AttemptTerminal.TransportFailure{reason: :timeout}, outcome.fact)

  defp attempt_fact(:head_decision, %{decision: decision}, _ctx), do: elem(decision, 0)

  defp attempt_fact(:answer_held?, _attempt, ctx) do
    held = ctx.head_policy || ctx.null_recovery || claim_peer?(ctx)
    held not in [nil, false]
  end

  defp attempt_fact(:claim_peer?, _attempt, ctx), do: claim_peer?(ctx)

  defp attempt_fact(:claim_mode, %{channel: channel}, _ctx), do: ClaimAudit.mode(channel.profile)

  defp attempt_fact(:claim_assessment, %{outcome: outcome}, ctx),
    do: ClaimAudit.assess(outcome, ctx)

  defp attempt_fact(:range_translation, %{outcome: outcome, channel: channel}, ctx) do
    {reason, _latency_ms} = owner_error(outcome)

    LogRangeLimit.translate(ctx.method, reason,
      params: ctx.params,
      context: %{profile: channel.profile, chain_id: ctx.chain_id},
      capabilities: channel.provider_capabilities,
      provider_id: channel.provider_id,
      transport: channel.transport
    )
  end

  defp attempt_fact(:upstream_limit?, %{outcome: outcome}, _ctx) do
    {reason, _latency_ms} = owner_error(outcome)
    LogRangeLimit.upstream_limit?(reason)
  end

  defp attempt_fact(:null_result?, %{decision: {:ok, result}}, _ctx),
    do: Success.null_result?(result)

  defp attempt_fact(:fallback_eligible?, %{outcome: outcome}, _ctx),
    do: outcome.projection.fallback_eligible not in [nil, false]

  defp attempt_fact(:mixed_method_not_found?, %{outcome: outcome}, ctx) do
    {reason, _latency_ms} = owner_error(outcome)
    mixed_method_not_found?(ctx, reason)
  end

  defp claim_peer?(ctx), do: match?(%ClaimAudit.State{status: :peer}, ctx.claim_audit)

  # A send that may not run again ends indeterminate once its attempt may have
  # reached the upstream: a sync send that timed out, or any ambiguous failure of
  # a send classified only by its signed bytes.
  defp follow_attempt(:indeterminate_send, %{attempt: attempt, ctx: ctx}) do
    %{outcome: outcome, channel: channel} = attempt

    error =
      TransactionConfirmation.indeterminate_dispatch_error(
        channel.provider_id,
        case owner_error(outcome) do
          {%JError{} = upstream, _} -> %{upstream_message: JError.summary(upstream).message}
          _ -> nil
        end
      )

    handle_owner_terminal(outcome, channel, ctx, error)
  end

  defp follow_attempt(:method_unavailable, %{attempt: attempt, ctx: ctx, guard: caller_guard}),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx, nil, caller_guard)

  defp follow_attempt(:success_rejected, %{attempt: attempt, ctx: ctx}) do
    %{outcome: %{result: {:ok, result, _io_ms}}, decision: {:error, error}} = attempt

    ctx =
      ctx
      |> RequestContext.release_lease(result, :head_policy_rejected)
      |> RequestContext.record_channel_success(attempt.channel)

    finalize_error(error, ctx)
  end

  defp follow_attempt({:serve, :caller_abandoned}, %{attempt: attempt, ctx: ctx}) do
    %{decision: {:ok, result}} = attempt

    ctx
    |> RequestContext.release_lease(result, :caller_abandoned)
    |> RequestContext.record_channel_success(attempt.channel)
    |> finalize_caller_abandoned()
  end

  defp follow_attempt(:peer_policy_rejected, walk) do
    {error, ctx} = policy_rejected(walk)
    :ok = ClaimAudit.decision(ctx, :peer_policy_rejected)
    finalize_error(error, ctx)
  end

  defp follow_attempt(:policy_retry, walk) do
    {_error, ctx} = policy_rejected(walk)
    next(%{walk | ctx: ctx, source: walk.rest, passed_over: []})
  end

  defp follow_attempt(:peer_inconclusive, %{attempt: attempt, ctx: ctx}) do
    :ok = ClaimAudit.decision(ctx, :peer_inconclusive)
    handle_owner_terminal(attempt.outcome, attempt.channel, ctx)
  end

  defp follow_attempt({:range_terminal, range_error}, %{attempt: attempt, ctx: ctx}),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx, range_error)

  defp follow_attempt(:terminal, %{attempt: attempt, ctx: ctx}),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx)

  defp policy_rejected(%{attempt: attempt, ctx: ctx}) do
    %{outcome: %{fact: fact, result: {:ok, result, _io_ms}}, decision: {:retry, error}} = attempt

    {error,
     ctx
     |> RequestContext.release_lease(result, :head_policy_rejected)
     |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
     |> RequestContext.record_channel_attempt(attempt.channel, error)
     |> RequestContext.increment_retries()}
  end

  defp claim_peer(%{attempt: attempt, ctx: ctx, guard: caller_guard} = walk) do
    %{outcome: outcome, channel: channel} = attempt

    case pop_candidate(walk.rest, ctx) do
      {%Channel{} = peer, remaining, ctx} ->
        case ClaimAudit.start(ctx, outcome, channel, caller_guard) do
          {:ok, ctx} ->
            {reason, _latency_ms} = owner_error(outcome)

            ctx =
              ctx
              |> record_owner_failure(channel, outcome.fact, reason)
              |> RequestContext.increment_retries()

            :ok = ClaimAudit.decision(ctx, :proposed)
            next(%{walk | ctx: ctx, source: {peer, remaining}, passed_over: []})

          {:error, :extra_send_spent} ->
            handle_owner_terminal(outcome, channel, ctx, nil, caller_guard)
        end

      {nil, _remaining, ctx} ->
        :ok = ClaimAudit.decision(ctx, :no_peer)
        handle_owner_terminal(outcome, channel, ctx, nil, caller_guard)
    end
  end

  defp fall_back(kind, %{attempt: attempt, ctx: ctx} = walk) do
    rest = walk.rest
    {%{outcome: outcome, channel: channel} = attempt, ctx} = fallback_attempt(kind, attempt, ctx)
    {reason, _latency_ms} = owner_error(outcome)
    next_channels = maybe_exclude_provider_for_method_not_found(rest, channel, reason)

    case pop_candidate(next_channels, ctx) do
      {%Channel{} = next_channel, remaining, ctx} ->
        ctx =
          ctx
          |> record_owner_failure(channel, outcome.fact, reason, attempt.exhaustion_category)
          |> RequestContext.increment_retries()
          |> RequestContext.track_error_category(extract_error_category(reason))

        next(%{walk | ctx: ctx, source: {next_channel, remaining}, passed_over: []})

      {nil, _remaining, ctx} ->
        decide(
          {:fallback_none, ExecutionEnding.from_fact(outcome.fact)},
          %{walk | ctx: ctx, attempt: attempt}
        )
    end
  end

  defp fallback_attempt({:capability_refusal, error}, %{outcome: outcome} = attempt, ctx),
    do: {%{attempt | outcome: %{outcome | result: {:error, error}}}, ctx}

  defp fallback_attempt({:range_limit, range_error}, attempt, ctx) do
    {%{attempt | exhaustion_category: :log_range_limit},
     %{ctx | log_range_error: LogRangeLimit.keep_advice(ctx.log_range_error, range_error)}}
  end

  defp fallback_attempt(:plain, attempt, ctx), do: {attempt, ctx}

  defp fallback_recorded(:recorded, ctx, %{outcome: outcome} = attempt) do
    {reason, _latency_ms} = owner_error(outcome)
    record_owner_failure(ctx, attempt.channel, outcome.fact, reason, attempt.exhaustion_category)
  end

  defp fallback_recorded(:unrecorded, ctx, _attempt), do: ctx

  defp fallback_ended(:exhaust_dispatch, %{attempt: attempt, ctx: ctx} = walk),
    do:
      walk_command(:exhaust_dispatch, %{
        walk
        | ctx: last_deadline_as_timeout(ctx, attempt.outcome, attempt.channel)
      })

  defp fallback_ended(:walk_on, walk), do: next(%{walk | source: [], passed_over: []})

  defp fallback_ended(:terminal, %{attempt: attempt, ctx: ctx}),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx, ctx.log_range_error)

  # The owner reports an attempt's cutoff as an atom. At the dispatch limit the last attempt's
  # error becomes the answer, so it is the timeout error a lone route answers with. An attempt
  # proven never dispatched returns its send to the budget, so it never ends at the limit.
  defp last_deadline_as_timeout(ctx, %{fact: %AttemptTerminal.Deadline{}} = outcome, channel),
    do: %{ctx | last_attempt_error: owner_terminal_error(outcome, channel)}

  defp last_deadline_as_timeout(ctx, _outcome, _channel), do: ctx

  defp handle_owner_terminal(
         outcome,
         channel,
         ctx,
         terminal_error \\ nil,
         caller_guard \\ :unchecked
       ) do
    {reason, _latency_ms} = owner_error(outcome)
    ctx = record_owner_failure(ctx, channel, outcome.fact, reason)
    ctx = record_public_response_attempt(ctx, outcome.fact)
    ctx = RequestContext.set_executed_channel(ctx, channel)
    finalize_error(terminal_error || owner_terminal_error(outcome, channel), ctx, caller_guard)
  end

  defp record_public_response_attempt(ctx, %AttemptTerminal.Response{} = fact),
    do: %{ctx | public_response_attempt: fact}

  defp record_public_response_attempt(ctx, _fact), do: ctx

  defp owner_error(%{result: result, fact: fact}),
    do: Ending.owner_error(result, fact_latency_ms(fact))

  defp owner_terminal_error(outcome, channel) do
    unsafe? =
      match?(
        %ExecutionProjector{recommended_action: :finish_unsafe_indeterminate},
        Map.get(outcome, :projection)
      )

    case ErrorChoice.owner_terminal(unsafe?, ExecutionEnding.from_fact(Map.get(outcome, :fact))) do
      :indeterminate_dispatch ->
        TransactionConfirmation.indeterminate_dispatch_error(channel.provider_id)

      :attempt_timeout ->
        JError.new(-32_007, "Request timeout",
          provider_id: channel.provider_id,
          category: :timeout,
          retriable?: true,
          breaker_penalty?: true
        )

      :cancelled ->
        JError.new(-32_000, "Request cancelled",
          provider_id: channel.provider_id,
          category: :cancelled,
          retriable?: false,
          breaker_penalty?: false
        )

      :invalid_response ->
        JError.new(-32_000, "Invalid upstream response",
          provider_id: channel.provider_id,
          category: :provider_error,
          retriable?: true,
          breaker_penalty?: true
        )

      :from_reason ->
        {reason, _latency_ms} = owner_error(outcome)
        JError.from(reason, provider_id: channel.provider_id, transport: channel.transport)
    end
  end

  defp record_owner_failure(ctx, channel, fact, reason, exhaustion_category \\ nil) do
    observe_upstream_capacity(channel, fact, reason)

    if authoritative_not_dispatched?(fact) do
      ctx
    else
      maybe_observe_credential_failure(ctx, channel, reason)

      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_attempt(channel, reason, exhaustion_category)
    end
  end

  defp maybe_observe_credential_failure(ctx, channel, %JError{
         category: category,
         http_status: status
       })
       when category == :auth_error or status == 401 do
    observe_credential_rejection(ctx, channel)
  end

  defp maybe_observe_credential_failure(ctx, channel, {kind, %{status: 401}})
       when kind in [:client_error, :server_error] do
    observe_credential_rejection(ctx, channel)
  end

  defp maybe_observe_credential_failure(_ctx, _channel, _reason), do: :ok

  defp observe_credential_rejection(ctx, channel) do
    CredentialHealth.observe_failure(%{
      error_category: :auth_error,
      upstream_instance_id: channel.instance_id,
      provider_id: channel.provider_id,
      chain_id: ctx.chain_id
    })
  end

  defp observe_upstream_capacity(
         channel,
         %AttemptTerminal.Response{},
         %JError{category: :rate_limit} = error
       ) do
    outcome =
      if Lasso.Core.Support.ErrorClassification.quota_exhausted?(error.http_status) or
           Lasso.Core.Support.ErrorClassification.quota_exhausted?(error.message),
         do: :quota_exhausted,
         else: :throttled

    :telemetry.execute([:lasso, :rpc, :upstream_capacity], %{count: 1}, %{
      transport: channel.transport,
      capacity_class: :customer_owned,
      outcome: outcome
    })
  end

  defp observe_upstream_capacity(_channel, _fact, _error), do: :ok

  defp fact_latency_ms(fact), do: fact |> ExecutionEnding.from_fact() |> Ending.latency_ms()

  defp authoritative_not_dispatched?(fact),
    do: fact |> ExecutionEnding.from_fact() |> Ending.authoritative_not_dispatched?()

  defp fact_certainty(%AttemptTerminal.PredispatchFailure{}), do: :not_dispatched
  defp fact_certainty(%AttemptTerminal.Response{}), do: :dispatched
  defp fact_certainty(%AttemptTerminal.InvalidResponse{}), do: :dispatched
  defp fact_certainty(%{dispatch_certainty: certainty}), do: certainty

  defp strongest_certainty(left, right) do
    rank = %{not_dispatched: 0, indeterminate: 1, dispatched: 2}
    if rank[right] > rank[left], do: right, else: left
  end

  @spec handle_success(any(), number(), Channel.t(), RequestContext.t()) :: result()
  defp cap_recovery_cursor(%CandidateCursor{} = cursor, envelope) do
    envelope = ExecutionEnvelope.cap_deadline(envelope, cursor.deadline_us)
    %{cursor | deadline_us: envelope.deadline_us}
  end

  defp cap_recovery_cursor(cursor, _envelope), do: cursor

  defp record_missing_attempt(ctx, channel, fact, %JError{} = error),
    do: record_owner_failure(ctx, channel, fact, error)

  defp record_missing_attempt(ctx, channel, fact, %Success{}),
    do:
      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_success(channel)

  defp alternate(cursor, ctx, routes) do
    case pop_candidate(cursor, ctx) do
      {%Channel{} = channel, rest, ctx} ->
        if MapSet.member?(routes, {channel.instance_id, channel.transport}),
          do: {channel, rest, ctx},
          else: alternate(rest, ctx, routes)

      {nil, rest, ctx} ->
        {nil, rest, ctx}
    end
  end

  defp return_original(decision, %{ctx: %{null_recovery: original} = ctx} = walk) do
    :ok = NullRecovery.decision(ctx, decision)
    ctx = ctx |> retire_last_error(:null_recovery_discarded) |> Map.put(:null_recovery, nil)
    decide(:original_held, %{walk | ctx: ctx, original: original})
  end

  defp explain_alternate_failure(:explained, ctx),
    do: :ok = ClaimAudit.decision(ctx, :extra_send_spent)

  defp explain_alternate_failure(:unexplained, _ctx), do: :ok

  defp handle_success(result, io_ms, channel, ctx) do
    log_slow_request_if_needed(io_ms, ctx.method, channel, ctx)

    ctx = ClaimAudit.finish_success(ctx)

    # Update context with success info
    ctx =
      ctx
      |> RequestContext.add_upstream_latency(io_ms)
      |> RequestContext.record_channel_success(channel)
      |> RequestContext.set_executed_channel(channel)
      |> RequestContext.mark_upstream_end()
      |> RequestContext.record_success(result)
      |> Map.put(:public_response_attempt, ctx.terminal_attempt_fact)

    {:ok, result, ctx}
  end

  defp log_circuit_open(channel, %{request_id: request_id}) do
    level = if block_sync_request?(request_id), do: :debug, else: :info

    Logger.log(level, "Circuit breaker open, skipping",
      channel: Channel.to_string(channel),
      request_id: request_id
    )
  end

  defp log_exhaustion(ctx) do
    level = if block_sync_request?(ctx.request_id), do: :debug, else: :warning

    Logger.log(level, "All channels exhausted",
      chain_id: ctx.chain_id,
      method: ctx.method,
      request_id: ctx.request_id,
      attempts: length(ctx.request.attempted_channels),
      terminal_reason: RequestContext.terminal_reason(ctx)
    )
  end

  defp block_sync_request?(request_id) when is_binary(request_id),
    do: String.starts_with?(request_id, "block-sync:")

  defp block_sync_request?(_), do: false

  defp selection_exhaustion_reason(%CandidateCursor{} = cursor),
    do: CandidateCursor.exhaustion_reason(cursor)

  defp selection_exhaustion_reason(_candidates), do: :no_eligible_providers

  @spec handle_no_channels(
          RequestContext.t(),
          atom(),
          selection_source()
        ) ::
          result()
  defp handle_no_channels(ctx, reason, candidates) do
    {message, data} =
      reason
      |> ErrorChoice.no_candidates()
      |> no_candidates_message(ctx, fn ->
        min_recovery_time(ctx.opts && ctx.opts.transport, ctx)
      end)

    data =
      Map.merge(data, %{reason: reason, upstream_attempts: ctx.request.budget.dispatch_count})

    jerr =
      JError.new(-32_000, message,
        category: :provider_error,
        retriable?: ErrorChoice.no_candidates_retriable?(reason),
        breaker_penalty?: false,
        data: data
      )

    Exhaustion.record(ctx, candidates, reason)

    finalize_profile_exhaustion(RequestContext.put_terminal_reason(ctx, :no_candidates), jerr)
  end

  defp no_candidates_message(:archive_required, ctx, _wait),
    do:
      {"No eligible upstream for #{ctx.method}: the requested block requires archival support, but no remaining provider on the requested transport declares it.",
       %{}}

  defp no_candidates_message(:transport_unavailable, ctx, _wait),
    do:
      {"No eligible upstream for #{ctx.method}: no remaining provider supports the requested transport.",
       %{}}

  defp no_candidates_message({:exhausted, wait?}, ctx, wait) do
    wait_ms = if wait?, do: wait.()
    exhaustion_message(ErrorChoice.recovery_wait(wait_ms), wait_ms, ctx)
  end

  defp exhaustion_message({:retry_after, wait_ms, seconds}, _wait_ms, ctx) do
    message =
      "No available channels for method: #{ctx.method}. All circuits open, retry after #{seconds}s"

    {message, %{retry_after_ms: wait_ms}}
  end

  defp exhaustion_message(:invalid, wait_ms, ctx) do
    Logger.warning("Invalid recovery time: #{inspect(wait_ms)}", chain_id: ctx.chain_id)
    exhaustion_message(:unknown, wait_ms, ctx)
  end

  defp exhaustion_message(:unknown, _wait_ms, ctx),
    do: {"No available channels for method: #{ctx.method}. All circuit breakers are open.", %{}}

  defp end_with(ctx, reason),
    do: RequestContext.update_request(ctx, &Request.end_with(&1, reason))

  defp finalize_profile_exhaustion(ctx, %JError{} = terminal_error) do
    ctx = end_with(ctx, :providers_exhausted)

    terminal_error =
      render_error(choose_error(&ErrorChoice.profile_exhaustion/1, ctx), ctx, terminal_error)

    {terminal_error, adopt?} =
      case choose_error(&ErrorChoice.method_rejection(&1, held_category(terminal_error)), ctx) do
        {:keep, adopt?} -> {terminal_error, adopt?}
        {:answer, choice, adopt?} -> {render_error(choice, ctx, terminal_error), adopt?}
      end

    ctx = if adopt?, do: RequestContext.adopt_terminal_response(ctx), else: ctx

    finalize_error(terminal_error, ctx)
  end

  defp policy_dispatched_error(%{
         routing_capture: capture,
         request: %{budget: %{execution_safety: safety}},
         last_attempt_error: error
       }) do
    if Ending.policy_dispatched_error?(
         match?({:ok, _, %{route: %{}}}, capture),
         safety,
         match?(%JError{}, error)
       ),
       do: error
  end

  defp policy_dispatched_error(_ctx), do: nil

  defp retire_last_error(%{last_attempt_error: error} = ctx, reason) do
    rule =
      &Request.retirement(
        captured_route(ctx),
        broadcast_safety(ctx),
        typed(error),
        reason,
        &1
      )

    case Facts.ask(rule, &retirement_fact(&1, &2, ctx, error)) do
      :keep ->
        ctx

      :summarize ->
        %{ctx | last_attempt_error: JError.summary(error)}

      :discard ->
        %{
          RequestContext.release_lease(ctx, error, reason)
          | last_attempt_error: JError.summary(error)
        }
    end
  end

  defp retirement_fact(:claim_holds, _facts, ctx, error),
    do: ClaimAudit.holds_original?(ctx, error)

  defp retirement_fact(:recovery_holds, _facts, ctx, error),
    do: NullRecovery.holds_original?(ctx, error)

  defp captured_route(%{routing_capture: {:ok, _, %{route: %{}}}}), do: :captured
  defp captured_route(_ctx), do: :uncaptured

  defp broadcast_safety(%{request: %{budget: %{execution_safety: :raw_transaction_broadcast}}}),
    do: :broadcast

  defp broadcast_safety(_ctx), do: :other

  defp typed(%JError{}), do: :typed
  defp typed(_error), do: :untyped

  @spec finalize_error(JError.t(), RequestContext.t()) :: result()
  defp finalize_error(jerr, ctx, caller_guard \\ :unchecked) do
    caller_guard =
      case Request.finish_guard(given_guard(caller_guard), audit_status(ctx.claim_audit)) do
        :audit -> ctx.claim_audit.caller_guard
        :given -> caller_guard
      end

    guard_state = if caller_guard == :unchecked, do: :unchecked, else: :checked

    openness =
      Facts.ask(
        &Request.error_openness(
          guard_state,
          RequestContext.terminal_reason(ctx),
          jerr.category,
          &1
        ),
        fn :request_open, _facts -> request_openness(ctx, caller_guard) end
      )

    case openness do
      :render ->
        finalize_selected_error(jerr, ctx)

      {:close, :caller_abandoned} ->
        finalize_selected_error(caller_abandoned_error(), %{
          RequestContext.put_terminal_reason(ctx, :caller_abandoned)
          | public_response_attempt: nil
        })

      {:close, :deadline_exhausted} ->
        finalize_selected_error(advised_error(ctx, {:bounded, :deadline_exhausted}, nil), %{
          RequestContext.put_terminal_reason(ctx, :deadline_exhausted)
          | public_response_attempt: nil
        })
    end
  end

  defp given_guard(:unchecked), do: :unchecked
  defp given_guard(_guard), do: :given

  defp audit_status(%ClaimAudit.State{status: status}), do: status
  defp audit_status(_audit), do: :none

  defp finalize_selected_error(jerr, ctx) do
    {ctx, jerr} = ClaimAudit.finish_failure(ctx, jerr)

    jerr =
      if Request.deadline_advice?(RequestContext.terminal_reason(ctx), jerr.category),
        do: advised_error(ctx, {:held, :given, :as_is}, jerr),
        else: jerr

    previous = ctx.last_attempt_error

    ctx = %{
      replace_last_error(ctx, previous, jerr)
      | last_attempt_error:
          if(match?(%JError{}, previous), do: JError.summary(previous), else: previous)
    }

    ctx =
      ctx
      |> RequestContext.mark_upstream_end()
      |> RequestContext.record_error(jerr)

    {:error, jerr, ctx}
  end

  # A claim audit settled as a local terminal has released the original it held, which can be
  # the last error too; that lease is released once.
  defp replace_last_error(
         %{claim_audit: %ClaimAudit.State{outcome: :local_terminal}} = ctx,
         previous,
         jerr
       ),
       do: RequestContext.replace_unreleased_lease(ctx, previous, jerr, :translated_or_replaced)

  defp replace_last_error(ctx, previous, jerr),
    do: RequestContext.replace_lease(ctx, previous, jerr, :translated_or_replaced)

  defp finalize_caller_abandoned(%{null_recovery: %NullRecovery.State{} = state} = ctx) do
    ctx = RequestContext.release_lease(ctx, state.original, :caller_abandoned)
    finalize_caller_abandoned(%{ctx | null_recovery: nil})
  end

  defp finalize_caller_abandoned(ctx) do
    finalize_error(
      caller_abandoned_error(),
      RequestContext.put_terminal_reason(ctx, :caller_abandoned)
    )
  end

  defp caller_abandoned_error do
    JError.new(-32_000, "Request caller abandoned execution",
      category: :cancelled,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  defp request_openness(ctx, caller_guard) do
    case request_open(ctx, caller_guard) do
      :ok -> :ok
      {:error, closed} -> closed
    end
  end

  defp request_open(ctx, caller_guard) do
    cond do
      not ExecutionScope.caller_alive?(caller_guard) or RequestOwner.shutdown_requested?() ->
        {:error, :caller_abandoned}

      System.monotonic_time(:microsecond) >= RequestContext.deadline_us(ctx) ->
        {:error, :deadline_exhausted}

      true ->
        :ok
    end
  end

  defp caller_guard_options(nil), do: []

  defp caller_guard_options(%ExecutionScope.CallerGuard{} = caller_guard),
    do: [caller_guard: caller_guard]

  defp finalize_bounded_error(ctx, reason) do
    if is_nil(ctx.selected_provider) and is_nil(ctx.selection_start) do
      Exhaustion.log_failure(ctx, [], reason)
    end

    finalize_error(
      advised_error(ctx, {:bounded, reason}, nil),
      RequestContext.put_terminal_reason(ctx, reason)
    )
  end

  # The caller learns the method is unsupported only when every upstream the request reached
  # said so and the context still holds the latest rejection whole. That rejection is then
  # delivered as the upstream's own response, replacing Lasso's generic exhaustion error. A
  # rejection mixed with any other outcome, or one a later pre-dispatch failure reduced to a
  # diagnostic summary, never becomes the answer. The choice is `LassoCore.ErrorChoice`'s.
  defp choose_error(rule, ctx), do: Facts.ask(rule, fn key, _facts -> error_fact(key, ctx) end)

  defp mixed_method_not_found?(ctx, reason),
    do: choose_error(&ErrorChoice.mixed_method_not_found?(&1, error_category(reason)), ctx)

  defp error_fact(:budget_only?, ctx),
    do: match?(%{request: %{budget_refusals: [_ | _], non_budget_attempts: 0}}, ctx)

  defp error_fact(:dispatch_spent?, ctx) do
    match?(
      %{
        request: %{
          budget: %{
            execution_safety: :replay_safe,
            dispatch_count: count,
            dispatch_limit: limit
          }
        }
      }
      when count >= limit,
      ctx
    )
  end

  defp error_fact(:profile_dispatch_spent?, ctx) do
    ctx.request.budget.dispatch_count >= ctx.request.budget.dispatch_limit and
      ctx.request.budget.execution_safety == :replay_safe
  end

  defp error_fact(:dispatch_count, ctx), do: ctx.request.budget.dispatch_count
  defp error_fact(:head_policy_error, ctx), do: held_category(head_policy_error(ctx))

  defp error_fact(:last_attempt_error, %RequestContext{last_attempt_error: error}),
    do: held_category(error)

  defp error_fact(:last_attempt_error, _ctx), do: :none

  defp error_fact(:last_attempt, %RequestContext{
         request: %{attempted_channels: [_ | _] = attempts}
       }) do
    %{channel: _channel, category: category, code: code} = List.last(attempts)
    {:some, {present(code), present(category)}}
  end

  defp error_fact(:last_attempt, _ctx), do: :none

  defp error_fact(:log_range_advice?, ctx),
    do: match?(%RequestContext{method: "eth_getLogs", log_range_error: %JError{}}, ctx)

  defp error_fact(:log_range_error?, ctx), do: present(ctx.log_range_error) != :none
  defp error_fact(:policy_dispatched?, ctx), do: not is_nil(policy_dispatched_error(ctx))

  defp error_fact(:terminal_response?, ctx),
    do: match?(%RequestContext{terminal_attempt_fact: %AttemptTerminal.Response{}}, ctx)

  defp error_fact({:attempt_category, index}, %RequestContext{
         request: %{attempted_channels: attempts}
       }) do
    case Enum.drop(attempts, index) do
      [attempt | _rest] -> {:some, attempt.category}
      [] -> :none
    end
  end

  defp error_fact({:attempt_category, _index}, _ctx), do: :none

  defp head_policy_error(%{head_policy: %{last_error: %JError{} = error}}), do: error
  defp head_policy_error(_ctx), do: nil

  defp held_category(%JError{category: category}), do: {:some, category}
  defp held_category(_error), do: :none

  defp error_category(%JError{category: category}), do: category
  defp error_category(_reason), do: nil

  # An attempt that recorded no code or category, as nil or false, takes the default.
  defp present(value) when value in [nil, false], do: :none
  defp present(value), do: {:some, value}

  defp advised_error(ctx, choice, given),
    do: render_error(choose_error(&ErrorChoice.advice(&1, choice), ctx), ctx, given)

  defp dispatch_exhaustion_error(ctx),
    do: render_error(choose_error(&ErrorChoice.dispatch_exhaustion/1, ctx), ctx, nil)

  defp render_error({:replaced, made, answer}, ctx, given) do
    render_error(made, ctx, given)
    render_error(answer, ctx, given)
  end

  defp render_error({:held, :head_policy, retry}, ctx, _given),
    do: retry_flag(head_policy_error(ctx), retry)

  defp render_error({:held, :last_attempt, retry}, ctx, _given),
    do: retry_flag(ctx.last_attempt_error, retry)

  defp render_error({:held, :log_range, _retry}, ctx, _given), do: ctx.log_range_error
  defp render_error({:held, :given, _retry}, _ctx, given), do: given
  defp render_error({:bounded, reason}, _ctx, _given), do: bounded_error(reason)

  defp render_error(:budget_exhausted, ctx, _given) do
    JError.new(-32_005, "Upstream request budget exhausted",
      category: :local_capacity_rejection,
      retriable?: true,
      breaker_penalty?: false,
      data: %{
        reason: :upstream_request_budget_exhausted,
        retry_after_ms: max(1, ctx.request.budget_retry_at_ms - RequestContext.elapsed_ms(ctx))
      }
    )
  end

  defp render_error({:last_attempt_summary, code, category}, ctx, _given) do
    %{channel: channel} = List.last(ctx.request.attempted_channels)

    JError.new(option_value(code, -32_000), "Request dispatch budget exhausted",
      provider_id: channel.provider_id,
      transport: channel.transport,
      category: option_value(category, :provider_error),
      retriable?: false
    )
  end

  defp render_error({:no_upstream_completed, reason}, ctx, _given) do
    JError.new(-32_000, "No available upstream completed the request within the routing policy",
      category: :provider_error,
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: reason, upstream_attempts: ctx.request.budget.dispatch_count}
    )
  end

  defp retry_flag(error, :as_is), do: error
  defp retry_flag(error, :not_retriable), do: %{error | retriable?: false}

  defp option_value({:some, value}, _default), do: value
  defp option_value(:none, default), do: default

  defp bounded_error(reason) do
    {code, category} = ErrorChoice.bounded(reason)

    message =
      case reason do
        :deadline_exhausted -> "Request deadline exhausted"
        :dispatch_budget_exhausted -> "Request dispatch budget exhausted"
        :candidate_budget_exhausted -> "Candidate admission budget exhausted"
      end

    JError.new(code, message,
      category: category,
      retriable?: false,
      data: %{reason: reason}
    )
  end

  defp finalize_request_terminal({status, value, %RequestContext{} = ctx})
       when status in [:ok, :error] do
    ctx = RequestContext.finish_leases(ctx, value)
    :ok = MissingBlock.finish(status, value, ctx)
    :ok = ShadowAgreement.record(ctx)
    request_terminal = build_request_terminal(status, value, ctx)

    ctx = %{
      ctx
      | learning_decision:
          LearningDecision.attach(
            ctx.learning_decision,
            ctx.attempt_observation
          )
    }

    _enqueue_result =
      RequestProjection.record_and_enqueue(
        request_terminal,
        ctx.method,
        request_projection_route(ctx),
        ctx.request.retries,
        ctx.opts.request_origin,
        ctx.account_id,
        %{
          ingress_transport: ctx.opts.ingress_transport,
          requested_profile: ctx.requested_profile,
          service_profile: ctx.service_profile,
          effective_profile: ctx.effective_profile,
          fallback_depth: ctx.fallback_depth,
          fallback_reason: ctx.fallback_reason,
          learning_decision: ctx.learning_decision,
          exhaustion_cause: exhaustion_cause(request_terminal, ctx),
          selector: selector_cell(ctx)
        }
      )

    {status, value, release_execution_payloads(ctx)}
  end

  defp selector_cell(%RequestContext{opts: %{request_origin: :client} = opts} = ctx) do
    strategy = if is_binary(opts.provider_override), do: :override, else: opts.strategy
    {RequestAnalysis.selector_class(ctx.method, ctx.block_facts), strategy}
  end

  defp selector_cell(_ctx), do: nil

  defp request_projection_route(%RequestContext{executed_channel: %{} = route}), do: route

  defp request_projection_route(%RequestContext{
         request: %{attempted_channels: attempted_channels}
       }) do
    case List.last(attempted_channels) do
      %{channel: %{} = route} -> route
      _other -> nil
    end
  end

  @doc "Materializes the single request terminal from the final public outcome."
  @spec build_request_terminal(:ok | :error, term(), RequestContext.t()) :: RequestTerminal.t()
  def build_request_terminal(status, value, ctx) do
    ending =
      ErrorChoice.request_ending(
        status,
        match?(
          %RequestContext{
            terminal_attempt_projection: %ExecutionProjector{
              recommended_action: :finish_unsafe_indeterminate
            }
          },
          ctx
        ),
        cancelled_reason(ctx),
        match?(%RequestContext{request: %{terminal_reason: :caller_abandoned}}, ctx),
        match?(%RequestContext{public_response_attempt: %AttemptTerminal.Response{}}, ctx),
        terminal_value(value, ctx),
        match?(%{head_policy: %{mode: "global"}}, ctx)
      )

    case ending do
      :unsafe_indeterminate_exhaustion ->
        RequestTerminal.UnsafeIndeterminateExhaustion.new(request_terminal_attrs(ctx))

      :caller_abandonment ->
        RequestTerminal.CallerAbandonment.new(
          request_terminal_attrs(ctx),
          ctx.request.request_dispatch_certainty
        )

      :upstream_response ->
        build_upstream_request_terminal(ctx, ctx.public_response_attempt)

      :deadline ->
        RequestTerminal.Deadline.new(
          request_terminal_attrs(ctx),
          ctx.request.request_dispatch_certainty
        )

      {:local_failure, reason} ->
        RequestTerminal.LocalFailure.new(request_terminal_attrs(ctx), reason)

      {:local_success, reason} ->
        RequestTerminal.LocalSuccess.new(request_terminal_attrs(ctx), reason)

      :ordinary_exhaustion ->
        RequestTerminal.OrdinaryExhaustion.new(
          request_terminal_attrs(ctx),
          final_exhaustion_reason(ctx)
        )
    end
  end

  defp cancelled_reason(%RequestContext{
         terminal_attempt_fact: %AttemptTerminal.Cancelled{} = fact
       }),
       do: {:some, fact.reason}

  defp cancelled_reason(_ctx), do: :none

  # A timeout ends the request as a deadline only when the context is a request context; any
  # other error value ends as exhaustion.
  defp terminal_value(%JError{category: :timeout}, %RequestContext{}),
    do: {:some, {:timeout, false}}

  defp terminal_value(%JError{category: :timeout}, _ctx), do: {:some, {:error, false}}

  defp terminal_value(%JError{category: category, data: data}, _ctx),
    do: {:some, {category, match?(%{policy: "global"}, data)}}

  defp terminal_value(_value, _ctx), do: :none

  defp build_upstream_request_terminal(ctx, attempt) do
    envelope = ctx.request.budget

    RequestTerminal.UpstreamResponse.new_runtime(
      attempt,
      request_elapsed_us(ctx),
      envelope.candidate_admission_count,
      envelope.dispatch_count,
      nil
    )
  end

  defp request_terminal_attrs(ctx) do
    envelope = ctx.request.budget

    [
      request_id: ctx.request_id,
      profile: ctx.routing_profile || ctx.opts.profile,
      subject_token: nil,
      chain_id: ctx.chain_id,
      execution_safety: envelope.execution_safety,
      classified_by: envelope.classified_by,
      routing_intent: Atom.to_string(ctx.opts.strategy),
      workload_key: request_workload_key(ctx),
      elapsed_us: request_elapsed_us(ctx),
      candidate_admission_count: envelope.candidate_admission_count,
      dispatch_count: envelope.dispatch_count,
      observed_at: nil
    ]
  end

  defp request_elapsed_us(ctx) do
    max(System.monotonic_time(:microsecond) - ctx.started_at_us, 0)
  end

  defp final_exhaustion_reason(%RequestContext{request: %{terminal_reason: reason}})
       when reason in [:candidate_budget_exhausted, :dispatch_budget_exhausted],
       do: reason

  defp final_exhaustion_reason(%RequestContext{request: %{terminal_reason: reason}})
       when reason in [:admission_unavailable | @admission_causes],
       do: :admission_unavailable

  defp final_exhaustion_reason(_ctx), do: :providers_exhausted

  # The precise reason no upstream attempt completed, for telemetry and routing decisions; the
  # request terminal keeps its coarse class.
  defp exhaustion_cause(%RequestTerminal.OrdinaryExhaustion{}, %RequestContext{} = ctx),
    do: RequestContext.terminal_reason(ctx) || :providers_exhausted

  defp exhaustion_cause(_request_terminal, _ctx), do: nil

  defp request_workload_key(%RequestContext{public_response_attempt: fact})
       when not is_nil(fact) do
    fact.identity.workload_key
  end

  defp request_workload_key(%RequestContext{terminal_attempt_fact: fact}) when not is_nil(fact),
    do: fact.identity.workload_key

  defp request_workload_key(ctx), do: origin_workload_key(ctx)

  defp origin_workload_key(ctx),
    do: Workload.encode(Workload.for_request(ctx.opts.request_origin, ctx.method))

  defp release_execution_payloads(ctx) do
    opts = bounded_return_options(ctx.opts)

    %{
      ctx
      | request_id: BoundedIdentifier.encode(ctx.request_id),
        account_id: bounded_optional(ctx.account_id),
        method: BoundedIdentifier.encode(ctx.method),
        requested_profile: bounded_optional(ctx.requested_profile),
        service_profile: bounded_optional(ctx.service_profile),
        effective_profile: bounded_optional(ctx.effective_profile),
        path: bounded_optional(ctx.path),
        client_ip: bounded_optional(ctx.client_ip),
        user_agent: bounded_optional(ctx.user_agent),
        candidate_providers: Enum.map(ctx.candidate_providers, &BoundedIdentifier.encode/1),
        selected_provider: bounded_selected_provider(ctx.selected_provider),
        selection_reason: bounded_optional(ctx.selection_reason),
        params: [],
        shadow_predictions: %{},
        rpc_request: nil,
        prepared_request: nil,
        opts: opts
    }
  end

  defp bounded_return_options(nil), do: nil

  defp bounded_return_options(%RequestOptions{} = opts) do
    %{
      opts
      | profile: BoundedIdentifier.encode(opts.profile),
        requested_profile: bounded_optional(opts.requested_profile),
        account_id: bounded_optional(opts.account_id),
        provider_override: bounded_optional(opts.provider_override),
        request_id: bounded_optional(opts.request_id),
        jsonrpc_id: nil,
        request_context: nil
    }
  end

  defp bounded_selected_provider(nil), do: nil

  defp bounded_selected_provider(%{id: id, protocol: protocol}),
    do: %{id: BoundedIdentifier.encode(id), protocol: protocol}

  defp bounded_selected_provider(_other), do: nil

  defp bounded_optional(nil), do: nil
  defp bounded_optional(value) when is_binary(value), do: BoundedIdentifier.encode(value)
  defp bounded_optional(_value), do: nil

  @spec initialize_context(chain_id(), method(), params(), RequestOptions.t()) ::
          RequestContext.t()
  defp initialize_context(chain_id, method, params, opts) do
    case opts.request_context do
      %RequestContext{} = ctx -> RequestContext.bound_request_id(ctx)
      nil -> RequestContext.new(chain_id, method, params, opts)
    end
  end

  @spec build_rpc_request(method(), params(), RequestContext.t(), RequestOptions.t()) :: map()
  defp build_rpc_request(method, params, ctx, opts) do
    jsonrpc_id = if opts.jsonrpc_id_present?, do: opts.jsonrpc_id, else: ctx.request_id

    %{
      "jsonrpc" => "2.0",
      "method" => method,
      "params" => params,
      "id" => jsonrpc_id
    }
  end

  defp prepare_request(%{budget: budget}, rpc_request) do
    PreparedRequest.new(rpc_request, "lasso-" <> budget.execution_nonce)
  end

  defp finalize_prepare_error(reason, ctx) do
    error =
      JError.new(-32_602, "Invalid JSON-RPC request payload",
        category: :invalid_params,
        retriable?: false,
        data: %{reason: inspect(reason, limit: 4, printable_limit: 256)}
      )

    finalize_error(error, RequestContext.put_terminal_reason(ctx, :invalid_request))
  end

  @spec get_provider_channels(String.t(), atom() | nil, integer(), term()) :: [Channel.t()]
  defp get_provider_channels(provider_id, transport_override, deadline_us, captured) do
    for transport <- if(transport_override, do: [transport_override], else: [:http, :ws]),
        {:ok, channel} <- [captured_channel(captured, provider_id, transport, deadline_us)],
        do: channel
  end

  defp captured_channel(captured, provider_id, transport, deadline_us) do
    Selection.channel(captured, provider_id, transport, deadline_us: deadline_us)
  catch
    :exit, reason -> {:error, reason}
  end

  @spec min_recovery_time(atom() | nil, RequestContext.t()) :: non_neg_integer() | nil
  defp min_recovery_time(transport_filter, ctx) do
    transport = transport_filter || :both

    {:ok, min_time} =
      CandidateListing.get_min_recovery_time(
        Selection.providers(ctx.routing_capture),
        transport: transport
      )

    min_time
  end

  @spec extract_error_category(any()) :: atom()
  defp extract_error_category(%JError{category: category}), do: category || :unknown
  defp extract_error_category(:circuit_open), do: :circuit_open
  defp extract_error_category(_), do: :unknown

  @spec maybe_exclude_provider_for_method_not_found(candidates(), Channel.t(), any()) ::
          candidates()
  defp maybe_exclude_provider_for_method_not_found(rest_channels, channel, %JError{
         category: :method_not_found
       }) do
    case rest_channels do
      %CandidateCursor{} = cursor -> CandidateCursor.exclude_provider(cursor, channel.provider_id)
      channels -> Enum.reject(channels, &(&1.provider_id == channel.provider_id))
    end
  end

  defp maybe_exclude_provider_for_method_not_found(rest_channels, _channel, _reason),
    do: rest_channels

  defp deduplicate_attempted_instances(channels, ctx) do
    Enum.reject(channels, fn channel ->
      RequestContext.attempted_instance?(ctx, channel.instance_id, channel.transport)
    end)
  end

  @spec log_slow_request_if_needed(number(), method(), Channel.t(), RequestContext.t()) :: :ok
  defp log_slow_request_if_needed(latency_ms, method, channel, ctx) when latency_ms > 4000 do
    Logger.warning("VERY SLOW request (may timeout clients)",
      request_id: ctx.request_id,
      method: method,
      provider: channel.provider_id,
      latency_ms: latency_ms
    )

    :ok
  end

  defp log_slow_request_if_needed(latency_ms, method, channel, ctx) when latency_ms > 2000 do
    Logger.warning("Slow request",
      request_id: ctx.request_id,
      method: method,
      provider: channel.provider_id,
      latency_ms: latency_ms
    )

    :ok
  end

  defp log_slow_request_if_needed(latency_ms, method, channel, ctx) when latency_ms > 1000 do
    Logger.info("Elevated latency",
      request_id: ctx.request_id,
      method: method,
      provider: channel.provider_id,
      latency_ms: latency_ms
    )
  end

  defp log_slow_request_if_needed(_latency_ms, _method, _channel, _ctx), do: :ok
end
