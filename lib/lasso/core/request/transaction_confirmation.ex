defmodule Lasso.Core.Request.TransactionConfirmation do
  @moduledoc """
  Confirms rejected raw transactions by hash lookup and decorates transaction send errors.
  """

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.TransactionOutcome
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{AttemptTerminal, ExecutionEnvelope, RequestContext, Selection}
  alias Lasso.RPC.Response.{Capacity, Success}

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
  defp confirm_raw_transaction(
         {:error, %JError{category: :provider_error} = error,
          %{
            request: %{budget: %{execution_safety: :raw_transaction_broadcast, dispatch_count: 0}},
            routing_capture: {:ok, _, %{route: %{}}}
          } = ctx},
         _scope,
         _guard,
         _callbacks
       ),
       do: {:error, transaction_error_hint(error, ctx), ctx}

  defp confirm_raw_transaction(
         {:error, %JError{category: :invalid_params} = error,
          %{method: "eth_sendRawTransaction", request: %{budget: %{dispatch_count: 0}}} = ctx},
         _scope,
         _guard,
         _callbacks
       ),
       do: {:error, transaction_error_hint(error, ctx), ctx}

  defp confirm_raw_transaction(
         {:error, error,
          %{
            method: "eth_sendRawTransaction",
            routing_capture: {:ok, _, %{route: %{}}},
            request: %{budget: %{dispatch_count: 0}}
          } = ctx},
         _scope,
         _guard,
         _callbacks
       ),
       do: {:error, transaction_error_hint(error, ctx), ctx}

  # Once an earlier send may have broadcast the transaction, the final answer
  # stands only after every such send says it does not hold it, and a lookup
  # that cannot answer leaves the send indeterminate rather than rejected.
  defp confirm_raw_transaction(
         {:error, error, %{method: "eth_sendRawTransaction"} = ctx},
         scope,
         guard,
         callbacks
       ) do
    hash = TransactionOutcome.hash(ctx.params)

    broadcasts =
      if Enum.any?(ctx.request.possible_broadcasts, &(&1 != ctx.terminal_attempt_channel)),
        do: ctx.request.possible_broadcasts,
        else: []

    evidence =
      case transaction_lookup_channels(ctx, broadcasts, hash, callbacks) do
        [] ->
          :unknown

        channels ->
          Enum.reduce_while(channels, :absent, fn channel, evidence ->
            case lookup_transaction(channel, hash, ctx, scope, guard, callbacks.execute) do
              :found -> {:halt, :found}
              :absent -> {:cont, evidence}
              :unknown -> {:cont, :unknown}
            end
          end)
      end

    :telemetry.execute([:lasso, :rpc, :transaction_lookup], %{count: 1}, %{
      chain_id: ctx.chain_id,
      profile: ctx.routing_profile,
      result: if(evidence == :found, do: :found, else: :not_found)
    })

    cond do
      evidence == :found ->
        Capacity.release(error, :transaction_found)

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

      evidence == :unknown and broadcasts != [] ->
        Capacity.release(error, :transaction_indeterminate)

        {:error,
         indeterminate_dispatch_error(error.provider_id, %{
           upstream_message: JError.summary(error).message
         }), ctx}

      true ->
        {:error, transaction_error_hint(error, ctx), ctx}
    end
  end

  defp confirm_raw_transaction(result, _scope, _guard, _callbacks), do: result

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

    case Enum.uniq_by(answered ++ broadcasts, &{&1.profile, &1.provider_id}) do
      [] ->
        Selection.select_channels(ctx.routing_profile, ctx.chain_id, "eth_getTransactionByHash",
          captured_selection: ctx.routing_capture,
          strategy: ctx.opts.strategy,
          transport: ctx.opts.transport || :both,
          limit: 1,
          request_origin: :system,
          params: [hash],
          deadline_us: RequestContext.deadline_us(ctx)
        )

      routes ->
        Enum.map(routes, &callbacks.route_channel.(ctx, &1))
    end
  end

  # A matching hash is found and a null result is absent; anything else,
  # including no time left to ask, leaves the transaction unknown.
  defp lookup_transaction(nil, _hash, _ctx, _scope, _guard, _execute), do: :unknown

  defp lookup_transaction(channel, hash, ctx, scope, guard, execute) do
    remaining = ExecutionEnvelope.remaining_ms(RequestContext.envelope(ctx))

    if remaining > 0 and ExecutionScope.caller_alive?(guard) do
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
          evidence =
            case Jason.decode(response.raw_bytes) do
              {:ok, %{"result" => %{"hash" => returned}}} when is_binary(returned) ->
                if String.downcase(returned) == hash, do: :found, else: :unknown

              {:ok, %{"result" => nil}} ->
                :absent

              _ ->
                :unknown
            end

          Success.release_capacity(response, :transaction_lookup)
          evidence

        {:error, lookup_error, _lookup_ctx} ->
          Capacity.release(lookup_error, :transaction_lookup)
          :unknown

        _ ->
          :unknown
      end
    else
      :unknown
    end
  end

  defp transaction_error_hint(error, ctx) do
    transaction_provider_unavailable? =
      not is_nil(RequestContext.send_route_metadata(ctx)) and
        ctx.request.budget.dispatch_count == 0 and
        error.category == :provider_error

    error =
      if transaction_provider_unavailable? do
        %{
          error
          | retriable?: true,
            data:
              Map.merge(TransactionOutcome.data_map(error.data), %{
                reason: :transaction_providers_unavailable
              })
        }
      else
        error
      end

    retryable? = error.retriable? == true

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
    retry = if retry_ms, do: " Retry after #{div(retry_ms + 999, 1000)}s.", else: ""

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
