defmodule Lasso.Core.Streaming.InstanceSubscriptionManager do
  @moduledoc """
  Per-socket manager for upstream WebSocket subscriptions.

  One manager per physical socket, living under `Lasso.Providers.SocketSupervisor`.
  Owns the upstream subscription lifecycle (eth_subscribe/eth_unsubscribe),
  connection tracking, staleness detection, and teardown grace period.

  The pool and BlockSync acquire and release membership here through the logical
  instance they route to; instances on one socket share its upstream subscriptions.
  Memberships are keyed by their instance, so one owner may hold the same subscription
  through several instances of a socket and releasing or withdrawing one keeps the others. InstanceSubscriptionRegistry
  delivers events to their registered processes.

  ## Message Flow

      WSConnection receives event
          │
          └─► Ingress send to the socket's manager
                  │
                  └─► InstanceSubscriptionManager
                          │
                          └─► InstanceSubscriptionRegistry.dispatch to consumers
  """

  use GenServer
  require Logger

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.{InstanceEventBus, InstanceSubscriptionRegistry}
  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.Events.Subscription
  alias Lasso.Fleet.Runtime
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Observations.HeadObservation
  alias Lasso.Providers.{Catalog, SocketSupervisor}
  alias Lasso.RPC.{ProviderCapacity, Response}
  alias Lasso.RPC.Transport.WebSocket.Connection

  @cleanup_interval_ms 30_000
  @unsubscribe_timeout_ms 5_000
  @unsubscribe_retry_ms 1_000
  @teardown_grace_period_ms 60_000
  @stale_connection_cleanup_ms 300_000
  @new_subscription_grace_ms 30_000

  @type sub_key :: {:newHeads} | {:logs, map()}

  defstruct [
    :socket_id,
    :chain_id,
    attached: [],
    active_subscriptions: %{},
    retiring: %{},
    unconfirmed_leases: [],
    members: %{},
    retirement_waiters: %{},
    upstream_index: %{},
    connection_state: nil,
    new_heads_staleness_threshold_ms: nil,
    orphan_event_count: 0
  ]

  # Client API

  @doc """
  Starts the manager of a socket's fleet row. The row's attached instances and newHeads
  timeout are refreshed from each fleet publication.
  """
  @spec start_link({String.t(), map()}) :: GenServer.on_start()
  def start_link({socket_id, %{chain_id: chain_id}} = args)
      when is_binary(socket_id) and is_integer(chain_id) and chain_id > 0,
      do: GenServer.start_link(__MODULE__, args, name: via_socket(socket_id))

  @doc "Names the subscription manager of the socket a published instance attaches to."
  @spec via(String.t()) :: {:via, Registry, {atom(), tuple()}}
  def via(instance_id) when is_binary(instance_id),
    do: via_socket(Catalog.ws_socket_id(instance_id))

  @doc "Names a socket's subscription manager by its socket ID."
  @spec via_socket(String.t() | nil) :: {:via, Registry, {atom(), tuple()}}
  def via_socket(socket_id),
    do: {:via, Registry, {Lasso.Registry, {:instance_sub_manager, socket_id}}}

  @spec acquire(String.t(), sub_key()) :: {:ok, :new | :existing} | {:error, term()}
  def acquire(instance, key), do: acquire(instance, key, {self(), key, nil}, 0, 15_000)

  @doc false
  @spec acquire(String.t(), sub_key(), tuple(), non_neg_integer(), pos_integer()) ::
          {:ok, :new | :existing} | {:error, term()}
  def acquire(instance, key, member, generation, timeout) do
    GenServer.call(
      via(instance),
      {:acquire, instance, key, member, generation, timeout},
      timeout + 100
    )
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  @spec release(String.t(), term(), term(), non_neg_integer()) :: :ok
  def release(instance, slot, provider \\ :all, generation \\ 0) do
    GenServer.cast(via(instance), {:release, instance, self(), slot, provider, generation})
  end

  @spec get_status(String.t()) :: map()
  def get_status(instance_id) when is_binary(instance_id) do
    GenServer.call(via(instance_id), :get_status)
  catch
    :exit, _ -> %{error: :not_running}
  end

  # GenServer Callbacks

  @impl true
  def init({socket_id, socket}) do
    Process.flag(:trap_exit, true)
    InstanceEventBus.subscribe(Lasso.Topics.ws_subs_instance(socket_id))
    InstanceEventBus.subscribe(Lasso.Topics.ws_conn_instance(socket_id))

    Process.send_after(self(), :cleanup_check, @cleanup_interval_ms)

    state = %__MODULE__{socket_id: socket_id, chain_id: socket.chain_id}
    {:ok, apply_row(state, SocketSupervisor.row(socket_id, socket))}
  end

  @impl true
  def handle_call(
        {:acquire, instance, key, {pool, slot, attachment}, generation, timeout},
        {caller, _},
        state
      ) do
    if Process.alive?(caller) and Process.alive?(pool) do
      case handle_subscription_call(state, instance, key, attachment, timeout) do
        {:reply, {:ok, _} = result, state} ->
          identity = {key, state.active_subscriptions[key].upstream_id}
          member = {pool, slot, attachment, instance}
          members = Map.put(state.members, member, {identity, generation})
          {:reply, result, %{state | members: members}}

        reply ->
          reply
      end
    else
      {:reply, {:error, :owner_down}, state}
    end
  end

  def handle_call({:await_retirement, {{_, _, _, instance}, _, _} = record, detach?}, from, state) do
    state = state |> reap_members() |> detach_withdrawn(instance)

    {:noreply,
     advance_retirement(put_in(state.retirement_waiters[record], {from, detach?}), record)}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    status = %{
      socket_id: state.socket_id,
      chain_id: state.chain_id,
      connection_state: state.connection_state,
      active_subscriptions:
        Map.new(state.active_subscriptions, fn {sub_key, info} ->
          consumer_count = Enum.count(state.members, &holds?(&1, {sub_key, info.upstream_id}))

          {sub_key,
           %{
             upstream_id: info.upstream_id,
             connection_id: info.connection_id,
             created_at: info.created_at,
             marked_for_teardown: info.marked_for_teardown_at != nil,
             consumer_count: consumer_count
           }}
        end)
    }

    {:reply, status, state}
  end

  defp handle_subscription_call(state, instance, sub_key, attachment, timeout_ms) do
    case state.connection_state do
      nil ->
        {:reply, {:error, :connection_unknown}, state}

      %{status: :disconnected} ->
        {:reply, {:error, :not_connected}, state}

      %{connection_id: current_conn_id} ->
        request = {instance, sub_key, current_conn_id, attachment, timeout_ms}
        handle_subscription_request(state, request)
    end
  end

  @impl true
  def handle_cast({:subscription_ingress_refused, generation, upstream_id}, state) do
    with sub_key when not is_nil(sub_key) <- Map.get(state.upstream_index, upstream_id),
         %{connection_id: ^generation} <- Map.get(state.active_subscriptions, sub_key) do
      {:noreply, shed_subscription(state, upstream_id)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:release, instance, owner, slot, provider, generation}, state) do
    {released, members} =
      Enum.split_with(state.members, fn
        {{^owner, ^slot, _, ^instance}, _} when provider == :all -> true
        {{^owner, ^slot, {_, _, ^provider, _}, ^instance}, _} -> true
        _ -> false
      end)

    {:noreply, state |> release_members(released, members, generation) |> advance_retirements()}
  end

  # An instance withdrawn from this socket loses every membership, including background
  # ones that name no attachment, so its retirement waits for their unsubscribes.
  defp detach_withdrawn(state, instance) do
    if Catalog.ws_socket_id(instance) == state.socket_id do
      state
    else
      {released, members} = Enum.split_with(state.members, &match?({{_, _, _, ^instance}, _}, &1))
      release_members(state, released, members, ConfigStore.route_generation())
    end
  end

  defp reap_members(state) do
    {dead, members} =
      Enum.split_with(state.members, fn {{pid, _, _, _}, _} -> not Process.alive?(pid) end)

    state
    |> release_members(dead, members, ConfigStore.route_generation())
    |> advance_retirements()
  end

  defp release_members(state, released, live, generation) do
    Enum.reduce(released, %{state | members: Map.new(live)}, fn
      {{_, _, attachment, instance}, {{key, upstream_id} = identity, joined}}, acc ->
        records = Runtime.withdrawals(attachment || instance, joined, generation)

        cond do
          records == [] ->
            mark_idle(acc, key)

          Map.has_key?(acc.retiring, identity) ->
            start_teardown(acc, identity, records)

          match?(%{upstream_id: ^upstream_id}, acc.active_subscriptions[key]) and
              not shared?(acc, identity) ->
            start_teardown(acc, identity, records)

          true ->
            acc
        end
    end)
  end

  defp mark_idle(state, key) do
    case state.active_subscriptions[key] do
      %{upstream_id: id, marked_for_teardown_at: nil} ->
        if shared?(state, {key, id}),
          do: state,
          else: put_in(state.active_subscriptions[key].marked_for_teardown_at, now())

      _ ->
        state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def handle_info({:stream_ingress, token, message}, state) do
    Lasso.Core.Streaming.Ingress.consume(token, fn -> handle_info(message, state) end)
  end

  def handle_info({:subscription_event, socket_id, upstream_id, payload, received_at}, state)
      when socket_id == state.socket_id do
    case Map.get(state.upstream_index, upstream_id) do
      nil ->
        orphan_count = state.orphan_event_count + 1

        if orphan_count == 1 or rem(orphan_count, 100) == 0 do
          Logger.debug("Orphaned subscription events",
            socket_id: state.socket_id,
            count: orphan_count
          )
        end

        emit_telemetry(:orphaned_event, state, nil)
        {:noreply, %{state | orphan_event_count: orphan_count}}

      sub_key ->
        case live_event(state, sub_key, payload) do
          {:ok, height} ->
            for instance <- state.attached,
                event = {:instance_subscription_event, instance, sub_key, payload, received_at},
                {:error, refused} <- [
                  InstanceSubscriptionRegistry.dispatch(instance, sub_key, event)
                ],
                {pid, meta} <- refused do
              send(
                pid,
                {:instance_subscription_invalidated, instance, sub_key, :ingress_refused,
                 meta.refusal_signal}
              )
            end

            {:noreply, update_subscription_liveness(state, sub_key, received_at, height)}

          :invalid ->
            emit_telemetry(:invalid_event, state, sub_key)
            {:noreply, state}
        end
    end
  end

  def handle_info(:fleet_published, state) do
    prepared = %{
      instances: state.attached,
      new_heads_timeout_ms: state.new_heads_staleness_threshold_ms
    }

    {:noreply,
     state
     |> apply_row(SocketSupervisor.row(state.socket_id, prepared))
     |> reschedule_new_heads_staleness()}
  end

  def handle_info({:subscription_teardown, identity, ref, result}, state) do
    case state.retiring[identity] do
      {^ref, _, lease, _} when result == :ok ->
        ProviderCapacity.release(lease)
        {:noreply, state |> complete_teardown(identity) |> advance_retirements()}

      {^ref, _, _, _} ->
        Process.send_after(self(), {:retry_unsubscribe, identity, ref}, @unsubscribe_retry_ms)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_unsubscribe, identity, ref}, state) do
    case state.retiring[identity] do
      {^ref, records, lease, instance} ->
        {:noreply, send_unsubscribe(state, identity, records, lease, instance)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:cleanup_check, state) do
    now = System.monotonic_time(:millisecond)

    state = reap_members(state)

    expired =
      for {key, info} <- state.active_subscriptions,
          info.marked_for_teardown_at != nil,
          now - info.marked_for_teardown_at >= @teardown_grace_period_ms,
          do: {key, info.upstream_id}

    state = Enum.reduce(expired, state, &start_teardown(&2, &1))

    connection =
      case state.connection_state do
        %{status: :disconnected, disconnected_at: at}
        when now - at >= @stale_connection_cleanup_ms ->
          nil

        other ->
          other
      end

    Process.send_after(self(), :cleanup_check, @cleanup_interval_ms)
    {:noreply, %{state | connection_state: connection}}
  end

  # Connection established - track state and invalidate stale subscriptions
  def handle_info({:ws_connected, socket_id, connection_id}, state)
      when socket_id == state.socket_id do
    state =
      case state.connection_state do
        %{connection_id: previous, status: :connected} when previous != connection_id ->
          disconnect_subscriptions(state, :connection_replaced)

        _ ->
          state
      end

    conn_state = %{
      connection_id: connection_id,
      status: :connected,
      connected_at: System.monotonic_time(:millisecond)
    }

    {:noreply, %{state | connection_state: conn_state}}
  end

  def handle_info({:ws_disconnected, socket_id, _error}, state)
      when socket_id == state.socket_id do
    handle_disconnect(state)
  end

  def handle_info({:ws_closed, socket_id, _code, _error}, state)
      when socket_id == state.socket_id do
    handle_disconnect(state)
  end

  # Staleness timer - ignore for logs subscriptions
  def handle_info({:staleness_check, {:logs, _filter}, _timer_ref}, state) do
    {:noreply, state}
  end

  def handle_info({:staleness_check, sub_key, timer_ref}, state) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        {:noreply, state}

      %{staleness_timer_ref: current_ref} when current_ref != timer_ref ->
        {:noreply, state}

      %{marked_for_teardown_at: teardown_at} when not is_nil(teardown_at) ->
        {:noreply, state}

      sub_info ->
        handle_stale_subscription(state, sub_key, sub_info)
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: release_subscriptions(state)

  # Private helpers

  defp shed_subscription(state, upstream_id) do
    case Map.get(state.upstream_index, upstream_id) do
      nil ->
        state

      sub_key ->
        invalidate(state, sub_key, :ingress_refused)
        start_teardown(state, {sub_key, upstream_id})
    end
  end

  defp handle_disconnect(state) do
    conn_state = %{
      connection_id: nil,
      status: :disconnected,
      disconnected_at: System.monotonic_time(:millisecond)
    }

    {:noreply,
     disconnect_subscriptions(%{state | connection_state: conn_state}, :provider_disconnected)}
  end

  defp disconnect_subscriptions(state, reason) do
    release_subscriptions(state)

    for {sub_key, info} <- state.active_subscriptions do
      if info.staleness_timer_ref, do: Process.cancel_timer(info.staleness_timer_ref)

      invalidate(state, sub_key, reason)
    end

    advance_retirements(%{
      state
      | active_subscriptions: %{},
        upstream_index: %{},
        members: %{},
        retiring: %{},
        unconfirmed_leases: []
    })
  end

  defp release_subscriptions(state) do
    for {_, info} <- state.active_subscriptions,
        do: ProviderCapacity.release(info[:capacity_lease])

    for {_, {_, _, lease, _}} <- state.retiring, do: ProviderCapacity.release(lease)
    for lease <- state.unconfirmed_leases, do: ProviderCapacity.release(lease)
    :ok
  end

  defp handle_subscription_request(state, {_, sub_key, current_conn_id, _, _} = request) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        create_new_subscription(state, request)

      %{marked_for_teardown_at: nil, connection_id: ^current_conn_id} ->
        {:reply, {:ok, :existing}, state}

      %{marked_for_teardown_at: nil, connection_id: _stale_conn_id} = sub_info ->
        Logger.info("Detected stale subscription, recreating",
          socket_id: state.socket_id,
          sub_key: inspect(sub_key)
        )

        emit_telemetry(:stale_subscription_detected, state, sub_key)
        ProviderCapacity.release(sub_info[:capacity_lease])
        state = remove_subscription(state, sub_key, sub_info.upstream_id)
        create_new_subscription(state, request)

      %{connection_id: ^current_conn_id} = sub_info ->
        Logger.debug("Cancelling teardown for subscription",
          socket_id: state.socket_id,
          sub_key: inspect(sub_key)
        )

        new_sub_info = %{sub_info | marked_for_teardown_at: nil}
        new_subs = Map.put(state.active_subscriptions, sub_key, new_sub_info)
        {:reply, {:ok, :existing}, %{state | active_subscriptions: new_subs}}

      %{upstream_id: upstream_id} = sub_info ->
        ProviderCapacity.release(sub_info[:capacity_lease])
        state = remove_subscription(state, sub_key, upstream_id)
        create_new_subscription(state, request)
    end
  end

  defp remove_subscription(state, sub_key, upstream_id) do
    case Map.get(state.active_subscriptions, sub_key) do
      %{staleness_timer_ref: ref} when not is_nil(ref) -> Process.cancel_timer(ref)
      _ -> :ok
    end

    new_subs = Map.delete(state.active_subscriptions, sub_key)
    new_index = Map.delete(state.upstream_index, upstream_id)
    %{state | active_subscriptions: new_subs, upstream_index: new_index}
  end

  defp create_new_subscription(
         state,
         {instance, sub_key, connection_id, attachment, timeout_ms}
       ) do
    decision =
      with {:ok, projection} <- committed_attachment(state, instance, attachment),
           {:ok, lease} <-
             ProviderCapacity.acquire(:subscription, fn ->
               subscription_facts(state, instance, sub_key, attachment, projection)
             end) do
        subscribe_with_lease(state.socket_id, instance, sub_key, timeout_ms, lease)
      end

    case decision do
      {:ok, upstream_id, lease} ->
        now = System.monotonic_time(:millisecond)

        staleness_timer_ref =
          schedule_staleness_check(state, sub_key, first_event_threshold_ms(state))

        sub_info = %{
          upstream_id: upstream_id,
          instance: instance,
          capacity_lease: lease,
          connection_id: connection_id,
          created_at: now,
          marked_for_teardown_at: nil,
          last_event_at: now,
          last_height: first_height(state, sub_key),
          event_received?: false,
          staleness_timer_ref: staleness_timer_ref
        }

        new_subs = Map.put(state.active_subscriptions, sub_key, sub_info)
        new_index = Map.put(state.upstream_index, upstream_id, sub_key)

        Logger.info("Created upstream subscription",
          socket_id: state.socket_id,
          sub_key: inspect(sub_key),
          upstream_id: upstream_id,
          connection_id: connection_id
        )

        emit_telemetry(:subscription_created, state, sub_key)

        {:reply, {:ok, :new},
         %{state | active_subscriptions: new_subs, upstream_index: new_index}}

      {:deny, retry, reason} ->
        {:reply, {:error, {:provider_capacity, retry, reason}}, state}

      {:unconfirmed, error, lease} ->
        {:reply, {:error, error},
         %{state | unconfirmed_leases: [lease | state.unconfirmed_leases]}}

      {:error, reason} ->
        Logger.debug("Failed to create upstream subscription",
          socket_id: state.socket_id,
          sub_key: inspect(sub_key),
          reason: ConfiguredValues.inspect_masked(reason, Catalog.configured_values(instance))
        )

        {:reply, {:error, reason}, state}
    end
  end

  # One committed snapshot decides a new acquisition: a subscriber's provider must still name
  # the instance there, and a background subscription's instance must still be attached to this
  # socket. An instance ID and its socket ID hash the same WebSocket URL, credentials and
  # isolation, so a provider that names the instance names one on this socket. The capacity
  # facts carry that snapshot's projection. A withdrawn instance is refused as if its manager
  # were gone, so the pool selects a current one.
  defp committed_attachment(state, instance, attachment) do
    with %{fleet: %{rows: rows}} = snapshot <- Catalog.snapshot(),
         true <- attached?(rows, state.socket_id, attachment, instance) do
      {:ok, snapshot[:projection]}
    else
      _ -> {:error, :noproc}
    end
  end

  defp attached?(rows, socket_id, nil, instance),
    do: instance in Map.get(rows, {:ws_socket, socket_id}, %{instances: []}).instances

  defp attached?(rows, _socket_id, {profile, chain, provider, _}, instance),
    do: Map.get(rows, {:provider_instance_id, profile, chain, provider}) == instance

  defp subscription_facts(state, instance, key, attachment, projection) do
    {profile, provider} =
      case attachment do
        {profile, _, provider, _} -> {profile, provider}
        nil -> {nil, nil}
      end

    %{
      target: {:instance, instance, :ws},
      socket: state.socket_id,
      chain_id: state.chain_id,
      profile: profile,
      provider_id: provider,
      subscription_kind: elem(key, 0),
      projection: projection
    }
  end

  defp subscribe_with_lease(socket, instance, key, timeout, lease) do
    case create_upstream_subscription(socket, instance, key, timeout) do
      {:ok, id} ->
        {:ok, id, lease}

      {:error, %JError{category: :timeout} = error} when not is_nil(lease) ->
        {:unconfirmed, error, lease}

      {:error, _} = error ->
        ProviderCapacity.release(lease)
        error
    end
  catch
    kind, reason ->
      ProviderCapacity.release(lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp create_upstream_subscription(socket, instance, sub_key, timeout_ms) do
    params = subscription_params(sub_key)

    case Connection.request(socket, instance, "eth_subscribe", params, timeout_ms) do
      {:ok, %Response.Success{} = response} ->
        Response.Success.decode_result(response)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp subscription_params({:newHeads}), do: ["newHeads"]
  defp subscription_params({:logs, filter}), do: ["logs", filter]

  defp holds?({{pid, _, _, _}, {identity, _}}, identity), do: Process.alive?(pid)
  defp holds?(_, _), do: false

  defp shared?(state, identity), do: Enum.any?(state.members, &holds?(&1, identity))

  defp advance_retirements(state) do
    Enum.reduce(Map.keys(state.retirement_waiters), state, &advance_retirement(&2, &1))
  end

  defp advance_retirement(state, {attachment, generation, _socket} = record) do
    {from, detach?} = state.retirement_waiters[record]

    live? =
      detach? and
        Enum.any?(state.members, fn
          {{_, _, ^attachment, _}, {_, joined}} -> joined <= generation
          _ -> false
        end)

    pending? = Enum.any?(state.retiring, fn {_, {_, records, _, _}} -> record in records end)

    if live? or pending? do
      state
    else
      GenServer.reply(from, :ok)
      update_in(state.retirement_waiters, &Map.delete(&1, record))
    end
  end

  # Keep only unfinished wire operations. The records identify which commits wait for this
  # unsubscribe, even if a re-add acquires another subscription before it finishes.
  defp start_teardown(state, {key, upstream_id} = identity, records \\ []) do
    case state.retiring[identity] do
      {ref, existing, lease, instance} ->
        put_in(state.retiring[identity], {ref, Enum.uniq(existing ++ records), lease, instance})

      nil ->
        sub_info = Map.get(state.active_subscriptions, key, %{})

        state
        |> remove_subscription(key, upstream_id)
        |> send_unsubscribe(identity, records, sub_info[:capacity_lease], sub_info[:instance])
    end
  end

  defp send_unsubscribe(state, {_, upstream_id} = identity, records, lease, instance) do
    ref = make_ref()
    manager = self()
    socket = state.socket_id

    Task.start(fn ->
      result = unsubscribe_upstream(socket, instance || socket, upstream_id)
      send(manager, {:subscription_teardown, identity, ref, result})
    end)

    put_in(state.retiring[identity], {ref, records, lease, instance})
  end

  defp complete_teardown(state, {key, _} = identity) do
    emit_telemetry(:subscription_destroyed, state, key)
    members = Map.reject(state.members, fn {_, {held, _}} -> held == identity end)
    %{state | retiring: Map.delete(state.retiring, identity), members: members}
  end

  defp unsubscribe_upstream(socket, instance, upstream_id) do
    case Connection.request(
           socket,
           instance,
           "eth_unsubscribe",
           [upstream_id],
           @unsubscribe_timeout_ms
         ) do
      {:ok, %Response.Success{} = success} ->
        case Response.Success.decode_result(success) do
          {:ok, true} -> :ok
          _ -> {:error, :invalid_unsubscribe_result}
        end

      {:error, _} = error ->
        error
    end
  end

  defp emit_telemetry(event, state, sub_key) do
    :telemetry.execute(
      [:lasso, :upstream_subscriptions, event],
      %{count: 1},
      %{socket_id: state.socket_id, chain_id: state.chain_id, sub_key: inspect(sub_key)}
    )
  end

  defp invalidate(state, sub_key, reason) do
    for instance <- state.attached do
      InstanceSubscriptionRegistry.dispatch(
        instance,
        sub_key,
        {:instance_subscription_invalidated, instance, sub_key, reason}
      )
    end
  end

  # Newly attached instances learn the manager exists so their consumers acquire through it.
  defp apply_row(state, %{instances: attached, new_heads_timeout_ms: timeout}) do
    for instance <- attached -- state.attached do
      InstanceEventBus.broadcast(
        Lasso.Topics.instance_sub_manager_restarted(state.chain_id),
        {:instance_sub_manager_restarted, instance}
      )
    end

    %{state | attached: attached, new_heads_staleness_threshold_ms: timeout}
  end

  defp schedule_staleness_check(_state, {:logs, _filter}, _delay_ms), do: nil

  defp schedule_staleness_check(_state, sub_key, delay_ms) do
    timer_ref = make_ref()
    Process.send_after(self(), {:staleness_check, sub_key, timer_ref}, delay_ms)
    timer_ref
  end

  defp update_subscription_liveness(state, sub_key, received_at, height) do
    case Map.get(state.active_subscriptions, sub_key) do
      nil ->
        state

      sub_info ->
        if sub_info.staleness_timer_ref do
          Process.cancel_timer(sub_info.staleness_timer_ref)
        end

        now = System.monotonic_time(:millisecond)
        last_event_at = min(now, max(sub_info.last_event_at, received_at))

        new_timer_ref =
          schedule_staleness_check(
            state,
            sub_key,
            max(0, state.new_heads_staleness_threshold_ms - (now - last_event_at))
          )

        updated_info = %{
          sub_info
          | last_event_at: last_event_at,
            last_height: height || sub_info.last_height,
            event_received?: true,
            staleness_timer_ref: new_timer_ref
        }

        %{
          state
          | active_subscriptions: Map.put(state.active_subscriptions, sub_key, updated_info)
        }
    end
  end

  defp handle_stale_subscription(state, sub_key, sub_info) do
    now = System.monotonic_time(:millisecond)
    stale_duration_ms = now - sub_info.last_event_at
    threshold_ms = staleness_threshold_ms(state, sub_info)

    if stale_duration_ms < threshold_ms do
      timer_ref = schedule_staleness_check(state, sub_key, threshold_ms - stale_duration_ms)
      updated = %{sub_info | staleness_timer_ref: timer_ref}
      {:noreply, put_in(state.active_subscriptions[sub_key], updated)}
    else
      invalidate_stale_subscription(state, sub_key, sub_info, stale_duration_ms, threshold_ms)
    end
  end

  defp invalidate_stale_subscription(state, sub_key, sub_info, stale_duration_ms, threshold_ms) do
    Logger.warning("Subscription stale - no events received",
      socket_id: state.socket_id,
      sub_key: inspect(sub_key),
      stale_duration_ms: stale_duration_ms,
      threshold_ms: threshold_ms,
      upstream_id: sub_info.upstream_id
    )

    :telemetry.execute(
      [:lasso, :upstream_subscriptions, :staleness_detected],
      %{count: 1, stale_duration_ms: stale_duration_ms},
      %{socket_id: state.socket_id, chain_id: state.chain_id, sub_key: inspect(sub_key)}
    )

    # Fan out Subscription.Stale to all profiles referencing this instance
    broadcast_stale_to_profiles(state, sub_key, stale_duration_ms)

    if moved_past?(state, sub_key, sub_info) do
      invalidate(state, sub_key, :chain_moved_past)
      state = start_teardown(state, {sub_key, sub_info.upstream_id})
      {:noreply, carry_logs(state, stale_duration_ms)}
    else
      invalidate(state, sub_key, :subscription_stale)
      {:noreply, start_teardown(state, {sub_key, sub_info.upstream_id})}
    end
  end

  # A stale newHeads whose last head another source has passed fell behind on this socket. Its
  # reason, :chain_moved_past, sends it to another provider when there is one; without that
  # evidence :subscription_stale remakes it on the same provider.
  defp moved_past?(state, {:newHeads}, %{last_height: last}) when is_integer(last),
    do: chain_moved_past?(state, last)

  defp moved_past?(_state, _sub_key, _sub_info), do: false

  # The socket's logs subscriptions move with its newHeads through the invalidate and failover
  # path, with the same reason, and the failover's gap fill covers the stretch before. On a quiet
  # chain no source is ahead, so they stay where they are.
  defp carry_logs(state, stale_duration_ms) do
    for {{:logs, _filter} = key, %{marked_for_teardown_at: nil} = info} <-
          state.active_subscriptions,
        reduce: state do
      acc ->
        Logger.warning("Subscription moved with its socket's stale newHeads",
          socket_id: acc.socket_id,
          sub_key: inspect(key),
          upstream_id: info.upstream_id
        )

        :telemetry.execute(
          [:lasso, :upstream_subscriptions, :staleness_detected],
          %{count: 1, stale_duration_ms: stale_duration_ms},
          %{socket_id: acc.socket_id, chain_id: acc.chain_id, sub_key: inspect(key)}
        )

        broadcast_stale_to_profiles(acc, key, stale_duration_ms)
        invalidate(acc, key, :chain_moved_past)
        start_teardown(acc, {key, info.upstream_id})
    end
  end

  # Whether a head Lasso holds from another source is above `last`: any transport of the other
  # upstreams the socket's profiles route this chain to, or this upstream's HTTP polls, never this
  # socket's own newHeads feed, whose heads are the silent subscription's.
  defp chain_moved_past?(state, last) do
    ids =
      case Catalog.snapshot() do
        %{routing_plans: plans} ->
          plans
          |> Catalog.head_scopes_by_instance()
          |> Map.take(state.attached)
          |> Map.values()
          |> Enum.concat()
          |> Enum.flat_map(& &1.instance_ids)

        _unpublished ->
          []
      end

    Enum.any?(Enum.uniq(state.attached ++ ids), fn id ->
      own? = id in state.attached

      Enum.any?(BlockSyncRegistry.get_observations(state.chain_id, id), fn head ->
        not (own? and head.transport == :ws) and head.height > last
      end)
    end)
  end

  # Before its first head, newHeads is compared with the newest head its upstream has shown on
  # any transport, when Lasso holds one.
  defp first_height(state, {:newHeads}) do
    state.attached
    |> Enum.flat_map(&BlockSyncRegistry.get_observations(state.chain_id, &1))
    |> Enum.map(& &1.height)
    |> Enum.max(fn -> :none end)
  end

  defp first_height(_state, _sub_key), do: :none

  # A newHeads event is live when it decodes as a head, and carries its height.
  defp live_event(state, {:newHeads}, payload) when is_map(payload) do
    case HeadObservation.new_head(
           state.chain_id,
           state.socket_id,
           payload,
           System.system_time(:millisecond)
         ) do
      {:ok, %HeadObservation{height: height}} -> {:ok, height}
      _invalid -> :invalid
    end
  end

  defp live_event(_state, {:newHeads}, _payload), do: :invalid
  defp live_event(_state, _sub_key, _payload), do: {:ok, nil}

  defp reschedule_new_heads_staleness(state) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state.active_subscriptions, {:newHeads}) do
      nil ->
        state

      %{marked_for_teardown_at: teardown_at} when not is_nil(teardown_at) ->
        state

      sub_info ->
        if sub_info.staleness_timer_ref, do: Process.cancel_timer(sub_info.staleness_timer_ref)
        threshold_ms = staleness_threshold_ms(state, sub_info)
        elapsed_ms = max(0, now - sub_info.last_event_at)

        timer_ref =
          schedule_staleness_check(state, {:newHeads}, max(0, threshold_ms - elapsed_ms))

        put_in(state.active_subscriptions[{:newHeads}], %{
          sub_info
          | staleness_timer_ref: timer_ref
        })
    end
  end

  defp staleness_threshold_ms(state, sub_info) do
    if Map.get(sub_info, :event_received?, true),
      do: state.new_heads_staleness_threshold_ms,
      else: first_event_threshold_ms(state)
  end

  defp first_event_threshold_ms(state),
    do: max(@new_subscription_grace_ms, state.new_heads_staleness_threshold_ms)

  defp broadcast_stale_to_profiles(state, sub_key, stale_duration_ms) do
    for instance <- state.attached,
        profile <- Catalog.get_instance_refs(instance) do
      provider_id =
        Catalog.reverse_lookup_provider_id(profile, state.chain_id, instance) || instance

      event = %Subscription.Stale{
        ts: System.system_time(:millisecond),
        chain_id: state.chain_id,
        provider_id: provider_id,
        subscription_type: Subscription.subscription_type(sub_key),
        stale_duration_ms: stale_duration_ms
      }

      topic = Lasso.Topics.subscription_event(profile, state.chain_id)
      Phoenix.PubSub.broadcast(Lasso.PubSub, topic, event)
    end
  end
end
