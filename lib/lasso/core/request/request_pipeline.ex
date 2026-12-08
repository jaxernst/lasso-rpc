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

  alias Lasso.Config.ChainConfig
  alias Lasso.Core.Request.{ExecutionScope, RequestOwner, TransactionConfirmation}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.AdmissionReceipt
  alias Lasso.Core.Support.{CredentialHealth, LogRangeLimit}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{CandidateListing, ChainIdentity, ProbeCoordinator}

  alias Lasso.RPC.{
    AttemptIdentity,
    AttemptProjection,
    AttemptTerminal,
    BoundedIdentifier,
    Channel,
    ExecutionEnding,
    ExecutionProjector,
    HeadPolicy,
    MissingBlock,
    NullRecovery,
    PreparedRequest,
    ProviderKnowledge,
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

  alias Lasso.RPC.Providers.{AdapterFilter, Capabilities}
  alias Lasso.RPC.RequestOptions
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias LassoCore.{Analysis, Attempt, Budget, Ending, Request}
  alias LassoCore.Request.ErrorChoice

  require LassoCore.Ending
  require LassoCore.Request.ErrorChoice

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
    ctx = %{ctx | block_facts: Analysis.block_facts(method, params)}

    rpc_request = build_rpc_request(method, params, ctx, opts)

    ctx =
      RequestContext.initialize_execution(
        ctx,
        rpc_request,
        opts.timeout_ms,
        opts,
        ExecutionScope.deadline_us(execution_scope)
      )

    ctx = HeadPolicy.initialize(ctx)
    walk = new_walk(ctx, caller_guard)

    result =
      if Lasso.RPC.RequestRunner.plain?(ctx) do
        Lasso.RPC.RequestRunner.run(walk)
      else
        {:method, method}
        |> walk(walk)
        |> TransactionConfirmation.confirm(
          execution_scope,
          caller_guard,
          &execute_owned/5,
          &request_projection_route/1,
          &transaction_route_channel/2
        )
      end

    result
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

  defp walk(observation, %{ctx: ctx} = walk) do
    case Request.step(ctx.request, observation) do
      {:await, request, effects, query} ->
        walk = %{walk | ctx: %{ctx | request: request}}
        query(query, effects(effects, walk))

      {:done, effects, {request, result}} ->
        walk = %{walk | ctx: %{ctx | request: request}}
        finish(result, effects(effects, walk))
    end
  end

  defp effects([], walk), do: walk
  defp effects([effect | rest], walk), do: effects(rest, effect(effect, walk))

  # The request is narrowed once, as soon as it is classified, to the providers its route lets
  # it reach; every later selection, pin, lookup and retry hint reads that view.
  def capture_routing(%{routing_capture: nil} = ctx) do
    capture =
      ctx.routing_profile
      |> Selection.capture(ctx.chain_id)
      |> Selection.route(ctx.method, RequestContext.execution_safety(ctx))

    %{ctx | routing_capture: capture}
  end

  def capture_routing(ctx), do: ctx

  def pin_scope({:ok, _snapshot, %{route: %{mode: :only} = route}}, provider_id),
    do: {:only_route, if(provider_id in route.providers, do: :member, else: :outside)}

  def pin_scope({:ok, _snapshot, %{routing: routing}}, provider_id),
    do:
      {:shared_route,
       if(ChainConfig.Routing.reserved?(routing, provider_id), do: :reserved, else: :open)}

  def pin_scope(_capture, _provider_id), do: :uncaptured

  @doc false
  def pin_refusal_for(ctx) do
    case pin_scope(ctx.routing_capture, ctx.opts.provider_override) do
      {:only_route, :outside} -> :outside_route
      {:shared_route, :reserved} -> :reserved
      _ -> :not_found
    end
  end

  defp pin_error(refusal, %{chain_id: chain_id} = ctx, opts) do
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

  def provider_override(
        %RequestOptions{captured_channel: channel, request_origin: :system},
        _ctx
      )
      when not is_nil(channel),
      do: :ok

  def provider_override(%RequestOptions{provider_override: nil}, _ctx), do: :ok

  def provider_override(%RequestOptions{provider_override: provider_id}, ctx) do
    case Selection.provider(ctx.routing_capture, provider_id) do
      {:ok, _snapshot, _provider, _instance} -> :ok
      {:error, _} -> :missing
    end
  end

  @spec select(channel_source(), map()) :: result()
  defp select(channel_source, walk) do
    {observation, walk} = select_channels(channel_source, walk)
    walk(observation, walk)
  end

  @doc false
  def select_channels(channel_source, %{ctx: ctx, guard: caller_guard} = walk) do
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

    {{:selected, found(selected, ending), caller_and_deadline(ctx, caller_guard)},
     %{walk | ctx: ctx, source: {selected, remaining}, selection: source}}
  end

  @spec get_channels_from_source(channel_source(), RequestContext.t()) :: selection_source()
  defp get_channels_from_source(channel_source, ctx), do: channel_source.(ctx)

  defp retain_learning_decision(existing, decision),
    do: LearningDecision.retain(existing, decision)

  # Builds a function that returns channels to try. Params are read from the RequestContext the
  # function receives rather than captured here.
  @spec build_channel_source(RequestOptions.t()) :: channel_source()
  def build_channel_source(%RequestOptions{} = opts) do
    opts.request_origin
    |> Request.source(
      presence(opts.captured_channel),
      presence(opts.provider_override),
      opts.failover_on_override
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
              Enum.map(Map.keys(RequestContext.attempted_instance_transports(ctx)), &elem(&1, 0)),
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
                    Enum.map(
                      Map.keys(RequestContext.attempted_instance_transports(ctx)),
                      &elem(&1, 0)
                    ),
                  deadline_us: deadline_us,
                  params: params
                ]
            )

          declared_serving(primary_channels, method) ++ failover_channels

        :alone ->
          primary_channels
      end
    end
  end

  # A pin with failover goes on to its peers when its own declaration refuses the method.
  defp declared_serving(channels, method),
    do: Enum.reject(channels, &(AdapterFilter.method_refusal(&1, method) == :declared))

  # Continuity may select for a different block; its phase captures its own facts.
  defp captured_block_options(%RequestContext{head_policy: nil, block_facts: facts}),
    do: [block_facts: facts]

  defp captured_block_options(_ctx), do: []

  defp presence(nil), do: :none
  defp presence(_value), do: :some

  defp found(%Channel{}, _ending), do: :some
  defp found(nil, :done), do: :none
  defp found(nil, :stale), do: :stale

  # The shell's one state for a request, from its method check to its answer: the context, the
  # candidates the walk holds, the attempt in flight and what preparation set aside to answer
  # with (`local`). The request's options and payload live in the context.
  defp new_walk(ctx, caller_guard) do
    %{
      source: nil,
      selection: nil,
      ctx: ctx,
      local: nil,
      passed_over: [],
      guard: caller_guard,
      channel: nil,
      rest: nil,
      receipt: nil,
      identity: nil,
      attempt_deadline_us: nil,
      attempt: nil
    }
  end

  defp new_attempt(outcome, channel, knowledge_dispatch),
    do: %{
      outcome: outcome,
      channel: channel,
      knowledge_dispatch: knowledge_dispatch,
      decision: nil,
      projection: nil,
      translation: nil
    }

  defp next(%{ctx: ctx, guard: caller_guard} = walk),
    do: walk({:next, caller_and_deadline(ctx, caller_guard)}, walk)

  def effect(:abandon_receipt, walk) do
    abandon_unclaimed(walk.receipt)
    walk
  end

  def effect(:log_identity_rejection, %{channel: channel, ctx: ctx} = walk) do
    Logger.warning("HTTP provider chain identity rejected, skipping",
      instance_id: channel.instance_id,
      request_id: ctx.request_id
    )

    walk
  end

  def effect({:retire_error, reason}, %{ctx: ctx} = walk),
    do: %{walk | ctx: retire_error(ctx, reason)}

  def effect(:note_failure, %{attempt: attempt, ctx: ctx} = walk) do
    {reason, _latency_ms} = owner_error(attempt.outcome)
    %{walk | ctx: note_failure(ctx, attempt.channel, attempt.outcome.fact, reason)}
  end

  def effect(
        {:release_answer, :qualified, reason},
        %{attempt: %{decision: {:ok, result}}, ctx: ctx} = walk
      ),
      do: %{walk | ctx: RequestContext.release_lease(ctx, result, reason)}

  def effect(
        {:release_answer, :attempt, reason},
        %{attempt: %{outcome: %{result: {:ok, result, _}}}, ctx: ctx} = walk
      ),
      do: %{walk | ctx: RequestContext.release_lease(ctx, result, reason)}

  def effect(
        {:release_answer, :held, reason},
        %{ctx: %{null_recovery: %NullRecovery.State{} = state} = ctx} = walk
      ) do
    ctx = RequestContext.release_lease(ctx, state.original, reason)
    %{walk | ctx: %{ctx | null_recovery: nil}}
  end

  def effect({:restore_original, decision}, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, decision)
    walk
  end

  def effect(:note_alternate_latency, %{attempt: %{outcome: %{fact: fact}}, ctx: ctx} = walk),
    do: %{walk | ctx: RequestContext.add_upstream_latency(ctx, fact_latency_ms(fact))}

  def effect(:initialize_head, walk), do: walk

  def effect({:commit, credential}, walk), do: commit_attempt(walk, credential)

  def effect({:steer_missing, order, {reason, steered_next}}, %{ctx: ctx} = walk) do
    {{channels, tail}, walk} = Map.pop(walk, :steer_window)
    :ok = MissingBlock.decision(ctx, reason, steered_next)
    ordered = Enum.map(order, &Enum.at(channels, &1))

    if ordered == [] or ordered == channels,
      do: walk,
      else: %{walk | rest: prepend(tail, ordered)}
  end

  def effect(:order_rest, %{rest: rest, ctx: ctx} = walk),
    do: %{walk | rest: order_siblings(rest, ctx)}

  defp prepend(%CandidateCursor{} = cursor, channels),
    do: CandidateCursor.prepend_preview(cursor, channels)

  defp prepend(tail, channels), do: channels ++ tail

  def commit_attempt(%{attempt: attempt, channel: channel, ctx: ctx} = walk, credential) do
    ctx = commit_attempt_context(ctx, channel, attempt.outcome, attempt.projection)
    :ok = observe_credential_success(credential, walk.identity)
    %{walk | ctx: ctx}
  end

  defp query(:capture_route, %{ctx: ctx, guard: caller_guard} = walk) do
    ctx = capture_routing(ctx)
    walk({:route_captured, caller_and_deadline(ctx, caller_guard)}, %{walk | ctx: ctx})
  end

  defp query(:prepare_payload, %{ctx: ctx, guard: caller_guard} = walk) do
    case prepare_request(ctx) do
      {:ok, prepared_request} ->
        ctx = RequestContext.set_prepared_request(ctx, prepared_request)
        walk({:payload, :ok, caller_and_deadline(ctx, caller_guard)}, %{walk | ctx: ctx})

      {:error, reason} ->
        walk({:payload, :invalid}, %{walk | local: reason})
    end
  end

  defp query(:check_override, %{ctx: %{opts: opts} = ctx} = walk) do
    case provider_override(opts, ctx) do
      :ok ->
        walk({:override, :ok}, walk)

      :missing ->
        scope = pin_scope(ctx.routing_capture, opts.provider_override)
        walk({:override, :missing, scope}, walk)
    end
  end

  defp query(:check_declared, %{ctx: ctx} = walk) do
    case declared_refusal(ctx, ctx.opts) do
      :serves -> walk({:declared, :serves}, walk)
      {refusal, error} -> walk({:declared, refusal}, %{walk | local: error})
    end
  end

  defp query(:check_local, %{ctx: ctx, guard: caller_guard} = walk) do
    case Lasso.BlockPublication.Admission.choose(ctx, caller_guard) do
      {:continue, ctx} ->
        walk({:local, :continue, caller_and_deadline(ctx, caller_guard)}, %{
          walk
          | ctx: ctx
        })

      {:ok, result, ctx} ->
        walk({:local, :served, caller_and_deadline(ctx, caller_guard)}, %{
          walk
          | ctx: ctx,
            local: result
        })

      {:error, closed, ctx} when closed in [:caller_abandoned, :deadline_exhausted] ->
        walk({:local, :closed, closed}, %{walk | ctx: ctx})

      {:error, error, ctx} ->
        walk({:local, :error}, %{walk | ctx: ctx, local: error})
    end
  end

  defp query(:select, %{ctx: ctx} = walk), do: select(build_channel_source(ctx.opts), walk)

  defp query(:start_upstream, %{source: {_channel, remaining}, ctx: ctx} = walk) do
    result = next(%{walk | ctx: RequestContext.mark_upstream_start(ctx)})
    StaleHedge.maybe_start(remaining, result)
    result
  end

  defp query(:pop, walk), do: pop(walk)

  defp query(:retry_passed_over, walk), do: next(retry_passed_over(walk))

  defp query(:check_refusal, %{ctx: ctx, channel: channel} = walk),
    do: walk({:refused, learned_method_refused?(ctx, channel)}, walk)

  defp query(:check_rest_refusal, %{ctx: ctx, rest: rest} = walk),
    do:
      walk(
        {:rest_refused, Enum.all?(rest, &learned_method_refused?(ctx, &1))},
        walk
      )

  defp query(:admit_candidate, %{ctx: ctx} = walk),
    do: walk({:admission_clock, RequestContext.since_start_us(ctx)}, walk)

  # A learned-refused channel moves behind the rest as their last resort, and is
  # tried in its turn once only learned-refused channels remain.
  defp query(:demote, walk), do: next(demote(walk))

  defp query(:validate_params, walk), do: walk({:params, validate_candidate(walk)}, walk)

  defp query(:pass_over, %{channel: channel, rest: rest} = walk),
    do: next(%{walk | source: rest, passed_over: walk.passed_over ++ [channel]})

  defp query(:drop_candidate, %{rest: rest} = walk), do: next(%{walk | source: rest})

  defp query(:walk_on, %{rest: rest} = walk),
    do: next(%{walk | source: rest, passed_over: []})

  defp query(:admit_breaker, walk) do
    case admit_breaker(walk) do
      {:ok, walk} -> walk({:breaker, :admitted}, walk)
      {:error, :unidentified} -> walk({:breaker, :unidentified}, walk)
      {:error, reason} -> walk({:breaker, {:rejected, reason}}, walk)
    end
  end

  defp query(:check_identity, walk) do
    case check_chain_identity(walk.channel, walk.ctx) do
      :ok -> walk({:identity, :ok}, walk)
      {:error, :chain_identity_rejected} -> walk({:identity, :rejected}, walk)
    end
  end

  defp query(:reserve, walk) do
    {route, now, fallback} = reservation(walk)
    walk({:reservation, route, now, fallback}, walk)
  end

  defp query({:activate, deadline_us}, walk) do
    case activate(deadline_us, walk) do
      {:ok, walk} ->
        walk({:activated, :ok, retirement_inputs(walk.ctx)}, walk)

      {:error, walk} ->
        channel = walk.channel
        walk({:activated, {:stale, {channel.instance_id, channel.transport}}}, walk)
    end
  end

  defp query(:send, walk) do
    {observed, walk} = send_candidate(walk)
    walk({:attempted, observed}, walk)
  end

  # Reports the attempt everywhere it is recorded before the machine accounts for it, in order:
  # the head policy's qualification, the circuit, a probe when the machine asks for one, the
  # attempt projection, provider knowledge, shadow agreement and learning. Then answers with
  # what the reporting found and the facts the machine's accounting reads.
  defp query({:report, probe}, walk) do
    {reported, walk} = report(probe, walk)
    walk({:reported, %{reported | historical: historical_state_read?(walk.ctx)}}, walk)
  end

  defp query(:check_missing, %{ctx: ctx} = walk) do
    head_policy = if ctx.head_policy, do: :head, else: :ordinary

    case MissingBlock.height(ctx) do
      nil -> walk({:settled, head_policy, :none}, walk)
      _height -> check_numeric_missing(walk, head_policy)
    end
  end

  defp query({:read_missing_heads, count}, walk) do
    {evidence, walk} = missing_heads(walk, count)
    walk({:missing_heads, evidence}, walk)
  end

  defp query(:check_caller, %{guard: caller_guard} = walk),
    do: walk({:caller, caller_status(caller_guard)}, walk)

  defp query(:translate_range, walk) do
    translation = translate_range(walk)

    walk(
      {:range, observe_translation(translation)},
      %{walk | attempt: %{walk.attempt | translation: translation}}
    )
  end

  defp query(:policy_retry, walk) do
    {_error, ctx} = policy_rejected(walk)
    next(%{walk | ctx: ctx, source: walk.rest, passed_over: []})
  end

  defp query(:discard_passed_over, walk), do: next(%{walk | source: [], passed_over: []})

  defp query(:read_recovery_clock, %{ctx: ctx} = walk),
    do: walk({:recovery_clock, RequestContext.since_start_us(ctx)}, walk)

  defp query({:fallback, kind}, walk), do: fall_back(kind, walk)

  defp query(:check_original_caller, %{guard: guard} = walk),
    do: walk({:original_held, caller_status(guard)}, walk)

  defp query({:prepare_exhaustion, source}, walk) do
    {ctx, given} = prepare_exhaustion(source, walk)
    walk({:exhaustion_facts, error_facts(ctx, given)}, %{ctx: ctx, given_error: given})
  end

  defp query({:recover, _height, routes}, walk) do
    case recover_missing(routes, walk) do
      {:ok, walk} -> next(walk)
      {:unavailable, walk} -> walk(:alternate_unavailable, walk)
    end
  end

  defp query({:decline_missing, reason}, %{ctx: ctx, guard: caller_guard} = walk) do
    :ok = NullRecovery.decision(ctx, reason)
    walk({:missing_declined, caller_status(caller_guard)}, walk)
  end

  # A missing-block error offers the head window of the next candidates for steering.
  @doc false
  def missing_steer(
        %{ctx: ctx} = walk,
        :fallback,
        {:steer, method},
        %{
          ending: Ending.response(kind: :application_error),
          error: {:typed, :block_not_available, _, _}
        }
      ) do
    if RequestContext.execution_safety(ctx) == :replay_safe and
         RequestContext.remaining_dispatches(ctx) > 0 do
      {heads, walk} = missing_heads(walk, 8)
      {%{head_window: {method, heads}}, walk}
    else
      {%{}, walk}
    end
  end

  def missing_steer(walk, _kind, _recovery, _observed), do: {%{}, walk}

  defp missing_heads(%{rest: rest, ctx: ctx, attempt: attempt} = walk, count) do
    {channels, tail} = steer_window(rest, ctx, count, [])

    evidence =
      Enum.with_index(channels, fn channel, index ->
        {MissingBlock.steer_evidence(attempt.steer_head, channel), index}
      end)

    {evidence, Map.put(walk, :steer_window, {channels, tail})}
  end

  @doc false
  def recover_missing(routes, %{attempt: attempt, ctx: ctx} = walk) do
    %{
      outcome: %{fact: fact},
      decision: {:ok, result},
      channel: channel
    } = attempt

    ctx = %{
      ctx
      | null_recovery: %NullRecovery.State{
          original: result,
          original_channel: channel,
          original_fact: ctx.terminal_attempt_fact
        }
    }

    cursor = cap_recovery_cursor(walk.rest, RequestContext.deadline_us(ctx))
    ctx = RequestContext.add_upstream_latency(ctx, fact_latency_ms(fact))

    case alternate(cursor, ctx, MapSet.new(routes)) do
      {%Channel{} = alternate, _rest, ctx} ->
        :ok = NullRecovery.decision(ctx, :proposed)
        {:ok, %{walk | ctx: ctx, source: {alternate, []}, passed_over: []}}

      {nil, _rest, ctx} ->
        {:unavailable, %{walk | ctx: ctx}}
    end
  end

  @compile {:inline, finish: 2}
  @doc false
  def activate(deadline_us, %{channel: channel, ctx: ctx} = walk) do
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
        {timeout_ms, knowledge_dispatch} = send_parameters(channel, walk)

        {:ok, %{walk | attempt: {timeout_ms, knowledge_dispatch}}}

      {:error, :stale} ->
        {:error, walk}
    end
  end

  @doc false
  def retire_runner_error(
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

    {%{walk | ctx: retire_error(walk.ctx, :retry_started)}, attempts}
  end

  def retire_runner_error(walk, attempts), do: {walk, attempts}

  @doc false
  def send_candidate(
        %{channel: channel, ctx: ctx, attempt: {timeout_ms, knowledge_dispatch}} = walk
      ) do
    outcome = run_owned_attempt(channel, ctx, walk, timeout_ms)
    {:attempted, observed} = observe_attempt(outcome, channel, ctx)
    {observed, %{walk | attempt: new_attempt(outcome, channel, knowledge_dispatch)}}
  end

  @doc false
  def report(probe, %{attempt: attempt, channel: channel} = walk) do
    %{outcome: outcome} = attempt
    {decision, ctx} = qualify_response(outcome, walk.ctx, channel)
    qualification = Request.qualification(elem(decision, 0))
    projection = ExecutionProjector.qualify(outcome.projection, qualification)
    _control_result = CircuitBreaker.report_canonical(walk.receipt, outcome.fact, projection)
    :ok = request_probe(probe, channel)

    _projection_result =
      AttemptProjection.process(
        AttemptProjection.new(outcome.fact, channel.provider_id, ctx.method, qualification),
        Lasso.ExecutionProjectionDispatcher,
        channel.instance_id
      )

    options =
      evidence_options(attempt.knowledge_dispatch) ++
        transaction_evidence_options(channel, ctx, outcome)

    marked = SiblingLast.mark(ctx, outcome, channel, options)

    _knowledge_result =
      ProviderKnowledge.record_attempt(channel, ctx, outcome.fact, qualification, options)

    ctx = ShadowAgreement.observe(ctx, channel, outcome, qualification, options)

    ctx = %{
      ctx
      | attempt_observation:
          LearningDecision.observe(ctx.attempt_observation, outcome.fact, qualification)
    }

    {disposition, rejection} = disposition(decision)

    {%{
       disposition: disposition,
       rejection: rejection,
       refused_vendor_groups: RequestContext.refused_vendor_groups(marked),
       historical: false,
       details: error_details(outcome),
       answer: answer_shape(decision),
       refusal: observe_refusal(outcome, ctx)
     }, %{walk | ctx: ctx, attempt: %{attempt | decision: decision, projection: projection}}}
  end

  @doc false
  def retry_passed_over(%{ctx: ctx, passed_over: passed_over} = walk) do
    Logger.warning("Only probe-observed parameter limits refused the remaining channels",
      chain_id: ctx.chain_id,
      method: ctx.method,
      request_id: ctx.request_id,
      candidates: length(passed_over)
    )

    %{walk | source: passed_over, passed_over: []}
  end

  @doc false
  def demote(%{ctx: ctx, channel: channel, rest: rest} = walk) do
    Lasso.RPC.ProviderKnowledge.AppliedEffects.record_exclusion(channel.profile, %{
      route: {channel.instance_id, channel.transport},
      kind: :method_refusal,
      dimension: Lasso.RPC.BoundedIdentifier.encode(ctx.method)
    })

    %{walk | source: rest ++ [channel]}
  end

  @doc false
  def validate_candidate(%{ctx: ctx, channel: channel}, bypass? \\ false) do
    %{"method" => method, "params" => params} = ctx.rpc_request

    case AdapterFilter.validate_params(channel, method, params) do
      :ok ->
        :ok

      {:error, reason} ->
        kind = params_rejection(reason)

        if bypass? and kind == :observed do
          :ok
        else
          Logger.debug("Parameters invalid for channel, skipping",
            channel: Channel.to_string(channel),
            method: method,
            reason: inspect(reason)
          )

          {:rejected, kind}
        end
    end
  end

  @doc false
  def admit_breaker(%{channel: %Channel{instance_id: instance_id} = channel, ctx: ctx} = walk)
      when is_binary(instance_id) do
    case CircuitBreaker.admit({instance_id, channel.transport}, RequestContext.deadline_us(ctx)) do
      {:ok, receipt} ->
        {:ok, %{walk | receipt: receipt}}

      {:error, reason} ->
        report_breaker_rejection(channel, ctx, reason)
        {:error, reason}
    end
  end

  def admit_breaker(%{channel: channel, ctx: ctx}) do
    Logger.error("Channel has no stable upstream instance identity",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )

    {:error, :unidentified}
  end

  @doc false
  def reservation(%{channel: channel, ctx: ctx, rest: rest}) do
    {{channel.instance_id, channel.transport}, RequestContext.since_start_us(ctx),
     fallback_availability(rest, ctx)}
  end

  @doc false
  def finish_unselected({:selected, :stale, status}, %{ctx: ctx} = walk) do
    ctx = RequestContext.put_terminal_reason(ctx, :routing_configuration_changed)
    finish_unselected({:selected, :none, status}, %{walk | ctx: ctx})
  end

  def finish_unselected({:selected, _, :caller_abandoned}, walk),
    do: complete(prepare_answer({:stop, :caller_abandoned}, walk))

  def finish_unselected({:selected, picked, :deadline_exhausted}, walk),
    do: complete(prepare_answer({:selection_bounded, picked}, walk))

  def finish_unselected({:selected, :none, :ok}, walk) do
    {ctx, error} = prepare_exhaustion(:selection, walk)
    ctx = RequestContext.put_terminal_reason(ctx, :no_candidates)
    complete(prepared_error(error, ctx))
  end

  def finish(:serve_success, walk), do: complete(walk)
  def finish(outcome, walk), do: complete(prepare_answer(outcome, walk))

  defp complete({:selection_deadline, answer, picked, ctx, source}) do
    result = complete(answer)
    log_selection_deadline(picked, result, ctx, source)
    result
  end

  defp complete({:error, error, ctx, guard}), do: finalize_error(error, ctx, guard)

  defp complete(%{
         ctx: ctx,
         attempt: %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel}
       }) do
    io_ms = fact_latency_ms(fact)
    log_slow_request_if_needed(io_ms, ctx.method, channel, ctx)
    render_success(result, io_ms, channel, ctx)
  end

  defp complete({:ok, _, _} = result), do: result

  defp prepared_error(error, ctx, guard \\ :unchecked), do: {:error, error, ctx, guard}

  defp prepare_answer(:serve_local, %{ctx: ctx, local: result}) do
    ctx =
      %{ctx | selection_reason: "served_locally"}
      |> RequestContext.add_upstream_latency(0)
      |> RequestContext.record_success(result)

    {:ok, result, ctx}
  end

  defp prepare_answer(:return_local_error, %{ctx: ctx, local: error}),
    do: prepared_error(error, ctx)

  defp prepare_answer(:refuse_method, %{ctx: ctx}),
    do: prepared_error(product_policy_error(), ctx)

  defp prepare_answer(:refuse_payload, %{ctx: ctx, local: reason}),
    do: prepare_payload_error(reason, ctx)

  defp prepare_answer({:refuse_pin, refusal}, %{ctx: ctx}),
    do: prepared_error(pin_error(refusal, ctx, ctx.opts), ctx)

  defp prepare_answer({:selection_bounded, picked}, %{selection: candidates} = walk) do
    %{source: {_selected, remaining}, ctx: ctx} = walk

    {:selection_deadline, prepare_bounded_error(ctx, :deadline_exhausted), picked, ctx,
     exhausted_selection(remaining, candidates)}
  end

  defp prepare_answer({:exhausted, initial, profile, choice, adopt?}, %{ctx: ctx} = walk) do
    given = render_error(initial, ctx, walk.given_error)
    error = render_error(profile, ctx, given)
    error = render_error(choice, ctx, error)
    ctx = if adopt?, do: RequestContext.adopt_terminal_response(ctx), else: ctx
    prepared_error(error, ctx)
  end

  defp prepare_answer({:follow, verdict}, walk),
    do: follow_attempt(Request.follow_error(verdict), verdict, walk)

  defp prepare_answer(:serve_original, %{ctx: %{null_recovery: original} = ctx}) do
    %{original: %Success{} = response, original_channel: channel, original_fact: fact} = original

    ctx =
      %{ctx | null_recovery: nil}
      |> RequestContext.set_executed_channel(channel)
      |> Map.put(:effective_profile, channel.profile)
      |> RequestContext.mark_upstream_end()
      |> Map.put(:public_response_attempt, fact)
      |> RequestContext.record_success(response)

    {:ok, response, ctx}
  end

  defp prepare_answer(:alternate_replaced, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, :replaced)
    walk
  end

  defp prepare_answer(:fallback_failed, %{attempt: attempt, ctx: ctx}),
    do:
      handle_owner_terminal(
        attempt.outcome,
        attempt.channel,
        ctx,
        ctx.log_range_error
      )

  defp prepare_answer({:stop, :caller_abandoned}, %{ctx: ctx}),
    do: prepare_caller_abandoned(ctx)

  defp prepare_answer({:stop, reason}, %{ctx: ctx}),
    do: prepare_bounded_error(ctx, reason)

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
        walk({:popped_none, passed_over(walk.passed_over), ending}, %{
          walk
          | ctx: ctx
        })
    end
  end

  defp pop(%{source: [], passed_over: passed_over} = walk),
    do: walk({:popped_none, passed_over(passed_over), :done}, walk)

  defp pop(%{source: [%Channel{} = channel | rest], ctx: ctx} = walk),
    do: popped(channel, rest, ctx, walk)

  defp popped(channel, rest, ctx, walk),
    do:
      walk({:popped, listing(rest)}, %{
        walk
        | channel: channel,
          rest: rest,
          ctx: ctx
      })

  defp listing(rest) when is_list(rest), do: :listed
  defp listing(_rest), do: :cursor

  defp passed_over([]), do: :none
  defp passed_over([_ | _]), do: :some

  def learned_method_refused?(ctx, channel) do
    Lasso.RPC.ProviderKnowledge.Effects.method_refusal(
      channel,
      ctx.method,
      Workload.for_request(ctx.opts.request_origin, ctx.method)
    ) != nil
  end

  defp order_siblings(%CandidateCursor{} = cursor, ctx) do
    groups = RequestContext.refused_vendor_groups(ctx)

    if groups != [] and RequestContext.remaining_dispatches(ctx) >= 2,
      do: CandidateCursor.sibling_last(cursor, groups),
      else: cursor
  end

  defp order_siblings(source, _ctx), do: source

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
  def next_candidate([%Channel{} = channel | rest], ctx), do: {channel, rest, ctx, :done}
  def next_candidate([], ctx), do: {nil, [], ctx, :done}

  def next_candidate(%CandidateCursor{} = cursor, ctx) do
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

  def track_materialized_candidate(ctx, channel) do
    label = "#{channel.provider_id}:#{channel.transport}"

    if label in ctx.candidate_providers do
      ctx
    else
      %{ctx | candidate_providers: ctx.candidate_providers ++ [label]}
    end
  end

  # A declared refusal is final. Any other rejection keeps the channel as a last resort.
  defp params_rejection({:declared, _reason}), do: :declared
  defp params_rejection(_reason), do: :observed

  # Declarations are facts about a provider, so when they rule out every provider the request
  # may reach, Lasso answers it before selection: a provider passed over for its breaker or
  # budget cannot turn a permanent refusal into a retryable one. The scan stops at the first
  # provider that serves the request. A limit refusal names the widest declared limit.
  def declared_refusal(%{rpc_request: %{"method" => method, "params" => params}} = ctx, opts) do
    case declared_refusal_providers(ctx, opts) do
      [] -> :serves
      providers -> declared_refusal(providers, method, params, ctx, opts)
    end
  end

  def declared_refusal(_ctx, _opts), do: :serves

  def declared_refusal(providers, method, params, ctx, opts) do
    providers
    |> Enum.reduce_while([], fn provider, limits ->
      with :ok <- Capabilities.supports_method?(method, provider.capabilities),
           {:error, {_kind, _value} = limit} <-
             Capabilities.validate_params(
               method,
               params,
               provider.capabilities,
               provider_ctx(ctx, opts, provider)
             ) do
        {:cont, [limit | limits]}
      else
        {:error, :method_unsupported} -> {:cont, limits}
        _serves -> {:halt, :serves}
      end
    end)
    |> case do
      :serves ->
        :serves

      [] ->
        {:unsupported_method, %{product_policy_error() | data: %{reason: :unsupported_method}}}

      limits ->
        {:declared_limit, limits |> Enum.max_by(&elem(&1, 1)) |> declared_limit_error(method)}
    end
  end

  defp declared_refusal_providers(ctx, %{provider_override: id, failover_on_override: false})
       when is_binary(id),
       do: ctx.routing_capture |> Selection.providers() |> Enum.filter(&(&1.id == id))

  defp declared_refusal_providers(ctx, _opts), do: Selection.providers(ctx.routing_capture)

  defp provider_ctx(ctx, opts, provider),
    do: %{provider_id: provider.id, profile: opts.profile, chain_id: ctx.chain_id}

  defp declared_limit_error({:max_block_range, cap}, _method),
    do: LogRangeLimit.declared_refusal(cap)

  defp declared_limit_error({:max_block_age, depth}, method) do
    JError.new(
      -32_000,
      "No eligible upstream for #{method}: the requested block is older than every provider's declared max_block_age",
      category: :provider_error,
      retriable?: false,
      breaker_penalty?: false,
      data: %{reason: :archive_required, max_block_age: depth, upstream_attempts: 0}
    )
  end

  def check_chain_identity(%Channel{transport: :http}, %{
        method: "eth_chainId",
        opts: %RequestOptions{
          request_origin: :system,
          observation_activity: :diagnostic_identity
        }
      }),
      do: :ok

  def check_chain_identity(channel, _ctx),
    do: ChainIdentity.check(channel.instance_id, channel.transport)

  defp fallback_availability(rest, ctx) do
    if fallback_channel_available?(rest, ctx), do: :fallback_available, else: :no_fallback
  end

  defp fallback_channel_available?(%CandidateCursor{} = cursor, _ctx),
    do: CandidateCursor.pending?(cursor)

  defp fallback_channel_available?([], _ctx), do: false

  # Without an override a learned-refused channel is only a last resort, so it
  # reserves no time.
  defp fallback_channel_available?(candidates, %{opts: %{provider_override: nil}} = ctx),
    do: Enum.any?(candidates, &(not learned_method_refused?(ctx, &1)))

  defp fallback_channel_available?(_candidates, _ctx), do: true

  defp send_parameters(channel, %{
         ctx: ctx,
         identity: identity,
         attempt_deadline_us: attempt_deadline_us
       }) do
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

    {timeout_ms, knowledge_dispatch}
  end

  defp run_owned_attempt(channel, ctx, walk, timeout_ms) do
    %{identity: identity, attempt_deadline_us: attempt_deadline_us, guard: caller_guard} = walk
    prepared_request = ctx.prepared_request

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
  end

  defp observe_attempt(outcome, channel, ctx) do
    {reason, _latency_ms} = owner_error(outcome)

    {:attempted,
     %{
       ending: ExecutionEnding.from_fact(outcome.fact),
       certainty: fact_certainty(outcome.fact),
       timed_out: match?(%AttemptTerminal.TransportFailure{reason: :timeout}, outcome.fact),
       fallback_eligible: outcome.projection.fallback_eligible not in [nil, false],
       breaker_effect: outcome.projection.breaker_effect,
       held_error: if(policy_dispatched_error(ctx), do: retirement_inputs(ctx), else: :none),
       identity: RequestContext.channel_identity(channel),
       route: attempt_route(channel),
       error: error_report(reason)
     }}
  end

  defp attempt_route(%Channel{instance_id: id, transport: transport}) when is_binary(id),
    do: {:some, {id, transport}}

  defp attempt_route(%Channel{}), do: :none

  defp disposition({:retry, error}), do: {:retry, error_report(error)}
  defp disposition({disposition, _value}), do: {disposition, :none}

  defp request_probe(:probe, channel),
    do: ProbeCoordinator.probe_soon(channel.chain_id, channel.instance_id)

  defp request_probe(:no_probe, _channel), do: :ok

  defp observe_credential_success(:credential_answered, identity) do
    CredentialHealth.observe_success(identity.upstream_instance_id)
    :ok
  end

  defp observe_credential_success(:no_credential_answer, _identity), do: :ok

  # An error as the machine classifies it: a typed error's category, integer code and the
  # constraint its resolution claims, or a bare reason.
  defp error_report(%JError{category: category, code: code, resolution: resolution}),
    do: {:typed, category, error_code(code), constraint_claim(resolution)}

  defp error_report(reason) when is_atom(reason), do: {:untyped, reason}
  defp error_report(_reason), do: :opaque

  defp error_code(code) when is_integer(code), do: {:some, code}
  defp error_code(_code), do: :none

  defp constraint_claim(%{constraint_claim: claim}), do: {:some, claim}
  defp constraint_claim(_resolution), do: :none

  defp evidence_options({epoch, dispatched_at_ms}),
    do: [epoch: epoch, dispatched_at_ms: dispatched_at_ms]

  defp evidence_options(nil), do: []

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
    AttemptIdentity.new_runtime(%{
      request_id: ctx.request_id,
      attempt_id:
        "#{RequestContext.execution_nonce(ctx)}:#{RequestContext.candidate_admission_count(ctx)}",
      profile: ctx.routing_profile || ctx.opts.profile,
      subject_token: nil,
      chain_id: ctx.chain_id,
      upstream_instance_id: instance_id,
      transport: channel.transport,
      route_generation: channel.route_generation,
      circuit_scope: :broad,
      circuit_epoch: receipt.epoch,
      execution_safety: RequestContext.execution_safety(ctx),
      classified_by: RequestContext.classified_by(ctx),
      routing_intent: Atom.to_string(ctx.opts.strategy),
      workload_key: origin_workload_key(ctx),
      request_budget_ms: RequestContext.original_timeout_ms(ctx),
      candidate_admission_count: RequestContext.candidate_admission_count(ctx),
      dispatch_count: RequestContext.dispatch_count(ctx)
    })
  end

  # The attempt that answers for the request if it ends now, with its qualified projection.
  defp commit_attempt_context(ctx, channel, outcome, projection) do
    ctx = RequestContext.record_terminal_attempt(ctx, channel, outcome.fact)
    %{ctx | terminal_attempt_projection: projection}
  end

  defp error_details(%{result: {:error, %JError{} = error, _elapsed}}), do: error
  defp error_details(%{result: {:error, %JError{} = error}}), do: error
  defp error_details(_outcome), do: :none

  defp answer_shape({:ok, %Success{result_shape: shape}}), do: {:success, shape}
  defp answer_shape(_decision), do: :other

  defp check_numeric_missing(walk, head_policy) do
    {recovery, walk} = numeric_missing(walk)
    walk({:settled, head_policy, recovery}, walk)
  end

  @doc false
  def numeric_missing(%{attempt: attempt, channel: channel, ctx: ctx} = walk) do
    %{outcome: outcome} = attempt

    head =
      if MissingBlock.candidate?(ctx, outcome),
        do: MissingBlock.capture(ctx, channel, walk.rest)

    ctx = MissingBlock.observe(ctx, channel, outcome, head)
    recovery = recovery_evidence(attempt.decision, ctx, head, channel)
    walk = %{walk | ctx: ctx}

    walk =
      case recovery do
        {:steer, _method} -> %{walk | attempt: Map.put(attempt, :steer_head, head)}
        _other -> walk
      end

    {recovery, walk}
  end

  defp recovery_evidence(
         {:ok, %Success{result_shape: shape}},
         %{null_recovery: nil} = ctx,
         head,
         channel
       )
       when shape in [:null, :empty_array] do
    {height, evidence} = MissingBlock.recovery_evidence(ctx, head, channel)
    {ctx.method, ctx.opts.request_origin, not is_nil(ctx.head_policy), height, evidence}
  end

  defp recovery_evidence(
         {:continue, _},
         %{
           opts: %{request_origin: :client, batch_item?: false},
           head_policy: nil,
           null_recovery: nil
         } = ctx,
         head,
         _channel
       )
       when not is_nil(head),
       do: {:steer, ctx.method}

  defp recovery_evidence(_decision, _ctx, _head, _channel), do: :none

  defp observe_refusal(%{result: {:ok, _result, _latency}}, _ctx), do: :answered

  defp observe_refusal(outcome, ctx) do
    case owner_error(outcome) do
      {%JError{data: %{reason: :upstream_request_budget_exhausted, retry_after_ms: delay}}, _} ->
        {:refused, delay, RequestContext.elapsed_ms(ctx)}

      _ ->
        :other
    end
  end

  # A block hash names a block that already exists. Any other selector counts
  # when its lowest fixed block is below the phase's accepted head.
  def historical_state_read?(%{block_facts: %{resource: resource} = facts} = ctx)
      when resource in [:state, :proofs, :traces] do
    match?(%{block: {:hash, _}}, facts) or
      Lasso.RPC.RequestFacts.before_reference?(ctx.request_facts)
  end

  def historical_state_read?(_ctx), do: false

  defp qualify_response(
         %{fact: %AttemptTerminal.Response{kind: :success}, result: {:ok, result, _io_ms}},
         ctx,
         channel
       ) do
    {disposition, value, ctx} = HeadPolicy.accept(result, ctx, channel.instance_id)
    {{disposition, value}, ctx}
  end

  defp qualify_response(_outcome, ctx, _channel), do: {{:continue, nil}, ctx}

  defp caller_status(caller_guard) do
    if caller_waiting?(caller_guard), do: :waiting, else: :gone
  end

  defp caller_waiting?(caller_guard),
    do: ExecutionScope.caller_alive?(caller_guard) and not RequestOwner.shutdown_requested?()

  @doc false
  def range_translation(%{ctx: %{method: "eth_getLogs"}} = walk, details) do
    case details do
      %{category: category}
      when category not in [
             :local_capacity_rejection,
             :capability_violation,
             :invalid_params,
             :client_error
           ] ->
        :not_range_limit

      _ ->
        translate_range(walk)
    end
  end

  def range_translation(_, _), do: :not_range_limit

  defp translate_range(%{attempt: attempt, channel: channel, ctx: ctx}) do
    {reason, _latency_ms} = owner_error(attempt.outcome)

    LogRangeLimit.translate(ctx.method, reason,
      params: ctx.params,
      context: %{profile: channel.profile, chain_id: ctx.chain_id},
      capabilities: channel.provider_capabilities,
      provider_id: channel.provider_id,
      transport: channel.transport
    )
  end

  defp observe_translation({:capability_refusal, error}),
    do: {:capability_refusal, error_report(error)}

  defp observe_translation({:ok, limit, _range_error}), do: {:range_limit, limit}
  defp observe_translation(:not_range_limit), do: :not_range_limit

  # A send that may not run again ends indeterminate once its attempt may have
  # reached the upstream: a sync send that timed out, or any ambiguous failure of
  # a send classified only by its signed bytes.
  defp follow_attempt(:owner_error, :indeterminate_send, %{attempt: attempt, ctx: ctx}) do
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

  defp follow_attempt(
         :owner_error,
         :method_unavailable,
         %{attempt: attempt, ctx: ctx, guard: caller_guard}
       ),
       do:
         handle_owner_terminal(
           attempt.outcome,
           attempt.channel,
           ctx,
           nil,
           caller_guard
         )

  defp follow_attempt({:held, :head_policy, :as_is}, _verdict, %{attempt: attempt, ctx: ctx}) do
    %{decision: {:error, error}} = attempt
    prepared_error(error, ctx)
  end

  defp follow_attempt(:owner_error, :range_terminal, %{attempt: attempt, ctx: ctx}) do
    {:ok, :local, range_error} = attempt.translation

    handle_owner_terminal(attempt.outcome, attempt.channel, ctx, range_error)
  end

  defp follow_attempt(:owner_error, :terminal, %{attempt: attempt, ctx: ctx}),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx)

  @doc false
  def policy_rejected(%{attempt: attempt, ctx: ctx}) do
    %{outcome: %{fact: fact}, decision: {:retry, error}} = attempt

    {error,
     ctx
     |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
     |> last_attempt_error(attempt.channel, error)}
  end

  @doc false
  def fall_back(:source, %{attempt: %{outcome: outcome, channel: channel}, rest: rest}) do
    {reason, _latency_ms} = owner_error(outcome)
    maybe_exclude_provider_for_method_not_found(rest, channel, reason)
  end

  def fall_back(kind, %{attempt: attempt, ctx: ctx} = walk) do
    {%{outcome: outcome, channel: channel} = attempt, ctx} = fallback_attempt(kind, attempt, ctx)
    {reason, _latency_ms} = owner_error(outcome)

    case pop_candidate(fall_back(:source, %{walk | attempt: attempt}), ctx) do
      {%Channel{} = next_channel, remaining, ctx} ->
        ctx = note_failure(ctx, channel, outcome.fact, reason)
        next(%{walk | ctx: ctx, source: {next_channel, remaining}, passed_over: []})

      {nil, _remaining, ctx} ->
        walk(:fallback_none, %{walk | ctx: ctx, attempt: attempt})
    end
  end

  defp fallback_attempt(
         :capability_refusal,
         %{outcome: outcome, translation: {:capability_refusal, error}} = attempt,
         ctx
       ),
       do: {%{attempt | outcome: %{outcome | result: {:error, error}}}, ctx}

  defp fallback_attempt(
         :range_limit,
         %{translation: {:ok, :upstream, range_error}} = attempt,
         ctx
       ),
       do:
         {attempt,
          %{ctx | log_range_error: LogRangeLimit.keep_advice(ctx.log_range_error, range_error)}}

  defp fallback_attempt(:plain, attempt, ctx), do: {attempt, ctx}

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
    ctx = note_failure(ctx, channel, outcome.fact, reason)
    ctx = record_public_response_attempt(ctx, outcome.fact)
    ctx = RequestContext.set_executed_channel(ctx, channel)

    prepared_error(
      owner_terminal_error(outcome, channel, terminal_error),
      ctx,
      caller_guard
    )
  end

  def record_public_response_attempt(ctx, %AttemptTerminal.Response{} = fact),
    do: %{ctx | public_response_attempt: fact}

  def record_public_response_attempt(ctx, _fact), do: ctx

  def owner_error(%{result: result, fact: fact}),
    do: Attempt.owner_error(result, fact_latency_ms(fact))

  def owner_terminal_error(outcome, channel, supplied \\ nil) do
    unsafe? =
      match?(
        %{recommended_action: :finish_unsafe_indeterminate},
        Map.get(outcome, :projection)
      )

    case Request.owner_terminal(
           not is_nil(supplied),
           unsafe?,
           ExecutionEnding.from_fact(Map.get(outcome, :fact))
         ) do
      :given ->
        supplied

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

  # The machine records the failed attempt; the shell observes it and keeps its error.
  def note_failure(ctx, channel, fact, reason) do
    observe_upstream_capacity(channel, fact, reason)

    if authoritative_not_dispatched?(fact) do
      ctx
    else
      maybe_observe_credential_failure(ctx, channel, reason)

      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> last_attempt_error(channel, reason)
    end
  end

  defp last_attempt_error(ctx, channel, reason),
    do: %{
      ctx
      | last_attempt_error:
          JError.from(reason, provider_id: channel.provider_id, transport: channel.transport)
    }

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

  defp cap_recovery_cursor(%CandidateCursor{deadline_us: cap} = cursor, deadline_us)
       when is_integer(cap),
       do: %{cursor | deadline_us: min(cap, deadline_us)}

  defp cap_recovery_cursor(%CandidateCursor{} = cursor, deadline_us),
    do: %{cursor | deadline_us: deadline_us}

  defp cap_recovery_cursor(cursor, _deadline_us), do: cursor

  defp steer_window(source, _ctx, 0, channels), do: {Enum.reverse(channels), source}

  defp steer_window(%CandidateCursor{} = cursor, ctx, count, channels) do
    case CandidateCursor.next_for_steer(cursor) do
      {:ok, channel, rest} ->
        if RequestContext.attempted_instance?(ctx, channel.instance_id, channel.transport),
          do: steer_window(rest, ctx, count, channels),
          else: steer_window(rest, ctx, count - 1, [channel | channels])

      :unavailable ->
        {Enum.reverse(channels), cursor}
    end
  end

  defp steer_window([channel | rest], ctx, count, channels),
    do: steer_window(rest, ctx, count - 1, [channel | channels])

  defp steer_window([], _ctx, _count, channels), do: {Enum.reverse(channels), []}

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

  defp render_success(result, io_ms, channel, ctx) do
    # Update context with success info
    ctx =
      ctx
      |> RequestContext.add_upstream_latency(io_ms)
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
      attempts: length(RequestContext.attempted_channels(ctx)),
      terminal_reason: RequestContext.terminal_reason(ctx)
    )
  end

  defp block_sync_request?(request_id) when is_binary(request_id),
    do: String.starts_with?(request_id, "block-sync:")

  defp block_sync_request?(_), do: false

  defp selection_exhaustion_reason(%CandidateCursor{} = cursor),
    do: CandidateCursor.exhaustion_reason(cursor)

  defp selection_exhaustion_reason(_candidates), do: :no_eligible_providers

  def prepare_exhaustion(:selection, %{selection: candidates, source: {nil, remaining}, ctx: ctx}),
    do:
      handle_no_channels(
        ctx,
        selection_exhaustion_reason(candidates),
        exhausted_selection(remaining, candidates)
      )

  def prepare_exhaustion(:fallback, %{attempt: attempt, ctx: ctx}),
    do: {last_deadline_as_timeout(ctx, attempt.outcome, attempt.channel), nil}

  def prepare_exhaustion(:candidates, %{ctx: ctx}) do
    log_exhaustion(ctx)
    {ctx, nil}
  end

  def prepare_exhaustion(:dispatch, %{ctx: ctx}), do: {ctx, nil}

  defp handle_no_channels(ctx, reason, candidates) do
    {message, data} =
      reason
      |> ErrorChoice.no_candidates()
      |> no_candidates_message(ctx, fn ->
        min_recovery_time(ctx.opts && ctx.opts.transport, ctx)
      end)

    data =
      Map.merge(data, %{reason: reason, upstream_attempts: RequestContext.dispatch_count(ctx)})

    jerr =
      JError.new(-32_000, message,
        category: :provider_error,
        retriable?: ErrorChoice.no_candidates_retriable?(reason),
        breaker_penalty?: false,
        data: data
      )

    Exhaustion.record(ctx, candidates, reason)

    {ctx, jerr}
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

  defp policy_dispatched_error(
         %{
           routing_capture: capture,
           last_attempt_error: error
         } = ctx
       ) do
    if Request.policy_dispatched_error?(
         match?({:ok, _, %{route: %{}}}, capture),
         RequestContext.execution_safety(ctx),
         match?(%JError{}, error)
       ),
       do: error
  end

  defp policy_dispatched_error(_ctx), do: nil

  defp retirement_inputs(%{last_attempt_error: %JError{}} = ctx) do
    if match?({:ok, _, %{route: %{}}}, ctx.routing_capture), do: :captured, else: :uncaptured
  end

  defp retirement_inputs(_ctx), do: :none

  defp retire_error(%{last_attempt_error: %JError{} = error} = ctx, reason),
    do: %{
      RequestContext.release_lease(ctx, error, reason)
      | last_attempt_error: JError.summary(error)
    }

  defp retire_error(ctx, _reason), do: ctx

  @doc false
  def error_openness(jerr, ctx, caller_guard) do
    guard_state = if caller_guard == :unchecked, do: :unchecked, else: :checked

    {request, openness} =
      case Request.error_openness(guard_state, ctx.ledger || ctx.request, jerr.category) do
        {request, :ask} -> Request.completion_guard(request, completion_guard(ctx, caller_guard))
        decision -> decision
      end

    ctx = if ctx.ledger, do: %{ctx | ledger: request}, else: %{ctx | request: request}
    {ctx, openness}
  end

  defp finalize_error(jerr, ctx, caller_guard) do
    {ctx, openness} = error_openness(jerr, ctx, caller_guard)

    case openness do
      :render ->
        render_selected_error(jerr, ctx)

      {:close, :caller_abandoned} ->
        render_selected_error(
          caller_abandoned_error(),
          %{ctx | public_response_attempt: nil}
        )

      {:close, :deadline_exhausted} ->
        render_selected_error(
          advised_error(ctx, {:bounded, :deadline_exhausted}, nil),
          %{ctx | public_response_attempt: nil}
        )
    end
  end

  defp render_selected_error(jerr, ctx) do
    jerr =
      if Request.deadline_advice?(RequestContext.terminal_reason(ctx), jerr.category),
        do: advised_error(ctx, {:held, :given, :as_is}, jerr),
        else: jerr

    render_runner_error(jerr, ctx)
  end

  @doc false
  def render_held(attempt, retry, ctx, fallback?) do
    {error, ctx} =
      if retry == :not_retriable do
        error =
          if match?(%Lasso.RPC.AttemptTerminal.Deadline{}, attempt.outcome.fact),
            do: attempt.error,
            else: ctx.last_attempt_error || attempt.error

        {error, RequestContext.put_terminal_reason(ctx, :dispatch_budget_exhausted)}
      else
        ctx =
          if fallback?,
            do: RequestContext.put_terminal_reason(ctx, :providers_exhausted),
            else: ctx

        ctx =
          ctx
          |> RequestContext.set_executed_channel(attempt.channel)
          |> record_public_response_attempt(attempt.outcome.fact)

        {attempt.error, ctx}
      end

    render_runner_error(retry_flag(error, retry), ctx)
  end

  @doc false
  def render_runner_error(jerr, ctx) do
    previous = ctx.last_attempt_error

    ctx = %{
      RequestContext.replace_lease(ctx, previous, jerr, :translated_or_replaced)
      | last_attempt_error:
          if(match?(%JError{}, previous), do: JError.summary(previous), else: previous)
    }

    ctx =
      ctx
      |> RequestContext.mark_upstream_end()
      |> RequestContext.record_error(jerr)

    {:error, jerr, ctx}
  end

  defp prepare_caller_abandoned(ctx) do
    prepared_error(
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

  defp completion_guard(ctx, caller_guard) do
    case caller_status(caller_guard) do
      :gone -> :gone
      :waiting -> {:waiting, RequestContext.since_start_us(ctx)}
    end
  end

  def caller_and_deadline(ctx, caller_guard) do
    cond do
      not caller_waiting?(caller_guard) ->
        :caller_abandoned

      System.monotonic_time(:microsecond) >= RequestContext.deadline_us(ctx) ->
        :deadline_exhausted

      true ->
        :ok
    end
  end

  defp caller_guard_options(nil), do: []

  defp caller_guard_options(%ExecutionScope.CallerGuard{} = caller_guard),
    do: [caller_guard: caller_guard]

  defp prepare_bounded_error(ctx, reason) do
    if is_nil(ctx.selected_provider) and is_nil(ctx.selection_start) do
      Exhaustion.log_failure(ctx, [], reason)
    end

    prepared_error(
      advised_error(ctx, {:bounded, reason}, nil),
      RequestContext.put_terminal_reason(ctx, reason)
    )
  end

  defp error_facts(ctx, given) do
    %{
      given: held_category(given),
      head: held_category(head_policy_error(ctx)),
      last: held_category(ctx.last_attempt_error),
      range: held_range(ctx),
      captured?: match?({:ok, _, %{route: %{}}}, ctx.routing_capture),
      terminal_response?: match?(%AttemptTerminal.Response{}, ctx.terminal_attempt_fact)
    }
  end

  defp held_range(%{log_range_error: %JError{category: category}}), do: {:typed, category}
  defp held_range(%{log_range_error: value}) when value not in [nil, false], do: :error
  defp held_range(_ctx), do: :none

  defp head_policy_error(%{head_policy: %{last_error: %JError{} = error}}), do: error
  defp head_policy_error(_ctx), do: nil

  defp held_category(%JError{category: category}), do: {:some, category}
  defp held_category(_error), do: :none

  defp advised_error(ctx, choice, given) do
    facts = %{log_read: RequestContext.log_read?(ctx)}
    render_error(Request.error_advice(facts, held_range(ctx), choice), ctx, given)
  end

  def render_error({:replaced, made, answer}, ctx, given) do
    render_error(made, ctx, given)
    render_error(answer, ctx, given)
  end

  def render_error({:held, :head_policy, retry}, ctx, _given),
    do: retry_flag(head_policy_error(ctx), retry)

  def render_error({:held, :last_attempt, retry}, ctx, _given),
    do: retry_flag(ctx.last_attempt_error, retry)

  def render_error({:held, :log_range, _retry}, ctx, _given), do: ctx.log_range_error
  def render_error({:held, :given, _retry}, _ctx, given), do: given
  def render_error({:bounded, reason}, _ctx, _given), do: bounded_error(reason)

  def render_error(:budget_exhausted, ctx, _given) do
    budget_error(RequestContext.budget_retry_at_ms(ctx) - RequestContext.elapsed_ms(ctx))
  end

  def render_error({:last_attempt_summary, code, _category} = choice, ctx, _given) do
    %{channel: channel} = List.last(RequestContext.attempted_channels(ctx))

    JError.new(option_value(code, -32_000), "Request dispatch budget exhausted",
      provider_id: channel.provider_id,
      transport: channel.transport,
      category: ErrorChoice.local_category(choice),
      retriable?: false
    )
  end

  def render_error({:no_upstream_completed, reason} = choice, ctx, _given) do
    JError.new(-32_000, "No available upstream completed the request within the routing policy",
      category: ErrorChoice.local_category(choice),
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: reason, upstream_attempts: RequestContext.dispatch_count(ctx)}
    )
  end

  @doc false
  def budget_error(remaining_ms) do
    JError.new(-32_005, "Upstream request budget exhausted",
      category: ErrorChoice.local_category(:budget_exhausted),
      retriable?: true,
      breaker_penalty?: false,
      data: %{
        reason: :upstream_request_budget_exhausted,
        retry_after_ms: max(1, remaining_ms)
      }
    )
  end

  def retry_flag(error, :as_is), do: error
  def retry_flag(error, :not_retriable), do: %{error | retriable?: false}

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
        RequestContext.retries(ctx),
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
    {Analysis.selector_class(ctx.method, ctx.block_facts), strategy}
  end

  defp selector_cell(_ctx), do: nil

  defp request_projection_route(%RequestContext{executed_channel: %{} = route}), do: route

  defp request_projection_route(%RequestContext{} = ctx) do
    case RequestContext.last_dispatched_attempt(ctx) do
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
            terminal_attempt_projection: %{
              recommended_action: :finish_unsafe_indeterminate
            }
          },
          ctx
        ),
        cancelled_reason(ctx),
        RequestContext.terminal_reason(ctx) == :caller_abandoned,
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
          RequestContext.dispatch_certainty(ctx)
        )

      :upstream_response ->
        build_upstream_request_terminal(ctx, ctx.public_response_attempt)

      :deadline ->
        RequestTerminal.Deadline.new(
          request_terminal_attrs(ctx),
          RequestContext.dispatch_certainty(ctx)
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
    RequestTerminal.UpstreamResponse.new_runtime(
      attempt,
      request_elapsed_us(ctx),
      RequestContext.candidate_admission_count(ctx),
      RequestContext.dispatch_count(ctx),
      nil
    )
  end

  defp request_terminal_attrs(ctx) do
    [
      request_id: ctx.request_id,
      profile: ctx.routing_profile || ctx.opts.profile,
      subject_token: nil,
      chain_id: ctx.chain_id,
      execution_safety: RequestContext.execution_safety(ctx),
      classified_by: RequestContext.classified_by(ctx),
      routing_intent: Atom.to_string(ctx.opts.strategy),
      workload_key: request_workload_key(ctx),
      elapsed_us: request_elapsed_us(ctx),
      candidate_admission_count: RequestContext.candidate_admission_count(ctx),
      dispatch_count: RequestContext.dispatch_count(ctx),
      observed_at: nil
    ]
  end

  defp request_elapsed_us(ctx) do
    max(System.monotonic_time(:microsecond) - ctx.started_at_us, 0)
  end

  defp final_exhaustion_reason(ctx) do
    case RequestContext.terminal_reason(ctx) do
      reason when reason in [:candidate_budget_exhausted, :dispatch_budget_exhausted] -> reason
      reason when reason in [:admission_unavailable | @admission_causes] -> :admission_unavailable
      _ -> :providers_exhausted
    end
  end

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
        request: Request.release_attempt_inputs(ctx.ledger || ctx.request),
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

  def prepare_request(ctx) do
    PreparedRequest.new(ctx.rpc_request, "lasso-" <> RequestContext.execution_nonce(ctx))
  end

  defp prepare_payload_error(reason, ctx) do
    error =
      JError.new(-32_602, "Invalid JSON-RPC request payload",
        category: :invalid_params,
        retriable?: false,
        data: %{reason: inspect(reason, limit: 4, printable_limit: 256)}
      )

    prepared_error(
      error,
      RequestContext.put_terminal_reason(ctx, :invalid_request)
    )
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
