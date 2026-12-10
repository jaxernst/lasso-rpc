defmodule Lasso.RPC.RequestOutcome do
  @moduledoc false

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{HeadPolicy, RequestContext, RequestProjection}
  alias LassoCore.Outcome

  @spec finish(:ok | :error, term(), RequestContext.t(), map()) :: Outcome.t()
  def finish(status, value, ctx, observation \\ %{}) do
    origin = if ctx.opts, do: ctx.opts.request_origin, else: :client
    ingress = if ctx.opts, do: ctx.opts.ingress_transport, else: ctx.transport
    ending = Map.get(observation, :ending, ending(status, ctx))
    client = client_facts(ctx)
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
        retries: client.retries,
        range_receipt: range_receipt(value),
        diagnostic: Map.get(observation, :diagnostic)
      },
      error_fields(value, attempts, client.attempted_channels),
      client
    )
  end

  @spec rejection(binary() | nil, integer(), JError.t()) :: Outcome.t()
  def rejection(op_id, status, %JError{code: code, category: category}) do
    Outcome.envelope(op_id, status, code, category)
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

    Outcome.request(context, status, attrs, error_fields(value, 0, []), nil)
  end

  defp ending(_status, %{public_response_attempt: %{kind: :success}}), do: :upstream_success

  defp ending(_status, %{public_response_attempt: %{kind: :application_error}}),
    do: :upstream_error

  defp ending(:ok, _ctx), do: :local_success
  defp ending(:error, _ctx), do: :local_error

  defp error_fields(%JError{code: code, category: category}, attempts, ledger),
    do: {code, category, capability_exhaustion?(attempts, ledger)}

  defp error_fields(_value, _attempts, _ledger), do: nil

  defp range_receipt(%JError{category: :log_range_limit, data: %{max_block_range: cap}})
       when is_integer(cap),
       do: %{max_block_range: cap, limit_fired: true}

  defp range_receipt(_), do: nil

  defp capability_exhaustion?(count, ledger) when count > 0 and length(ledger) == count do
    Enum.all?(ledger, fn attempt ->
      attempt[:exhaustion_category] in [:capability_violation, :method_not_found]
    end)
  end

  defp capability_exhaustion?(_count, _ledger), do: false

  defp client_facts(ctx) do
    {{safety, source}, attempts, refusals, retries} =
      case RequestContext.execution_safety(ctx) do
        nil ->
          {LassoCore.MethodKind.classify(ctx.method, ctx.params), [], [], 0}

        safety ->
          {{safety, RequestContext.classified_by(ctx)}, RequestContext.attempted_channels(ctx),
           RequestContext.budget_refusals(ctx), RequestContext.retries(ctx)}
      end

    %{
      execution_safety: safety,
      classified_by: source,
      route: RequestContext.route_metadata(ctx),
      profile_id: ctx.opts && ctx.opts.profile,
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

  @spec after_http(Plug.Conn.t(), (-> Plug.Conn.t())) :: Plug.Conn.t()
  def after_http(conn, respond) do
    if configured?() do
      caller = self()
      pending = http_items(conn)
      delivery = spawn(fn -> await_http(caller, pending) end)
      Process.put({__MODULE__, :http}, {delivery, []})

      try do
        response = respond.()
        {^delivery, outcomes} = Process.get({__MODULE__, :http})
        send(delivery, {:sent, outcomes})
        response
      after
        Process.delete({__MODULE__, :http})
      end
    else
      respond.()
    end
  end

  @spec note_http(Outcome.t()) :: :ok
  def note_http(outcome) do
    case Process.get({__MODULE__, :http}) do
      {delivery, pending} -> Process.put({__MODULE__, :http}, {delivery, [outcome | pending]})
      nil -> :ok
    end

    :ok
  end

  @spec note_local_http(JError.t(), map()) :: :ok
  def note_local_http(error, attrs) do
    if Process.get({__MODULE__, :http}) do
      note_http(local(:local_error, error, attrs))
    end

    :ok
  end

  @spec reject_http_body(Plug.Conn.t(), JError.t()) :: :ok
  def reject_http_body(conn, error) do
    if Process.get({__MODULE__, :http}) do
      for attrs <- http_items(conn), do: note_local_http(error, attrs)
    end

    :ok
  end

  @doc false
  @spec http_op_id(Plug.Conn.t()) :: binary() | nil
  def http_op_id(conn), do: List.first(Plug.Conn.get_resp_header(conn, "x-request-id"))

  defp http_items(conn) do
    body = Map.get(conn.params, "_json", conn.params)
    id = http_op_id(conn)

    case body do
      [_ | _] = batch ->
        for {item, index} <- Enum.with_index(batch), do: http_item(item, id, index)

      item ->
        [http_item(item, id, nil)]
    end
  end

  defp http_item(body, id, index) do
    method =
      case body do
        %{"method" => method} when is_binary(method) -> method
        _ -> nil
      end

    %{
      op_id: id,
      method: method,
      chain_id: nil,
      batch_position: index,
      ingress_transport: :http
    }
  end

  defp await_http(caller, pending) do
    reference = Process.monitor(caller)

    receive do
      {:sent, outcomes} ->
        Process.demonitor(reference, [:flush])
        Enum.each(outcomes, &publish/1)

      {:DOWN, ^reference, :process, ^caller, _reason} ->
        Enum.each(pending, fn attrs -> publish(local(:caller_gone, nil, attrs)) end)
    end
  end

  @spec configured?() :: boolean()
  def configured?, do: is_function(callback(), 1)

  defp callback, do: Application.get_env(:lasso, :outcome_callback)

  @spec publish_internal(Outcome.t()) :: :ok
  def publish_internal(%Outcome{ingress_transport: transport}) when transport in [:http, :ws],
    do: :ok

  def publish_internal(outcome), do: publish(outcome)

  @spec publish(Outcome.t() | nil) :: :ok
  def publish(nil), do: :ok
  def publish(%Outcome{origin: :system}), do: :ok

  def publish(%Outcome{} = outcome) do
    case callback() do
      callback when is_function(callback, 1) ->
        spawn(fn ->
          try do
            callback.(outcome)
          catch
            _, _ -> :ok
          end
        end)

        :ok

      _disabled ->
        :ok
    end
  end
end
