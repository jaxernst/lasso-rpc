defmodule Lasso.RPC.RequestOutcome do
  @moduledoc """
  Builds terminal facts and hands them off through the configured Outcome hook.

  The hook may only do local, non-blocking work (an ETS or atomics write, a cast,
  or a telemetry event), never I/O or a call. It must not link, trap exits,
  or send exit signals. Only catchable failures are isolated.

  An Outcome is delivered for each admitted item whose owning process lives to
  finish it, and the item is billable only when its answer is handed to the
  transport. If the owner ends first, it publishes `:caller_gone` when it can
  still publish. An untrappable kill yields no Outcome.
  """

  require Logger

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{HeadPolicy, RequestContext, RequestProjection}
  alias LassoCore.Outcome

  @spec finish(:ok | :error, term(), RequestContext.t(), map()) :: Outcome.t()
  def finish(status, value, ctx, observation \\ %{}) do
    facts =
      facts(
        ctx,
        Map.get_lazy(observation, :ending, fn -> ending(status, ctx) end),
        Map.get(observation, :elapsed_us)
      )

    Outcome.request(%{
      facts: facts,
      selected_response: ctx.public_response_attempt,
      final_error: error_fields(value, facts.attempts, facts.attempted_channels)
    })
  end

  @spec local(atom(), term(), map()) :: Outcome.t()
  def local(ending, error, attrs) do
    facts = attrs |> Map.put_new(:attempts, 0) |> Map.put(:ending, ending)
    Outcome.request(%{facts: facts, final_error: error_fields(error, 0, [])})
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

  defp facts(ctx, ending, elapsed_us) do
    {{safety, source}, attempts, refusals, retries} =
      case RequestContext.execution_safety(ctx) do
        nil ->
          {LassoCore.MethodKind.classify(ctx.method, ctx.params), [], [], 0}

        safety ->
          {{safety, RequestContext.classified_by(ctx)}, RequestContext.attempted_channels(ctx),
           RequestContext.budget_refusals(ctx), RequestContext.retries(ctx)}
      end

    count = RequestContext.dispatch_count(ctx) || 0

    %{
      op_id: ctx.request_id,
      method: ctx.method,
      chain_id: ctx.chain_id,
      origin: if(ctx.opts, do: ctx.opts.request_origin, else: :client),
      ingress_transport: if(ctx.opts, do: ctx.opts.ingress_transport, else: ctx.transport),
      batch_position: ctx.opts && ctx.opts.batch_position,
      estimated_cu: ctx.opts && ctx.opts.estimated_cu,
      attempts: count,
      ending: ending,
      served_provider: ctx.executed_channel && ctx.executed_channel.provider_id,
      execution_safety: safety,
      classified_by: source,
      route: RequestContext.route_metadata(ctx),
      service_profile: ctx.opts && ctx.opts.profile,
      requested_profile: ctx.requested_profile,
      effective_profile: ctx.effective_profile,
      fallback_depth: ctx.fallback_depth,
      fallback_reason: ctx.fallback_reason,
      dispatch_certainty: get_in(ctx.request, [:request_dispatch_certainty]),
      elapsed_us: elapsed_us,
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
