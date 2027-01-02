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

  alias Lasso.BlockPublication.Admission
  alias Lasso.Config.ChainConfig
  alias Lasso.Core.Request.{ExecutionScope, RequestOwner, TransactionConfirmation}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.{AdmissionReceipt, Snapshot}
  alias Lasso.Core.Support.{ConfiguredValues, CredentialHealth, LogRangeLimit}
  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.Providers.{
    CandidateListing,
    Catalog,
    ChainIdentity,
    ChainSleep,
    InstanceState,
    ProbeCoordinator
  }

  alias Lasso.RPC.{
    AttemptIdentity,
    AttemptProjection,
    AttemptTerminal,
    BoundedIdentifier,
    Channel,
    ExecutionEnding,
    ExecutionProjector,
    HeadPolicy,
    HistoryFrom,
    LogEvidence,
    MissingBlock,
    NullRecovery,
    PreparedRequest,
    ProviderCapacity,
    ProviderKnowledge,
    RequestContext,
    RequestOutcome,
    RequestProjection,
    RequestTerminal,
    RoutingPlan,
    Selection,
    Selection.CandidateCursor,
    Selection.Exhaustion,
    Selection.SiblingLast
  }

  alias Lasso.RPC.ProviderKnowledge.Decision, as: LearningDecision

  alias Lasso.RPC.ProviderKnowledge.ShadowAgreement

  alias Lasso.RPC.Providers.{AdapterFilter, Capabilities}
  alias Lasso.RPC.RequestOptions
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.RoutingEvidence.Workload
  alias LassoCore.{Analysis, Attempt, Budget, Ending, MethodKind, Request}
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
    :provider_capacity,
    :circuit_open
  ]

  require Lasso.RPC.Selection.ReplayProbe, as: ReplayProbe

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
  - `exclude_providers` - Provider IDs the request may not reach, default `[]`. Selection,
    failover and declared refusals skip them, a pin with failover moves on to its peers, and
    a strict pin to one is refused before dispatch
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
    running = if opts.request_origin == :client, do: ChainSleep.begin(opts.profile, chain_id)

    try do
      Lasso.Observability.Tracing.request(chain_id, method, opts, fn ->
        ReplayProbe.request method, opts.strategy do
          execute_owned_request(execution_scope, caller_guard, chain_id, method, params, opts)
        end
      end)
    after
      ChainSleep.done(running)
      ExecutionScope.close(caller_guard)
    end
  end

  defp execute_owned_request(execution_scope, caller_guard, chain_id, method, params, opts) do
    opts =
      if opts.profile_admission,
        do: opts,
        else: %{
          opts
          | profile_admission: Lasso.Config.ConfigStore.profile_admission(opts.profile)
        }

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

    walk
    |> Lasso.RPC.RequestRunner.run()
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

  @doc """
  Readies a request for its walk: the method check, the route capture, the payload, the pin,
  declared refusals and publication admission, each followed by the caller and deadline
  check. Returns the walk to route, or the request's finished result.
  """
  def prepare(%{ctx: ctx, guard: guard} = walk) do
    with false <- MethodKind.disallowed?(ctx.method),
         ctx = capture_routing(ctx),
         {:route, :ok, _} <- {:route, caller_and_deadline(ctx, guard), ctx},
         nonce = "lasso-" <> RequestContext.execution_nonce(ctx),
         {:payload, {:ok, prepared}, _} <-
           {:payload, PreparedRequest.new(ctx.rpc_request, nonce), ctx},
         ctx = RequestContext.set_prepared_request(ctx, prepared),
         {:prepared, :ok, _} <- {:prepared, caller_and_deadline(ctx, guard), ctx},
         :ok <- validate_capture(ctx),
         {:continue, ctx} <- Admission.choose(ctx, guard),
         {:admitted, :ok, _} <- {:admitted, caller_and_deadline(ctx, guard), ctx} do
      {:continue, %{walk | ctx: ctx}}
    else
      true ->
        finish(:refuse_method, walk)

      {:payload, {:error, reason}, ctx} ->
        finish(:refuse_payload, %{walk | ctx: ctx, local: reason})

      {:capture_refused, refusal, ctx} ->
        finish({:capture_refused, refusal}, %{walk | ctx: ctx})

      {:ok, result, ctx} ->
        case caller_and_deadline(ctx, guard) do
          :ok -> finish(:serve_local, %{walk | ctx: ctx, local: result})
          closed -> finish({:stop, closed}, %{walk | ctx: ctx})
        end

      {tag, closed, ctx}
      when tag in [:route, :prepared, :admitted, :error] and
             closed in [:caller_abandoned, :deadline_exhausted] ->
        finish({:stop, closed}, %{walk | ctx: ctx})

      {:error, error, ctx} ->
        finish(:return_local_error, %{walk | ctx: ctx, local: error})
    end
  end

  # Narrow the capture to the providers the classified request may reach.
  defp capture_routing(%{routing_capture: nil} = ctx) do
    capture = Selection.capture(ctx.routing_profile, ctx.chain_id, ctx.opts.profile_admission)
    routed = Selection.route(capture, ctx.method, RequestContext.execution_safety(ctx))
    own(%{ctx | routing_capture: routed}, ctx.opts.captured_channel, capture)
  end

  defp capture_routing(ctx), do: ctx

  defp validate_capture(
         %{routing_capture: {:unavailable, %{catalog_status: :profile_not_found}}} = ctx
       ) do
    error = Lasso.Config.ProfileValidator.unknown_profile(ctx.opts.profile)
    {:capture_refused, {:scope, error}, ctx}
  end

  defp validate_capture(ctx) do
    case provider_override(ctx.opts, ctx) do
      :ok ->
        case declared_refusal(ctx, ctx.opts) do
          :serves -> :ok
          {_refusal, error} -> {:capture_refused, {:declared, error}, ctx}
        end

      :missing ->
        if strict_pin_refused?(ctx) do
          {:capture_refused, {:declared, unsupported_method_error()}, ctx}
        else
          refusal = pin_refusal(ctx.routing_capture, ctx.opts.provider_override)
          {:capture_refused, {:refuse_pin, refusal}, ctx}
        end

      :excluded ->
        {:capture_refused, {:refuse_pin, :excluded}, ctx}
    end
  end

  # A route leaves out a provider whose declarations refuse the method, so its pin is answered
  # as the same refusal it gets with no route.
  defp strict_pin_refused?(%{
         opts: %{provider_override: id, failover_on_override: false},
         routing_capture: {:ok, _snapshot, plan}
       }),
       do: RoutingPlan.refused(plan, id) != nil

  defp strict_pin_refused?(_ctx), do: false

  defp pin_refusal({:ok, _snapshot, %{route: %{mode: :only} = route}}, provider_id),
    do: if(provider_id in route.providers, do: :not_found, else: :outside_route)

  defp pin_refusal({:ok, _snapshot, %{routing: routing}}, provider_id),
    do: if(ChainConfig.Routing.reserved?(routing, provider_id), do: :reserved, else: :not_found)

  defp pin_refusal(_capture, _provider_id), do: :not_found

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

        :excluded ->
          {"Provider '#{provider_id}' is both pinned and excluded",
           Map.put(data, :reason, "provider_excluded")}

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

  defp unsupported_method_error,
    do: %{product_policy_error() | data: %{reason: :unsupported_method}}

  defp provider_override(
         %RequestOptions{captured_channel: channel, request_origin: :system},
         _ctx
       )
       when not is_nil(channel),
       do: :ok

  defp provider_override(%RequestOptions{provider_override: nil}, _ctx), do: :ok

  defp provider_override(%RequestOptions{provider_override: provider_id} = opts, ctx) do
    case Selection.provider(ctx.routing_capture, provider_id) do
      {:ok, _snapshot, _provider, _instance} ->
        if strictly_excluded?(opts), do: :excluded, else: :ok

      {:error, _} ->
        :missing
    end
  end

  defp strictly_excluded?(%RequestOptions{failover_on_override: false} = opts),
    do: opts.provider_override in opts.exclude_providers

  defp strictly_excluded?(_opts), do: false

  @doc "Selects the request's candidates and pops the first; the observation says what it found."
  def select_channels(%{ctx: ctx, guard: caller_guard} = walk) do
    ctx = if ctx.request_start_ms, do: ctx, else: RequestContext.mark_request_start(ctx)

    ctx = RequestContext.mark_selection_start(ctx)
    {source, ctx} = selection_source(ctx)

    {selected, remaining, candidate_labels, ctx} =
      prepare_candidates(source, ctx, caller_guard)

    ctx =
      RequestContext.mark_selection_end(ctx,
        candidates: ctx.candidate_providers ++ candidate_labels,
        selected: selected
      )

    {{:selected, found(selected), caller_and_deadline(ctx, caller_guard)},
     %{walk | ctx: ctx, source: {selected, remaining}, selection: source}}
  end

  defp selection_source(ctx) do
    # Ranked facts belong to the cursor that selected them.
    ctx = %{ctx | request_facts: nil}
    {build_channel_source(ctx.opts).(ctx), ctx}
  end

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
      opts.failover_on_override
    )
    |> channel_source(opts)
  end

  defp channel_source(:captured, %RequestOptions{captured_channel: %Channel{} = channel}),
    do: fn _ctx -> [channel] end

  defp channel_source(:captured, %RequestOptions{captured_channel: {:unavailable, _} = refused}),
    do: fn _ctx -> refused end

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
            step_back:
              if(opts.strategy == :priority and opts.request_origin == :client, do: ctx.method),
            transport: opts.transport || :both,
            exclude: opts.exclude_providers,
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

  defp channel_source({:pinned, :alone}, %RequestOptions{provider_override: id} = opts) do
    fn ctx ->
      with {:ok, _, provider, _} <- Selection.provider(ctx.routing_capture, id),
           true <- strict_pin_serves_history?(provider.history_from, ctx) do
        get_provider_channels(
          id,
          opts.transport,
          RequestContext.deadline_us(ctx),
          ctx.routing_capture
        )
      else
        _ -> []
      end
    end
  end

  defp channel_source(
         {:pinned, :with_failover},
         %RequestOptions{provider_override: provider_id} = opts
       ) do
    fn ctx ->
      {method, params} = HeadPolicy.selection_request(ctx)
      deadline_us = RequestContext.deadline_us(ctx)
      capture = ctx.routing_capture

      selection_opts =
        captured_block_options(ctx) ++
          [
            strategy: opts.strategy,
            transport: :both,
            exclude: [provider_id | opts.exclude_providers],
            request_origin: opts.request_origin,
            limit: @max_channel_candidates,
            attempted_instances:
              Enum.map(Map.keys(RequestContext.attempted_instance_transports(ctx)), &elem(&1, 0)),
            deadline_us: deadline_us,
            params: params
          ]

      case Selection.provider(capture, provider_id) do
        {:ok, _, provider, _} ->
          phase = Selection.capture_phase(capture, method, selection_opts)
          {_transport, _workload, filters, _snapshot} = phase

          primary_channels =
            if provider_id not in opts.exclude_providers and
                 HistoryFrom.serves?(provider.history_from, filters.history) do
              get_provider_channels(provider_id, opts.transport, deadline_us, capture)
            else
              []
            end

          pinned = declared_serving(primary_channels, method)

          case Selection.select_channel_candidates_from_phase(
                 capture,
                 method,
                 selection_opts,
                 phase
               ) do
            %CandidateCursor{} = cursor -> CandidateCursor.pin(cursor, pinned)
            channels -> pinned ++ channels
          end

        {:error, :not_found} ->
          []
      end
    end
  end

  # Owned work borrows its owner's channel while the request's unrouted capture holds. Under a
  # host projection it takes that instance's channel from the capture, the one its dispatch facts
  # come from, and the provider must still name that instance there; the method's route does not
  # matter. An unavailable capture refuses owned work.
  defp own(ctx, nil, _capture), do: ctx
  defp own(ctx, %Channel{}, {:ok, %{projection: nil}, _}), do: ctx

  defp own(ctx, %Channel{} = channel, {:ok, _, _} = capture) do
    rebound = rebind(channel, capture, RequestContext.deadline_us(ctx))
    put_in(ctx.opts.captured_channel, rebound)
  end

  defp own(ctx, %Channel{}, {:unavailable, _} = refused),
    do: put_in(ctx.opts.captured_channel, refused)

  defp rebind(
         %Channel{provider_id: provider_id, instance_id: instance} = channel,
         capture,
         deadline
       ) do
    case Selection.provider(capture, provider_id) do
      {:ok, _, %{instance_id: ^instance}, _} ->
        case Selection.channel(capture, provider_id, channel.transport,
               deadline_us: deadline,
               await_connect: true
             ) do
          {:ok, current} -> current
          {:error, reason} -> {:unavailable, %{catalog_status: reason}}
        end

      _ ->
        {:unavailable, %{catalog_status: :instance_withdrawn}}
    end
  end

  defp strict_pin_serves_history?(declaration, _ctx) when map_size(declaration) == 0, do: true

  defp strict_pin_serves_history?(declaration, %{routing_capture: {:ok, _, plan}} = ctx) do
    {method, params} = HeadPolicy.selection_request(ctx)

    facts =
      case ctx.head_policy do
        nil -> ctx.block_facts
        _ -> Analysis.block_facts(method, params)
      end

    HistoryFrom.serves?(declaration, Selection.history_requirement(plan, facts, method))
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

  defp found(%Channel{}), do: :some
  defp found(nil), do: :none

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

  def effect(:abandon_receipt, walk) do
    abandon_unclaimed(walk.receipt)
    walk
  end

  def effect(:log_identity_rejection, %{channel: channel, ctx: ctx} = walk) do
    Logger.warning("Provider chain identity rejected, skipping",
      instance_id: channel.instance_id,
      request_id: ctx.request_id
    )

    walk
  end

  def effect({:retire_error, reason}, %{ctx: ctx} = walk),
    do: %{walk | ctx: retire_error(ctx, reason)}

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

  def effect(:note_alternate_latency, %{attempt: %{outcome: %{fact: fact}}, ctx: ctx} = walk),
    do: %{walk | ctx: RequestContext.add_upstream_latency(ctx, fact_latency_ms(fact))}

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

  def effect({:commit_attempt, credential}, %{attempt: attempt, channel: channel} = walk) do
    ctx = commit_attempt_context(walk.ctx, channel, attempt.outcome, attempt.projection)
    :ok = observe_credential_success(credential, walk.identity)
    %{walk | ctx: ctx}
  end

  def effect(:retry_passed_over, %{ctx: ctx, passed_over: passed_over} = walk) do
    Logger.warning("Only probe-observed parameter limits refused the remaining channels",
      chain_id: ctx.chain_id,
      method: ctx.method,
      request_id: ctx.request_id,
      candidates: length(passed_over)
    )

    %{walk | source: passed_over, passed_over: []}
  end

  def effect(:demote, %{ctx: ctx, channel: channel, rest: rest} = walk) do
    Lasso.RPC.ProviderKnowledge.AppliedEffects.record_exclusion(channel.profile, %{
      route: {channel.instance_id, channel.transport},
      kind: :method_refusal,
      dimension: Lasso.RPC.BoundedIdentifier.encode(ctx.method)
    })

    %{walk | source: rest ++ [channel]}
  end

  def effect(:log_exhaustion, %{ctx: ctx} = walk) do
    log_exhaustion(ctx)
    walk
  end

  defp prepend(%CandidateCursor{} = cursor, channels),
    do: CandidateCursor.prepend_preview(cursor, channels)

  defp prepend(tail, channels), do: channels ++ tail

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

    case alternate(cursor, ctx, walk.guard, MapSet.new(routes)) do
      {%Channel{} = alternate, _rest, ctx} ->
        :ok = NullRecovery.decision(ctx, :proposed)
        {:ok, %{walk | ctx: ctx, source: {alternate, []}, passed_over: []}}

      {nil, {:capture_refused, {:scope, _} = refusal}, ctx} ->
        {:refused, refusal, %{walk | ctx: ctx}}

      {nil, _rest, ctx} ->
        {:unavailable, %{walk | ctx: ctx}}
    end
  end

  @doc """
  Whether missing-block recovery's own pick from `routes` can't be sent the request now: its one
  half-open trial is taken, it is rate limited, or it doesn't take the request. An instance the
  request already tried is passed over, as recovery passes over it. True too when none of `routes` is
  left. False when that can't be told without opening a channel.
  """
  @spec recovery_blocked?([{String.t(), :http | :ws}], map()) :: boolean()
  def recovery_blocked?(routes, %{rest: %CandidateCursor{} = cursor, ctx: ctx}) do
    others = Enum.reject(cursor.plan.providers, &List.keymember?(routes, &1.instance_id, 0))

    others
    |> Enum.reduce(cursor, &CandidateCursor.exclude_provider(&2, &1.id))
    |> blocked?(routes, ctx)
  end

  def recovery_blocked?(routes, %{rest: rest, ctx: ctx}), do: blocked?(rest, routes, ctx)

  defp blocked?(source, routes, ctx) do
    case peek(source) do
      {:ok, channel, rest} ->
        %{instance_id: instance_id, transport: transport} = channel

        if {instance_id, transport} in routes and
             not RequestContext.attempted_instance?(ctx, instance_id, transport),
           do: not (takes?(channel, ctx) and recovery_admitted?(channel)),
           else: blocked?(rest, routes, ctx)

      none ->
        none == :done
    end
  end

  # A half-open circuit closes only on a request that reports to it, which recovery's does and
  # `light`'s question doesn't. So recovery keeps its turn while the one trial is free, or when Lasso
  # can't tell. Another request may still take the trial first.
  defp recovery_admitted?(%{instance_id: instance_id, transport: transport}) do
    case InstanceState.read_candidate_gate(instance_id, transport) do
      {:closed, false} -> true
      {:half_open, false} -> trial_free?({instance_id, transport})
      _gate -> false
    end
  end

  defp trial_free?(route) do
    case Snapshot.lookup(CircuitBreaker.owner(route)) do
      # A breaker that restarted while open reads as half-open, but gives no trial yet.
      {:ok, %{state: :open}} -> false
      {:ok, circuit} -> circuit.half_open_inflight < circuit.half_open_capacity
      :missing -> true
    end
  end

  defp peek(%CandidateCursor{} = cursor), do: CandidateCursor.next_for_steer(cursor)
  defp peek([channel | rest]), do: {:ok, channel, rest}
  defp peek(_none), do: :done

  @doc """
  The next candidates `keep?` admits that could be sent the request now: those with an open channel,
  or else the first whose HTTP channel opens by `until_us` (monotonic microseconds). A route whose
  circuit isn't closed, or that is rate limited, is left out. None is found once the request's routing
  capture is stale.
  """
  @spec ready_candidates(map(), integer(), (Channel.t() -> boolean())) :: [Channel.t()]
  def ready_candidates(%{rest: rest, ctx: ctx}, until_us, keep?) do
    fits? = &(keep?.(&1) and ready?(&1, ctx))

    with [] <- rest |> upcoming() |> Enum.filter(fits?),
         do: rest |> cap_recovery_cursor(until_us) |> first_opened(fits?)
  end

  defp upcoming(%CandidateCursor{} = cursor) do
    case CandidateCursor.next_cached(cursor) do
      {:ok, channel, rest} -> [channel | upcoming(rest)]
      {_ended, _rest} -> []
    end
  end

  defp upcoming(channels) when is_list(channels), do: channels
  defp upcoming(_unavailable), do: []

  # A provider's channel opens when a request first selects it, so one behind a provider that always
  # answers may never have been opened.
  defp first_opened(%CandidateCursor{} = cursor, fits?) do
    case CandidateCursor.next_opening_http(cursor) do
      {:ok, channel, rest} -> if fits?.(channel), do: [channel], else: first_opened(rest, fits?)
      {_ended, _rest} -> []
    end
  end

  defp first_opened(_no_cursor, _fits?), do: []

  @doc "Whether the providers the request was routed among are still the configured ones."
  @spec capture_current?(RequestContext.t()) :: boolean()
  def capture_current?(%{routing_capture: {:ok, %{publication: publication}, _plan}}),
    do: Catalog.publication() == publication

  def capture_current?(_ctx), do: false

  defp ready?(%{instance_id: instance_id, transport: transport} = channel, ctx) do
    takes?(channel, ctx) and
      InstanceState.read_candidate_gate(instance_id, transport) == {:closed, false}
  end

  defp takes?(%{instance_id: instance_id, transport: transport} = channel, ctx) do
    %{"method" => method, "params" => params} = ctx.rpc_request

    not RequestContext.attempted_instance?(ctx, instance_id, transport) and
      not learned_method_refused?(ctx, channel) and
      AdapterFilter.validate_params(channel, method, params) == :ok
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

  @doc """
  Sends the activated attempt and reports its outcome to the breaker, projections and
  knowledge. An attempt whose projected breaker effect is a failure and that timed out or
  ran into its deadline asks for a probe.
  """
  def send_candidate(
        %{channel: channel, ctx: ctx, attempt: {timeout_ms, knowledge_dispatch}} = walk
      ) do
    outcome = run_owned_attempt(channel, ctx, walk, timeout_ms)
    {:attempted, observed} = observe_attempt(outcome, channel, ctx)
    observed = breaker_neutral(observed, outcome.fact, ctx)
    attempt = new_attempt(outcome, channel, knowledge_dispatch)

    timed_out? = observed.timed_out or match?(Ending.deadline(), observed.ending)
    probe = if observed.breaker_effect == :failure and timed_out?, do: :probe, else: :no_probe

    {decision, ctx} = qualify_response(outcome, ctx, channel)
    qualification = Request.qualification(elem(decision, 0))

    projection =
      outcome.projection
      |> ExecutionProjector.qualify(qualification)
      |> breaker_neutral(outcome.fact, ctx)

    origin = ctx.opts.request_origin
    _ = CircuitBreaker.report_canonical(walk.receipt, outcome.fact, projection, origin)
    :ok = request_probe(probe, channel)

    projected =
      AttemptProjection.new(
        outcome.fact,
        channel.provider_id,
        ctx.method,
        routing_qualification(qualification, ctx),
        Integer.floor_div(ctx.start_time, 1_000)
      )

    dispatcher = Lasso.ExecutionProjectionDispatcher

    _projection_result =
      if timed_out? and short_wait?(ctx),
        do: AttemptProjection.enqueue_diagnostic(projected, dispatcher),
        else: AttemptProjection.process(projected, dispatcher, channel.instance_id)

    options =
      evidence_options(attempt.knowledge_dispatch) ++
        transaction_evidence_options(channel, ctx, outcome)

    marked = SiblingLast.mark(ctx, outcome, channel, options)

    if not cut_short?(outcome.fact, ctx),
      do: ProviderKnowledge.record_attempt(channel, ctx, outcome.fact, qualification, options)

    ctx = ShadowAgreement.observe(ctx, channel, outcome, qualification, options)

    ctx = %{
      ctx
      | attempt_observation:
          LearningDecision.observe(ctx.attempt_observation, outcome.fact, qualification)
    }

    {disposition, rejection} = disposition(decision)

    {observed,
     %{
       disposition: disposition,
       rejection: rejection,
       refused_vendor_groups: RequestContext.refused_vendor_groups(marked),
       historical: false,
       details: error_details(outcome),
       answer: answer_shape(decision),
       refusal: observe_refusal(outcome, ctx)
     }, %{walk | ctx: ctx, attempt: %{attempt | decision: decision, projection: projection}}}
  end

  defp routing_qualification(:accepted, %{opts: %{short_deadline?: true}}), do: :short_deadline
  defp routing_qualification(qualification, _ctx), do: qualification

  @doc "Whether an attempt timed out under a shortened deadline, which says nothing about the upstream."
  def cut_short?(%AttemptTerminal.Deadline{}, %{opts: %{short_deadline?: true}}), do: true

  def cut_short?(
        %AttemptTerminal.TransportFailure{reason: :timeout},
        %{opts: %{short_deadline?: true}}
      ),
      do: true

  def cut_short?(_fact, _ctx), do: false

  # A log evidence read checks another request's answer. Its outcome says nothing the breaker
  # should act on, so it neither opens nor closes the route's breaker and asks for no probe. Nor
  # does a timeout that a shortened deadline caused: a half-open trial it held is freed for the
  # next request, with the circuit's reason and rank as they were.
  defp breaker_neutral(%{breaker_effect: _} = effect, fact, ctx) do
    if ctx.opts.observation_activity == :log_evidence or cut_short?(fact, ctx),
      do: %{effect | breaker_effect: :none},
      else: effect
  end

  # A client's request asks a second provider only within the short wait of `verify_logs: light`.
  # When that ends the attempt, the route's record isn't told: the provider may just need longer.
  defp short_wait?(%{opts: opts}),
    do: opts.observation_activity == :log_evidence and opts.request_origin == :client

  @doc "Admits the walk's channel: its parameters, then its breaker."
  def admit(%{ctx: ctx, channel: channel} = walk, bypass?) do
    %{"method" => method, "params" => params} = ctx.rpc_request

    case AdapterFilter.validate_params(channel, method, params) do
      :ok ->
        admit_breaker(walk)

      {:error, reason} ->
        kind = params_rejection(reason)

        if bypass? and kind == :observed do
          admit_breaker(walk)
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

  defp admit_breaker(%{channel: %Channel{instance_id: instance_id} = channel, ctx: ctx} = walk)
       when is_binary(instance_id) do
    case admit_circuit(breaker_id(channel), ctx) do
      {:ok, receipt} ->
        {:ok, %{walk | receipt: receipt}}

      {:error, reason} ->
        report_breaker_rejection(channel, ctx, reason)
        {:error, reason}
    end
  end

  defp admit_breaker(%{channel: channel, ctx: ctx}) do
    Logger.error("Channel has no stable upstream instance identity",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )

    {:error, :unidentified}
  end

  # A log evidence read reports as neutral, so it cannot settle a half-open circuit; that trial
  # stays free for a request that can.
  defp admit_circuit(id, %{opts: %{observation_activity: :log_evidence}} = ctx),
    do: CircuitBreaker.admit_closed(id, RequestContext.deadline_us(ctx))

  defp admit_circuit(id, ctx), do: CircuitBreaker.admit(id, RequestContext.deadline_us(ctx))

  defp breaker_id(%Channel{transport: :ws, raw_channel: %{socket_id: socket_id}}),
    do: {socket_id, :ws}

  defp breaker_id(%Channel{instance_id: instance_id, transport: transport}),
    do: CircuitBreaker.owner({instance_id, transport})

  @doc "The admitted channel's dispatch inputs, once its chain identity holds."
  def reservation(%{channel: channel, ctx: ctx, rest: rest}) do
    with :ok <- check_chain_identity(channel, ctx) do
      {:ok, {channel.instance_id, channel.transport}, RequestContext.since_start_us(ctx),
       fallback_availability(rest, ctx, channel)}
    end
  end

  @doc false
  def dispatch_capacity(nil, _walk), do: {:ok, nil}

  def dispatch_capacity(adapter, %{channel: channel, ctx: ctx}) do
    ProviderCapacity.acquire(adapter, :dispatch, fn ->
      %{
        target: {:instance, channel.instance_id, channel.transport},
        provider_id: channel.provider_id,
        profile: channel.profile,
        actor_scope: ctx.actor_scope,
        account_id: ctx.account_id,
        chain_id: ctx.chain_id,
        origin: ctx.opts.request_origin,
        deadline_us: RequestContext.deadline_us(ctx),
        count: 1,
        projection: Selection.projection(ctx.routing_capture)
      }
    end)
  end

  @doc """
  Completes the request with its answer: the attempt that succeeded, a local answer, an
  unselected walk's observation, a held attempt's error or an error the runner chose.
  """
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
    ReplayProbe.note({:success, ReplayProbe.route(channel), io_ms})
    log_slow_request_if_needed(io_ms, ctx.method, channel, ctx)
    complete({:served, result, channel, render_success(result, io_ms, channel, ctx)})
  end

  # Every upstream answer the request serves ends here, whichever attempt it came from.
  defp complete({:served, result, channel, ctx}) do
    :ok = LogEvidence.check_after(ctx, result, channel)
    {:ok, result, ctx}
  end

  defp complete({:ok, _, _} = result), do: result
  defp complete({:error, _, _} = result), do: result

  defp prepared_error(error, ctx, guard \\ :unchecked), do: {:error, error, ctx, guard}

  defp prepare_answer({:selected, _, :caller_abandoned}, walk),
    do: prepare_answer({:stop, :caller_abandoned}, walk)

  defp prepare_answer({:selected, picked, :deadline_exhausted}, walk),
    do: prepare_answer({:selection_bounded, picked}, walk)

  defp prepare_answer(
         {:selected, :none, :ok},
         %{source: {nil, {:capture_refused, refusal}}} = walk
       ),
       do: prepare_answer({:capture_refused, refusal}, walk)

  defp prepare_answer({:selected, :none, :ok}, walk) do
    %{selection: original, source: {nil, remaining}, ctx: ctx} = walk
    selection = exhausted_selection(remaining, original)
    {ctx, error} = handle_no_channels(ctx, selection_exhaustion_reason(selection), selection)
    prepared_error(error, RequestContext.put_terminal_reason(ctx, :no_candidates))
  end

  defp prepare_answer({:capture_refused, {:scope, error}}, walk),
    do: prepare_answer(:return_local_error, %{walk | local: error})

  defp prepare_answer({:capture_refused, {:declared, error}}, %{ctx: ctx} = walk) do
    ctx = RequestContext.put_terminal_reason(ctx, :no_candidates)
    prepare_answer(:return_local_error, %{walk | ctx: ctx, local: error})
  end

  defp prepare_answer({:capture_refused, {:refuse_pin, _} = refusal}, walk),
    do: prepare_answer(refusal, walk)

  defp prepare_answer({:render, %JError{} = error}, %{ctx: ctx}),
    do: render_runner_error(error, ctx)

  defp prepare_answer({:render, choice}, %{ctx: ctx}),
    do: render_runner_error(render_error(choice, ctx, nil), ctx)

  defp prepare_answer({:held, attempt, retry, fallback?}, %{ctx: ctx}) do
    {error, ctx} =
      if retry == :not_retriable do
        {ctx.last_attempt_error || attempt.error,
         RequestContext.put_terminal_reason(ctx, :dispatch_budget_exhausted)}
      else
        ctx =
          if fallback?,
            do: RequestContext.put_terminal_reason(ctx, :providers_exhausted),
            else: ctx

        ctx =
          ctx
          |> RequestContext.set_executed_channel(attempt.channel)
          |> RequestContext.record_public_response_attempt(attempt.outcome.fact)

        {attempt.error, ctx}
      end

    render_runner_error(retry_flag(error, retry), ctx)
  end

  defp prepare_answer({:return_local_error, retry}, %{ctx: ctx, local: error}),
    do: prepared_error(retry_flag(error, retry), ctx)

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

  defp prepare_answer(:serve_original, %{ctx: %{null_recovery: original} = ctx}) do
    %{original: %Success{} = response, original_channel: channel, original_fact: fact} = original

    ctx =
      %{ctx | null_recovery: nil}
      |> RequestContext.set_executed_channel(channel)
      |> Map.put(:effective_profile, channel.profile)
      |> RequestContext.mark_upstream_end()
      |> Map.put(:public_response_attempt, fact)
      |> RequestContext.record_success(response)

    {:served, response, channel, ctx}
  end

  defp prepare_answer(:alternate_replaced, %{ctx: ctx} = walk) do
    :ok = NullRecovery.decision(ctx, :replaced)
    walk
  end

  defp prepare_answer({:stop, :caller_abandoned}, %{ctx: ctx}),
    do: prepare_caller_abandoned(ctx)

  defp prepare_answer({:stop, reason}, %{ctx: ctx}),
    do: prepare_bounded_error(ctx, reason)

  defp exhausted_selection(%CandidateCursor{} = cursor, _original), do: cursor
  defp exhausted_selection({:unavailable, _} = source, _original), do: source
  defp exhausted_selection(_remaining, original), do: original

  defp log_selection_deadline(:none, {:error, _, %{selected_provider: nil}}, ctx, source),
    do: Exhaustion.log_failure(ctx, source, :deadline_exhausted)

  defp log_selection_deadline(_picked, _result, _ctx, _source), do: :ok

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

  defp prepare_candidates(channels, ctx, guard) when is_list(channels) do
    channels = deduplicate_attempted_instances(channels, ctx)
    {selected, remaining, ctx, _held} = next_candidate(channels, ctx, guard, [])
    labels = Enum.map(channels, &"#{&1.provider_id}:#{&1.transport}")
    {selected, remaining, labels, ctx}
  end

  defp prepare_candidates(%CandidateCursor{} = cursor, ctx, guard) do
    cursor = order_siblings(cursor, ctx)
    {selected, remaining, ctx, _held} = next_candidate(cursor, ctx, guard, [])

    labels =
      case {cursor.candidate_labels, selected} do
        {[_ | _] = candidate_labels, _selected} -> candidate_labels
        {[], %Channel{} = channel} -> ["#{channel.provider_id}:#{channel.transport}"]
        {[], nil} -> []
      end

    {selected, remaining, labels, ctx}
  end

  defp prepare_candidates({:unavailable, _} = source, ctx, _guard),
    do: {nil, source, [], ctx}

  @doc "Pops the next candidate and retains any admissions held for last resort."
  def take_candidate({channel, rest}, ctx, _guard, held),
    do: {channel, rest, track_materialized_candidate(ctx, channel), held}

  def take_candidate(source, ctx, guard, held) do
    case next_candidate(source, ctx, guard, held) do
      {%Channel{} = channel, rest, ctx, held} when not is_list(source) ->
        {channel, rest, track_materialized_candidate(ctx, channel), held}

      result ->
        result
    end
  end

  defp next_candidate([%Channel{} = channel | rest], ctx, _guard, held),
    do: {channel, rest, ctx, held}

  defp next_candidate(%CandidateCursor{} = cursor, ctx, guard, held) do
    pop_cursor(cursor, ctx, guard, held, :recapture)
  end

  defp next_candidate(source, ctx, _guard, held), do: {nil, source, ctx, held}

  defp pop_cursor(cursor, ctx, guard, held, on_stale) do
    {cursor, ctx} = capture_cursor_decisions(cursor, ctx)

    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, remaining} ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)

        if RequestContext.attempted_instance?(ctx, channel.instance_id, channel.transport) do
          pop_cursor(remaining, ctx, guard, held, on_stale)
        else
          {channel, remaining, ctx, held}
        end

      {:done, remaining} ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)
        {nil, remaining, ctx, held}

      {:stale, previous} when on_stale == :recapture ->
        recapture_candidate(previous, ctx, guard, held)

      {:stale, remaining} ->
        {nil, remaining, ctx, held}
    end
  end

  defp recapture_candidate(previous, ctx, guard, held) do
    case caller_and_deadline(ctx, guard) do
      :ok ->
        ctx = capture_routing(%{ctx | routing_capture: nil})

        case validate_capture(ctx) do
          :ok ->
            {source, ctx} = selection_source(ctx)
            pop_refreshed(source, ctx, guard, held, previous.excluded_provider_ids)

          {:capture_refused, {:scope, _} = refusal, ctx} ->
            {nil, {:capture_refused, refusal}, ctx, []}

          {:capture_refused, refusal, ctx} ->
            if RequestContext.dispatch_count(ctx) == 0,
              do: {nil, {:capture_refused, refusal}, ctx, []},
              else: {nil, [], ctx, []}
        end

      # Too late to look for a provider: a read that was sent answers as fallback does with none
      # left, usually with its last attempt's error.
      closed ->
        if closed == :deadline_exhausted and RequestContext.dispatch_count(ctx) > 0 and
             RequestContext.execution_safety(ctx) == :replay_safe,
           do: {nil, [], ctx, []},
           else: {nil, {:capture_closed, closed}, ctx, []}
    end
  end

  defp pop_refreshed(%CandidateCursor{} = cursor, ctx, guard, held, excluded) do
    cursor =
      excluded
      |> Enum.reduce(cursor, &CandidateCursor.exclude_provider(&2, &1))
      |> CandidateCursor.exclude_dispatched_routes(RequestContext.dispatched_provider_routes(ctx))

    {cursor, held} = CandidateCursor.retain_passed_over(cursor, held)
    cursor = order_siblings(cursor, ctx)
    pop_cursor(cursor, ctx, guard, held, :exhaust)
  end

  defp pop_refreshed(source, ctx, guard, _held, excluded) when is_list(source) do
    dispatched = RequestContext.dispatched_provider_routes(ctx)

    source =
      source
      |> Enum.reject(fn channel ->
        MapSet.member?(excluded, channel.provider_id) or
          MapSet.member?(
            dispatched,
            {BoundedIdentifier.encode(channel.provider_id), channel.transport}
          )
      end)
      |> deduplicate_attempted_instances(ctx)

    next_candidate(source, ctx, guard, [])
  end

  defp pop_refreshed({:unavailable, _} = source, ctx, _guard, _held, _excluded),
    do: {nil, source, ctx, []}

  # Each selection phase records the facts and head reference it used, so every
  # dispatch from that phase, including a delayed retry, evaluates the same
  # reference. A head-policy acquisition selects and dispatches a rewritten head
  # request rather than the client's selector, so it records no client facts.
  defp capture_cursor_decisions(
         %CandidateCursor{learning_decision: decision, shadow_proposals: []} = cursor,
         ctx
       )
       when decision in [nil, []],
       do: {cursor, capture_request_facts(ctx, cursor)}

  defp capture_cursor_decisions(cursor, ctx) do
    {decisions, cursor} = CandidateCursor.take_learning_decisions(cursor)
    {proposals, cursor} = CandidateCursor.take_shadow_proposals(cursor)

    ctx =
      ctx
      |> ShadowAgreement.prepare(%{shadow_proposals: proposals})
      |> capture_request_facts(cursor)

    {cursor,
     %{ctx | learning_decision: retain_learning_decision(ctx.learning_decision, decisions)}}
  end

  defp capture_request_facts(%{head_policy: nil} = ctx, cursor) do
    facts = CandidateCursor.request_facts(cursor)
    if ctx.request_facts == facts, do: ctx, else: %{ctx | request_facts: facts}
  end

  defp capture_request_facts(ctx, _cursor), do: ctx

  @doc "Lists the channel among the providers the request considered."
  @spec track_materialized_candidate(RequestContext.t(), Channel.t()) :: RequestContext.t()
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
  defp declared_refusal(%{rpc_request: %{"method" => method, "params" => params}} = ctx, opts),
    do: declared_refusal_for_params(ctx, opts, method, params)

  defp declared_refusal(_ctx, _opts), do: :serves

  defp declared_refusal_for_params(ctx, opts, method, params) do
    case declared_refusal_providers(ctx, opts) do
      [] ->
        if route_refused?(ctx), do: unsupported_method(), else: :serves

      providers ->
        declared_refusal(
          providers,
          method,
          params,
          declared_history(providers, ctx, method),
          &provider_ctx(ctx, opts, &1)
        )
    end
  end

  @doc """
  The answer the providers' declarations give a request before any send: `:serves` when one
  provider declares it supports the method, serves the history and accepts the parameters, or
  the refusal Lasso returns without an upstream attempt. `history` is the request's
  `Lasso.RPC.HistoryFrom` requirement, and `provider_ctx` builds each provider's parameter
  validation context.
  """
  @spec declared_refusal([map()], String.t(), term(), tuple() | nil, (map() -> map())) ::
          :serves | {:unsupported_method, JError.t()} | {:declared_limit, JError.t()}
  def declared_refusal(providers, method, params, history, provider_ctx) do
    providers
    |> Enum.reduce_while([], fn provider, limits ->
      cond do
        Capabilities.supports_method?(method, provider.capabilities) != :ok ->
          {:cont, limits}

        not HistoryFrom.serves?(provider.history_from, history) ->
          {:cont, [{:history_from, 0} | limits]}

        true ->
          case Capabilities.validate_params(
                 method,
                 params,
                 provider.capabilities,
                 provider_ctx.(provider)
               ) do
            :ok -> {:halt, :serves}
            {:error, limit} -> {:cont, [limit | limits]}
          end
      end
    end)
    |> case do
      :serves ->
        :serves

      [] ->
        unsupported_method()

      limits ->
        {:declared_limit,
         limits
         |> Enum.max_by(fn {kind, value} -> {kind != :history_from, value} end)
         |> declared_limit_error(method)}
    end
  end

  defp unsupported_method, do: {:unsupported_method, unsupported_method_error()}

  # Lasso's own reads over a captured channel don't depend on the method's route.
  defp route_refused?(%{opts: %{captured_channel: nil}, routing_capture: {:ok, _, plan}}),
    do: RoutingPlan.route_refused?(plan)

  defp route_refused?(_ctx), do: false

  defp declared_history(providers, %{routing_capture: {:ok, _, plan}, block_facts: facts}, method)
       when not is_nil(facts) do
    if Enum.any?(providers, &(map_size(&1.history_from) > 0)) do
      Selection.history_requirement(plan, facts, method)
    end
  end

  defp declared_history(_providers, _ctx, _method), do: nil

  defp declared_refusal_providers(ctx, %{provider_override: id, failover_on_override: false})
       when is_binary(id),
       do: ctx.routing_capture |> Selection.providers() |> Enum.filter(&(&1.id == id))

  defp declared_refusal_providers(ctx, opts),
    do:
      ctx.routing_capture
      |> Selection.providers()
      |> Enum.reject(&(&1.id in opts.exclude_providers))

  defp provider_ctx(ctx, opts, provider),
    do: %{provider_id: provider.id, profile: opts.profile, chain_id: ctx.chain_id}

  defp declared_limit_error({:max_block_range, cap}, _method),
    do: LogRangeLimit.declared_refusal(cap)

  defp declared_limit_error({:history_from, _}, method) do
    JError.new(
      -32_000,
      "No eligible upstream for #{method}: the requested block is older than the history served by the remaining providers.",
      category: :provider_error,
      retriable?: false,
      breaker_penalty?: false,
      data: %{reason: :archive_required, upstream_attempts: 0}
    )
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

  defp fallback_availability(rest, ctx, channel) do
    if fallback_channel_available?(rest, ctx, channel),
      do: :fallback_available,
      else: :no_fallback
  end

  defp fallback_channel_available?(%CandidateCursor{} = cursor, ctx, channel),
    do: CandidateCursor.pending?(cursor, ctx.rpc_request["params"], channel)

  defp fallback_channel_available?([], _ctx, _channel), do: false

  # Without an override a learned-refused channel is only a last resort, so it
  # reserves no time.
  defp fallback_channel_available?(candidates, %{opts: %{provider_override: nil}} = ctx, _),
    do: Enum.any?(candidates, &(not learned_method_refused?(ctx, &1)))

  defp fallback_channel_available?(_candidates, _ctx, _channel), do: true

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

  defp request_probe(:probe, %Channel{transport: :ws} = channel),
    do: ProbeCoordinator.probe_ws_soon(channel.chain_id, channel.instance_id)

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
    fn ->
      Lasso.Fleet.SendDrain.request(channel, fn ->
        Channel.request(channel, prepared_request, timeout_ms)
      end)
    end
  end

  defp build_transport_task(
         %Channel{} = channel,
         prepared_request,
         timeout_ms,
         %{request_origin: :system, observation_activity: activity}
       )
       when activity in [:head, :diagnostic_head, :diagnostic_identity, :revalidation] do
    fn ->
      Lasso.Fleet.SendDrain.request(channel, fn ->
        Channel.request(channel, prepared_request, timeout_ms, observation_activity: activity)
      end)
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

    %{
      ctx
      | terminal_attempt_projection: projection,
        terminal_attempt_refusal: local_refusal(error_details(outcome))
    }
  end

  defp local_refusal(%JError{category: :local_capacity_rejection, data: %{reason: reason}})
       when is_atom(reason),
       do: reason

  defp local_refusal(_error), do: nil

  defp error_details(%{result: {:error, %JError{} = error, _elapsed}}), do: error
  defp error_details(%{result: {:error, %JError{} = error}}), do: error
  defp error_details(_outcome), do: :none

  defp answer_shape({:ok, %Success{result_shape: shape}}), do: {:success, shape}
  defp answer_shape(_decision), do: :other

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

  # Reads of history a full node may prune: state, proofs, traces and logs. A block
  # hash names a block that already exists; any other selector is judged by its
  # lowest fixed block.
  def prunable_history_read?(%{block_facts: %{resource: resource} = facts} = ctx, exact?)
      when resource in [:state, :proofs, :traces, :logs] do
    match?(%{block: {:hash, _}}, facts) or
      Lasso.RPC.RequestFacts.history_block?(ctx.request_facts, exact?)
  end

  def prunable_history_read?(_ctx, _exact?), do: false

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

  @doc """
  The error a failed attempt answers with: indeterminate for a send that may have gone out,
  a log range translation for `eth_getLogs`, otherwise the owner's terminal error.
  """
  def translate_failure(%{attempt: %{outcome: outcome}, channel: channel}, true, _details) do
    {:indeterminate_send,
     TransactionConfirmation.indeterminate_dispatch_error(
       channel.provider_id,
       case owner_error(outcome) do
         {%JError{} = upstream, _} -> %{upstream_message: JError.summary(upstream).message}
         _ -> nil
       end
     )}
  end

  def translate_failure(
        %{attempt: %{outcome: outcome}, channel: channel, ctx: ctx},
        false,
        details
      ) do
    with "eth_getLogs" <- ctx.method,
         false <-
           match?(
             %{category: category}
             when category not in [
                    :local_capacity_rejection,
                    :capability_violation,
                    :invalid_params,
                    :client_error
                  ],
             details
           ),
         {reason, _latency_ms} = owner_error(outcome),
         translation when translation != :not_range_limit <-
           LogRangeLimit.translate(ctx.method, reason,
             params: ctx.params,
             context: %{profile: channel.profile, chain_id: ctx.chain_id},
             provider_id: channel.provider_id,
             transport: channel.transport,
             request_origin: ctx.opts.request_origin
           ) do
      translation
    else
      _ -> {:not_range_limit, owner_terminal_error(outcome, channel)}
    end
  end

  @doc "The candidates a failed attempt leaves, without its provider after a method rejection."
  def fallback_source(%{attempt: %{outcome: outcome, channel: channel}, rest: rest}) do
    {reason, _latency_ms} = owner_error(outcome)
    maybe_exclude_provider_for_method_not_found(rest, channel, reason)
  end

  @doc "The candidates a history refusal leaves: none of its provider's, so a read asks it once."
  def history_fallback_source(%{attempt: %{channel: channel}, rest: rest}),
    do: exclude_provider(rest, channel)

  defp owner_error(%{result: result, fact: fact}),
    do: Attempt.owner_error(result, fact_latency_ms(fact))

  defp owner_terminal_error(outcome, channel) do
    unsafe? =
      match?(
        %{recommended_action: :finish_unsafe_indeterminate},
        Map.get(outcome, :projection)
      )

    case Request.owner_terminal(unsafe?, ExecutionEnding.from_fact(Map.get(outcome, :fact))) do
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

  @doc "Records a failed attempt's latency, capacity and credential evidence and its error."
  def note_failure(ctx, %{channel: channel, outcome: %{fact: fact} = outcome} = attempt) do
    {reason, _latency_ms} = owner_error(outcome)
    observe_upstream_capacity(channel, fact, reason)

    if authoritative_not_dispatched?(fact) do
      ctx
    else
      maybe_observe_credential_failure(ctx, channel, reason)

      %{
        RequestContext.add_upstream_latency(ctx, fact_latency_ms(fact))
        | last_attempt_error: failure_error(attempt, reason)
      }
    end
  end

  # An attempt cut off at its deadline answers with its translated timeout, not the owner's
  # expiry reason.
  defp failure_error(%{outcome: %{fact: %AttemptTerminal.Deadline{}}, error: error}, _),
    do: error

  defp failure_error(%{channel: channel}, reason),
    do: JError.from(reason, provider_id: channel.provider_id, transport: channel.transport)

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

      _none ->
        {Enum.reverse(channels), cursor}
    end
  end

  defp steer_window([channel | rest], ctx, count, channels),
    do: steer_window(rest, ctx, count - 1, [channel | channels])

  defp steer_window([], _ctx, _count, channels), do: {Enum.reverse(channels), []}

  defp alternate(cursor, ctx, guard, routes) do
    case next_candidate(cursor, ctx, guard, []) do
      {%Channel{} = channel, rest, ctx, _held} ->
        if MapSet.member?(routes, {channel.instance_id, channel.transport}),
          do: {channel, rest, ctx},
          else: alternate(rest, ctx, guard, routes)

      {nil, rest, ctx, _held} ->
        {nil, rest, ctx}
    end
  end

  defp render_success(result, io_ms, channel, ctx) do
    # Update context with success info
    ctx
    |> RequestContext.add_upstream_latency(io_ms)
    |> RequestContext.set_executed_channel(channel)
    |> RequestContext.mark_upstream_end()
    |> RequestContext.record_success(result)
    |> Map.put(:public_response_attempt, ctx.terminal_attempt_fact)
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
      {"No eligible upstream for #{ctx.method}: the requested block is older than the history served by the remaining providers on the requested transport.",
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
      case Request.error_openness(guard_state, ctx.request, jerr.category) do
        {request, :ask} -> Request.completion_guard(request, completion_guard(ctx, caller_guard))
        decision -> decision
      end

    ctx = %{ctx | request: request}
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

  defp render_runner_error(jerr, ctx) do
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

  defp held_range(%{log_range_error: %JError{category: category}}), do: {:typed, category}
  defp held_range(%{log_range_error: value}) when value not in [nil, false], do: :error
  defp held_range(_ctx), do: :none

  defp head_policy_error(%{head_policy: %{last_error: %JError{} = error}}), do: error
  defp head_policy_error(_ctx), do: nil

  defp advised_error(ctx, choice, given) do
    facts = %{log_read: RequestContext.log_read?(ctx)}
    render_error(Request.error_advice(facts, held_range(ctx), choice), ctx, given)
  end

  defp render_error({:replaced, made, answer}, ctx, given) do
    render_error(made, ctx, given)
    render_error(answer, ctx, given)
  end

  defp render_error({:held, :head_policy, retry}, ctx, _given),
    do: retry_flag(head_policy_error(ctx), retry)

  defp render_error({:held, :log_range, _retry}, ctx, _given), do: ctx.log_range_error
  defp render_error({:held, :given, _retry}, _ctx, given), do: given

  # The client's own timeout ends in the same error whether or not an attempt was running.
  defp render_error({:bounded, :deadline_exhausted}, %{opts: %{client_deadline?: true}}, _given) do
    JError.new(-32_007, "Request timeout",
      category: :timeout,
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: :deadline_exhausted}
    )
  end

  defp render_error({:bounded, reason}, _ctx, _given), do: bounded_error(reason)

  defp render_error(:budget_exhausted, ctx, _given) do
    budget_error(RequestContext.budget_retry_at_ms(ctx) - RequestContext.elapsed_ms(ctx))
  end

  defp render_error({:last_attempt_summary, code, _category} = choice, ctx, _given) do
    %{channel: channel} = List.last(RequestContext.attempted_channels(ctx))

    JError.new(option_value(code, -32_000), "Request dispatch budget exhausted",
      provider_id: channel.provider_id,
      transport: channel.transport,
      category: ErrorChoice.local_category(choice),
      retriable?: false
    )
  end

  defp render_error({:no_upstream_completed, reason} = choice, ctx, _given) do
    JError.new(-32_000, "No available upstream completed the request within the routing policy",
      category: ErrorChoice.local_category(choice),
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: reason, upstream_attempts: RequestContext.dispatch_count(ctx)}
    )
  end

  defp render_error({:budget_retry_in, remaining_ms}, _ctx, _given),
    do: budget_error(remaining_ms)

  defp budget_error(remaining_ms) do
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
    {ctx, replaced_attempt?} = clear_synthesized_provenance(value, ctx)
    :ok = MissingBlock.finish(status, value, ctx)
    :ok = ShadowAgreement.record(ctx)
    {request_terminal, terminal} = decide_request_terminal(status, value, ctx, replaced_attempt?)
    reply = configured_reply(value, ctx)

    ctx = %{
      ctx
      | learning_decision:
          LearningDecision.attach(
            ctx.learning_decision,
            ctx.attempt_observation
          )
    }

    diagnostic = %{
      ingress_transport: ctx.opts.ingress_transport,
      requested_profile: ctx.requested_profile,
      service_profile: ctx.service_profile,
      effective_profile: ctx.effective_profile,
      fallback_depth: ctx.fallback_depth,
      fallback_reason: ctx.fallback_reason,
      learning_decision: ctx.learning_decision,
      exhaustion_cause: exhaustion_cause(request_terminal, ctx)
    }

    route = request_projection_route(ctx)
    account_id = ctx.account_id
    log_evidence = ctx.log_evidence
    verify_logs = ctx.verify_logs
    ctx = release_execution_payloads(ctx)

    outcome =
      ctx
      |> RequestOutcome.finish(terminal, request_terminal.elapsed_us)
      |> RequestOutcome.put_log_filter_check(status, value)
      |> RequestOutcome.put_log_evidence(status, log_evidence, verify_logs)

    RequestProjection.record_and_enqueue(
      request_terminal,
      outcome.method,
      route,
      outcome.retries,
      outcome.origin,
      account_id,
      diagnostic
    )

    {status, reply, %{ctx | outcome: outcome}}
  end

  defp configured_reply(%JError{} = error, ctx) do
    ids =
      for %{channel: %{instance_id: id}} <- RequestContext.attempted_channels(ctx),
          is_binary(id),
          uniq: true,
          do: id

    values = ids |> Enum.flat_map(&Catalog.configured_values/1) |> Enum.uniq()
    ConfiguredValues.replace(error, values, Enum.flat_map(ids, &Catalog.configured_credentials/1))
  end

  defp configured_reply(value, _ctx), do: value

  defp clear_synthesized_provenance(%JError{category: :indeterminate_dispatch}, ctx) do
    replaced? =
      ctx.public_response_attempt != nil and
        RequestContext.terminal_reason(ctx) != :transaction_indeterminate

    {%{ctx | public_response_attempt: nil}, replaced?}
  end

  defp clear_synthesized_provenance(_value, ctx), do: {ctx, false}

  defp request_projection_route(%RequestContext{executed_channel: %{} = route}), do: route

  defp request_projection_route(%RequestContext{} = ctx) do
    case RequestContext.last_dispatched_attempt(ctx) do
      %{channel: %{} = route} -> route
      _other -> nil
    end
  end

  defp decide_request_terminal(status, value, ctx, replaced_attempt?) do
    ending =
      ErrorChoice.request_ending(
        status,
        replaced_attempt? or
          match?(
            %{recommended_action: :finish_unsafe_indeterminate},
            ctx.terminal_attempt_projection
          ),
        cancelled_reason(ctx),
        RequestContext.terminal_reason(ctx) == :caller_abandoned,
        match?(%RequestContext{public_response_attempt: %AttemptTerminal.Response{}}, ctx),
        terminal_value(value),
        match?(%{head_policy: %{mode: "global"}}, ctx)
      )

    local =
      case {status, RequestContext.terminal_reason(ctx)} do
        {:ok, :transaction_found} -> :synthesized
        {:ok, _reason} -> :local_success
        {:error, _reason} -> :local_error
      end

    {fact, ending} =
      case ending do
        :unsafe_indeterminate_exhaustion ->
          {RequestTerminal.UnsafeIndeterminateExhaustion.new(request_terminal_attrs(ctx)), local}

        :caller_abandonment ->
          {RequestTerminal.CallerAbandonment.new(
             request_terminal_attrs(ctx),
             RequestContext.dispatch_certainty(ctx)
           ), :caller_gone}

        :upstream_response ->
          {build_upstream_request_terminal(ctx, ctx.public_response_attempt),
           if(status == :ok, do: :upstream_success, else: :upstream_error)}

        :deadline ->
          {RequestTerminal.Deadline.new(
             request_terminal_attrs(ctx),
             RequestContext.dispatch_certainty(ctx)
           ), :deadline}

        {:local_failure, reason} ->
          {RequestTerminal.LocalFailure.new(request_terminal_attrs(ctx), reason), local}

        {:local_success, reason} ->
          {RequestTerminal.LocalSuccess.new(request_terminal_attrs(ctx), reason), local}

        :ordinary_exhaustion ->
          {RequestTerminal.OrdinaryExhaustion.new(
             request_terminal_attrs(ctx),
             final_exhaustion_reason(ctx)
           ), local}
      end

    {fact, RequestOutcome.terminal(ending, value, ctx)}
  end

  defp cancelled_reason(%RequestContext{
         terminal_attempt_fact: %AttemptTerminal.Cancelled{} = fact
       }),
       do: {:some, fact.reason}

  defp cancelled_reason(_ctx), do: :none

  defp terminal_value(%JError{category: category, data: data}),
    do: {:some, {category, match?(%{policy: "global"}, data)}}

  defp terminal_value(_value), do: :none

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

  defp prepare_payload_error(reason, ctx) do
    error =
      JError.new(-32_602, "Invalid JSON-RPC request payload",
        category: :invalid_params,
        retriable?: false,
        data: %{reason: payload_reason(reason)}
      )

    prepared_error(
      error,
      RequestContext.put_terminal_reason(ctx, :invalid_request)
    )
  end

  defp payload_reason(reason) when is_atom(reason), do: reason
  defp payload_reason(_reason), do: :unencodable

  # A request free to use either transport waits on its socket's first connect only when the
  # provider gives it no HTTP channel.
  @spec get_provider_channels(String.t(), atom() | nil, integer(), term()) :: [Channel.t()]
  defp get_provider_channels(provider_id, nil, deadline_us, captured) do
    http = captured_channel(captured, provider_id, :http, deadline_us, false)
    http ++ captured_channel(captured, provider_id, :ws, deadline_us, http == [])
  end

  defp get_provider_channels(provider_id, transport, deadline_us, captured),
    do: captured_channel(captured, provider_id, transport, deadline_us, true)

  defp captured_channel(captured, provider_id, transport, deadline_us, await?) do
    case Selection.channel(captured, provider_id, transport,
           deadline_us: deadline_us,
           await_connect: await?
         ) do
      {:ok, channel} -> [channel]
      {:error, _} -> []
    end
  catch
    :exit, _reason -> []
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
       }),
       do: exclude_provider(rest_channels, channel)

  defp maybe_exclude_provider_for_method_not_found(rest_channels, _channel, _reason),
    do: rest_channels

  defp exclude_provider(%CandidateCursor{} = cursor, channel),
    do: CandidateCursor.exclude_provider(cursor, channel.provider_id)

  defp exclude_provider(channels, channel),
    do: Enum.reject(channels, &(&1.provider_id == channel.provider_id))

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
