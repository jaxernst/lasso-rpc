defmodule LassoWeb.RPCSocket.ItemOwner do
  @moduledoc false

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Streaming.SubscriptionRouter
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.SubscriptionParams

  alias Lasso.RPC.{
    RequestContext,
    RequestOptions,
    RequestOutcome,
    RequestPipeline,
    Response,
    Selection
  }

  alias Lasso.RPC.Response.Capacity
  alias LassoWeb.RPC.{BatchResult, Helpers}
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
                [:provider_id, :jsonrpc_id, :op_id, :batch_position, :profile_admission] ++
                [actor_scope: nil, client_timeout_ms: nil, client_deadline?: false] ++
                [short_deadline?: false, subscription_known?: false]

    @type t :: %__MODULE__{
            chain_id: pos_integer(),
            op_id: binary() | nil,
            batch_position: non_neg_integer() | nil,
            actor_scope: term(),
            method: String.t(),
            params: list() | map(),
            profile: String.t(),
            profile_admission: Lasso.Config.ConfigStore.profile_admission() | nil,
            strategy: atom(),
            provider_id: String.t() | nil,
            client_timeout_ms: pos_integer() | nil,
            client_deadline?: boolean(),
            short_deadline?: boolean(),
            jsonrpc_id: integer() | String.t() | nil,
            jsonrpc_id_present?: boolean(),
            subscription_known?: boolean(),
            started_at_us: integer()
          }
  end

  @spec start(pid(), reference(), Work.t() | {:batch, [map()], map(), String.t() | nil}) ::
          {:ok, pid()} | {:error, term()}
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

  defp execute_item({:batch, items, settlement, requested_profile}, socket) do
    {ready, pending} = Enum.split_with(items, &Map.has_key?(&1, :result))
    ready = Enum.map(ready, &{&1, finish_notification(&1, &1.result, settlement)})

    %{items: results} =
      BatchExecutor.run(pending, &execute_batch_item(&1, socket, &2, settlement),
        caller: socket,
        max_active: 1
      )

    results
    |> Enum.concat(ready)
    |> Enum.sort_by(fn {item, _} -> item.index end)
    |> batch_reply(settlement, requested_profile)
  end

  defp execute_item(work, socket) do
    {timeout_ms, client_deadline?} = request_timeout(work)
    scope = ExecutionScope.monitored(self(), socket, work.started_at_us + timeout_ms * 1_000)
    flags = %{client_deadline?: client_deadline?, short_deadline?: client_deadline?}
    execute_item(struct!(work, flags), socket, scope)
  end

  @doc "Whether the client's timeout is what sets the request's deadline."
  def client_deadline?(work) do
    {_ms, client_deadline?} = request_timeout(work)
    client_deadline?
  end

  defp request_timeout(work) do
    work.method
    |> MethodPolicy.timeout_for(work.profile, work.chain_id)
    |> Helpers.request_timeout(work.client_timeout_ms)
  end

  defp execute_batch_item(item, socket, scope, settlement),
    do: finish_notification(item, run_batch_item(item, socket, scope), settlement)

  defp run_batch_item(%{method: method}, _socket, _scope)
       when method in ["eth_subscribe", "eth_unsubscribe"],
       do: {:error, JError.new(-32_601, "Subscriptions require a unary WebSocket request")}

  defp run_batch_item(%{work: %{method: "eth_chainId", params: []} = work}, _socket, _scope),
    do: local_chain_id(work.profile, work.chain_id, work.profile_admission)

  defp run_batch_item(%{work: work} = item, socket, scope) do
    flags = Map.take(item, [:client_deadline?, :short_deadline?])
    execute_item(struct!(work, flags), socket, scope)
  end

  @doc false
  @spec local_chain_id(
          String.t(),
          pos_integer(),
          Lasso.Config.ConfigStore.profile_admission() | nil
        ) ::
          {:ok, String.t()} | {:error, term()}
  def local_chain_id(profile, chain_id, admission) do
    case Selection.capture(profile, chain_id, admission) do
      {:unavailable, %{catalog_status: :profile_not_found}} ->
        {:error, Lasso.Config.ProfileValidator.unknown_profile(profile)}

      {:ok, _, _} ->
        {:ok, "0x" <> Integer.to_string(chain_id, 16)}

      _ ->
        {:error, "Chain not configured: #{chain_id}"}
    end
  end

  # The notification owner and socket teardown share this claim.
  def claim_outcome(%{notification_settlement: claim}),
    do: :atomics.compare_exchange(claim, 1, 0, 1) == :ok

  def claim_outcome(_item), do: true

  defp finish_notification(%{notification_settlement: _} = item, result, settlement) do
    completion = BatchResult.finish(item, result, settlement, nil)
    if claim_outcome(item), do: RequestOutcome.publish(completion.outcome)

    Capacity.release(result, :batch_serialized)
    :ok
  end

  defp finish_notification(_item, result, _settlement), do: result

  defp settled?(%{notification_settlement: claim}), do: :atomics.get(claim, 1) == 1
  defp settled?(_item), do: false

  defp batch_reply(results, settlement, requested_profile) do
    items =
      for {item, result} <- results, not settled?(item) do
        BatchResult.finish(item, result, settlement, requested_profile)
      end

    frames =
      for %{respond?: true, response: response} <- items do
        {:ok, bytes} = Response.to_bytes(response)
        bytes
      end

    settled =
      Enum.map(items, &Map.take(&1, [:outcome, :meta_outcome, :respond?, :request_id, :meta]))

    lease =
      Enum.find_value(items, fn item -> if item.respond?, do: Capacity.lease(item.response) end)

    payload = if frames != [], do: IO.iodata_to_binary(["[", Enum.intersperse(frames, ","), "]"])

    case if(lease, do: UpstreamAdmission.reserve_retention(lease, byte_size(payload)), else: :ok) do
      :ok ->
        Enum.each(items, fn %{response: response} ->
          if Capacity.lease(response) != lease, do: Capacity.release(response, :batch_serialized)
        end)

        {:ok, %{raw_bytes: payload, capacity_lease: lease}, %{batch_items: settled}}

      {:error, _} ->
        {:error, :response_handoff_failed, %{batch_items: settled}}
    end
  end

  defp execute_item(work, socket_pid, scope) do
    context =
      RequestContext.new(work.chain_id, work.method, work.params,
        request_id: work.op_id,
        actor_scope: work.actor_scope,
        transport: :ws,
        strategy: work.strategy,
        plug_start_time: work.started_at_us
      )

    timeout_ms = div(ExecutionScope.deadline_us(scope) - work.started_at_us + 999, 1_000)

    opts = %RequestOptions{
      profile: work.profile,
      profile_admission: work.profile_admission,
      strategy: work.strategy,
      timeout_ms: timeout_ms,
      client_deadline?: work.client_deadline?,
      short_deadline?: work.short_deadline?,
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

    with_subscription_scope(work, scope, context, fn guard ->
      with {:ok, key} <- SubscriptionParams.subscribe_key(work.params),
           request_id <-
             SubscriptionRouter.subscribe_request(work.profile, work.chain_id, key,
               provider_id: work.provider_id,
               profile_admission: work.profile_admission,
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

    with_subscription_scope(work, scope, context, fn guard ->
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
         %Work{method: "eth_unsubscribe", params: [subscription_id]} = work,
         scope,
         _socket_pid,
         context,
         _opts
       )
       when is_binary(subscription_id) do
    with_subscription_scope(work, scope, context, fn _guard ->
      {:ok, {:subscription_missing, false}, RequestContext.record_success(context, false)}
    end)
  end

  defp execute(%Work{method: method} = work, scope, _socket_pid, context, _opts)
       when method in ["eth_subscribe", "eth_unsubscribe"] do
    with_subscription_scope(work, scope, context, fn _guard ->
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

  defp with_subscription_scope(work, scope, context, operation) do
    guard = ExecutionScope.open(scope)

    try do
      if ExecutionScope.caller_alive?(guard) and
           System.monotonic_time(:microsecond) < ExecutionScope.deadline_us(scope) do
        operation.(guard)
      else
        error = unauthorized_error(work)
        {:error, error, RequestContext.record_error(context, error)}
      end
    after
      ExecutionScope.close(guard)
    end
  end

  # A caller that is gone reads no reply, so what a client's deadline leaves here is a timeout.
  defp unauthorized_error(work) do
    if client_deadline?(work),
      do: Helpers.client_timeout_error(),
      else: subscription_error("Subscription request is no longer authorized", :unavailable)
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
