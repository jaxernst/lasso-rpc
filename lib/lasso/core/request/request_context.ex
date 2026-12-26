defmodule Lasso.RPC.RequestContext do
  @moduledoc """
  Tracks request lifecycle data for rpc request pipeline observability and client-visible metadata.

  This struct threads through the request pipeline to collect:
  - Request identification and timing
  - Provider selection details
  - Routing decisions and circuit breaker states
  - Channel execution history
  - Result or error shapes
  """

  alias Lasso.JSONRPC.Error, as: JError

  alias Lasso.RPC.{
    AttemptTerminal,
    BoundedIdentifier,
    Channel,
    ExecutionEnvelope,
    PreparedRequest,
    RequestOptions,
    Response,
    Selection
  }

  alias Lasso.Core.Transport.UpstreamAdmission
  alias LassoCore.{Budget, Request}

  @type channel_identity :: %{
          profile: binary(),
          provider_id: binary(),
          instance_id: binary() | nil,
          transport: :http | :ws,
          route_generation: non_neg_integer()
        }
  @type channel_attempt :: %{
          optional(:exhaustion_category) => atom(),
          channel: channel_identity(),
          outcome: :success | :error,
          category: atom() | nil,
          code: integer() | nil
        }

  @type t :: %__MODULE__{
          # Request identification
          request_id: String.t(),
          account_id: String.t() | nil,
          actor_scope: term(),
          chain_id: pos_integer(),
          method: String.t(),
          params: list() | map(),
          transport: :http | :ws,
          strategy: atom(),
          path: String.t() | nil,
          client_ip: String.t() | nil,
          user_agent: String.t() | nil,

          # Routing
          requested_profile: String.t() | nil,
          service_profile: String.t() | nil,
          effective_profile: String.t() | nil,
          routing_profile: String.t() | nil,
          fallback_depth: non_neg_integer(),
          fallback_reason: atom() | nil,
          visited_profiles: %{optional(String.t()) => true},
          candidate_providers: [String.t()],
          selected_provider: %{id: String.t(), protocol: :http | :ws} | nil,
          selection_reason: String.t() | nil,
          selection_latency_ms: float() | nil,
          circuit_breaker_state: :open | :half_open | :closed | nil,

          # Channel execution tracking (for observability without polluting return types)
          executed_channel: channel_identity() | nil,
          # Full error retained for a terminal upstream answer.
          last_attempt_error: JError.t() | nil,
          # An upstream's eth_getLogs range or result limit. Other upstreams may
          # accept the range, so it is returned only once none of them did.
          log_range_error: JError.t() | nil,
          shadow_predictions: map(),
          learning_decision: map() | nil,
          block_facts: LassoCore.Analysis.block_facts(),
          request_facts: Lasso.RPC.RequestFacts.t() | nil,
          null_recovery: Lasso.RPC.NullRecovery.State.t() | nil,
          missing_block: %{original?: boolean(), missing: map() | nil},
          log_evidence: LassoCore.LogEvidence.finding() | nil,
          log_quorum: map() | nil,
          log_split: map() | nil,
          # The sends a split read started for this request, its pieces', its header reads' and
          # any whole send it went on from, with their comparison sends.
          read_sends: non_neg_integer() | nil,
          verify_logs: String.t() | nil,
          attempt_observation: map() | nil,

          # Timing
          # Plug-level start time for true E2E measurement (from RequestTimingPlug)
          plug_start_time: integer() | nil,

          # Pipeline-level start time (fallback if plug timing not available)
          start_time: integer(),
          request_start_ms: integer() | nil,
          selection_start: integer() | nil,
          selection_end: integer() | nil,
          upstream_start: integer() | nil,
          upstream_end: integer() | nil,

          # TRUE upstream provider I/O time (HTTP/WS send→receive at transport boundary)
          upstream_latency_ms: float() | nil,
          end_to_end_latency_ms: float() | nil,

          # Computed: end_to_end - upstream = Lasso internal overhead
          lasso_overhead_ms: float() | nil,

          # Response
          status: :success | :error | nil,
          result_type: String.t() | nil,
          result_size_bytes: non_neg_integer() | nil,
          error: map() | nil,

          # Execution parameters (immutable throughout pipeline)
          rpc_request: map() | nil,
          prepared_request: PreparedRequest.t() | nil,
          head_policy: map() | nil,
          timeout_ms: timeout() | nil,
          # The monotonic microsecond the request's budget counts from.
          started_at_us: integer() | nil,
          # The budget and what the attempts have established; see `LassoCore.Request`.
          request: LassoCore.Request.t() | nil,
          opts: RequestOptions.t() | nil,
          outcome: LassoCore.Outcome.t() | nil,
          terminal_attempt_fact: struct() | nil,
          terminal_attempt_channel: channel_identity() | nil,
          terminal_attempt_projection: struct() | nil,
          public_response_attempt: struct() | nil
        }

  @doc "Discards an answer's capacity lease with the reason of the path that discarded it."
  @spec release_lease(t(), term(), atom()) :: t()
  def release_lease(ctx, answer, reason) do
    release(Response.Capacity.lease(answer), reason)
    ctx
  end

  @doc "Discards a replaced answer's capacity lease unless the new answer carries it."
  @spec replace_lease(t(), term(), term(), atom()) :: t()
  def replace_lease(ctx, previous, answer, reason) do
    case {Response.Capacity.lease(previous), Response.Capacity.lease(answer)} do
      {lease, lease} -> :ok
      {lease, _answer} -> release(lease, reason)
    end

    ctx
  end

  defp release(nil, _reason), do: :ok

  defp release(lease, reason), do: UpstreamAdmission.release(lease, reason)

  @doc "The captured route of a send-class request, as metadata; nil for reads or no route."
  @spec send_route_metadata(t()) :: map() | nil
  def send_route_metadata(ctx) do
    if execution_safety(ctx) == :raw_transaction_broadcast, do: route_metadata(ctx)
  end

  @doc "The captured route of any request, as metadata; nil when no route applies."
  @spec route_metadata(t()) :: map() | nil
  def route_metadata(ctx), do: Selection.route_metadata(ctx.routing_capture)

  @derive {Inspect, except: [:routing_capture, :actor_scope]}
  defstruct request_id: nil,
            outcome: nil,
            routing_capture: nil,
            account_id: nil,
            actor_scope: nil,
            chain_id: nil,
            method: nil,
            params: [],
            transport: :http,
            strategy: nil,
            path: nil,
            client_ip: nil,
            user_agent: nil,
            requested_profile: nil,
            service_profile: nil,
            effective_profile: nil,
            routing_profile: nil,
            fallback_depth: 0,
            fallback_reason: nil,
            visited_profiles: %{},
            candidate_providers: [],
            selected_provider: nil,
            selection_reason: nil,
            selection_latency_ms: nil,
            circuit_breaker_state: nil,
            executed_channel: nil,
            last_attempt_error: nil,
            log_range_error: nil,
            shadow_predictions: %{},
            learning_decision: nil,
            request_facts: nil,
            block_facts: nil,
            null_recovery: nil,
            missing_block: %{original?: false, missing: nil},
            log_evidence: nil,
            log_quorum: nil,
            log_split: nil,
            cut?: false,
            read_sends: nil,
            verify_logs: nil,
            attempt_observation: nil,
            plug_start_time: nil,
            start_time: nil,
            request_start_ms: nil,
            selection_start: nil,
            selection_end: nil,
            upstream_start: nil,
            upstream_end: nil,
            upstream_latency_ms: nil,
            end_to_end_latency_ms: nil,
            lasso_overhead_ms: nil,
            status: nil,
            result_type: nil,
            result_size_bytes: nil,
            error: nil,
            rpc_request: nil,
            prepared_request: nil,
            head_policy: nil,
            timeout_ms: nil,
            started_at_us: nil,
            request: nil,
            opts: nil,
            terminal_attempt_fact: nil,
            terminal_attempt_channel: nil,
            terminal_attempt_projection: nil,
            public_response_attempt: nil

  @doc """
  Creates a new request context with request_id and start_time.

  If :request_id is provided in opts, it will be used (typically from Phoenix's Plug.RequestId).
  Otherwise, a new request_id will be generated.
  """
  @spec new(pos_integer(), String.t(), list() | map(), keyword() | RequestOptions.t()) :: t()
  def new(chain_id, method, params, opts \\ [])

  def new(chain_id, method, params, opts) when is_list(opts) do
    request_id =
      bounded_request_id(Keyword.get(opts, :request_id) || Logger.metadata()[:request_id])

    plug_start = Keyword.get(opts, :plug_start_time)
    start_time = plug_start || System.monotonic_time(:microsecond)

    %__MODULE__{
      request_id: request_id,
      account_id: Keyword.get(opts, :account_id),
      actor_scope: Keyword.get(opts, :actor_scope),
      chain_id: chain_id,
      method: method,
      params: params,
      transport: Keyword.get(opts, :transport, :http),
      strategy: Keyword.get(opts, :strategy),
      requested_profile: Keyword.get(opts, :requested_profile),
      path: Keyword.get(opts, :path),
      client_ip: Keyword.get(opts, :client_ip),
      user_agent: Keyword.get(opts, :user_agent),
      plug_start_time: plug_start,
      start_time: start_time
    }
  end

  def new(chain_id, method, params, %RequestOptions{} = opts) do
    plug_start = opts.plug_start_time

    %__MODULE__{
      request_id: bounded_request_id(opts.request_id),
      account_id: opts.account_id,
      actor_scope: Lasso.RPC.RequestOutcome.actor_scope(opts.actor_scope),
      chain_id: chain_id,
      method: method,
      params: params,
      transport: opts.transport || :http,
      strategy: opts.strategy,
      requested_profile: opts.requested_profile,
      plug_start_time: plug_start,
      start_time: plug_start || System.monotonic_time(:microsecond)
    }
  end

  @doc "Whole milliseconds left before the request's deadline."
  @spec remaining_ms(t()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{started_at_us: started_at_us, request: request}),
    do: Budget.remaining_ms(request.budget, System.monotonic_time(:microsecond) - started_at_us)

  @doc "The request's absolute monotonic deadline in microseconds."
  @spec deadline_us(t()) :: integer()
  def deadline_us(%__MODULE__{started_at_us: started_at_us, request: request}),
    do: started_at_us + request.budget.deadline_us

  @doc """
  Ends the request's time at `deadline_us`, a monotonic microsecond, when that comes before its
  deadline, and marks the request cut: an attempt that runs into that time was stopped by Lasso.
  """
  @spec cut(t(), integer()) :: t()
  def cut(%__MODULE__{started_at_us: started_at_us, request: request} = ctx, deadline_us) do
    if deadline_us < deadline_us(ctx),
      do: %{
        ctx
        | cut?: true,
          request: %{request | budget: cap_budget(request.budget, started_at_us, deadline_us)}
      },
      else: ctx
  end

  @doc """
  Whole monotonic milliseconds since the millisecond the request's budget started in, the
  count `LassoCore.Request` keeps its retry time in.
  """
  @spec elapsed_ms(t()) :: integer()
  def elapsed_ms(%__MODULE__{started_at_us: started_at_us}),
    do: System.monotonic_time(:millisecond) - Integer.floor_div(started_at_us, 1_000)

  @doc "A fresh clock reading, in microseconds since the request's start."
  @spec since_start_us(t()) :: integer()
  def since_start_us(%__MODULE__{started_at_us: started_at_us}),
    do: System.monotonic_time(:microsecond) - started_at_us

  # Accounting reads shared by the request shell and its observers.
  @compile {:inline, dispatch_count: 1, execution_safety: 1, candidate_admission_count: 1}
  @compile {:inline, attempted_channels: 1, attempted_instance_transports: 1}
  def dispatch_count(%{request: %{budget: %{dispatch_count: value}}}), do: value
  def dispatch_count(_ctx), do: nil

  @doc """
  The upstream sends the client's request started: a split read's sends, which its pieces and
  header reads made as requests of their own, or otherwise the request's own dispatches.
  """
  @spec sends(t()) :: non_neg_integer() | nil
  def sends(%{read_sends: sends}) when is_integer(sends), do: sends
  def sends(ctx), do: dispatch_count(ctx)

  def execution_safety(%{request: %{budget: %{execution_safety: value}}}), do: value
  def execution_safety(_ctx), do: nil
  def execution_nonce(%{request: %{budget: %{execution_nonce: value}}}), do: value

  def candidate_admission_count(%{request: %{budget: %{candidate_admission_count: value}}}),
    do: value

  def candidate_admission_count(_ctx), do: nil
  def classified_by(%{request: %{budget: %{classified_by: value}}}), do: value
  def original_timeout_ms(%{request: %{budget: %{original_timeout_ms: value}}}), do: value
  def retries(%{request: %{retries: value}}), do: value
  def attempted_channels(%{request: %{attempted_channels: value}}), do: value

  def attempted_instance_transports(%{request: %{attempted_instance_transports: value}}),
    do: value

  def dispatch_certainty(%{request: %{request_dispatch_certainty: value}}), do: value
  def possible_broadcasts(%{request: %{possible_broadcasts: value}}), do: value

  def refused_vendor_groups(%{request: %{refused_vendor_groups: value}}), do: value
  def budget_refusals(%{request: %{budget_refusals: value}}), do: value
  def budget_retry_at_ms(%{request: %{budget_retry_at_ms: value}}), do: value
  def log_read?(%{request: %{log_read: value}}), do: value

  def remaining_dispatches(%{request: %{budget: %{dispatch_limit: limit, dispatch_count: count}}}),
    do: limit - count

  @doc "Why the request's latest selection or attempt ended, if it has said."
  @spec terminal_reason(t()) :: LassoCore.Ending.stop_reason() | nil
  def terminal_reason(%{request: %{terminal_reason: reason}}), do: reason
  def terminal_reason(_ctx), do: nil

  @doc "Records why the request's latest selection or attempt ended."
  @spec put_terminal_reason(t(), LassoCore.Ending.stop_reason() | nil) :: t()
  def put_terminal_reason(%__MODULE__{request: request} = ctx, reason),
    do: %{ctx | request: %{request | terminal_reason: reason}}

  @doc false
  def runner_report(%{request: request} = ctx, certainty, groups) do
    request = %{
      request
      | refused_vendor_groups: groups,
        terminal_reason: nil,
        request_dispatch_certainty: strongest(request.request_dispatch_certainty, certainty)
    }

    %{ctx | request: request}
  end

  defp strongest(:dispatched, _), do: :dispatched
  defp strongest(held, :not_dispatched), do: held
  defp strongest(_, certainty), do: certainty

  @doc false
  def runner_attempt(
        %{request: request} = ctx,
        %{route: {:some, route}, identity: identity},
        attempt
      ) do
    request = %{
      request
      | attempted_channels: request.attempted_channels ++ [Map.put(attempt, :channel, identity)],
        attempted_instance_transports: Map.put(request.attempted_instance_transports, route, true)
    }

    %{ctx | request: request}
  end

  @doc false
  def runner_broadcast(%{request: request} = ctx, identity),
    do: %{
      ctx
      | request: %{request | possible_broadcasts: request.possible_broadcasts ++ [identity]}
    }

  @doc false
  def runner_refusal(%{request: request} = ctx, channel, delay, elapsed) do
    refusal = %{
      provider_id: channel.provider_id,
      transport: channel.transport,
      reason: :upstream_request_budget_exhausted,
      retry_after_ms: delay
    }

    at = elapsed + delay

    request = %{
      request
      | budget_refusals: request.budget_refusals ++ [refusal],
        budget_retry_at_ms: min(request.budget_retry_at_ms || at, at)
    }

    %{ctx | request: request}
  end

  @doc "Records the upstream response the client is served, when the attempt ended in one."
  def record_public_response_attempt(ctx, %AttemptTerminal.Response{} = fact),
    do: %{ctx | public_response_attempt: fact}

  def record_public_response_attempt(ctx, _fact), do: ctx

  @doc "Applies `fun` to the request's decision state."
  @spec update_request(t(), (Request.t() -> Request.t())) :: t()
  def update_request(%__MODULE__{request: request} = ctx, fun),
    do: %{ctx | request: fun.(request)}

  @doc "Stores the prepared request while keeping it eligible for explicit release at closure."
  @spec set_prepared_request(t(), PreparedRequest.t()) :: t()
  def set_prepared_request(%__MODULE__{} = ctx, %PreparedRequest{} = prepared_request) do
    %{ctx | prepared_request: prepared_request}
  end

  @doc "Normalizes the request identifier to the bounded execution identity contract."
  @spec bound_request_id(t()) :: t()
  def bound_request_id(%__MODULE__{} = ctx),
    do: %{ctx | request_id: bounded_request_id(ctx.request_id)}

  @doc """
  Sets the execution parameters for pipeline processing.

  These are immutable throughout the pipeline execution:
  - rpc_request: The JSON-RPC request map being executed
  - timeout_ms: Total request-envelope timeout in milliseconds
  - opts: The RequestOptions struct with routing configuration
  """
  @spec set_execution_params(t(), map(), integer(), RequestOptions.t()) :: t()
  def set_execution_params(%__MODULE__{} = ctx, rpc_request, timeout_ms, %RequestOptions{} = opts)
      when is_map(rpc_request) and is_integer(timeout_ms) do
    set_execution_params(ctx, rpc_request, timeout_ms, opts, nil)
  end

  @doc "Installs the immutable inputs and deadline used by request-owned execution."
  @spec set_execution_params(t(), map(), integer(), RequestOptions.t(), integer() | nil) :: t()
  def set_execution_params(
        %__MODULE__{} = ctx,
        rpc_request,
        timeout_ms,
        %RequestOptions{} = opts,
        deadline_us
      )
      when is_map(rpc_request) and is_integer(timeout_ms) do
    ctx
    |> bound_request_id()
    |> put_execution_params(rpc_request, timeout_ms, opts, deadline_us)
  end

  @doc false
  @spec initialize_execution(t(), map(), integer(), RequestOptions.t(), integer() | nil) :: t()
  def initialize_execution(
        %__MODULE__{} = ctx,
        rpc_request,
        timeout_ms,
        %RequestOptions{} = opts,
        deadline_us
      )
      when is_map(rpc_request) and is_integer(timeout_ms) do
    put_execution_params(ctx, rpc_request, timeout_ms, opts, deadline_us)
  end

  defp put_execution_params(ctx, rpc_request, timeout_ms, opts, deadline_us) do
    requested_profile = opts.requested_profile || opts.profile
    routing_profile = ctx.routing_profile || opts.profile

    {started_at_us, request} =
      case ctx.request do
        %{budget: budget} = request ->
          {ctx.started_at_us,
           %{request | budget: cap_budget(budget, ctx.started_at_us, deadline_us)}}

        nil ->
          started_at_us = ctx.start_time || System.monotonic_time(:microsecond)

          budget =
            ExecutionEnvelope.budget(
              ctx.method,
              ctx.params,
              timeout_ms,
              started_at_us,
              deadline_us
            )

          budget =
            if is_integer(opts.split_sends),
              do: Budget.cap_dispatches(budget, opts.split_sends),
              else: budget

          {started_at_us, Request.new(budget, ctx.method)}
      end

    %{
      ctx
      | rpc_request: rpc_request,
        timeout_ms: timeout_ms,
        opts: opts,
        requested_profile: ctx.requested_profile || requested_profile,
        service_profile: opts.profile,
        effective_profile: ctx.effective_profile || routing_profile,
        routing_profile: routing_profile,
        visited_profiles: Map.put(ctx.visited_profiles, routing_profile, true),
        started_at_us: started_at_us,
        request: request
    }
  end

  defp cap_budget(budget, _started_at_us, nil), do: budget

  defp cap_budget(budget, started_at_us, deadline_us),
    do: Budget.cap_deadline(budget, deadline_us - started_at_us)

  @doc """
  Records the start of provider selection phase.
  """
  @spec mark_selection_start(t()) :: t()
  def mark_selection_start(%__MODULE__{} = ctx) do
    %{ctx | selection_start: System.monotonic_time(:microsecond)}
  end

  @doc """
  Records provider selection completion with metadata.
  """
  @spec mark_selection_end(t(), keyword()) :: t()
  def mark_selection_end(%__MODULE__{} = ctx, opts \\ []) do
    now = System.monotonic_time(:microsecond)

    selection_latency_ms =
      if ctx.selection_start do
        (now - ctx.selection_start) / 1000.0
      else
        nil
      end

    %{
      ctx
      | selection_end: now,
        selection_latency_ms: selection_latency_ms,
        candidate_providers: Keyword.get(opts, :candidates, ctx.candidate_providers),
        selected_provider:
          normalize_selected_provider(Keyword.get(opts, :selected, ctx.selected_provider)),
        selection_reason: Keyword.get(opts, :reason, ctx.selection_reason),
        circuit_breaker_state: Keyword.get(opts, :cb_state, ctx.circuit_breaker_state)
    }
  end

  @doc """
  Records the start of upstream request.
  """
  @spec mark_upstream_start(t()) :: t()
  def mark_upstream_start(%__MODULE__{} = ctx) do
    %{ctx | upstream_start: System.monotonic_time(:microsecond)}
  end

  @doc """
  Records upstream request completion.

  Note: This calculates timing from mark_upstream_start to now, but the actual
  upstream_latency_ms should be set via set_upstream_latency/2 with the measured
  I/O time from the transport layer for accuracy.
  """
  @spec mark_upstream_end(t()) :: t()
  def mark_upstream_end(%__MODULE__{} = ctx) do
    now = System.monotonic_time(:microsecond)
    %{ctx | upstream_end: now}
  end

  @doc """
  Adds upstream I/O latency measured at the transport boundary (HTTP/WS send→receive).

  On failover, this sums the I/O time from all attempts so that:
  - `upstream_latency_ms` = total time waiting on providers
  - `lasso_overhead_ms` = e2e - upstream = actual Lasso processing time

  Without accumulation, failover would inflate apparent Lasso overhead since
  failed provider I/O time would be attributed to Lasso instead of upstream.
  """
  @spec add_upstream_latency(t(), number()) :: t()
  def add_upstream_latency(%__MODULE__{} = ctx, io_ms) when is_number(io_ms) do
    current = ctx.upstream_latency_ms || 0
    %{ctx | upstream_latency_ms: current + io_ms}
  end

  @doc """
  Marks the start of request execution for duration tracking.
  Stores current monotonic time in milliseconds for later duration calculation.
  """
  @spec mark_request_start(t()) :: t()
  def mark_request_start(%__MODULE__{} = ctx) do
    %{ctx | request_start_ms: System.monotonic_time(:millisecond)}
  end

  @doc """
  Calculates request duration from marked start time.
  Returns duration in milliseconds, or 0 if start was never marked.
  """
  @spec get_duration(t()) :: non_neg_integer()
  def get_duration(%__MODULE__{request_start_ms: nil}), do: 0

  @spec get_duration(t()) :: non_neg_integer()
  def get_duration(%__MODULE__{request_start_ms: start_ms}) do
    System.monotonic_time(:millisecond) - start_ms
  end

  @doc """
  Records successful result shape and calculates Lasso overhead.
  """
  @spec record_success(t(), term()) :: t()
  def record_success(%__MODULE__{} = ctx, result) do
    now = System.monotonic_time(:microsecond)
    end_to_end_ms = (now - ctx.start_time) / 1000.0

    {result_type, result_size} = analyze_result(result)

    # Calculate Lasso internal overhead (everything except upstream I/O)
    lasso_overhead_ms =
      if ctx.upstream_latency_ms do
        end_to_end_ms - ctx.upstream_latency_ms
      else
        nil
      end

    %{
      ctx
      | status: :success,
        result_type: result_type,
        result_size_bytes: result_size,
        end_to_end_latency_ms: end_to_end_ms,
        lasso_overhead_ms: lasso_overhead_ms
    }
  end

  @doc """
  Records error shape and calculates Lasso overhead.
  """
  @spec record_error(t(), term()) :: t()
  def record_error(%__MODULE__{} = ctx, error) do
    now = System.monotonic_time(:microsecond)
    end_to_end_ms = (now - ctx.start_time) / 1000.0

    error_map =
      case error do
        %{code: code} = e ->
          %{
            code: code,
            category: bounded_category(Map.get(e, :category))
          }

        _ ->
          %{
            code: -32_000,
            category: :unknown
          }
      end

    # Calculate Lasso internal overhead (everything except upstream I/O)
    lasso_overhead_ms =
      if ctx.upstream_latency_ms do
        end_to_end_ms - ctx.upstream_latency_ms
      else
        nil
      end

    %{
      ctx
      | status: :error,
        error: error_map,
        end_to_end_latency_ms: end_to_end_ms,
        lasso_overhead_ms: lasso_overhead_ms
    }
  end

  @doc """
  Records the channel that successfully executed the request.
  Also updates selected_provider for backwards compatibility.
  """
  @spec set_executed_channel(t(), Channel.t()) :: t()
  def set_executed_channel(%__MODULE__{} = ctx, %Channel{} = channel) do
    %{
      ctx
      | executed_channel: channel_identity(channel),
        selected_provider: %{
          id: BoundedIdentifier.encode(channel.provider_id),
          protocol: channel.transport
        }
    }
  end

  @doc """
  The last attempt that was actually sent to a provider, or nil. Attempts that failed
  before dispatch are not recorded, so this names who the request last reached, which
  can differ from `selected_provider` when a later choice was never sent.
  """
  @spec last_dispatched_attempt(t()) :: channel_attempt() | nil
  def last_dispatched_attempt(%__MODULE__{} = ctx),
    do: List.last(attempted_channels(ctx))

  @doc "Keeps the terminal fact and its channel together across later selection phases."
  @spec record_terminal_attempt(t(), Channel.t(), struct()) :: t()
  def record_terminal_attempt(%__MODULE__{} = ctx, %Channel{} = channel, fact) do
    %{ctx | terminal_attempt_fact: fact, terminal_attempt_channel: channel_identity(channel)}
  end

  @doc """
  Names the latest upstream response and its profile as the public answer, leaving the request's own
  counters untouched. A response whose dispatch count disagrees with the request cannot be a
  request terminal, so the context is then unchanged.
  """
  @spec adopt_terminal_response(t()) :: t()
  def adopt_terminal_response(
        %__MODULE__{
          terminal_attempt_fact: %AttemptTerminal.Response{identity: identity} = fact,
          terminal_attempt_channel: %{provider_id: provider_id, transport: transport} = channel
        } = ctx
      ) do
    if identity.candidate_admission_count <= candidate_admission_count(ctx) and
         identity.dispatch_count == dispatch_count(ctx) do
      %{
        ctx
        | public_response_attempt: fact,
          executed_channel: channel,
          routing_profile: identity.profile,
          effective_profile: identity.profile,
          selected_provider: %{id: provider_id, protocol: transport}
      }
    else
      ctx
    end
  end

  @doc "Provider and transport pairs that spent a dispatch in the request ledger."
  @spec dispatched_provider_routes(t()) :: MapSet.t({String.t(), :http | :ws})
  def dispatched_provider_routes(%__MODULE__{request: request}) do
    for %{channel: channel} <- request.attempted_channels,
        {channel.instance_id, channel.transport} in request.budget.dispatched_channels,
        into: MapSet.new(),
        do: {channel.provider_id, channel.transport}
  end

  @doc "Reports whether a physical instance and transport were already attempted."
  @spec attempted_instance?(t(), String.t() | nil, :http | :ws) :: boolean()
  def attempted_instance?(%__MODULE__{}, nil, _transport), do: false

  def attempted_instance?(%__MODULE__{} = ctx, instance_id, transport),
    do: Map.has_key?(attempted_instance_transports(ctx), {instance_id, transport})

  # Private helpers

  defp bounded_request_id(nil), do: new_request_id()

  defp bounded_request_id(request_id) when is_binary(request_id),
    do: BoundedIdentifier.encode(request_id)

  defp bounded_request_id(_request_id), do: new_request_id()

  @doc false
  @spec new_request_id() :: binary()
  def new_request_id do
    :crypto.strong_rand_bytes(16)
    |> Base.encode16(case: :lower)
  end

  defp analyze_result(%Response.Success{raw_bytes: raw_bytes}) do
    # For passthrough responses, use raw bytes size directly (no re-encoding)
    {"passthrough", byte_size(raw_bytes)}
  end

  defp analyze_result(result) do
    result_type =
      cond do
        is_nil(result) -> "null"
        is_boolean(result) -> "boolean"
        is_number(result) -> "number"
        is_binary(result) -> "string"
        is_list(result) -> "array"
        is_map(result) -> "object"
        true -> "unknown"
      end

    # Estimate serialized size
    result_size =
      try do
        result |> Jason.encode!() |> byte_size()
      rescue
        _ -> 0
      end

    {result_type, result_size}
  end

  @doc "The identity of the route a channel sends on, as the request records it."
  @spec channel_identity(Channel.t()) :: Request.route_identity()
  def channel_identity(channel) do
    %{
      profile: BoundedIdentifier.encode(channel.profile),
      provider_id: BoundedIdentifier.encode(channel.provider_id),
      instance_id: BoundedIdentifier.encode_optional(channel.instance_id),
      transport: channel.transport,
      route_generation: channel.route_generation
    }
  end

  defp normalize_selected_provider(%Channel{} = channel) do
    %{id: BoundedIdentifier.encode(channel.provider_id), protocol: channel.transport}
  end

  defp normalize_selected_provider(%{id: id, protocol: protocol})
       when is_binary(id) and protocol in [:http, :ws] do
    %{id: BoundedIdentifier.encode(id), protocol: protocol}
  end

  defp normalize_selected_provider(_other), do: nil

  defp bounded_category(category) when is_atom(category), do: category
  defp bounded_category(_category), do: :unknown
end
