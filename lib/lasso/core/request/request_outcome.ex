defmodule Lasso.RPC.RequestOutcome do
  @moduledoc """
  Builds terminal facts and hands them off through the configured Outcome hook.

  The hook may only do local, non-blocking work (an ETS or atomics write, a cast,
  or a telemetry event), never I/O or a call. It must not link, trap exits,
  or send exit signals. Only catchable failures are isolated.

  An Outcome is delivered for each admitted item whose owning process lives to
  finish it, and the item is billable when its answer is handed to the transport
  or, for a notification, when it completes. If the owner ends first, it publishes
  `:caller_gone` when it can still publish. An untrappable kill yields no Outcome.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{HeadPolicy, HostHook, ReplyProjection, RequestContext, RequestProjection}
  alias LassoCore.Outcome

  def finish(ctx, terminal, elapsed_us \\ nil) do
    facts = facts(ctx, elapsed_us)
    Map.merge(facts, Outcome.request(terminal, facts))
  end

  @doc """
  Records the error a client received in place of a settled answer. The upstream facts stay,
  and the ending, error code and category, and so billing, follow what was delivered.
  """
  @spec delivered(Outcome.t(), JError.t()) :: Outcome.t()
  def delivered(outcome, %JError{code: code, category: category}) do
    terminal =
      {ending(:local_error, code, category), outcome.upstream_kind, outcome.served_provider, code,
       category, outcome.capability_exhaustion}

    outcome
    |> Map.drop([:log_filter_check, :log_evidence])
    |> Map.merge(Outcome.request(terminal, outcome, outcome.scope, outcome.http_status))
  end

  @doc """
  Records the filter check on a served `eth_getLogs` answer: the verdict its transport
  stamped on that upstream reply, or `:unverified` for an answer no check reached.
  """
  @spec put_log_filter_check(Outcome.t(), :ok | :error, term()) :: Outcome.t()
  def put_log_filter_check(%{method: "eth_getLogs"} = outcome, :ok, value),
    do: Map.put(outcome, :log_filter_check, log_filter_check(value))

  def put_log_filter_check(outcome, _status, _value), do: outcome

  defp log_filter_check(%{log_filter_check: verdict}) when verdict != nil, do: verdict
  defp log_filter_check(_value), do: :unverified

  @doc """
  Records the `verify_logs` level a served `eth_getLogs` answer was checked at and what block
  evidence established for it, from the request's finding, with the checked block hashes as hex.
  A request no check started has no level and no finding, so its Outcome is as without the check.
  """
  @spec put_log_evidence(
          Outcome.t(),
          :ok | :error,
          LassoCore.LogEvidence.finding() | nil,
          String.t() | nil
        ) :: Outcome.t()
  def put_log_evidence(%{method: "eth_getLogs"} = outcome, status, finding, verify_logs)
      when is_binary(verify_logs) do
    outcome = Map.put(outcome, :verify_logs, verify_logs)

    case {status, finding} do
      {:ok, %{verdict: _}} ->
        facts = LassoCore.LogEvidence.facts(finding)
        blocks = Enum.map(facts.blocks, &("0x" <> Base.encode16(&1, case: :lower)))
        Map.put(outcome, :log_evidence, %{facts | blocks: blocks})

      {:error, %{dispute: true}} ->
        Map.put(outcome, :log_dispute, true)

      _unchecked ->
        outcome
    end
  end

  def put_log_evidence(outcome, _status, _finding, _verify_logs), do: outcome

  @doc "Records how a wide `eth_getLogs` answer was compared with a second operator's, when it was."
  @spec put_log_quorum(Outcome.t(), map() | nil) :: Outcome.t()
  def put_log_quorum(outcome, nil), do: outcome
  def put_log_quorum(outcome, comparison), do: Map.put(outcome, :log_quorum, comparison)

  @doc """
  Records a split read's pieces: each piece's provider in block order, the weakest comparison
  among them, and the read's sends started.
  """
  @spec put_log_split(Outcome.t(), map() | nil) :: Outcome.t()
  def put_log_split(outcome, nil), do: outcome

  def put_log_split(outcome, %{sources: sources, comparison: comparison, totals: totals}),
    do:
      Map.put(outcome, :log_split, %{
        pieces: sources,
        comparison: comparison,
        sends: totals.sends,
        comparison_sends: totals.peer_sends
      })

  @doc """
  The Outcome client metadata describes once the reply callback has run. A rewritten
  `eth_getLogs` result is one no check or comparison reached, and a rewritten error is no
  answer at all.
  """
  @spec projected(Outcome.t(), term(), term()) :: Outcome.t()
  def projected(outcome, reply, reply), do: outcome

  def projected(%{method: "eth_getLogs"} = outcome, _reply, %JError{}),
    do: Map.drop(outcome, [:log_filter_check, :log_evidence, :log_quorum])

  def projected(%{method: "eth_getLogs"} = outcome, _reply, _projected),
    do:
      outcome
      |> Map.put(:log_filter_check, :unverified)
      |> Map.drop([:log_evidence, :log_quorum])

  def projected(outcome, _reply, _projected), do: outcome

  @doc "Applies `projected/3` to the Outcome a request context carries."
  @spec projected_context(RequestContext.t() | nil, term(), term()) :: RequestContext.t() | nil
  def projected_context(%RequestContext{outcome: %{} = outcome} = ctx, reply, projected),
    do: %{ctx | outcome: projected(outcome, reply, projected)}

  def projected_context(ctx, _reply, _projected), do: ctx

  @doc false
  @spec put_admitted_profile(map(), String.t() | nil) :: map()
  def put_admitted_profile(facts, nil), do: facts

  def put_admitted_profile(%{service_profile: service, effective_profile: effective} = facts, _)
      when is_binary(service) and is_binary(effective),
      do: facts

  def put_admitted_profile(facts, profile) do
    Map.merge(facts, %{
      service_profile: Map.get(facts, :service_profile) || profile,
      effective_profile: Map.get(facts, :effective_profile) || profile
    })
  end

  def local(ending, error, attrs) do
    facts = attrs |> Map.put_new(:attempts, 0) |> Outcome.defaults()
    Map.merge(facts, Outcome.request(local_terminal(ending, error), facts))
  end

  def envelope(id, status, code, category, transport \\ :http) do
    facts = Outcome.defaults(%{op_id: id, ingress_transport: transport})
    terminal = {ending(:local_error, code, category), nil, nil, code, category, nil}
    Map.merge(facts, Outcome.request(terminal, facts, :envelope, status))
  end

  def local_terminal(ending, %JError{code: code, category: category}),
    do: {ending(ending, code, category), nil, nil, code, category, false}

  def local_terminal(ending, _value), do: {ending, nil, nil, nil, nil, false}

  @doc """
  The terminal of a read served in pieces: an upstream success that no single provider served,
  so the provider is nil and the Outcome's `log_split` names each piece's provider.
  """
  def split_terminal, do: {:upstream_success, :success, nil, nil, nil, false}

  def terminal(ending, _, %{public_response_attempt: %{kind: :success}} = ctx),
    do: {ending, :success, provider(ctx), nil, nil, false}

  def terminal(
        ending,
        value,
        %{
          public_response_attempt: %{
            kind: :application_error,
            error_code: code,
            error_category: category
          }
        } = ctx
      ) do
    category =
      case value do
        %JError{code: ^code, category: :block_not_available} when category == :capability ->
          :block_not_available

        _ ->
          category
      end

    {ending(ending, code, category), :application_error, provider(ctx), code, category,
     capability_exhaustion?(value, ctx)}
  end

  def terminal(ending, %JError{code: code, category: category} = error, ctx),
    do:
      {ending(ending, code, category), nil, nil, code, category,
       capability_exhaustion?(error, ctx)}

  def terminal(ending, _value, _ctx), do: local_terminal(ending, nil)

  defp provider(ctx), do: ctx.executed_channel && ctx.executed_channel.provider_id

  # A piece or header read of a split read is one of the client request's sends, not a
  # request of its own.
  defp origin(nil), do: :client
  defp origin(%{split_sends: sends}) when sends != nil, do: :system
  defp origin(opts), do: opts.request_origin

  defp ending(:local_error, _, :local_capacity_rejection), do: :capacity_rejection
  defp ending(:local_error, -32_601, _), do: :unsupported
  defp ending(:local_error, _, :timeout), do: :deadline

  defp ending(ending, _, category)
       when ending in [:local_error, :upstream_error] and category in [:quota, :rate_limit],
       do: :rate_limited

  defp ending(ending, _, _), do: ending

  defp capability_exhaustion?(%JError{}, ctx),
    do:
      exhausted_ledger?(
        RequestContext.dispatch_count(ctx),
        RequestContext.attempted_channels(ctx)
      )

  defp capability_exhaustion?(_, _ctx), do: false

  defp exhausted_ledger?(count, ledger)
       when is_integer(count) and count > 0 and length(ledger) == count do
    Enum.all?(ledger, fn attempt ->
      attempt[:exhaustion_category] in [:capability_violation, :method_not_found]
    end)
  end

  defp exhausted_ledger?(_count, _ledger), do: false

  defp facts(ctx, elapsed_us) do
    {{safety, source}, attempts, refusals, retries} =
      case RequestContext.execution_safety(ctx) do
        nil ->
          {LassoCore.MethodKind.classify(ctx.method, ctx.params), [], [], 0}

        safety ->
          {{safety, RequestContext.classified_by(ctx)}, RequestContext.attempted_channels(ctx),
           RequestContext.budget_refusals(ctx), RequestContext.retries(ctx)}
      end

    count = RequestContext.sends(ctx) || 0

    %{
      op_id: ctx.request_id,
      method: ctx.method,
      chain_id: ctx.chain_id,
      origin: origin(ctx.opts),
      ingress_transport: if(ctx.opts, do: ctx.opts.ingress_transport, else: ctx.transport),
      batch_position: ctx.opts && ctx.opts.batch_position,
      actor_scope: ctx.actor_scope,
      estimated_cu: ctx.opts && ctx.opts.estimated_cu,
      attempts: count,
      execution_safety: safety,
      classified_by: source,
      route: RequestContext.route_metadata(ctx),
      service_profile: if(ctx.opts, do: ctx.opts.profile, else: ctx.service_profile),
      requested_profile: ctx.requested_profile,
      effective_profile: ctx.effective_profile,
      fallback_depth: ctx.fallback_depth,
      fallback_reason: ctx.fallback_reason,
      dispatch_certainty: dispatch_certainty(ctx),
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

  # A split read's root dispatches nothing itself: a served read's pieces were sent, and a
  # failed read's sends may or may not have reached their providers.
  defp dispatch_certainty(%{read_sends: sends, log_split: split})
       when is_integer(sends) and sends > 0,
       do: if(split, do: :dispatched, else: :indeterminate)

  defp dispatch_certainty(ctx), do: get_in(ctx.request, [:request_dispatch_certainty])

  @doc false
  def actor_scope(nil), do: nil
  def actor_scope(scope), do: if(:erlang.external_size(scope) <= 128, do: scope)

  @doc "Whether a host hook consumes terminal facts, so local endings need an Outcome built."
  @spec configured?() :: boolean()
  def configured?, do: is_function(callback(), 1) or ReplyProjection.configured?()

  defp callback, do: Application.get_env(:lasso, :outcome_callback)

  @spec publish(Outcome.t() | nil) :: :ok
  def publish(nil), do: :ok
  def publish(%{origin: :system}), do: :ok

  def publish(outcome) do
    case callback() do
      callback when is_function(callback, 1) ->
        HostHook.run(
          fn -> callback.(outcome) end,
          [:lasso, :rpc, :outcome, :hook],
          %{ingress_transport: outcome.ingress_transport},
          "RPC Outcome hook failed",
          :ok
        )

        :ok

      _disabled ->
        :ok
    end
  end
end
