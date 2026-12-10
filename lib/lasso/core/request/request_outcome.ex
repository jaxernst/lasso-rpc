defmodule Lasso.RPC.RequestOutcome do
  @moduledoc """
  Builds terminal facts and hands them off through the configured Outcome hook.

  The hook may only do local, non-blocking work (an ETS or atomics write, a cast,
  or a telemetry event), never I/O or a call.
  """

  require Logger

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{HeadPolicy, RequestContext, RequestProjection}
  alias LassoCore.Outcome

  @spec finish(:ok | :error, term(), RequestContext.t(), map()) :: Outcome.t()
  def finish(status, value, ctx, observation \\ %{}) do
    origin = if ctx.opts, do: ctx.opts.request_origin, else: :client
    ingress = if ctx.opts, do: ctx.opts.ingress_transport, else: ctx.transport
    ending = Map.get(observation, :ending, ending(status, ctx))
    facts = facts(ctx, observation)
    attempts = RequestContext.dispatch_count(ctx) || 0

    Outcome.request(
      ctx,
      ending,
      %{
        request_origin: origin,
        ingress_transport: ingress,
        batch_position: ctx.opts && ctx.opts.batch_position,
        estimated_cu: ctx.opts && ctx.opts.estimated_cu,
        attempts: attempts,
        retries: facts.retries
      },
      error_fields(value, attempts, facts.attempted_channels),
      facts
    )
  end

  @spec local(atom(), term(), map()) :: Outcome.t()
  def local(status, value, attrs) do
    context = %{
      request_id: attrs.op_id,
      method: attrs.method,
      chain_id: attrs.chain_id,
      public_response_attempt: nil,
      executed_channel: nil
    }

    facts = Map.take(attrs, [:dispatch_certainty])

    Outcome.request(
      context,
      status,
      Map.put_new(attrs, :attempts, 0),
      error_fields(value, 0, []),
      Map.merge(Outcome.defaults(), facts)
    )
  end

  defp ending(_status, %{public_response_attempt: %{kind: :success}}), do: :upstream_success

  defp ending(_status, %{public_response_attempt: %{kind: :application_error}}),
    do: :upstream_error

  defp ending(:ok, _ctx), do: :local_success
  defp ending(:error, _ctx), do: :local_error

  defp error_fields(%JError{code: code, category: category}, attempts, ledger),
    do: {code, category, capability_exhaustion?(attempts, ledger)}

  defp error_fields(_value, _attempts, _ledger), do: nil

  defp capability_exhaustion?(count, ledger) when count > 0 and length(ledger) == count do
    Enum.all?(ledger, fn attempt ->
      attempt[:exhaustion_category] in [:capability_violation, :method_not_found]
    end)
  end

  defp capability_exhaustion?(_count, _ledger), do: false

  defp facts(ctx, observation) do
    {{safety, source}, attempts, refusals, retries} =
      case RequestContext.execution_safety(ctx) do
        nil ->
          {LassoCore.MethodKind.classify(ctx.method, ctx.params), [], [], 0}

        safety ->
          {{safety, RequestContext.classified_by(ctx)}, RequestContext.attempted_channels(ctx),
           RequestContext.budget_refusals(ctx), RequestContext.retries(ctx)}
      end

    Map.merge(Outcome.defaults(), %{
      execution_safety: safety,
      classified_by: source,
      route: RequestContext.route_metadata(ctx),
      service_profile: ctx.opts && ctx.opts.profile,
      requested_profile: ctx.requested_profile,
      effective_profile: ctx.effective_profile,
      fallback_depth: ctx.fallback_depth,
      fallback_reason: ctx.fallback_reason,
      dispatch_certainty: get_in(ctx.request, [:request_dispatch_certainty]),
      elapsed_us: Map.get(observation, :elapsed_us),
      head_policy: HeadPolicy.metadata(ctx),
      learning_decision:
        RequestProjection.learning_metadata(ctx.learning_decision, ctx.executed_channel),
      strategy: ctx.strategy,
      transport: ctx.transport,
      candidate_providers: ctx.candidate_providers,
      selected_provider: ctx.selected_provider,
      executed_channel: ctx.executed_channel,
      attempted_channels: attempts,
      budget_refusals: refusals,
      selection_latency_ms: ctx.selection_latency_ms,
      upstream_latency_ms: ctx.upstream_latency_ms,
      end_to_end_latency_ms: ctx.end_to_end_latency_ms,
      lasso_overhead_ms: ctx.lasso_overhead_ms,
      retries: retries,
      circuit_breaker_state: ctx.circuit_breaker_state
    })
  end

  @max_batch_requests Application.compile_env(:lasso, :max_batch_requests, 50)

  @spec max_batch_requests() :: pos_integer()
  def max_batch_requests, do: @max_batch_requests

  @spec reject_http_body(Plug.Conn.t(), JError.t(), pos_integer() | nil) :: :ok
  def reject_http_body(conn, error, chain_id \\ nil) do
    if configured?() do
      id = http_op_id(conn)

      case Map.get(conn.params, "_json", conn.params) do
        batch when is_list(batch) and length(batch) > @max_batch_requests ->
          publish(Outcome.envelope(id, conn.status || 200, error.code, error.category))

        [_ | _] = batch ->
          for {item, index} <- Enum.with_index(batch),
              do: publish(local(:local_error, error, http_item(item, id, index, chain_id)))

        item ->
          publish(local(:local_error, error, http_item(item, id, nil, chain_id)))
      end
    end

    :ok
  end

  @doc false
  @spec http_op_id(Plug.Conn.t()) :: binary() | nil
  def http_op_id(%Plug.Conn{assigns: %{outcome_op_id: id}}), do: id

  def http_op_id(conn) do
    id =
      List.first(Plug.Conn.get_resp_header(conn, "x-request-id")) ||
        Logger.metadata()[:request_id]

    Lasso.RPC.BoundedIdentifier.encode_optional(id)
  end

  defp http_item(body, id, index, chain_id) do
    method =
      case body do
        %{"method" => method} when is_binary(method) -> method
        _ -> nil
      end

    %{
      op_id: id,
      method: method,
      chain_id: chain_id,
      batch_position: index,
      ingress_transport: :http
    }
  end

  @spec configured?() :: boolean()
  def configured?, do: is_function(callback(), 1)

  defp callback, do: Application.get_env(:lasso, :outcome_callback)

  @spec publish(Outcome.t() | nil) :: :ok
  def publish(nil), do: :ok
  def publish(%{origin: :system}), do: :ok

  def publish(outcome) do
    case callback() do
      callback when is_function(callback, 1) ->
        started = System.monotonic_time()

        result =
          try do
            callback.(outcome)
            :ok
          rescue
            _error -> hook_failure(:error, outcome.ingress_transport)
          catch
            kind, _reason -> hook_failure(kind, outcome.ingress_transport)
          end

        :telemetry.execute(
          [:lasso, :rpc, :outcome, :hook],
          %{duration: System.monotonic_time() - started},
          %{result: result, ingress_transport: outcome.ingress_transport}
        )

      _disabled ->
        :ok
    end
  end

  defp hook_failure(kind, transport) do
    Logger.warning("RPC Outcome hook failed", error_kind: kind)

    :telemetry.execute(
      [:lasso, :rpc, :outcome, :hook, :failure],
      %{count: 1},
      %{kind: kind, ingress_transport: transport}
    )

    :error
  end
end
