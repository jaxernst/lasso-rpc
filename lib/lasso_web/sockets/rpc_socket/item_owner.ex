defmodule LassoWeb.RPCSocket.ItemOwner do
  @moduledoc false

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Streaming.SubscriptionRouter
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.SubscriptionParams
  alias Lasso.RPC.{RequestContext, RequestOptions, RequestOutcome, RequestPipeline, Response}
  alias Lasso.RPC.Response.Capacity
  alias LassoWeb.RPC.Helpers
  alias LassoWeb.RPCController.BatchExecutor

  defmodule Work do
    @moduledoc false

    @enforce_keys [
      :chain_id,
      :method,
      :params,
      :profile,
      :strategy,
      :jsonrpc_id_present?,
      :started_at_us
    ]
    defstruct @enforce_keys ++
                [:provider_id, :jsonrpc_id, :op_id, :batch_position, subscription_known?: false]

    @type t :: %__MODULE__{
            chain_id: pos_integer(),
            op_id: binary() | nil,
            method: String.t(),
            params: list() | map(),
            profile: String.t(),
            strategy: atom(),
            provider_id: String.t() | nil,
            jsonrpc_id: integer() | String.t() | nil,
            jsonrpc_id_present?: boolean(),
            subscription_known?: boolean(),
            started_at_us: integer()
          }
  end

  @spec start(pid(), reference(), Work.t() | {:batch, [map()]}) :: {:ok, pid()} | {:error, term()}
  def start(socket_pid, item_ref, work)
      when is_pid(socket_pid) and is_reference(item_ref) do
    Task.Supervisor.start_child(
      Lasso.TaskSupervisor,
      Lasso.Observability.Tracing.wrap(fn ->
        :ok = ExecutionScope.watch_caller(socket_pid)
        result = execute_item(work, socket_pid)

        Lasso.RPC.Response.Capacity.deliver(
          result,
          socket_pid,
          item_ref,
          {:rpc_item_result, item_ref, self(), result}
        )
      end),
      shutdown: ExecutionScope.owner_shutdown_ms()
    )
  catch
    :exit, _reason -> {:error, :supervisor_unavailable}
  end

  defp execute_item({:batch, items}, socket) do
    {ready, pending} = Enum.split_with(items, &Map.has_key?(&1, :result))

    %{items: results} =
      BatchExecutor.run(pending, &execute_batch_item(&1, socket, &2),
        caller: socket,
        max_active: 1
      )

    batch_reply(
      Enum.sort_by(results ++ Enum.map(ready, &{&1, &1.result}), fn {item, _} -> item.index end)
    )
  end

  defp execute_item(work, socket) do
    scope = ExecutionScope.monitored(self(), socket, deadline(work))
    execute_item(work, socket, scope)
  end

  def deadline(work), do: work.started_at_us + MethodPolicy.timeout_for(work.method) * 1_000

  defp execute_batch_item(%{method: method}, _socket, _scope)
       when method in ["eth_subscribe", "eth_unsubscribe"],
       do: {:error, JError.new(-32_601, "Subscriptions require a unary WebSocket request")}

  defp execute_batch_item(%{work: %{method: "eth_chainId", params: []} = work}, _socket, _scope),
    do: Helpers.get_chain_id(work.profile, work.chain_id)

  defp execute_batch_item(%{work: work}, socket, scope), do: execute_item(work, socket, scope)

  defp batch_reply(results) do
    frames = for {%{respond?: true} = item, result} <- results, do: batch_entry(item, result)

    outcomes =
      Enum.map(results, fn {item, result} ->
        {batch_outcome(item, result), if(item.respond? and item[:meta] == "notify", do: :notify)}
      end)

    lease =
      Enum.find_value(results, fn {item, result} ->
        if item.respond?, do: Capacity.lease(result)
      end)

    payload = if frames != [], do: IO.iodata_to_binary(["[", Enum.intersperse(frames, ","), "]"])

    case if(lease, do: UpstreamAdmission.reserve_retention(lease, byte_size(payload)), else: :ok) do
      :ok ->
        Enum.each(results, fn {_, result} ->
          if lease == nil or Capacity.lease(result) != lease,
            do: Capacity.release(result, :batch_serialized)
        end)

        {:ok, %{raw_bytes: payload, capacity_lease: lease}, %{batch_outcomes: outcomes}}

      {:error, _} ->
        {:error, :response_handoff_failed}
    end
  end

  defp batch_entry(_item, {:ok, %Response.Success{raw_bytes: bytes}, _ctx}), do: bytes

  defp batch_entry(item, {:ok, value}),
    do: Jason.encode!(%{jsonrpc: "2.0", result: value, id: item.request_id})

  defp batch_entry(item, result),
    do: Jason.encode!(JError.to_response(batch_error(result), item.request_id))

  defp batch_outcome(_item, {_, _, %{outcome: outcome}}), do: outcome

  defp batch_outcome(item, result) do
    {ending, error} =
      case result do
        {:ok, _} -> {:local_success, nil}
        {:error, :deadline_expired} -> {:deadline_expired, batch_error(result)}
        _ -> {:local_error, batch_error(result)}
      end

    RequestOutcome.local(ending, error, %{
      op_id: item.op_id,
      method: item.method,
      chain_id: item.chain_id,
      batch_position: item.index,
      ingress_transport: :ws
    })
  end

  defp batch_error({:error, %JError{} = error, _ctx}), do: error
  defp batch_error({:error, %JError{} = error}), do: error

  defp batch_error(_),
    do:
      JError.new(-32_008, "Local request capacity unavailable",
        category: :local_capacity_rejection
      )

  defp execute_item(work, socket_pid, scope) do
    context =
      RequestContext.new(work.chain_id, work.method, work.params,
        request_id: work.op_id,
        transport: :ws,
        strategy: work.strategy,
        plug_start_time: work.started_at_us
      )

    timeout_ms = div(ExecutionScope.deadline_us(scope) - work.started_at_us, 1_000)

    opts = %RequestOptions{
      profile: work.profile,
      strategy: work.strategy,
      timeout_ms: timeout_ms,
      ingress_transport: :ws,
      batch_position: work.batch_position,
      batch_item?: work.batch_position != nil,
      request_context: context,
      provider_override: work.provider_id,
      jsonrpc_id: work.jsonrpc_id,
      jsonrpc_id_present?: work.jsonrpc_id_present?
    }

    execute(work, scope, socket_pid, context, opts)
  end

  defp execute(%Work{method: "eth_subscribe"} = work, scope, socket_pid, context, _opts) do
    deadline_us = ExecutionScope.deadline_us(scope)

    with_subscription_scope(scope, context, fn guard ->
      with {:ok, key} <- SubscriptionParams.subscribe_key(work.params),
           request_id <-
             SubscriptionRouter.subscribe_request(work.profile, work.chain_id, key,
               provider_id: work.provider_id,
               client_pid: socket_pid,
               bounded_delivery?: true,
               request_owner_pid: self(),
               deadline_us: deadline_us
             ),
           {:ok, subscription_id} <-
             await_subscription_response(request_id, guard, deadline_us) do
        {:ok, {:subscription_added, subscription_id},
         RequestContext.record_success(context, subscription_id)}
      else
        {:error, %JError{} = error} ->
          {:error, error, RequestContext.record_error(context, error)}

        {:error, reason} ->
          error = subscription_error("Failed to create subscription", reason)
          {:error, error, RequestContext.record_error(context, error)}
      end
    end)
  end

  defp execute(
         %Work{method: "eth_unsubscribe", params: [subscription_id], subscription_known?: true} =
           work,
         scope,
         socket_pid,
         context,
         _opts
       )
       when is_binary(subscription_id) do
    deadline_us = ExecutionScope.deadline_us(scope)

    with_subscription_scope(scope, context, fn guard ->
      request_id =
        SubscriptionRouter.unsubscribe_checked_request(
          work.profile,
          work.chain_id,
          subscription_id,
          client_pid: socket_pid,
          request_owner_pid: self(),
          deadline_us: deadline_us
        )

      case await_subscription_response(request_id, guard, deadline_us) do
        {:ok, removed?} ->
          result = {:subscription_removed, subscription_id, removed?}
          {:ok, result, RequestContext.record_success(context, removed?)}

        {:error, reason} ->
          error = subscription_error("Failed to remove subscription", reason)
          {:error, error, RequestContext.record_error(context, error)}
      end
    end)
  end

  defp execute(
         %Work{method: "eth_unsubscribe", params: [subscription_id]},
         scope,
         _socket_pid,
         context,
         _opts
       )
       when is_binary(subscription_id) do
    with_subscription_scope(scope, context, fn _guard ->
      {:ok, {:subscription_missing, false}, RequestContext.record_success(context, false)}
    end)
  end

  defp execute(%Work{method: method}, scope, _socket_pid, context, _opts)
       when method in ["eth_subscribe", "eth_unsubscribe"] do
    with_subscription_scope(scope, context, fn _guard ->
      error = JError.new(-32_602, "Invalid subscription parameters", category: :invalid_params)
      {:error, error, RequestContext.record_error(context, error)}
    end)
  end

  defp execute(work, scope, _socket_pid, _context, opts) do
    RequestPipeline.execute_owned(
      scope,
      work.chain_id,
      work.method,
      work.params,
      opts
    )
  end

  defp subscription_error(message, reason) do
    JError.new(-32_000, message,
      category: :server_error,
      retriable?: false,
      breaker_penalty?: false,
      data: %{reason: bounded_reason(reason)}
    )
  end

  defp bounded_reason(reason) when reason in [:not_found, :timeout, :unavailable], do: reason
  defp bounded_reason(_reason), do: :subscription_failed

  defp with_subscription_scope(scope, context, operation) do
    guard = ExecutionScope.open(scope)

    try do
      if ExecutionScope.caller_alive?(guard) and
           System.monotonic_time(:microsecond) < ExecutionScope.deadline_us(scope) do
        operation.(guard)
      else
        error = subscription_error("Subscription request is no longer authorized", :unavailable)
        {:error, error, RequestContext.record_error(context, error)}
      end
    after
      ExecutionScope.close(guard)
    end
  end

  defp await_subscription_response(request_id, guard, deadline_us) do
    caller_monitor = ExecutionScope.caller_monitor(guard)

    receive do
      {:DOWN, monitor, :process, _caller_pid, _reason}
      when monitor == caller_monitor ->
        exit(:caller_down)

      message ->
        case SubscriptionRouter.check_response(message, request_id) do
          {:reply, reply} -> settle_subscription_response(reply, guard, deadline_us)
          {:error, _reason} -> exit(:subscription_owner_down)
          :no_reply -> await_subscription_response(request_id, guard, deadline_us)
        end
    after
      remaining_ms(deadline_us) -> exit(:deadline_expired)
    end
  end

  defp settle_subscription_response(reply, guard, deadline_us) do
    if ExecutionScope.caller_alive?(guard) and
         System.monotonic_time(:microsecond) < deadline_us do
      reply
    else
      exit(:deadline_expired)
    end
  end

  defp remaining_ms(deadline_us) do
    max(div(deadline_us - System.monotonic_time(:microsecond) + 999, 1_000), 0)
  end
end
