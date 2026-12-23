defmodule Lasso.Core.Request.TransactionConfirmation do
  @moduledoc """
  Confirms rejected raw transactions by hash lookup and decorates transaction send errors.
  """

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.TransactionOutcome
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{AttemptTerminal, RequestContext, Selection}
  alias Lasso.RPC.Response.Success
  alias LassoCore.Request.Confirmation

  @doc "Confirms the send outcome and attaches the send's route metadata to errors."
  @spec confirm(
          Lasso.RPC.RequestPipeline.result(),
          ExecutionScope.t(),
          ExecutionScope.CallerGuard.t() | nil,
          (ExecutionScope.t(), pos_integer(), String.t(), list(), Lasso.RPC.RequestOptions.t() ->
             Lasso.RPC.RequestPipeline.result()),
          (RequestContext.t() -> map() | nil),
          (RequestContext.t(), map() -> Lasso.RPC.Channel.t() | nil)
        ) :: Lasso.RPC.RequestPipeline.result()
  def confirm(result, scope, guard, execute, answered_route, route_channel) do
    callbacks = %{execute: execute, answered_route: answered_route, route_channel: route_channel}

    result
    |> confirm_raw_transaction(scope, guard, callbacks)
    |> decorate_send_error()
  end

  @doc "The error for a send whose upstream outcome cannot be known."
  @spec indeterminate_dispatch_error(String.t() | nil, map() | nil) :: JError.t()
  def indeterminate_dispatch_error(provider_id, data \\ nil) do
    JError.new(-32_000, "Upstream dispatch outcome is indeterminate",
      provider_id: provider_id,
      data: data,
      category: :indeterminate_dispatch,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  # A send that reached no upstream has nothing to confirm.
  defp confirm_raw_transaction({:error, error, ctx} = result, scope, guard, callbacks) do
    {:error, category(error)}
    |> Confirmation.path(method(ctx), safety(ctx), dispatched(ctx), captured_route(ctx))
    |> follow_path(result, scope, guard, callbacks)
  end

  defp confirm_raw_transaction(result, _scope, _guard, _callbacks), do: result

  defp follow_path(:hint, {:error, error, ctx}, _scope, _guard, _callbacks),
    do: {:error, transaction_error_hint(error, ctx), ctx}

  defp follow_path(:pass, result, _scope, _guard, _callbacks), do: result

  # Once an earlier send may have broadcast the transaction, the final answer
  # stands only after every such send says it does not hold it, and a lookup
  # that cannot answer leaves the send indeterminate rather than rejected.
  defp follow_path(:confirm, {:error, error, ctx}, scope, guard, callbacks) do
    hash = TransactionOutcome.hash(ctx.params)

    broadcasts =
      Confirmation.broadcasts(
        RequestContext.possible_broadcasts(ctx),
        ctx.terminal_attempt_channel
      )

    channels = transaction_lookup_channels(ctx, broadcasts, hash, callbacks)

    {evidence, ctx} =
      Enum.reduce_while(channels, {Confirmation.initial(channels), ctx}, fn channel,
                                                                            {evidence, ctx} ->
        {answer, ctx} = lookup_transaction(channel, hash, ctx, scope, guard, callbacks.execute)
        {next, evidence} = Confirmation.combine(evidence, answer)
        {next, {evidence, ctx}}
      end)

    :telemetry.execute([:lasso, :rpc, :transaction_lookup], %{count: 1}, %{
      chain_id: ctx.chain_id,
      profile: ctx.routing_profile,
      result: if(evidence == :found, do: :found, else: :not_found)
    })

    confirmed(Confirmation.verdict(evidence, broadcasts), hash, error, ctx)
  end

  defp confirmed(:found, hash, error, ctx) do
    ctx = RequestContext.release_lease(ctx, error, :transaction_found)

    response = %Success{
      id: ctx.opts.jsonrpc_id,
      jsonrpc: "2.0",
      raw_bytes: Jason.encode!(%{jsonrpc: "2.0", id: ctx.opts.jsonrpc_id, result: hash})
    }

    ctx = ctx |> RequestContext.record_success(response) |> Map.put(:error, nil)

    {:ok, response,
     %{
       RequestContext.put_terminal_reason(ctx, :transaction_found)
       | public_response_attempt: nil
     }}
  end

  defp confirmed(:indeterminate, _hash, error, ctx) do
    ctx = RequestContext.release_lease(ctx, error, :transaction_indeterminate)

    {:error,
     indeterminate_dispatch_error(error.provider_id, %{
       upstream_message: JError.summary(error).message
     }), ctx}
  end

  defp confirmed(:rejected, _hash, error, ctx),
    do: {:error, transaction_error_hint(error, ctx), ctx}

  defp category(%JError{category: category}), do: category
  defp category(_error), do: :untyped

  defp method(%{method: "eth_sendRawTransaction"}), do: :send_raw
  defp method(_ctx), do: :other

  defp safety(ctx),
    do:
      if(RequestContext.execution_safety(ctx) == :raw_transaction_broadcast,
        do: :broadcast,
        else: :other
      )

  defp dispatched(ctx),
    do: if(RequestContext.dispatch_count(ctx) == 0, do: :none, else: :some)

  defp captured_route(%{routing_capture: {:ok, _, %{route: %{}}}}), do: :captured
  defp captured_route(_ctx), do: :uncaptured

  defp decorate_send_error({:error, %JError{} = error, ctx} = result) do
    case RequestContext.send_route_metadata(ctx) do
      nil ->
        result

      route ->
        data = Map.put(TransactionOutcome.data_map(error.data), :route, route)
        {:error, %{error | data: data, raw_response: nil}, ctx}
    end
  end

  defp decorate_send_error(result), do: result

  # The route that answered last, then each earlier send that may have
  # broadcast the transaction, as a channel or nil when the route is gone.
  # Routes resolve from the send's captured view, which holds every provider
  # the send could reach. Pinning them keeps read failover from turning a
  # lookup into peer checks; with no route, any route in that view may answer.
  defp transaction_lookup_channels(_ctx, _broadcasts, nil, _callbacks), do: []

  defp transaction_lookup_channels(ctx, broadcasts, hash, callbacks) do
    answered =
      case {ctx.terminal_attempt_fact, callbacks.answered_route.(ctx)} do
        {%AttemptTerminal.Response{}, route} when is_map(route) -> [route]
        _ -> []
      end

    case Confirmation.lookup_routes(answered, broadcasts) do
      :select ->
        Selection.select_channels(ctx.routing_profile, ctx.chain_id, "eth_getTransactionByHash",
          captured_selection: ctx.routing_capture,
          strategy: ctx.opts.strategy,
          transport: ctx.opts.transport || :both,
          exclude: ctx.opts.exclude_providers,
          limit: 1,
          request_origin: :system,
          params: [hash],
          deadline_us: RequestContext.deadline_us(ctx)
        )

      {:routes, routes} ->
        Enum.map(routes, &callbacks.route_channel.(ctx, &1))
    end
  end

  # A matching hash is found and a null result is absent; anything else,
  # including no time left to ask, leaves the transaction unknown.
  defp lookup_transaction(channel, hash, ctx, scope, guard, execute) do
    remaining = RequestContext.remaining_ms(ctx)

    case Confirmation.lookup(presence(channel), remaining, ExecutionScope.caller_alive?(guard)) do
      :ask -> ask(channel, hash, remaining, ctx, scope, execute)
      :unknown -> {:unknown, ctx}
    end
  end

  defp ask(channel, hash, remaining, ctx, scope, execute) do
    opts = %{
      ctx.opts
      | profile: channel.profile,
        captured_channel: channel,
        provider_override: nil,
        transport: channel.transport,
        request_origin: :system,
        timeout_ms: remaining,
        request_context: nil,
        plug_start_time: nil
    }

    case execute.(scope, ctx.chain_id, "eth_getTransactionByHash", [hash], opts) do
      {:ok, %Success{} = response, _lookup_ctx} ->
        evidence = response.raw_bytes |> lookup_answer() |> Confirmation.evidence(hash)
        {evidence, looked_up(ctx, response)}

      {:error, lookup_error, _lookup_ctx} ->
        {Confirmation.evidence(:failed, hash), looked_up(ctx, lookup_error)}

      _ ->
        {Confirmation.evidence(:failed, hash), ctx}
    end
  end

  defp looked_up(ctx, answer),
    do: RequestContext.release_lease(ctx, answer, :transaction_lookup)

  defp lookup_answer(raw_bytes) do
    case Jason.decode(raw_bytes) do
      {:ok, %{"result" => %{"hash" => returned}}} when is_binary(returned) ->
        {:hash, String.downcase(returned)}

      {:ok, %{"result" => nil}} ->
        :null

      _ ->
        :other
    end
  end

  defp presence(nil), do: :none
  defp presence(_value), do: :some

  defp transaction_error_hint(error, ctx) do
    transaction_provider_unavailable? =
      Confirmation.unavailable?(
        presence(RequestContext.send_route_metadata(ctx)),
        dispatched(ctx),
        error.category
      )

    error =
      if transaction_provider_unavailable? do
        # A local refusal, such as a spent request budget, reports no attempts and no retry
        # time, because its refill time is not a circuit recovery.
        data =
          case {error.category, TransactionOutcome.data_map(error.data)} do
            {:local_capacity_rejection, data} ->
              data |> Map.delete(:retry_after_ms) |> Map.put(:upstream_attempts, 0)

            {_category, data} ->
              data
          end

        %{
          error
          | code: -32_000,
            retriable?: true,
            data: Map.merge(data, %{reason: :transaction_providers_unavailable})
        }
      else
        error
      end

    retryable? = Confirmation.retryable?(transaction_provider_unavailable?, error.retriable?)

    next_action =
      if retryable? do
        "It is safe to resend the same signed transaction."
      else
        "Check this transaction's hash for a receipt before signing a new one, then address the cause in the error message before retrying."
      end

    data =
      TransactionOutcome.data_map(error.data)
      |> Map.drop(["retryable", "next_action", "code", "error_type", "request_id"])

    data =
      Map.merge(data, %{
        code: "provider_error",
        error_type:
          if(transaction_provider_unavailable?,
            do: "transaction_provider_unavailable",
            else: "transaction_rejection"
          ),
        request_id: ctx.request_id,
        retryable: retryable?,
        next_action: next_action
      })

    # Rebuild both HTTP and WS documents so raw passthrough cannot drop hints.
    message =
      if transaction_provider_unavailable?,
        do: transaction_provider_unavailable_message(ctx, data),
        else: error.message

    %{error | raw_response: nil, data: data, retriable?: retryable?, message: message}
  end

  defp transaction_provider_unavailable_message(ctx, data) do
    retry_ms = data[:retry_after_ms] || data["retry_after_ms"]
    retry = if retry_ms, do: " Retry after #{Confirmation.retry_seconds(retry_ms)}s.", else: ""

    reach =
      case RequestContext.send_route_metadata(ctx) do
        %{mode: "only", key: key, providers: ids} ->
          "the #{key} route sends only to #{length(ids)} #{plural(ids, "provider")} and none is available"

        %{key: key} ->
          "no provider the #{key} route prefers, and none in the general pool, is available"
      end

    "No transaction provider available on chain #{ctx.chain_id}: #{reach}." <> retry
  end

  defp plural([_], noun), do: noun
  defp plural(_items, noun), do: noun <> "s"
end
