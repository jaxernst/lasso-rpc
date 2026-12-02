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

  alias Lasso.Config.{ChainConfig, MethodConstraints, ProfileValidator}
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
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias LassoCore.{Budget, Ending, ErrorChoice, Recovery, Request}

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

    result =
      if MethodConstraints.disallowed?(method) do
        finalize_error(product_policy_error(), ctx)
      else
        execute_open_request(
          HeadPolicy.initialize(ctx),
          rpc_request,
          chain_id,
          opts,
          caller_guard
        )
      end

    result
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

  defp execute_admitted_request(ctx, opts, caller_guard) do
    case Lasso.BlockPublication.Admission.choose(ctx, caller_guard) do
      {:continue, ctx} ->
        execute_pipeline(build_channel_source(opts), ctx, caller_guard)

      {:ok, result, ctx} ->
        case request_open(ctx, caller_guard) do
          :ok ->
            ctx =
              %{ctx | selection_reason: "served_locally"}
              |> RequestContext.add_upstream_latency(0)
              |> RequestContext.record_success(result)

            {:ok, result, ctx}

          {:error, :caller_abandoned} ->
            finalize_caller_abandoned(ctx)

          {:error, :deadline_exhausted} ->
            finalize_bounded_error(ctx, :deadline_exhausted)
        end

      {:error, :caller_abandoned, ctx} ->
        finalize_caller_abandoned(ctx)

      {:error, :deadline_exhausted, ctx} ->
        finalize_bounded_error(ctx, :deadline_exhausted)

      {:error, error, ctx} ->
        finalize_error(error, ctx)
    end
  end

  defp execute_open_request(ctx, rpc_request, chain_id, opts, caller_guard) do
    ctx = capture_routing(ctx)

    case request_open(ctx, caller_guard) do
      :ok ->
        case prepare_request(ctx, rpc_request) do
          {:ok, prepared_request} ->
            ctx = RequestContext.set_prepared_request(ctx, prepared_request)

            case request_open(ctx, caller_guard) do
              :ok ->
                case validate_provider_override(chain_id, opts, ctx) do
                  :ok ->
                    execute_admitted_request(ctx, opts, caller_guard)

                  {:error, jerr} ->
                    finalize_error(jerr, ctx)
                end

              {:error, :caller_abandoned} ->
                finalize_caller_abandoned(ctx)

              {:error, :deadline_exhausted} ->
                finalize_bounded_error(ctx, :deadline_exhausted)
            end

          {:error, reason} ->
            finalize_prepare_error(reason, ctx)
        end

      {:error, :caller_abandoned} ->
        finalize_caller_abandoned(ctx)

      {:error, :deadline_exhausted} ->
        finalize_bounded_error(ctx, :deadline_exhausted)
    end
  end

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

  defp pin_error_message(ctx, provider_id, chain_id, profile) do
    case pin_error_data(ctx, provider_id, chain_id, profile) do
      %{reason: "pin_outside_route", route: %{key: key}} ->
        "Provider '#{provider_id}' is outside the #{key} route on chain #{chain_id}"

      %{reason: "provider_reserved"} ->
        "Provider '#{provider_id}' is reserved for the routes that name it on chain #{chain_id}"

      _ ->
        "Provider '#{provider_id}' not found"
    end
  end

  defp pin_error_data(ctx, provider_id, chain_id, profile) do
    data = %{provider_id: provider_id, chain_id: chain_id, profile: profile}

    case ctx.routing_capture do
      {:ok, _snapshot, %{route: %{mode: :only} = route} = plan} ->
        if provider_id in route.providers,
          do: data,
          else:
            Map.merge(data, %{
              reason: "pin_outside_route",
              route: RoutingPlan.route_metadata(plan)
            })

      {:ok, _snapshot, %{routing: routing}} ->
        if ChainConfig.Routing.reserved?(routing, provider_id),
          do: Map.put(data, :reason, "provider_reserved"),
          else: data

      _ ->
        data
    end
  end

  defp routing_selection_options(ctx), do: [captured_selection: ctx.routing_capture]

  defp product_policy_error do
    JError.new(-32_601, "Method not supported by proxy",
      category: :method_not_found,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  @spec validate_provider_override(chain_id(), RequestOptions.t(), RequestContext.t()) ::
          :ok | {:error, JError.t()}
  defp validate_provider_override(
         _chain_id,
         %RequestOptions{
           captured_channel: channel,
           request_origin: :system
         },
         _ctx
       )
       when not is_nil(channel),
       do: :ok

  defp validate_provider_override(_chain_id, %RequestOptions{provider_override: nil}, _ctx),
    do: :ok

  defp validate_provider_override(
         chain_id,
         %RequestOptions{
           provider_override: provider_id,
           profile: profile
         },
         ctx
       ) do
    case Selection.provider(ctx.routing_capture, provider_id) do
      {:ok, _snapshot, _provider, _instance} ->
        :ok

      {:error, _} ->
        {:error,
         JError.new(-32_602, pin_error_message(ctx, provider_id, chain_id, profile),
           category: :invalid_params,
           retriable?: false,
           data: pin_error_data(ctx, provider_id, chain_id, profile)
         )}
    end
  end

  @spec execute_pipeline(
          channel_source(),
          RequestContext.t(),
          ExecutionScope.CallerGuard.t() | nil
        ) ::
          result()
  defp execute_pipeline(channel_source, ctx, caller_guard) do
    case request_open(ctx, caller_guard) do
      :ok -> do_execute_pipeline(channel_source, ctx, caller_guard)
      {:error, :caller_abandoned} -> finalize_caller_abandoned(ctx)
      {:error, :deadline_exhausted} -> finalize_bounded_error(ctx, :deadline_exhausted)
    end
  end

  defp do_execute_pipeline(channel_source, ctx, caller_guard) do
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

    {selected, remaining, candidate_labels, ctx} = prepare_candidates(candidates, ctx)

    ctx =
      RequestContext.mark_selection_end(ctx,
        candidates: ctx.candidate_providers ++ candidate_labels,
        selected: selected
      )

    execute_selected(selected, remaining, ctx, caller_guard, source)
  end

  defp execute_selected(selected, remaining, ctx, caller_guard, candidates) do
    case request_open(ctx, caller_guard) do
      :ok ->
        case selected do
          nil ->
            handle_no_channels(
              ctx,
              selection_exhaustion_reason(candidates),
              if(match?(%CandidateCursor{}, remaining), do: remaining, else: candidates)
            )

          %Channel{} = channel ->
            ctx = RequestContext.mark_upstream_start(ctx)
            result = attempt_channels({channel, remaining}, ctx, [], caller_guard)
            StaleHedge.maybe_start(remaining, result)
            result
        end

      {:error, :caller_abandoned} ->
        finalize_caller_abandoned(ctx)

      {:error, :deadline_exhausted} ->
        result = finalize_bounded_error(ctx, :deadline_exhausted)

        case result do
          {:error, _, %{selected_provider: nil}} when is_nil(selected) ->
            Exhaustion.log_failure(
              ctx,
              if(match?(%CandidateCursor{}, remaining), do: remaining, else: candidates),
              :deadline_exhausted
            )

          _ ->
            :ok
        end

        result
    end
  end

  @spec get_channels_from_source(channel_source(), RequestContext.t()) :: selection_source()
  defp get_channels_from_source(channel_source, ctx), do: channel_source.(ctx)

  defp retain_learning_decision(existing, decision),
    do: LearningDecision.retain(existing, decision)

  # Builds a function that returns channels to try, unifying override vs normal selection
  # Params are extracted from RequestContext - no need to pass separately (prevents closure footgun)
  @spec build_channel_source(RequestOptions.t()) :: channel_source()
  defp build_channel_source(%RequestOptions{captured_channel: channel, request_origin: :system})
       when not is_nil(channel) do
    fn _ctx ->
      case channel do
        %Channel{} -> [channel]
        {:unavailable, _} = unavailable -> unavailable
      end
    end
  end

  defp build_channel_source(%RequestOptions{provider_override: nil, profile: profile} = opts) do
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

  defp build_channel_source(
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

      if opts.failover_on_override do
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
      else
        primary_channels
      end
    end
  end

  # Continuity may select for a different block; its phase captures its own facts.
  defp captured_block_options(%RequestContext{head_policy: nil, block_facts: facts}),
    do: [block_facts: facts]

  defp captured_block_options(_ctx), do: []

  @spec attempt_channels(
          candidates() | {Channel.t(), candidates()},
          RequestContext.t(),
          [Channel.t()],
          ExecutionScope.CallerGuard.t() | nil
        ) :: result()
  defp attempt_channels(channels, ctx, param_rejected, caller_guard) do
    case request_open(ctx, caller_guard) do
      :ok ->
        do_attempt_channels(channels, ctx, param_rejected, caller_guard)

      {:error, :caller_abandoned} ->
        finalize_caller_abandoned(ctx)

      {:error, :deadline_exhausted} ->
        finalize_bounded_error(ctx, :deadline_exhausted)
    end
  end

  defp do_attempt_channels({%Channel{} = channel, rest}, ctx, param_rejected, caller_guard) do
    do_attempt_channels(
      [channel],
      track_materialized_candidate(ctx, channel),
      param_rejected,
      caller_guard,
      rest
    )
  end

  defp do_attempt_channels(%CandidateCursor{} = cursor, ctx, param_rejected, caller_guard) do
    case pop_candidate(cursor, ctx) do
      {%Channel{} = channel, rest, ctx} ->
        do_attempt_channels(
          [channel],
          track_materialized_candidate(ctx, channel),
          param_rejected,
          caller_guard,
          rest
        )

      {nil, _remaining, ctx} ->
        do_attempt_channels([], ctx, param_rejected, caller_guard)
    end
  end

  defp do_attempt_channels([], ctx, param_rejected, caller_guard) do
    case Request.no_candidate(ctx.request, passed_over(param_rejected)) do
      :retry_param_rejected -> retry_param_rejected(param_rejected, ctx, caller_guard)
      :exhausted -> exhausted(ctx, caller_guard)
    end
  end

  defp do_attempt_channels([%Channel{} = channel | rest], ctx, param_rejected, caller_guard)
       when is_list(rest) do
    do_attempt_channels([channel], ctx, param_rejected, caller_guard, rest)
  end

  # A learned-refused channel moves behind the rest as their last resort, and is
  # tried in its turn once only learned-refused channels remain.
  defp do_attempt_channels([%Channel{} = channel], ctx, param_rejected, caller_guard, rest) do
    turn =
      Facts.ask(&Request.candidate_turn(ctx.request, &1), fn
        :listed_rest?, _ -> is_list(rest)
        :pinned?, _ -> not is_nil(ctx.opts.provider_override)
        :refused?, _ -> learned_method_refused?(ctx, channel)
        :rest_refused?, _ -> Enum.all?(rest, &learned_method_refused?(ctx, &1))
      end)

    case turn do
      :admit_unchecked ->
        admit_unchecked(channel, rest, ctx, caller_guard)

      :demote ->
        Lasso.RPC.ProviderKnowledge.AppliedEffects.record_exclusion(channel.profile, %{
          route: {channel.instance_id, channel.transport},
          kind: :method_refusal,
          dimension: Lasso.RPC.BoundedIdentifier.encode(ctx.method)
        })

        attempt_channels(rest ++ [channel], ctx, param_rejected, caller_guard)

      :admit ->
        admit_channel(channel, rest, ctx, param_rejected, caller_guard)
    end
  end

  defp passed_over([]), do: :none
  defp passed_over([_ | _]), do: :some

  defp admit_unchecked(channel, rest, ctx, caller_guard) do
    case ExecutionEnvelope.admit_candidate(RequestContext.envelope(ctx)) do
      {:ok, envelope} ->
        execute_on_channel(
          channel,
          rest,
          RequestContext.put_envelope(ctx, envelope),
          caller_guard
        )

      {:error, reason} ->
        finalize_bounded_error(ctx, reason)
    end
  end

  defp learned_method_refused?(ctx, channel) do
    Lasso.RPC.ProviderKnowledge.Effects.method_refusal(
      channel,
      ctx.method,
      Workload.for_request(ctx.opts.request_origin, ctx.method)
    ) != nil
  end

  defp admit_channel(channel, rest, ctx, param_rejected, caller_guard) do
    case ExecutionEnvelope.admit_candidate(RequestContext.envelope(ctx)) do
      {:ok, envelope} ->
        ctx = RequestContext.put_envelope(ctx, envelope)
        %{"method" => method, "params" => params} = ctx.rpc_request

        case AdapterFilter.validate_params(channel, method, params) do
          :ok ->
            execute_on_channel(channel, rest, ctx, caller_guard)

          {:error, reason} ->
            Logger.debug("Parameters invalid for channel, skipping",
              channel: Channel.to_string(channel),
              method: method,
              reason: inspect(reason)
            )

            ctx = skip_candidate(ctx, :none)
            attempt_channels(rest, ctx, param_rejected ++ [channel], caller_guard)
        end

      {:error, reason} ->
        finalize_bounded_error(ctx, reason)
    end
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
    {selected, remaining, ctx} = pop_candidate(channels, ctx)

    labels =
      Enum.map(channels, &"#{&1.provider_id}:#{&1.transport}")

    {selected, remaining, labels, ctx}
  end

  defp prepare_candidates(%CandidateCursor{} = cursor, ctx) do
    cursor = order_siblings(cursor, ctx)
    {selected, remaining, ctx} = pop_candidate(cursor, ctx)

    labels =
      case {cursor.candidate_labels, selected} do
        {[_ | _] = candidate_labels, _selected} ->
          candidate_labels

        {[], %Channel{} = channel} ->
          ["#{channel.provider_id}:#{channel.transport}"]

        {[], nil} ->
          []
      end

    {selected, remaining, labels, ctx}
  end

  defp pop_candidate([%Channel{} = channel | rest], ctx), do: {channel, rest, ctx}
  defp pop_candidate([], ctx), do: {nil, [], ctx}

  defp pop_candidate(%CandidateCursor{} = cursor, ctx) do
    {cursor, ctx} = capture_cursor_decisions(cursor, ctx)

    case CandidateCursor.next_with_evidence(cursor) do
      {:ok, channel, remaining} ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)

        if RequestContext.attempted_instance?(ctx, channel.instance_id, channel.transport) do
          pop_candidate(remaining, ctx)
        else
          {channel, remaining, ctx}
        end

      {terminal, remaining} when terminal in [:done, :stale] ->
        {remaining, ctx} = capture_cursor_decisions(remaining, ctx)

        ctx =
          if terminal == :stale,
            do: RequestContext.put_terminal_reason(ctx, :routing_configuration_changed),
            else: ctx

        {nil, remaining, ctx}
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

  defp retry_param_rejected(channels, ctx, caller_guard) do
    Logger.warning("All channels rejected by parameter limits, attempting anyway",
      chain_id: ctx.chain_id,
      method: ctx.method,
      request_id: ctx.request_id,
      candidates: length(channels)
    )

    attempt_channels(
      channels,
      RequestContext.update_request(ctx, &%{&1 | bypass_param_limits: true}),
      [],
      caller_guard
    )
  end

  defp exhausted(%{null_recovery: %NullRecovery.State{}} = ctx, caller_guard),
    do: return_original_null(ctx, :alternate_unavailable, caller_guard)

  defp exhausted(ctx, _caller_guard) do
    log_exhaustion(ctx)

    {reason, jerr} = exhaustion_error(ctx)

    finalize_profile_exhaustion(end_with(ctx, reason), jerr)
  end

  defp exhaustion_error(ctx) do
    {reason, choice} = choose_error(&ErrorChoice.exhaustion/1, ctx)
    {reason, render_error(choice, ctx, nil)}
  end

  @spec execute_on_channel(
          Channel.t(),
          candidates(),
          RequestContext.t(),
          ExecutionScope.CallerGuard.t() | nil
        ) :: result()
  defp execute_on_channel(
         %Channel{instance_id: instance_id} = channel,
         rest_channels,
         ctx,
         caller_guard
       )
       when is_binary(instance_id) do
    breaker_id = {instance_id, channel.transport}

    case CircuitBreaker.admit(breaker_id, RequestContext.deadline_us(ctx)) do
      {:ok, receipt} ->
        admit_chain_identity(
          channel,
          instance_id,
          rest_channels,
          ctx,
          receipt,
          caller_guard
        )

      {:error, reason} ->
        handle_breaker_rejection(channel, rest_channels, ctx, reason, caller_guard)
    end
  end

  defp execute_on_channel(channel, rest_channels, ctx, caller_guard) do
    Logger.error("Channel has no stable upstream instance identity",
      channel: Channel.to_string(channel),
      request_id: ctx.request_id
    )

    attempt_channels(rest_channels, skip_candidate(ctx, :none), [], caller_guard)
  end

  defp skip_candidate(ctx, reason),
    do: RequestContext.update_request(ctx, &Request.skip_candidate(&1, reason))

  defp admit_chain_identity(channel, instance_id, rest_channels, ctx, receipt, caller_guard) do
    case check_chain_identity(channel, ctx) do
      :ok ->
        admit_identity_checked_capacity(
          channel,
          instance_id,
          rest_channels,
          ctx,
          receipt,
          caller_guard
        )

      {:error, :chain_identity_rejected} ->
        abandon_unclaimed(receipt)

        Logger.warning("HTTP provider chain identity rejected, skipping",
          instance_id: instance_id,
          request_id: ctx.request_id
        )

        attempt_channels(
          rest_channels,
          skip_candidate(ctx, {:some, :chain_identity_rejected}),
          [],
          caller_guard
        )
    end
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

  defp admit_identity_checked_capacity(
         channel,
         instance_id,
         rest_channels,
         ctx,
         receipt,
         caller_guard
       ) do
    reserve_admitted_channel(channel, instance_id, rest_channels, ctx, receipt, caller_guard)
  end

  defp reserve_admitted_channel(
         channel,
         instance_id,
         rest_channels,
         ctx,
         receipt,
         caller_guard
       ) do
    reserve_current_channel(
      channel,
      instance_id,
      rest_channels,
      ctx,
      receipt,
      caller_guard,
      System.monotonic_time(:microsecond)
    )
  end

  defp reserve_current_channel(
         channel,
         instance_id,
         rest_channels,
         ctx,
         receipt,
         caller_guard,
         reserved_at_us
       ) do
    case ExecutionEnvelope.reserve_dispatch(
           RequestContext.envelope(ctx),
           instance_id,
           channel.transport,
           reserved_at_us,
           fallback_channel_available?(rest_channels, ctx)
         ) do
      {:ok, envelope, attempt_timeout_ms} ->
        allocated_deadline_us =
          ExecutionEnvelope.attempt_deadline_us(envelope, reserved_at_us, attempt_timeout_ms)

        execute_owned_channel(
          channel,
          instance_id,
          rest_channels,
          RequestContext.put_envelope(ctx, envelope),
          receipt,
          allocated_deadline_us,
          caller_guard
        )

      {:error, reason} ->
        abandon_unclaimed(receipt)
        handle_dispatch_rejection(rest_channels, ctx, reason, caller_guard)
    end
  end

  defp fallback_channel_available?(%CandidateCursor{} = cursor, _ctx),
    do: CandidateCursor.pending?(cursor)

  defp fallback_channel_available?([], _ctx), do: false

  # Without an override a learned-refused channel is only a last resort, so it
  # reserves no time.
  defp fallback_channel_available?(candidates, %{opts: %{provider_override: nil}} = ctx),
    do: Enum.any?(candidates, &(not learned_method_refused?(ctx, &1)))

  defp fallback_channel_available?(_candidates, _ctx), do: true

  defp execute_owned_channel(
         channel,
         instance_id,
         rest_channels,
         ctx,
         receipt,
         attempt_deadline_us,
         caller_guard
       ) do
    cb_state = if receipt.kind == :half_open, do: :half_open, else: :closed

    ctx = %{
      ctx
      | selected_provider: %{id: channel.provider_id, protocol: channel.transport},
        circuit_breaker_state: cb_state
    }

    ctx = HeadPolicy.prepare_attempt(ctx)
    identity = attempt_identity(channel, instance_id, ctx, receipt)
    prepared_request = ctx.prepared_request

    case CircuitBreaker.activate_attempt(receipt, self()) do
      :ok ->
        run_owned_attempt(
          channel,
          rest_channels,
          ctx,
          receipt,
          identity,
          prepared_request,
          attempt_deadline_us,
          caller_guard
        )

      {:error, :stale} ->
        abandon_unclaimed(receipt)
        handle_activation_failure(channel, instance_id, rest_channels, ctx, caller_guard)
    end
  end

  defp run_owned_attempt(
         channel,
         rest_channels,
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

    handle_owner_outcome(outcome, channel, rest_channels, ctx, caller_guard, decision)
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

  defp handle_activation_failure(channel, instance_id, rest_channels, ctx, caller_guard) do
    envelope =
      ExecutionEnvelope.release_dispatch(
        RequestContext.envelope(ctx),
        instance_id,
        channel.transport
      )

    ctx =
      ctx
      |> RequestContext.put_envelope(envelope)
      |> skip_candidate({:some, :breaker_receipt_stale})

    attempt_channels(rest_channels, ctx, [], caller_guard)
  end

  defp abandon_unclaimed(%AdmissionReceipt{kind: :half_open} = receipt),
    do: CircuitBreaker.abandon_unclaimed(receipt, self())

  defp abandon_unclaimed(%AdmissionReceipt{}), do: :ok

  defp handle_dispatch_rejection(rest_channels, ctx, reason, caller_guard) do
    case Request.dispatch_rejection(reason) do
      :next_candidate ->
        attempt_channels(rest_channels, ctx, [], caller_guard)

      :profile_exhausted ->
        ctx = RequestContext.put_terminal_reason(ctx, reason)
        finalize_profile_exhaustion(ctx, dispatch_exhaustion_error(ctx))

      {:bounded, reason} ->
        finalize_bounded_error(RequestContext.put_terminal_reason(ctx, reason), reason)
    end
  end

  defp handle_breaker_rejection(channel, rest_channels, ctx, reason, caller_guard) do
    report_breaker_rejection(channel, ctx, reason)
    skipped = skip_candidate(ctx, {:some, Request.breaker_rejection(reason)})
    attempt_channels(rest_channels, skipped, [], caller_guard)
  end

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

  defp handle_owner_outcome(outcome, channel, rest_channels, ctx, caller_guard, decision) do
    head =
      if MissingBlock.candidate?(ctx, outcome),
        do: MissingBlock.capture(ctx, channel, rest_channels)

    ctx = MissingBlock.observe(ctx, channel, outcome, head)
    ending = ExecutionEnding.from_fact(outcome.fact)

    {verdict, facts} =
      Facts.collect(&Request.after_attempt(ctx.request, ending, &1), fn key, _facts ->
        attempt_fact(key, outcome, channel, ctx, caller_guard, decision)
      end)

    attempt = %{outcome: outcome, channel: channel, decision: decision, head: head}
    follow_attempt(verdict, attempt, facts, rest_channels, ctx, caller_guard)
  end

  defp attempt_fact(:sync_send?, _outcome, _channel, ctx, _guard, _decision),
    do: ctx.method == "eth_sendRawTransactionSync"

  defp attempt_fact(:timed_out?, outcome, _channel, _ctx, _guard, _decision),
    do: match?(%AttemptTerminal.TransportFailure{reason: :timeout}, outcome.fact)

  defp attempt_fact(:head_decision, _outcome, _channel, _ctx, _guard, decision),
    do: elem(decision, 0)

  defp attempt_fact(:answer_held?, _outcome, _channel, ctx, _guard, _decision) do
    held = ctx.head_policy || ctx.null_recovery || claim_peer?(ctx)
    held not in [nil, false]
  end

  defp attempt_fact(:request_open, _outcome, _channel, ctx, guard, _decision) do
    case request_open(ctx, guard) do
      :ok -> :ok
      {:error, reason} -> reason
    end
  end

  defp attempt_fact(:recovering?, _outcome, _channel, ctx, _guard, _decision),
    do: match?(%NullRecovery.State{}, ctx.null_recovery)

  defp attempt_fact(:claim_peer?, _outcome, _channel, ctx, _guard, _decision),
    do: claim_peer?(ctx)

  defp attempt_fact(:claim_mode, _outcome, channel, _ctx, _guard, _decision),
    do: ClaimAudit.mode(channel.profile)

  defp attempt_fact(:claim_assessment, outcome, _channel, ctx, _guard, _decision),
    do: ClaimAudit.assess(outcome, ctx)

  defp attempt_fact(:range_translation, outcome, channel, ctx, _guard, _decision) do
    {reason, _latency_ms} = owner_error(outcome)

    LogRangeLimit.translate(ctx.method, reason,
      params: ctx.params,
      context: %{profile: channel.profile, chain_id: ctx.chain_id},
      capabilities: channel.provider_capabilities,
      provider_id: channel.provider_id,
      transport: channel.transport
    )
  end

  defp attempt_fact(:upstream_limit?, outcome, _channel, _ctx, _guard, _decision) do
    {reason, _latency_ms} = owner_error(outcome)
    LogRangeLimit.upstream_limit?(reason)
  end

  defp attempt_fact(:fallback_eligible?, outcome, _channel, _ctx, _guard, _decision),
    do: outcome.projection.fallback_eligible not in [nil, false]

  defp claim_peer?(ctx), do: match?(%ClaimAudit.State{status: :peer}, ctx.claim_audit)

  # A send that may not run again ends indeterminate once its attempt may have
  # reached the upstream: a sync send that timed out, or any ambiguous failure of
  # a send classified only by its signed bytes.
  defp follow_attempt(
         :indeterminate_send,
         %{outcome: outcome, channel: channel},
         _facts,
         _rest,
         ctx,
         _guard
       ) do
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

  defp follow_attempt(:method_unavailable, attempt, _facts, _rest, ctx, caller_guard),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx, nil, caller_guard)

  defp follow_attempt(:success_rejected, attempt, _facts, _rest, ctx, _guard) do
    %{outcome: %{result: {:ok, result, _io_ms}}, decision: {:error, error}} = attempt
    Success.release_capacity(result, :head_policy_rejected)
    finalize_error(error, RequestContext.record_channel_success(ctx, attempt.channel))
  end

  defp follow_attempt({:serve, :open}, attempt, _facts, rest_channels, ctx, caller_guard) do
    %{outcome: %{fact: fact}, decision: {:ok, result}, channel: channel, head: head} = attempt
    serve_success(result, fact, channel, rest_channels, ctx, caller_guard, head)
  end

  defp follow_attempt({:serve, :caller_abandoned}, attempt, _facts, _rest, ctx, _guard) do
    %{decision: {:ok, result}} = attempt
    Success.release_capacity(result, :caller_abandoned)
    finalize_caller_abandoned(RequestContext.record_channel_success(ctx, attempt.channel))
  end

  defp follow_attempt({:serve, :deadline_exhausted}, attempt, _facts, _rest, ctx, _guard) do
    %{decision: {:ok, result}} = attempt
    Success.release_capacity(result, :deadline_exhausted)

    finalize_bounded_error(
      RequestContext.record_channel_success(ctx, attempt.channel),
      :deadline_exhausted
    )
  end

  defp follow_attempt(verdict, attempt, _facts, rest_channels, ctx, caller_guard)
       when verdict in [:peer_policy_rejected, :policy_retry] do
    %{outcome: %{fact: fact, result: {:ok, result, _io_ms}}, decision: {:retry, error}} = attempt
    Success.release_capacity(result, :head_policy_rejected)

    ctx =
      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_attempt(attempt.channel, error)
      |> RequestContext.increment_retries()

    if verdict == :peer_policy_rejected do
      :ok = ClaimAudit.decision(ctx, :peer_policy_rejected)
      finalize_error(error, ctx)
    else
      attempt_channels(rest_channels, ctx, [], caller_guard)
    end
  end

  defp follow_attempt(:alternate_failed, attempt, _facts, _rest, ctx, caller_guard) do
    %{outcome: outcome, channel: channel} = attempt
    {reason, _latency_ms} = owner_error(outcome)

    # Recovery keeps its original-null terminal. Explain why the alternate's
    # request-fault claim cannot spend a second exploratory send.
    if ClaimAudit.mode(channel.profile) == :on and
         ClaimAudit.assess(outcome, ctx) == :eligible_claim do
      :ok = ClaimAudit.decision(ctx, :extra_send_spent)
    end

    ctx
    |> record_owner_failure(channel, outcome.fact, reason)
    |> return_original_null(:alternate_failed, caller_guard)
  end

  defp follow_attempt(:peer_inconclusive, attempt, _facts, _rest, ctx, _guard) do
    :ok = ClaimAudit.decision(ctx, :peer_inconclusive)
    handle_owner_terminal(attempt.outcome, attempt.channel, ctx)
  end

  defp follow_attempt(:range_terminal, attempt, facts, _rest, ctx, _guard) do
    %{range_translation: {:ok, range_error}} = facts
    handle_owner_terminal(attempt.outcome, attempt.channel, ctx, range_error)
  end

  defp follow_attempt(:terminal, attempt, _facts, _rest, ctx, _guard),
    do: handle_owner_terminal(attempt.outcome, attempt.channel, ctx)

  defp follow_attempt(verdict, attempt, facts, rest_channels, ctx, caller_guard) do
    %{outcome: outcome, channel: channel} = attempt
    rest_channels = order_siblings(rest_channels, ctx)

    case {verdict, facts} do
      {:capability_fallback, %{range_translation: {:capability_refusal, error}}} ->
        handle_owner_fallback(
          %{outcome | result: {:error, error}},
          channel,
          rest_channels,
          ctx,
          caller_guard
        )

      {:claim, _facts} ->
        begin_claim_audit(outcome, channel, rest_channels, ctx, caller_guard)

      {:range_fallback, %{range_translation: {:ok, range_error}}} ->
        ctx = %{
          ctx
          | log_range_error: LogRangeLimit.keep_advice(ctx.log_range_error, range_error)
        }

        handle_owner_fallback(
          outcome,
          channel,
          rest_channels,
          ctx,
          caller_guard,
          :log_range_limit
        )

      {:fallback, _facts} ->
        handle_owner_fallback(outcome, channel, rest_channels, ctx, caller_guard)
    end
  end

  defp begin_claim_audit(outcome, channel, rest_channels, ctx, caller_guard) do
    {reason, _latency_ms} = owner_error(outcome)

    admission =
      Facts.ask(&Request.claim_admission(ctx.request, &1), fn :now_us, _facts ->
        RequestContext.since_start_us(ctx)
      end)

    case admission do
      denied when denied in [:dispatch_budget_denied, :deadline_denied] ->
        :ok = ClaimAudit.decision(ctx, denied)
        handle_owner_terminal(outcome, channel, ctx, nil, caller_guard)

      :admitted ->
        case pop_candidate(rest_channels, ctx) do
          {%Channel{} = peer, remaining, ctx} ->
            case ClaimAudit.start(ctx, outcome, channel, caller_guard) do
              {:ok, ctx} ->
                ctx =
                  ctx
                  |> record_owner_failure(channel, outcome.fact, reason)
                  |> RequestContext.increment_retries()

                :ok = ClaimAudit.decision(ctx, :proposed)
                attempt_channels({peer, remaining}, ctx, [], caller_guard)

              {:error, :extra_send_spent} ->
                handle_owner_terminal(outcome, channel, ctx, nil, caller_guard)
            end

          {nil, _remaining, ctx} ->
            :ok = ClaimAudit.decision(ctx, :no_peer)
            handle_owner_terminal(outcome, channel, ctx, nil, caller_guard)
        end
    end
  end

  defp handle_owner_fallback(
         outcome,
         channel,
         rest_channels,
         ctx,
         caller_guard,
         exhaustion_category \\ nil
       ) do
    {reason, _latency_ms} = owner_error(outcome)
    next_channels = maybe_exclude_provider_for_method_not_found(rest_channels, channel, reason)

    case pop_candidate(next_channels, ctx) do
      {%Channel{} = next_channel, remaining, ctx} ->
        ctx = record_owner_failure(ctx, channel, outcome.fact, reason, exhaustion_category)

        ctx =
          ctx
          |> RequestContext.increment_retries()
          |> RequestContext.track_error_category(extract_error_category(reason))

        attempt_channels({next_channel, remaining}, ctx, [], caller_guard)

      {nil, _remaining, ctx} ->
        handle_exhausted_owner_fallback(
          outcome,
          channel,
          ctx,
          caller_guard,
          reason,
          exhaustion_category
        )
    end
  end

  defp handle_exhausted_owner_fallback(
         outcome,
         channel,
         ctx,
         caller_guard,
         reason,
         exhaustion_category
       ) do
    ending = ExecutionEnding.from_fact(outcome.fact)

    exhausted =
      Facts.ask(&Request.exhausted_fallback(ctx.request, ending, &1), fn
        :mixed_method_not_found?, _facts -> mixed_method_not_found?(ctx, reason)
      end)

    case exhausted do
      :dispatch_budget_exhausted ->
        ctx = record_owner_failure(ctx, channel, outcome.fact, reason, exhaustion_category)
        handle_dispatch_rejection([], ctx, :dispatch_budget_exhausted, caller_guard)

      :walk_on ->
        attempt_channels([], ctx, [], caller_guard)

      :walk_on_recorded ->
        ctx = record_owner_failure(ctx, channel, outcome.fact, reason, exhaustion_category)
        attempt_channels([], ctx, [], caller_guard)

      :providers_exhausted ->
        handle_owner_terminal(
          outcome,
          channel,
          RequestContext.put_terminal_reason(ctx, :providers_exhausted),
          ctx.log_range_error
        )
    end
  end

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
  defp serve_success(
         result,
         fact,
         channel,
         _rest_channels,
         %{null_recovery: %NullRecovery.State{} = state} = ctx,
         caller_guard,
         _head
       ) do
    if Success.null_result?(result) do
      Success.release_capacity(result, :null_recovery_alternate_null)

      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_success(channel)
      |> return_original_null(:alternate_null, caller_guard)
    else
      Capacity.release(state.original, :null_recovery_replaced)
      :ok = NullRecovery.decision(ctx, :replaced)
      handle_success(result, fact_latency_ms(fact), channel, %{ctx | null_recovery: nil})
    end
  end

  defp serve_success(result, fact, channel, rest_channels, ctx, caller_guard, head) do
    case NullRecovery.assess(ctx, channel, result, head) do
      :ordinary ->
        handle_success(result, fact_latency_ms(fact), channel, ctx)

      {:declined, reason} ->
        decline_missing(result, fact, channel, ctx, caller_guard, reason)

      {:recover, _, _} = assessment ->
        recover_missing(result, fact, channel, rest_channels, ctx, caller_guard, assessment)
    end
  end

  defp recover_missing(
         result,
         fact,
         channel,
         cursor,
         ctx,
         caller_guard,
         {:recover, height, routes}
       ) do
    denial =
      Facts.ask(&Recovery.denial(ctx.request.budget, &1), fn :now_us, _ ->
        RequestContext.since_start_us(ctx)
      end)

    case denial do
      :admitted ->
        ctx = %{
          RequestContext.update_request(ctx, &%{&1 | budget: Recovery.reserve(&1.budget)})
          | null_recovery: %NullRecovery.State{
              height: height,
              original: result,
              original_channel: channel,
              original_fact: ctx.terminal_attempt_fact,
              caller_guard: caller_guard
            }
        }

        cursor = cap_recovery_cursor(cursor, RequestContext.envelope(ctx))
        ctx = record_missing_attempt(ctx, channel, fact, result)

        case alternate(cursor, ctx, routes) do
          {%Channel{} = alternate, _rest, ctx} ->
            :ok = NullRecovery.decision(ctx, :proposed)

            attempt_channels(
              {alternate, []},
              RequestContext.increment_retries(ctx),
              [],
              caller_guard
            )

          {nil, _rest, ctx} ->
            return_original_null(ctx, :alternate_unavailable, caller_guard)
        end

      reason ->
        decline_missing(result, fact, channel, ctx, caller_guard, reason)
    end
  end

  defp cap_recovery_cursor(%CandidateCursor{} = cursor, envelope) do
    envelope = ExecutionEnvelope.cap_deadline(envelope, cursor.deadline_us)
    %{cursor | deadline_us: envelope.deadline_us}
  end

  defp cap_recovery_cursor(cursor, _envelope), do: cursor

  defp decline_missing(result, fact, channel, ctx, caller_guard, reason) do
    :ok = NullRecovery.decision(ctx, reason)
    finish_missing_response(result, fact, channel, ctx, caller_guard)
  end

  defp record_missing_attempt(ctx, channel, fact, %JError{} = error),
    do: record_owner_failure(ctx, channel, fact, error)

  defp record_missing_attempt(ctx, channel, fact, %Success{}),
    do:
      ctx
      |> RequestContext.add_upstream_latency(fact_latency_ms(fact))
      |> RequestContext.record_channel_success(channel)

  defp finish_missing_response(result, fact, channel, ctx, caller_guard) do
    case request_open(ctx, caller_guard) do
      :ok ->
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

      {:error, reason} ->
        Capacity.release(result, reason)

        if reason == :caller_abandoned,
          do: finalize_caller_abandoned(ctx),
          else: finalize_bounded_error(ctx, reason)
    end
  end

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

  defp return_original_null(%{null_recovery: state} = ctx, decision, caller_guard) do
    :ok = NullRecovery.decision(ctx, decision)
    ctx = ctx |> retire_last_error(:null_recovery_discarded) |> Map.put(:null_recovery, nil)

    if ExecutionScope.caller_alive?(caller_guard) and not RequestOwner.shutdown_requested?() do
      ctx =
        ctx
        |> RequestContext.set_executed_channel(state.original_channel)
        |> Map.put(:effective_profile, state.original_channel.profile)
        |> RequestContext.mark_upstream_end()
        |> Map.put(:public_response_attempt, state.original_fact)

      case state.original do
        %Success{} = original -> {:ok, original, RequestContext.record_success(ctx, original)}
        %JError{} = original -> finalize_error(original, ctx)
      end
    else
      Capacity.release(state.original, :caller_abandoned)
      finalize_caller_abandoned(ctx)
    end
  end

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
    profile =
      ctx.routing_profile ||
        if(ctx.opts, do: ctx.opts.profile, else: ProfileValidator.default_profile())

    retry_after_ms =
      if reason == :no_eligible_providers,
        do:
          calculate_min_recovery_time(profile, ctx.chain_id, ctx.opts && ctx.opts.transport, ctx)

    {message, data} = build_exhaustion_error_message(ctx.method, retry_after_ms, ctx.chain_id)

    message =
      case reason do
        :archive_required ->
          "No eligible upstream for #{ctx.method}: the requested block requires archival support, but no remaining provider on the requested transport declares it."

        :transport_unavailable ->
          "No eligible upstream for #{ctx.method}: no remaining provider supports the requested transport."

        _ ->
          message
      end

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

  defp retire_last_error(
         %{
           routing_capture: {:ok, _, %{route: %{}}},
           request: %{budget: %{execution_safety: :raw_transaction_broadcast}},
           last_attempt_error: %JError{}
         } = ctx,
         :retry_started
       ),
       do: ctx

  defp retire_last_error(%{last_attempt_error: %JError{} = error} = ctx, reason) do
    retired =
      if ClaimAudit.holds_original?(ctx, error) or NullRecovery.holds_original?(ctx, error),
        do: JError.summary(error),
        else: Capacity.discard(error, reason)

    %{ctx | last_attempt_error: retired}
  end

  defp retire_last_error(ctx, _reason), do: ctx

  @spec finalize_error(JError.t(), RequestContext.t()) :: result()
  defp finalize_error(jerr, ctx, caller_guard \\ :unchecked) do
    caller_guard =
      case {caller_guard, ctx.claim_audit} do
        {:unchecked, %ClaimAudit.State{status: status, caller_guard: guard}}
        when status in [:pending, :peer] ->
          guard

        _ ->
          caller_guard
      end

    openness =
      cond do
        caller_guard == :unchecked ->
          :ok

        RequestContext.terminal_reason(ctx) == :caller_abandoned or
            jerr.category == :cancelled ->
          {:error, :caller_abandoned}

        true ->
          request_open(ctx, caller_guard)
      end

    case openness do
      :ok ->
        finalize_selected_error(jerr, ctx)

      {:error, :caller_abandoned} ->
        finalize_selected_error(caller_abandoned_error(), %{
          RequestContext.put_terminal_reason(ctx, :caller_abandoned)
          | public_response_attempt: nil
        })

      {:error, :deadline_exhausted} ->
        finalize_selected_error(advised_error(ctx, {:bounded, :deadline_exhausted}, nil), %{
          RequestContext.put_terminal_reason(ctx, :deadline_exhausted)
          | public_response_attempt: nil
        })
    end
  end

  defp finalize_selected_error(jerr, ctx) do
    {ctx, jerr} = ClaimAudit.finish_failure(ctx, jerr)

    jerr =
      if RequestContext.terminal_reason(ctx) == :deadline_exhausted and
           jerr.category != :cancelled,
         do: advised_error(ctx, {:held, :given, :as_is}, jerr),
         else: jerr

    previous = ctx.last_attempt_error

    if Capacity.lease(previous) != Capacity.lease(jerr),
      do: Capacity.release(previous, :translated_or_replaced)

    ctx = %{
      ctx
      | last_attempt_error:
          if(match?(%JError{}, previous), do: JError.summary(previous), else: previous)
    }

    ctx =
      ctx
      |> RequestContext.mark_upstream_end()
      |> RequestContext.record_error(jerr)

    {:error, jerr, ctx}
  end

  defp finalize_caller_abandoned(%{null_recovery: %NullRecovery.State{} = state} = ctx) do
    Capacity.release(state.original, :caller_abandoned)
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

  # The alternate's deadline sits inside the request's, so the original null is
  # still returned on time.
  defp finalize_bounded_error(%{null_recovery: %NullRecovery.State{} = state} = ctx, _reason),
    do: return_original_null(ctx, :alternate_failed, state.caller_guard)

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

  defp prepare_request(%RequestContext{request: %{budget: budget}}, rpc_request) do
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

  @spec build_exhaustion_error_message(method(), non_neg_integer() | nil, chain_id()) ::
          {String.t(), map()}
  defp build_exhaustion_error_message(method, nil, _chain_id) do
    {"No available channels for method: #{method}. All circuit breakers are open.", %{}}
  end

  defp build_exhaustion_error_message(method, ms, _chain_id) when is_integer(ms) and ms > 0 do
    seconds = div(ms, 1000)

    message =
      "No available channels for method: #{method}. All circuits open, retry after #{seconds}s"

    {message, %{retry_after_ms: ms}}
  end

  defp build_exhaustion_error_message(method, retry_after_ms, chain_id) do
    Logger.warning("Invalid recovery time: #{inspect(retry_after_ms)}", chain_id: chain_id)
    {"No available channels for method: #{method}. All circuit breakers are open.", %{}}
  end

  @spec calculate_min_recovery_time(String.t(), chain_id(), atom() | nil, RequestContext.t()) ::
          non_neg_integer() | nil
  defp calculate_min_recovery_time(_profile, _chain_id, transport_filter, ctx) do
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
