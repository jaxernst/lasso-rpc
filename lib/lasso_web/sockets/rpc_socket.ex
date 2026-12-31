defmodule LassoWeb.RPCSocket do
  @moduledoc """
  Raw JSON-RPC WebSocket handler for standard Ethereum json rpc clients.

  Implements Phoenix.Socket.Transport behavior to handle raw WebSocket frames
  instead of Phoenix Channel protocol.

  **Protocol:**
  - Client sends: `{"jsonrpc":"2.0","method":"eth_subscribe","params":["newHeads"],"id":1}`
  - Server responds: `{"jsonrpc":"2.0","id":1,"result":"0xabc123..."}`
  - Server pushes: `{"jsonrpc":"2.0","method":"eth_subscription","params":{...}}`

  **Supported Methods:**
  - `eth_subscribe` - Create subscription (newHeads, logs)
  - `eth_unsubscribe` - Cancel subscription
  - All read-only methods (`eth_blockNumber`, `eth_getLogs`, etc.)
  """

  @behaviour Phoenix.Socket.Transport
  require Logger

  alias Lasso.RPC.Response.Capacity
  alias Lasso.Config.{ChainConfig, ConfigStore, MethodPolicy, ProfileValidator}
  alias Lasso.Core.Request.ByteBudget
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.RequestValidator
  alias Lasso.RPC.{Observability, ReplyProjection, RequestContext, RequestOutcome, Response}
  alias Lasso.RPC.Strategies.Registry, as: StrategyRegistry
  alias LassoWeb.RPC.{Admission, Helpers}
  alias LassoWeb.RPCSocket.ItemOwner

  # Heartbeat configuration (aggressive keepalive for subscription connections)
  # Send ping every 30 seconds
  @heartbeat_interval 30_000
  # Expect pong within 5 seconds (more aggressive than 10)
  @heartbeat_timeout 5_000
  # Allow 2 missed heartbeats before closing (stricter than 3)
  @max_missed_heartbeats 2
  @max_forwarded_items 32
  @max_subscriptions 128
  @default_forwarded_byte_limit 32 * 1_024 * 1_024
  @max_item_owner_count 9_223_372_036_854_775_807
  @item_owner_counts %{
    byte_capacity_rejected: 0,
    capacity_rejected: 0,
    orphaned_subscription: 0,
    subscription_capacity_rejected: 0,
    owner_down: 0,
    spawn_failed: 0,
    stale_down: 0,
    stale_subscription_event: 0,
    stale_result: 0
  }

  ## Phoenix.Socket.Transport callbacks

  @impl true
  def child_spec(_opts) do
    # Return :ignore since we don't need a persistent process
    :ignore
  end

  @impl true
  def connect(transport_info) do
    client_ip = extract_client_ip(transport_info)
    connection_id = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    params = transport_info[:params] || %{}
    connect_info = transport_info[:connect_info] || %{}
    uri = connect_info[:uri]
    chain_identifier = params["chain_id"] || "ethereum"

    {strategy, provider_id} = extract_routing_params(uri, params)

    admission = Admission.configured()

    with {:ok, %{profile: profile_id, strategy: strategy} = route, scope} <-
           connect_route(admission, transport_info, params["profile"], connection_id, strategy),
         {:ok, profile_meta} <- ConfigStore.get_profile(profile_id),
         {:ok, profile_slug} <- profile_display(admission, profile_meta),
         {:ok, chain_id} <- resolve_chain_id(profile_meta.profile_id, chain_identifier),
         :ok <-
           validate_provider_override(
             profile_meta.profile_id,
             chain_id,
             provider_id,
             connection_id
           ) do
      socket_state = %{
        profile: profile_meta.profile_id,
        profile_scope: profile_meta.scope,
        actor_scope: RequestOutcome.actor_scope(scope),
        admission: admission,
        admission_notify: route[:notify],
        profile_slug: profile_slug,
        requested_profile: params["profile"],
        chain_id: chain_id,
        strategy: strategy,
        provider_id: provider_id,
        client_timeout_ms: Helpers.parse_timeout_ms(params["timeout_ms"]),
        subscriptions: %{},
        orphaned_subscription_count: 0,
        pending_subscription_adds: 0,
        forwarded_items: %{},
        forwarded_monitors: %{},
        forwarded_bytes: 0,
        forwarded_byte_limit:
          Application.get_env(
            :lasso,
            :ws_connection_inflight_byte_limit,
            @default_forwarded_byte_limit
          ),
        forwarded_item_counts: @item_owner_counts,
        item_owner_module: ItemOwner,
        client_pid: self(),
        heartbeat_ref: nil,
        missed_heartbeats: 0,
        last_ping_time: nil,
        connection_id: connection_id,
        client_ip: client_ip
      }

      routing_info = build_routing_info(strategy, provider_id)

      Logger.info(
        "JSON-RPC WebSocket client connected: #{profile_slug}:#{chain_id}#{routing_info} (id: #{connection_id}, ip: #{client_ip})"
      )

      {:ok, socket_state}
    else
      {:error, %JError{}} = error ->
        error

      {:error, {_, _, %JError{}}} = error ->
        error

      reason ->
        Logger.warning("WebSocket connection rejected: #{inspect(reason)}",
          connection_id: connection_id,
          client_ip: client_ip
        )

        :error
    end
  end

  defp connect_route(admission, transport, profile, connection, strategy) do
    case admission do
      nil ->
        with {:ok, profile_id} <- validate_profile(profile, connection),
             do: {:ok, %{profile: profile_id, strategy: strategy}, nil}

      adapter ->
        Admission.invoke(adapter, {:connect, transport})
    end
  end

  defp profile_display(nil, %{scope: :system, slug: slug}), do: {:ok, slug}
  defp profile_display(nil, _meta), do: {:error, :not_found}
  defp profile_display(_admission, %{profile_id: profile_id}), do: {:ok, profile_id}

  @doc false
  def connect_error(conn, %JError{} = error), do: connect_error(conn, {403, [], error})

  def connect_error(conn, {status, headers, %JError{} = error}) do
    conn
    |> Plug.Conn.merge_resp_headers(headers)
    |> Plug.Conn.put_status(status)
    |> Phoenix.Controller.json(JError.to_response(error, nil))
  end

  @doc """
  Closes a connected socket for a host decision.

  The socket closes with code 1008 and `reason`, or "Access revoked" when `reason` is not a
  UTF-8 binary of at most 123 bytes. `code:` sets another sendable close code (1000, 1001,
  1008, 1011 to 1013, or 3000 to 4999), and `frame:` delivers one UTF-8 text frame, such as a
  JSON-RPC error, to the client before the CLOSE frame. Invalid options raise `ArgumentError`
  before anything is sent.
  """
  @spec close(pid(), String.t(), keyword()) :: :ok
  def close(pid, reason, opts \\ []) do
    unless Admission.valid_close_opts?(opts), do: raise(ArgumentError, "invalid close options")
    send(pid, {:rpc_host_close, reason, opts})
    :ok
  end

  defp host_close(reason, opts, state) do
    message =
      if is_binary(reason) and byte_size(reason) <= 123 and String.valid?(reason),
        do: reason,
        else: "Access revoked"

    close = {Keyword.get(opts, :code, 1008), message}

    case Keyword.fetch(opts, :frame) do
      {:ok, frame} -> {:stop, :host_closed, close, [{:text, frame}], state}
      :error -> {:stop, :host_closed, close, state}
    end
  end

  defp validate_profile(profile_param, connection_id) do
    case ProfileValidator.validate_with_default(profile_param) do
      {:ok, validated} ->
        {:ok, validated}

      {:error, error_type, message} ->
        Logger.warning("WebSocket connection rejected: #{message}",
          error_type: error_type,
          provided_profile: profile_param,
          connection_id: connection_id
        )

        :error
    end
  end

  defp validate_provider_override(_profile, _chain, nil, _connection_id), do: :ok

  defp validate_provider_override(profile, chain_id, provider_id, connection_id) do
    case ConfigStore.get_provider(profile, chain_id, provider_id) do
      {:ok, _provider} ->
        :ok

      {:error, _} ->
        Logger.warning("WebSocket connection rejected: provider not found",
          provided_provider: provider_id,
          chain_id: chain_id,
          profile: profile,
          connection_id: connection_id
        )

        :error
    end
  end

  @impl true
  def init(state) do
    if is_pid(state.admission_notify),
      do: send(state.admission_notify, {:lasso_socket_connected, self(), state.actor_scope})

    # Start heartbeat timer
    heartbeat_ref = Process.send_after(self(), :send_heartbeat, @heartbeat_interval)

    {:ok, %{state | heartbeat_ref: heartbeat_ref}}
  end

  @impl true
  def handle_in({text, [opcode: :text]}, state) do
    started_at_us = System.monotonic_time(:microsecond)

    case ByteBudget.reserve(byte_size(text), self()) do
      {:ok, reservation} ->
        handle_budgeted_text(text, state, started_at_us, reservation)

      {:error, _reason} ->
        state = count_item_owner(state, :byte_capacity_rejected)
        capacity_response(state)
    end
  end

  @impl true
  def handle_in(_, state) do
    # Ignore other non-text frames (binary, etc)
    {:ok, state}
  end

  @impl true
  def handle_control({_payload, [opcode: :pong]}, state) do
    # Handle pong response from client - reset heartbeat counter and cancel timeout
    Logger.debug("[Client←] Received pong from downstream client")

    # Cancel the pending heartbeat timeout since we received the pong
    if state.heartbeat_ref, do: Process.cancel_timer(state.heartbeat_ref)

    # Schedule the next heartbeat
    heartbeat_ref = Process.send_after(self(), :send_heartbeat, @heartbeat_interval)

    {:ok, %{state | missed_heartbeats: 0, last_ping_time: nil, heartbeat_ref: heartbeat_ref}}
  end

  @impl true
  def handle_control({_payload, [opcode: :ping]}, state) do
    # Client sent us a ping - respond with pong (standard keepalive behavior)
    Logger.debug("[Client←] Received ping from client, responding with pong")
    {:reply, :ok, {:pong, ""}, state}
  end

  @impl true
  def handle_info({:rpc_host_close, reason, opts}, state), do: host_close(reason, opts, state)

  @impl true
  def handle_info(
        {:subscription_event, payload, {:continuity_delivery, bytes}},
        state
      )
      when is_integer(bytes) and bytes >= 0 do
    result = handle_subscription_event(payload, state)

    Lasso.Core.Streaming.ContinuityBudget.release_delivery(
      Lasso.Core.Streaming.ContinuityBudget,
      self(),
      bytes
    )

    result
  end

  def handle_info(
        {:subscription_event, %{"params" => %{"subscription" => _subscription_id}} = payload},
        state
      ) do
    handle_subscription_event(payload, state)
  end

  def handle_info({:subscription_event, _payload}, state) do
    {:ok, count_item_owner(state, :stale_subscription_event)}
  end

  @impl true
  def handle_info({:subscription_terminated, subscription_id, :continuity_exhausted}, state) do
    if Map.has_key?(state.subscriptions, subscription_id) do
      {:stop, :continuity_exhausted, {1011, "Lasso subscription continuity exhausted"}, state}
    else
      {:ok, state}
    end
  end

  def handle_info({:subscription_terminated, subscription_id, :slow_consumer}, state) do
    if Map.has_key?(state.subscriptions, subscription_id) do
      {:stop, :slow_consumer, {1013, "Lasso subscription client too slow"}, state}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_info({:send_notification, notification_json}, state) do
    # Send metadata notification as separate WebSocket frame
    {:push, {:text, notification_json}, state}
  end

  @impl true
  def handle_info({:rpc_item_result, item_ref, owner_pid, result}, state)
      when is_reference(item_ref) and is_pid(owner_pid) do
    case Map.get(state.forwarded_items, item_ref) do
      %{pid: ^owner_pid} = item ->
        Process.demonitor(item.monitor, [:flush])
        state = remove_forwarded_item(state, item_ref, item)
        handle_forwarded_result(Capacity.accept(result, owner_pid, item_ref), item, state)

      _missing_or_stale ->
        Capacity.reject(result, owner_pid, item_ref, :stale_socket_result)
        {:ok, count_item_owner(state, :stale_result)}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, owner_pid, reason}, state)
      when is_reference(monitor) and is_pid(owner_pid) do
    case Map.get(state.forwarded_monitors, monitor) do
      nil ->
        {:ok, count_item_owner(state, :stale_down)}

      item_ref ->
        case Map.get(state.forwarded_items, item_ref) do
          %{pid: ^owner_pid, monitor: ^monitor} = item ->
            state =
              state
              |> maybe_record_orphaned_subscription(item)
              |> remove_forwarded_item(item_ref, item)
              |> count_item_owner(:owner_down)

            owner_down_response(item, state, reason)

          _missing_or_stale ->
            state = count_item_owner(state, :stale_down)
            {:ok, %{state | forwarded_monitors: Map.delete(state.forwarded_monitors, monitor)}}
        end
    end
  end

  @impl true
  def handle_info(:send_heartbeat, state) do
    # Send ping frame and set timeout for pong response
    Logger.debug("[Client→] Sending heartbeat ping to downstream client")

    # Cancel existing timeout if any
    if state.heartbeat_ref, do: Process.cancel_timer(state.heartbeat_ref)

    # Send ping frame (empty payload)
    ping_frame = {:ping, ""}

    # Set timeout for pong response
    timeout_ref = Process.send_after(self(), :heartbeat_timeout, @heartbeat_timeout)

    {:push, ping_frame,
     %{state | heartbeat_ref: timeout_ref, last_ping_time: System.monotonic_time(:millisecond)}}
  end

  @impl true
  def handle_info(:heartbeat_timeout, state) do
    # Pong not received within timeout - increment missed counter
    missed = state.missed_heartbeats + 1

    Logger.warning(
      "Client heartbeat timeout - missed #{missed}/#{@max_missed_heartbeats} heartbeats"
    )

    if missed >= @max_missed_heartbeats do
      Logger.error("Too many missed client heartbeats (#{missed}), closing connection")
      # Close with proper WebSocket code: 1002 = Protocol Error (failed to respond to pings)
      {:stop, {:shutdown, {1002, "Heartbeat timeout - no pong responses"}}, state}
    else
      # Schedule next heartbeat
      heartbeat_ref = Process.send_after(self(), :send_heartbeat, @heartbeat_interval)
      {:ok, %{state | missed_heartbeats: missed, heartbeat_ref: heartbeat_ref}}
    end
  end

  @impl true
  def handle_info(_msg, state) do
    {:ok, state}
  end

  @impl true
  def terminate(reason, state) do
    Logger.debug("WebSocket terminated: #{inspect(reason)}")

    # Cancel heartbeat timer
    if state.heartbeat_ref, do: Process.cancel_timer(state.heartbeat_ref)

    Enum.each(state.forwarded_items, fn {_item_ref, item} ->
      release_item_reservation(item)
      publish_pending(item, state, :caller_gone, nil)
    end)

    :ok
  end

  ## JSON-RPC handling

  defp handle_budgeted_text(text, state, started_at_us, reservation) do
    case Jason.decode(text) do
      {:ok, requests} when is_list(requests) ->
        handle_batch(requests, state, started_at_us, reservation)

      {:ok, decoded} ->
        case RequestValidator.validate(decoded) do
          {:ok, request} ->
            with_admission(state, request, started_at_us, reservation, fn route ->
              handle_json_rpc(request, state, route, started_at_us, reservation)
            end)

          {:invalid, error, response_id} ->
            ByteBudget.release(reservation)
            outcome = note_local_outcome(state, method_of(decoded), :local_error, error)

            cond do
              RequestValidator.notification?(decoded) ->
                {:ok, state}

              is_map(decoded) ->
                {:reply, :ok, reply_frame(error, outcome, response_id, state), state}

              true ->
                {:reply, :ok, frame(error, response_id), state}
            end
        end

      {:error, _reason} ->
        ByteBudget.release(reservation)
        error = JError.new(-32_700, "Parse error")
        note_local_outcome(state, nil, :local_error, error)
        {:reply, :ok, frame(error, nil), state}
    end
  end

  defp with_admission(state, message, started, reservation, run) do
    case state.admission do
      nil ->
        admit_current_route(state, message, started, reservation, connection_route(state), run)

      adapter ->
        requests = List.wrap(message)

        methods =
          for request <- requests,
              {:ok, rpc} <- [RequestValidator.validate(request)],
              do: rpc["method"]

        case Admission.invoke(adapter, {:message, methods, length(requests), state.actor_scope}) do
          {:ok, %{profile: profile, strategy: granted}, scope} ->
            strategy = strategy_for(state, profile, granted)
            route = {profile, strategy, RequestOutcome.actor_scope(scope), nil}

            # As granted first: a reload between two resolutions would tell equal routes apart.
            if subscription_message?(message) and
                 {profile, granted} != {state.profile, state.strategy} and
                 {profile, strategy} !=
                   {state.profile, strategy_for(state, state.profile, state.strategy)} do
              ByteBudget.release(reservation)
              error = JError.new(-32_002, "Subscription route requires reconnecting")
              refusal(message, state, started, error, route)
            else
              admit_current_route(state, message, started, reservation, route, run)
            end

          {:error, error} ->
            ByteBudget.release(reservation)
            refusal(message, state, started, error, connection_route(state))
        end
    end
  end

  defp admit_current_route(
         state,
         message,
         started,
         reservation,
         {profile, strategy, actor, nil} = route,
         run
       ) do
    snapshot = Lasso.Providers.Catalog.snapshot()
    scope = if profile == state.profile, do: Map.get(state, :profile_scope, :system)

    case ConfigStore.get_profile(snapshot, profile, scope) do
      {:ok, meta} ->
        run.({profile, strategy, actor, {profile, meta.scope}})

      {:error, :not_found} ->
        ByteBudget.release(reservation)
        refusal(message, state, started, ProfileValidator.unknown_profile(profile), route)
    end
  end

  defp connection_route(state) do
    strategy = strategy_for(state, state.profile, state.strategy)
    {state.profile, strategy, state.actor_scope, nil}
  end

  # Resolved per message, so a config reload reaches open connections.
  defp strategy_for(state, profile, named),
    do: named || StrategyRegistry.default_strategy(profile, state.chain_id, state.provider_id)

  defp subscription_message?(%{"method" => method}),
    do: method in ["eth_subscribe", "eth_unsubscribe"]

  defp subscription_message?(_), do: false

  defp handle_batch(requests, state, started, reservation) do
    if requests == [] or length(requests) > Helpers.max_batch_requests() do
      ByteBudget.release(reservation)

      error =
        if requests == [],
          do: JError.new(-32_600, "Invalid Request"),
          else: Helpers.batch_too_large(length(requests))

      if RequestOutcome.configured?() do
        op_id = RequestContext.new_request_id()

        RequestOutcome.envelope(op_id, nil, error.code, error.category, :ws)
        |> Map.put(:actor_scope, state.actor_scope)
        |> RequestOutcome.put_admitted_profile(state.profile)
        |> RequestOutcome.publish()
      end

      {:reply, :ok, frame(error, nil), state}
    else
      with_admission(state, requests, started, reservation, fn route ->
        items = Enum.with_index(requests, &batch_item(&1, &2, state, route, started))

        pending =
          Enum.map(
            items,
            &Map.take(&1, [
              :index,
              :op_id,
              :method,
              :respond?,
              :request_id,
              :notification_settlement
            ])
          )

        settlement = outcome_context(state, route)

        start_forwarded_item(
          state,
          {:batch, items, settlement, state.requested_profile},
          %{pending: pending, settlement: settlement},
          reservation
        )
      end)
    end
  end

  defp refusal(requests, state, started, error, route) when is_list(requests) do
    items = Enum.with_index(requests, &batch_item(&1, &2, state, route, started))

    as_reply(
      item_error(
        %{pending: items, settlement: outcome_context(state, route)},
        state,
        :local_error,
        error,
        0
      )
    )
  end

  defp refusal(request, state, _started, error, route) do
    outcome = note_local_outcome(state, method_of(request), :local_error, error, route)

    if Map.has_key?(request, "id"),
      do: {:reply, :ok, reply_frame(error, outcome, request["id"], state), state},
      else: {:ok, state}
  end

  defp batch_item(request, index, state, route, started) do
    op_id = RequestContext.new_request_id()

    {id, respond?, result} =
      case RequestValidator.validate(request) do
        {:ok, %{"method" => method} = rpc} ->
          id = rpc["id"]
          respond? = Map.has_key?(rpc, "id")

          work =
            unary_work(state, route, method, rpc["params"] || [], id, respond?, started, op_id)

          {id, respond?,
           %{
             work: %{work | batch_position: index},
             arrived_us: started,
             timeout_ms: MethodPolicy.timeout_for(method, work.profile, work.chain_id),
             client_timeout_ms: work.client_timeout_ms,
             meta: lasso_meta_mode(rpc["lasso_meta"])
           }}

        {:invalid, error, id} ->
          {id, not RequestValidator.notification?(request), %{result: {:error, error}}}
      end

    result =
      if not respond? and RequestOutcome.configured?(),
        do: Map.put(result, :notification_settlement, :atomics.new(1, [])),
        else: result

    Map.merge(result, %{
      index: index,
      op_id: op_id,
      method: method_of(request),
      request_id: id,
      respond?: respond?
    })
  end

  defp handle_json_rpc(%{"method" => method} = request, state, route, started_at_us, reservation) do
    # Extract lasso_meta preference (notify or nil - inline mode removed)
    lasso_meta_mode = lasso_meta_mode(request["lasso_meta"])

    # Normalize params to list (JSON-RPC params can be null)
    params = Map.get(request, "params", []) || []
    id = Map.get(request, "id")
    respond? = Map.has_key?(request, "id")

    if local_request?(method, params) do
      ByteBudget.release(reservation)

      {profile, strategy, actor_scope, profile_admission} = route

      ctx =
        RequestContext.new(state.chain_id, method, params,
          transport: :ws,
          strategy: strategy,
          actor_scope: actor_scope,
          plug_start_time: started_at_us
        )

      ctx = RequestOutcome.put_admitted_profile(ctx, profile)

      method
      |> handle_rpc_method(params, state, profile, profile_admission, ctx)
      |> handle_local_result(id, respond?, lasso_meta_mode)
    else
      work =
        unary_work(
          state,
          route,
          method,
          params,
          id,
          respond?,
          started_at_us,
          RequestContext.new_request_id()
        )

      item = %{
        actor_scope: work.actor_scope,
        profile: work.profile,
        id: id,
        op_id: work.op_id,
        method: method,
        respond?: respond?,
        subscription_add?: method == "eth_subscribe",
        lasso_meta_mode: lasso_meta_mode
      }

      start_forwarded_item(state, work, item, reservation)
    end
  end

  ## RPC method handlers

  defp handle_rpc_method("eth_chainId", [], state, profile, profile_admission, ctx) do
    case ItemOwner.local_chain_id(profile, state.chain_id, profile_admission) do
      {:ok, chain_id} ->
        updated_ctx = RequestContext.record_success(ctx, chain_id)
        {:ok, chain_id, state, updated_ctx}

      {:error, reason} ->
        updated_ctx = RequestContext.record_error(ctx, reason)
        {:error, reason, state, updated_ctx}
    end
  end

  ## Helper functions

  defp handle_subscription_event(
         %{"params" => %{"subscription" => subscription_id}} = payload,
         state
       ) do
    if Map.has_key?(state.subscriptions, subscription_id) do
      adapter = state.admission

      case adapter && Admission.invoke(adapter, {:delivery, subscription_id, state.actor_scope}) do
        allowed when allowed in [nil, :ok] -> push_subscription_event(payload, state)
        {:close, reason} -> host_close(reason, [], state)
        {:close, reason, opts} -> host_close(reason, opts, state)
        _ -> host_close("Subscription admission unavailable", [], state)
      end
    else
      {:ok, count_item_owner(state, :stale_subscription_event)}
    end
  end

  defp handle_subscription_event(_payload, state),
    do: {:ok, count_item_owner(state, :stale_subscription_event)}

  defp push_subscription_event(payload, state) do
    case Jason.encode(payload) do
      {:ok, json} ->
        {:push, {:text, json}, state}

      {:error, reason} ->
        Logger.error("Failed to encode subscription event: #{inspect(reason)}")
        {:ok, state}
    end
  end

  defp unary_work(
         state,
         {profile, strategy, actor_scope, profile_admission},
         method,
         params,
         id,
         respond?,
         started_at_us,
         op_id
       ) do
    %ItemOwner.Work{
      chain_id: state.chain_id,
      actor_scope: actor_scope,
      op_id: op_id,
      method: method,
      params: params,
      profile: profile,
      profile_admission: profile_admission,
      strategy: strategy,
      provider_id: state.provider_id,
      client_timeout_ms: client_timeout_ms(state, method),
      jsonrpc_id: id,
      jsonrpc_id_present?: respond?,
      subscription_known?: subscription_known?(state, method, params),
      started_at_us: started_at_us
    }
  end

  # Both subscription operations keep their normal limits. Clients setting up the same
  # subscription can share one upstream attempt, which ends at the shortest deadline among them,
  # so one client's timeout must not set it.
  defp client_timeout_ms(_state, method) when method in ["eth_subscribe", "eth_unsubscribe"],
    do: nil

  defp client_timeout_ms(state, _method), do: state.client_timeout_ms

  defp start_forwarded_item(state, work, item, reservation) do
    item_ref = make_ref()

    started =
      cond do
        map_size(state.forwarded_items) >= @max_forwarded_items ->
          {:error, :capacity_rejected}

        state.forwarded_bytes + reservation.bytes > state.forwarded_byte_limit ->
          {:error, :byte_capacity_rejected}

        item[:subscription_add?] == true and
            map_size(state.subscriptions) + state.pending_subscription_adds +
              state.orphaned_subscription_count >= @max_subscriptions ->
          {:error, :subscription_capacity_rejected}

        true ->
          state.item_owner_module.start(self(), item_ref, work)
      end

    case started do
      {:ok, owner_pid} ->
        monitor = Process.monitor(owner_pid)

        item = Map.merge(item, %{pid: owner_pid, monitor: monitor, byte_reservation: reservation})

        state = %{
          state
          | forwarded_items: Map.put(state.forwarded_items, item_ref, item),
            forwarded_monitors: Map.put(state.forwarded_monitors, monitor, item_ref),
            forwarded_bytes: state.forwarded_bytes + reservation.bytes,
            pending_subscription_adds:
              increment_pending_subscriptions(state, Map.get(item, :subscription_add?, false))
        }

        {:ok, state}

      {:error, :subscription_capacity_rejected} ->
        ByteBudget.release(reservation)
        state = count_item_owner(state, :subscription_capacity_rejected)
        subscription_capacity_response(item, state)

      {:error, reason} ->
        ByteBudget.release(reservation)

        event =
          if reason in [:capacity_rejected, :byte_capacity_rejected],
            do: reason,
            else: :spawn_failed

        state = count_item_owner(state, event)

        as_reply(item_error(item, state, :local_error, capacity_error(), 0))
    end
  end

  defp handle_local_result({status, value, state, ctx}, id, respond?, mode) do
    item = %{id: id, respond?: respond?, lasso_meta_mode: if(status == :ok, do: mode)}
    as_reply(handle_forwarded_result({status, value, ctx}, item, state))
  end

  defp as_reply({:push, frame, state}), do: {:reply, :ok, frame, state}
  defp as_reply(result), do: result

  defp handle_forwarded_result({:ok, frame, %{batch_items: items}}, _item, state) do
    Enum.each(items, fn %{outcome: outcome, meta_outcome: projected, respond?: respond?} = item ->
      RequestOutcome.publish(outcome)
      maybe_enqueue_metadata(if(respond?, do: item.meta), projected || outcome)
    end)

    if frame.raw_bytes, do: {:push, {:text, frame.raw_bytes}, state}, else: {:ok, state}
  after
    Capacity.release(frame, :websocket_sent)
  end

  # The batch settled but its payload found no byte capacity or its owner exited before the
  # frame was handed over. Each answered item keeps its upstream facts and records the owner
  # error it receives instead, without a second projection.
  defp handle_forwarded_result(
         {:error, :response_handoff_failed, %{batch_items: items}},
         _item,
         state
       ) do
    error = owner_error()

    Enum.each(items, fn %{outcome: outcome, respond?: respond?} ->
      RequestOutcome.publish(
        if respond?, do: RequestOutcome.delivered(outcome, error), else: outcome
      )
    end)

    entries = for %{respond?: true, request_id: id} <- items, do: encode(error, id)
    batch_frame(entries, state)
  end

  defp handle_forwarded_result({:error, :response_handoff_failed, _context}, item, state),
    do: handle_forwarded_result({:error, :response_handoff_failed}, item, state)

  defp handle_forwarded_result({:ok, result, updated_ctx}, item, state) do
    {result, state} = apply_subscription_result(result, state)
    outcome = note_context_outcome(:local_success, nil, updated_ctx, item[:profile])

    if item.respond?,
      do: reply_with_metadata(result, outcome, item, state),
      else: {:ok, state}
  after
    Capacity.release(result, :websocket_sent)
  end

  defp handle_forwarded_result({:error, reason, updated_ctx}, item, state) do
    outcome = note_context_outcome(:local_error, reason, updated_ctx, item[:profile])

    if item.respond?,
      do: reply_with_metadata(JError.from(reason), outcome, item, state),
      else: {:ok, state}
  after
    Capacity.release(reason, :websocket_error_consumed)
  end

  defp handle_forwarded_result(_invalid_result, item, state) do
    state = maybe_record_orphaned_subscription(state, item)
    owner_down_response(item, state, :result_unavailable)
  end

  # The notified metadata describes the reply the client receives once the callback has run.
  defp reply_with_metadata(reply, outcome, item, state) do
    projected = ReplyProjection.project(reply, outcome, item.id, state.requested_profile)

    maybe_enqueue_metadata(
      item.lasso_meta_mode,
      RequestOutcome.projected(outcome, reply, projected)
    )

    {:push, frame(projected, item.id), state}
  end

  defp reply_frame(reply, outcome, id, state),
    do: reply |> ReplyProjection.project(outcome, id, state.requested_profile) |> frame(id)

  defp frame(reply, id), do: {:text, encode(reply, id)}

  defp encode(%Response.Success{raw_bytes: bytes}, _id), do: bytes
  defp encode(%JError{} = error, id), do: Jason.encode!(JError.to_response(error, id))

  defp encode(result, id),
    do: Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})

  defp capacity_response(state) do
    error = capacity_error()
    note_local_outcome(state, nil, :local_error, error)
    {:reply, :ok, frame(error, nil), state}
  end

  defp capacity_error do
    JError.new(-32_008, "Local request capacity unavailable",
      category: :local_capacity_rejection,
      retriable?: true,
      breaker_penalty?: false
    )
  end

  defp subscription_capacity_response(item, state) do
    error =
      JError.new(-32_008, "Subscription capacity unavailable",
        category: :local_capacity_rejection,
        retriable?: false,
        breaker_penalty?: false
      )

    as_reply(item_error(item, state, :local_error, error, 0))
  end

  defp owner_down_response(item, state, reason) do
    ending = if reason == :deadline_expired, do: :deadline, else: :local_error
    item_error(item, state, ending, owner_error(), nil)
  end

  defp owner_error do
    JError.new(-32_000, "Request outcome unavailable after owner exit",
      category: :server_error,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  defp item_error(%{pending: items} = item, state, ending, error, attempts) do
    entries =
      for {%{respond?: true, request_id: id}, outcome} <-
            Enum.zip(items, publish_pending(item, state, ending, error, attempts)),
          do: error |> ReplyProjection.project(outcome, id, state.requested_profile) |> encode(id)

    batch_frame(entries, state)
  end

  defp item_error(item, state, ending, error, attempts) do
    outcome = publish_pending(item, state, ending, error, attempts)

    if item.respond?,
      do: {:push, reply_frame(error, outcome, item.id, state), state},
      else: {:ok, state}
  end

  defp batch_frame([], state), do: {:ok, state}

  defp batch_frame(entries, state),
    do: {:push, {:text, IO.iodata_to_binary(["[", Enum.intersperse(entries, ","), "]"])}, state}

  defp note_context_outcome(ending, value, %{outcome: existing} = ctx, profile) do
    outcome =
      (existing || RequestOutcome.finish(ctx, RequestOutcome.local_terminal(ending, value)))
      |> RequestOutcome.put_admitted_profile(profile)

    RequestOutcome.publish(outcome)
    outcome
  end

  defp note_local_outcome(state, method, ending, error, route \\ nil) do
    if RequestOutcome.configured?() do
      facts =
        state
        |> outcome_context(route || connection_route(state))
        |> Map.merge(%{op_id: RequestContext.new_request_id(), method: method})

      outcome = RequestOutcome.local(ending, error, facts)
      RequestOutcome.publish(outcome)
      outcome
    end
  end

  defp outcome_context(state, {profile, _strategy, scope, _profile_admission}),
    do: outcome_context(state.chain_id, profile, scope)

  defp outcome_context(chain_id, profile, scope) do
    %{actor_scope: scope, chain_id: chain_id, ingress_transport: :ws}
    |> RequestOutcome.put_admitted_profile(profile)
  end

  defp publish_pending(item, state, ending, error, attempts \\ nil)

  defp publish_pending(
         %{pending: items, settlement: settlement},
         _state,
         ending,
         error,
         attempts
       ),
       do: Enum.map(items, &publish_pending_item(&1, settlement, ending, error, attempts))

  defp publish_pending(item, state, ending, error, attempts) do
    settlement = outcome_context(state.chain_id, item[:profile], item[:actor_scope])
    publish_pending_item(item, settlement, ending, error, attempts)
  end

  defp publish_pending_item(item, settlement, ending, error, attempts) do
    if RequestOutcome.configured?() and ItemOwner.claim_outcome(item) do
      facts =
        Map.merge(settlement, %{
          op_id: item[:op_id],
          method: item[:method],
          batch_position: item[:index],
          attempts: attempts
        })

      outcome = RequestOutcome.local(ending, error, facts)
      RequestOutcome.publish(outcome)
      outcome
    end
  end

  defp method_of(%{"method" => method}) when is_binary(method), do: method
  defp method_of(_), do: nil

  defp remove_forwarded_item(state, item_ref, item) do
    release_item_reservation(item)

    %{
      state
      | forwarded_items: Map.delete(state.forwarded_items, item_ref),
        forwarded_monitors: Map.delete(state.forwarded_monitors, item.monitor),
        forwarded_bytes: max(state.forwarded_bytes - reservation_bytes(item), 0),
        pending_subscription_adds:
          decrement_pending_subscriptions(state, Map.get(item, :subscription_add?, false))
    }
  end

  defp release_item_reservation(%{byte_reservation: reservation}) do
    ByteBudget.release(reservation)
  end

  defp release_item_reservation(_item), do: :ok

  defp reservation_bytes(%{byte_reservation: %{bytes: bytes}}), do: bytes
  defp reservation_bytes(_item), do: 0

  defp count_item_owner(state, event) do
    counts =
      Map.update!(state.forwarded_item_counts, event, fn count ->
        min(count + 1, @max_item_owner_count)
      end)

    %{state | forwarded_item_counts: counts}
  end

  defp maybe_enqueue_metadata(:notify, updated_ctx) do
    notification = build_metadata_notification(updated_ctx)
    {:ok, notification_json} = Jason.encode(notification)
    send(self(), {:send_notification, notification_json})
    :ok
  end

  defp maybe_enqueue_metadata(_mode, _updated_ctx), do: :ok

  defp local_request?("eth_chainId", []), do: true
  defp local_request?(_method, _params), do: false

  defp subscription_known?(state, "eth_unsubscribe", [subscription_id]),
    do: Map.has_key?(state.subscriptions, subscription_id)

  defp subscription_known?(_state, _method, _params), do: false

  defp increment_pending_subscriptions(state, true), do: state.pending_subscription_adds + 1
  defp increment_pending_subscriptions(state, false), do: state.pending_subscription_adds

  defp decrement_pending_subscriptions(state, true),
    do: max(state.pending_subscription_adds - 1, 0)

  defp decrement_pending_subscriptions(state, false), do: state.pending_subscription_adds

  defp maybe_record_orphaned_subscription(state, %{subscription_add?: true}) do
    count = min(state.orphaned_subscription_count + 1, @max_subscriptions)

    state
    |> Map.put(:orphaned_subscription_count, count)
    |> count_item_owner(:orphaned_subscription)
  end

  defp maybe_record_orphaned_subscription(state, _item), do: state

  defp apply_subscription_result({:subscription_added, subscription_id}, state) do
    {subscription_id,
     %{state | subscriptions: Map.put(state.subscriptions, subscription_id, true)}}
  end

  defp apply_subscription_result({:subscription_removed, subscription_id, removed?}, state) do
    {removed?, %{state | subscriptions: Map.delete(state.subscriptions, subscription_id)}}
  end

  defp apply_subscription_result({:subscription_missing, false}, state), do: {false, state}
  defp apply_subscription_result(result, state), do: {result, state}

  defp resolve_chain_id(profile, identifier) when is_binary(identifier) do
    case ConfigStore.lookup_chain_id_in_profile(profile, identifier) do
      {:ok, chain_id} -> {:ok, chain_id}
      :not_found -> {:error, "Unknown chain '#{identifier}'"}
    end
  end

  ## Observability helpers

  defp lasso_meta_mode(value) when is_binary(value),
    do: if(String.downcase(value) == "notify", do: :notify)

  defp lasso_meta_mode(_), do: nil

  defp build_metadata_notification(ctx) do
    metadata = Observability.build_client_metadata(ctx)

    %{
      "jsonrpc" => "2.0",
      "method" => "lasso_meta",
      "params" => metadata
    }
  end

  ## Routing parameter extraction

  defp extract_routing_params(nil, _params), do: {nil, nil}

  defp extract_routing_params(uri, _params) when is_binary(uri) do
    # Parse the URI path: /ws/rpc/[strategy|provider|chain_id]/[chain_id|provider_id]
    path_segments =
      uri
      |> String.split("?")
      |> List.first()
      |> String.split("/", trim: true)

    case path_segments do
      ["ws", "rpc", "profile", _profile, segment, _chain] ->
        {Map.get(ChainConfig.strategies(), segment), nil}

      # Pattern: ["ws", "rpc", "provider", provider_id, _chain_id]
      ["ws", "rpc", "provider", provider_id | _] ->
        {nil, provider_id}

      # Pattern: ["ws", "rpc", segment, _chain_id_or_provider]
      # Could be strategy or chain_id - check if it's a known strategy
      ["ws", "rpc", segment, next_segment] ->
        case Map.get(ChainConfig.strategies(), segment) do
          nil ->
            # Not a strategy, treat as ["ws", "rpc", chain_id, provider_id]
            {nil, next_segment}

          strategy_atom ->
            # Valid strategy
            {strategy_atom, nil}
        end

      # Pattern: ["ws", "rpc", _chain_id] - base endpoint
      ["ws", "rpc" | _] ->
        {nil, nil}

      _ ->
        {nil, nil}
    end
  end

  defp extract_routing_params(%URI{} = uri, params) do
    strategy = Helpers.normalize_strategy_token(params["strategy"])
    provider_id = params["provider_id"]

    case {strategy, provider_id} do
      {nil, nil} -> extract_routing_params(uri.path, params)
      routing -> routing
    end
  end

  defp build_routing_info(nil, nil), do: ""
  defp build_routing_info(strategy, nil) when is_atom(strategy), do: " [strategy: #{strategy}]"

  defp build_routing_info(nil, provider_id) when is_binary(provider_id),
    do: " [provider: #{provider_id}]"

  defp build_routing_info(strategy, provider_id)
       when is_atom(strategy) and is_binary(provider_id),
       do: " [strategy: #{strategy}, provider: #{provider_id}]"

  ## Connection tracking helpers

  defp extract_client_ip(transport_info) do
    # Extract client IP from various possible locations in transport_info
    # Phoenix WebSocket transport provides peer information

    cond do
      # Check for x-forwarded-for header (when behind proxy/load balancer)
      # x_headers is a list of tuples like [{"x-forwarded-for", "value"}]
      x_headers = get_in(transport_info, [:connect_info, :x_headers]) ->
        extract_ip_from_headers(x_headers, transport_info)

      # Check for peer data
      peer = get_in(transport_info, [:connect_info, :peer]) ->
        format_ip(peer)

      # Fallback to unknown
      true ->
        "unknown"
    end
  end

  defp extract_ip_from_headers(x_headers, transport_info) do
    case List.keyfind(x_headers, "x-forwarded-for", 0) do
      {"x-forwarded-for", value} ->
        parse_forwarded_for(value)

      nil ->
        extract_ip_from_peer(transport_info)
    end
  end

  defp parse_forwarded_for(value) do
    # Take the first IP if multiple are present
    value
    |> String.split(",")
    |> List.first()
    |> String.trim()
  end

  defp extract_ip_from_peer(transport_info) do
    case get_in(transport_info, [:connect_info, :peer]) do
      nil -> "unknown"
      peer -> format_ip(peer)
    end
  end

  defp format_ip({ip_tuple, _port}) when is_tuple(ip_tuple) do
    # Convert IP tuple to string
    ip_tuple
    |> :inet.ntoa()
    |> to_string()
  end

  defp format_ip(ip) when is_binary(ip) do
    ip
  end

  defp format_ip(_), do: "unknown"
end
