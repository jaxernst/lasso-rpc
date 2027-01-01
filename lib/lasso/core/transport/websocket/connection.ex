defmodule Lasso.RPC.Transport.WebSocket.Connection do
  @moduledoc """
  A GenServer that manages a single WebSocket connection to a blockchain RPC endpoint.

  This process handles:
  - WebSocket connection lifecycle
  - Automatic reconnection on failure
  - Heartbeat/ping to keep connection alive
  - Subscription management
  - Message routing and handling

  Each WebSocket connection runs in its own process, allowing for:
  - Fault isolation (one connection failure doesn't affect others)
  - Independent reconnection strategies
  - Process supervision and monitoring

  Remote closes retain bounded, redacted `last_close` evidence in connection and
  instance WS status across recovery. Connection recovery is separate from RPC
  retry eligibility: protocol/authentication refusals park; an upgrade refused
  with HTTP 403, or a 1003/1008 close whose reason Lasso doesn't recognize, is
  dialled again after five minutes; code 1013 and
  capacity-marked codes 1003/1008 use existing rate-limit backoff, except that a
  1013 idle timeout on a stable socket with nothing pending uses the ordinary
  reconnect backoff. Code 4429 and
  capacity-marked codes 3000 or above use it only when the socket closes before
  the stability mark, and reconnect at once after it; an authentication reason on
  them parks either way. A provider that closes each connection just after the
  mark is redialled 11 to 12 times a minute. A lone provider that refuses before
  the mark leaves its subscribers with nothing to resubscribe to, so they are
  closed with 1011 when subscription recovery gives up after 30 seconds. An
  oversized message does not park unrelated future requests.

  ## Telemetry Events

  This module emits comprehensive telemetry events for observability:

  ### Connection Lifecycle

  * `[:lasso, :websocket, :connected]` - Connection established successfully
    * Measurements: `%{}`
    * Metadata: `%{provider_id, chain, reconnect_attempt}`

  * `[:lasso, :websocket, :disconnected]` - Connection lost or closed
    * Measurements: `%{}`
    * Metadata: `%{provider_id, chain, reason, unexpected, pending_request_count}`; a remote
      close adds `code` and `matched`, the list of wordings its reason is on (`:auth`,
      `:capacity` or `:unmatched`)

  * `[:lasso, :websocket, :connection_failed]` - Connection attempt failed
    * Measurements: `%{}`
    * Metadata: `%{provider_id, chain, error_code, error_message, retriable, will_reconnect}`

  ### Reconnection Logic

  * `[:lasso, :websocket, :reconnect_scheduled]` - Reconnection scheduled
    * Measurements: `%{delay_ms}`: the scheduled wait
    * Metadata: `%{provider_id, attempt, max_attempts}`, with a `reason` of `:rate_limited`,
      `:refused` or `:idle_timeout` when the wait isn't the ordinary backoff

  * `[:lasso, :websocket, :reconnect_exhausted]` - Max reconnection attempts reached
    * Measurements: `%{}`
    * Metadata: `%{provider_id, attempts, max_attempts}`

  ### Request Lifecycle

  * `[:lasso, :websocket, :request, :sent]` - Request sent to WebSocket
    * Measurements: `%{}`
    * Metadata: `%{provider_id, method, request_id, timeout_ms}`

  * `[:lasso, :websocket, :request, :completed]` - Request received response
    * Measurements: `%{duration_ms}`
    * Metadata: `%{provider_id, method, request_id, status}`

  * `[:lasso, :websocket, :request, :timeout]` - Request timed out
    * Measurements: `%{timeout_ms}`
    * Metadata: `%{provider_id, method, request_id}`

  ### Heartbeat

  * `[:lasso, :websocket, :heartbeat, :sent]` - Heartbeat ping sent
    * Measurements: `%{}`
    * Metadata: `%{provider_id}`

  * `[:lasso, :websocket, :heartbeat, :failed]` - Heartbeat ping failed
    * Measurements: `%{}`
    * Metadata: `%{provider_id, reason}`
  """

  use GenServer, restart: :permanent
  require Logger

  alias Lasso.Core.Streaming.{Ingress, InstanceEventBus, InstanceSubscriptionManager}
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.{ConfiguredValues, ErrorClassifier, ErrorNormalizer}
  alias Lasso.Core.Transport.UpstreamResponse
  alias Lasso.Core.Transport.UpstreamResponse.Validated
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{Catalog, ChainSleep, SocketSupervisor}
  alias Lasso.RPC.{ProviderCapacity, Response}
  alias Lasso.RPC.Transport.WebSocket.{Client, Endpoint, Handler}
  alias LassoCore.Classify.RetryAfter
  alias LassoCore.Reconnect

  @reconnect_log_threshold 5
  @shared_profile "__shared__"

  # Spread initial WS connection attempts across this window at boot to avoid a
  # thundering herd of simultaneous handshakes against the same upstream CDN
  # (Cloudflare in front of most providers will rate-limit a synchronized burst).
  # Configurable so tests can disable jitter; defaults to 3s in dev/prod.
  @default_startup_jitter_ms 3_000
  @default_transport_pending_limit 256
  @default_send_cleanup_ms 100
  # What a probe's write may take before the provider's time counts as cut short.
  @probe_write_ms 250
  @max_diagnostic_count 9_223_372_036_854_775_807

  # Client API

  @doc """
  Starts a new WebSocket connection process.

  ## Examples

      iex> {:ok, pid} = Lasso.RPC.Transport.WebSocket.Connection.start_link(endpoint)
      iex> Process.alive?(pid)
      true
  """
  @spec start_link(Endpoint.t()) :: GenServer.on_start()
  def start_link(%Endpoint{} = endpoint) do
    socket_id = endpoint_instance_id(endpoint)
    GenServer.start_link(__MODULE__, {endpoint, [socket_id]}, name: via_socket(socket_id))
  end

  @doc """
  Starts the physical WebSocket for a socket key, attached to the socket's prepared
  logical instances.
  """
  @spec start_shared_link(String.t(), map()) :: GenServer.on_start()
  def start_shared_link(socket_id, socket) do
    endpoint = %Endpoint{
      profile: @shared_profile,
      id: socket_id,
      name: socket.name || "Shared WebSocket #{socket_id}",
      ws_url: socket.ws_url,
      headers: Map.get(socket, :headers, []),
      chain_id: socket.chain_id
    }

    GenServer.start_link(__MODULE__, {endpoint, socket.instances}, name: via_socket(socket_id))
  end

  @doc """
  Gets the current connection status.

  ## Examples

      iex> Lasso.RPC.Transport.WebSocket.Connection.status("ethereum:ethereum_ws")
      %{connected: true, endpoint_id: "ethereum_ws", reconnect_attempts: 0}
  """
  @spec status(String.t()) :: map()
  def status(instance_id) when is_binary(instance_id) do
    GenServer.call(via_instance_name(instance_id), :status)
  end

  # Server Callbacks

  @impl true
  def init({%Endpoint{} = endpoint, prepared}) do
    Process.flag(:trap_exit, true)

    socket_id = endpoint_instance_id(endpoint)

    state = %{
      endpoint: endpoint,
      configured_values: endpoint |> ConfiguredValues.of() |> ConfiguredValues.hide(),
      provider_capacity: :pending,
      profile: endpoint.profile,
      socket_id: socket_id,
      attached: SocketSupervisor.attached(socket_id, prepared),
      connection: nil,
      connected: false,
      announced_profiles: MapSet.new(),
      subscription_delivery: %{},
      reconnect_attempts: 0,
      pending_requests: %{},
      transport_pending: %{},
      control_sends: %{},
      transport_pending_limit: transport_pending_limit(),
      transport_diagnostics: %{},
      heartbeat_ref: nil,
      reconnect_ref: nil,
      stability_timer_ref: nil,
      connection_stable: false,
      last_close: nil,
      last_reply_us: nil,
      connection_id: nil,
      # Why a socket with no connection and no retry timer isn't connecting: nil, :asleep (held
      # back until its chain wakes), :unpublished (until its first publication says who uses
      # it), :parked (the upstream refused permanently), or {:spread, timer} (waiting out
      # the startup spread). A connect clears it.
      held: nil
    }

    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.chain_sleep())
    write_ws_status(state, :connecting)
    {:ok, state, {:continue, :start}}
  end

  @doc false
  @spec transport_snapshot(String.t(), timeout()) ::
          {:ok, {pid(), term()}} | {:error, :not_connected}
  def transport_snapshot(instance_id, timeout_ms) do
    GenServer.call(via_instance_name(instance_id), :transport_snapshot, timeout_ms)
  end

  @doc false
  @spec authorize_transport(
          String.t(),
          String.t(),
          String.t(),
          pid(),
          integer(),
          binary(),
          timeout()
        ) ::
          {:ok, {pid(), term(), reference()}}
          | {:error,
             :authorization_unknown
             | :capacity
             | :cancelled
             | :deadline
             | :duplicate_transport_id
             | :invalid_transport_id
             | :not_connected}
  def authorize_transport(
        socket_id,
        instance_id,
        transport_id,
        owner,
        deadline_us,
        encoded,
        timeout_ms
      ) do
    GenServer.call(
      via_socket(socket_id),
      {:authorize_transport, instance_id, transport_id, owner, deadline_us, encoded},
      timeout_ms
    )
  catch
    :exit, _reason -> {:error, :authorization_unknown}
  end

  @doc false
  @spec register_transport(
          String.t(),
          String.t(),
          {pid(), term()},
          term(),
          pid(),
          integer(),
          timeout()
        ) ::
          {:ok, reference()}
          | {:error,
             :capacity
             | :deadline
             | :duplicate_transport_id
             | :invalid_transport_id
             | :stale_connection}
  def register_transport(
        socket_id,
        instance_id,
        snapshot,
        transport_id,
        owner,
        deadline_us,
        timeout_ms
      ) do
    GenServer.call(
      via_socket(socket_id),
      {:register_transport, instance_id, snapshot, transport_id, owner, deadline_us},
      timeout_ms
    )
  end

  @doc false
  @spec queue_transport(
          String.t(),
          term(),
          term(),
          reference(),
          binary(),
          timeout()
        ) :: :ok | {:error, :cancelled | :deadline | :queue_unknown | :stale_connection}
  def queue_transport(socket_id, transport_id, generation, token, encoded, timeout_ms) do
    GenServer.call(
      via_socket(socket_id),
      {:queue_transport, transport_id, generation, token, encoded},
      timeout_ms
    )
  catch
    :exit, _reason -> {:error, :queue_unknown}
  end

  @doc false
  @spec cancel_transport(String.t(), term(), term(), reference()) :: :ok
  def cancel_transport(socket_id, transport_id, generation, token) do
    GenServer.cast(
      via_socket(socket_id),
      {:cancel_transport, transport_id, generation, token}
    )
  end

  # Stagger a socket's first connect with a random delay so it does not synchronize with
  # sibling sockets to the same CDN. When the jitter window is 0 (e.g. in tests) it
  # connects immediately.
  defp start_connecting(state) do
    unless_asleep(state, fn -> start_jittered(state) end)
  end

  defp fleet_published(state) do
    cond do
      state.connected ->
        {:noreply, announce_connected_profiles(state)}

      state.connection == nil and state.reconnect_ref == nil and
          not match?({:spread, _}, state.held) ->
        start_connecting(state)

      true ->
        {:noreply, state}
    end
  end

  # Runs `fun`, a connect, unless every chain using this socket sleeps or its first publication
  # hasn't said who uses it. Then a live connection closes, after failing its requests in flight
  # as retriable, and restarts idle; a connect not yet started is held. A pending retry stays as
  # it is, so its wait is never shortened.
  defp unless_asleep(%{held: :parked} = state, _fun), do: {:noreply, state}

  defp unless_asleep(state, fun) do
    case sleep_state(state) do
      :awake ->
        fun.()

      :asleep when is_pid(state.connection) ->
        close_asleep(state)

      _ when state.reconnect_ref != nil ->
        {:noreply, state}

      :asleep ->
        write_ws_status(state, :disconnected)
        {:noreply, hold(state, :asleep)}

      :unpublished ->
        {:noreply, hold(state, :unpublished)}
    end
  end

  defp close_asleep(state) do
    error =
      JError.new(-32_000, "WebSocket closed: chain asleep",
        provider_id: state.endpoint.id,
        transport: :ws,
        retriable?: true,
        breaker_penalty?: false
      )

    {:stop, {:shutdown, :asleep}, cleanup_pending_requests(state, error)}
  end

  defp hold(state, why) do
    with {:spread, timer} <- state.held, do: Process.cancel_timer(timer)
    %{state | held: why}
  end

  defp sleep_state(state) do
    case ChainSleep.enabled?() && profiles(state) do
      false ->
        :awake

      [] ->
        :unpublished

      profiles ->
        if Enum.any?(profiles, &ChainSleep.awake?(&1, state.endpoint.chain_id)),
          do: :awake,
          else: :asleep
    end
  end

  defp serves?(state, {profile, chain_id}),
    do: chain_id == state.endpoint.chain_id and profile in profiles(state)

  defp profiles(state),
    do: for(id <- state.attached, profile <- Catalog.get_instance_refs(id), do: profile)

  defp start_jittered(state) do
    case startup_jitter_ms() do
      0 ->
        {:noreply, state, {:continue, :connect}}

      max ->
        timer = Process.send_after(self(), :initial_connect, :rand.uniform(max))
        {:noreply, hold(state, {:spread, timer})}
    end
  end

  defp startup_jitter_ms do
    Application.get_env(:lasso, :ws_startup_jitter_ms, @default_startup_jitter_ms)
  end

  defp transport_pending_limit do
    case Application.get_env(
           :lasso,
           :ws_transport_pending_limit,
           @default_transport_pending_limit
         ) do
      limit when is_integer(limit) and limit > 0 -> limit
      _invalid -> @default_transport_pending_limit
    end
  end

  @doc """
  Performs a unary JSON-RPC request over a physical socket with response correlation,
  charged to the request budget of `instance_id`, an instance attached to it.

  Returns {:ok, result} | {:error, reason}.
  """
  @spec request(
          String.t(),
          String.t(),
          String.t(),
          list() | map() | nil,
          non_neg_integer(),
          String.t() | nil
        ) ::
          {:ok, Response.Success.t()} | {:error, JError.t()}
  def request(socket_id, instance_id, method, params, timeout_ms \\ 30_000, request_id \\ nil),
    do:
      socket_id
      |> via_socket()
      |> call_request(instance_id, method, params, timeout_ms, request_id)
      |> request_result()

  @doc """
  Asks the socket for `eth_chainId` and tells a silent socket from a slow one.

  `:silent` means the provider had the whole `timeout_ms` after the request was written and
  replied to none on this socket, this one or any other. A subscription event is not a reply.
  `:answered` is any reply to this request, an error too, except `{:refused, ms}`: a refusal for
  capacity and the rest it asks for. `:no_verdict` covers the rest: another request was answered
  while this one waited, as on a socket that answers in order behind a slow read; the request
  was written over #{@probe_write_ms} ms late or never; the socket is down; or this process was
  too busy to report.
  """
  @spec probe(String.t(), String.t(), non_neg_integer()) ::
          :answered | :silent | {:refused, non_neg_integer() | nil} | :no_verdict
  def probe(socket_id, instance_id, timeout_ms) do
    name = via_socket(socket_id)

    case call_request(name, instance_id, "eth_chainId", [], timeout_ms + @probe_write_ms, nil) do
      {:ok, _response} ->
        :answered

      {:timeout, silent_us, _error} when silent_us >= timeout_ms * 1_000 ->
        :silent

      {:replied, %JError{resolution: %{control_category: :rate_limit}} = error} ->
        {:refused, RetryAfter.asked_rest(:rate_limit, nil, nil, error.data, error.message)}

      {:replied, _error} ->
        :answered

      _undecided_or_unavailable ->
        :no_verdict
    end
  end

  defp request_result({:timeout, _silent_us, error}), do: {:error, error}
  defp request_result({:replied, error}), do: {:error, error}
  defp request_result(result), do: result

  defp call_request(name, instance_id, method, params, timeout_ms, request_id) do
    GenServer.call(
      name,
      {:request, instance_id, method, params, timeout_ms, request_id},
      timeout_ms + 2_000
    )
  catch
    :exit, {:noproc, _} ->
      {:error,
       JError.new(-32_000, "WebSocket connection not available",
         provider_id: instance_id,
         retriable?: true,
         breaker_penalty?: false,
         category: :local_capacity_rejection
       )}

    :exit, {:timeout, _} ->
      {:error,
       JError.new(-32_000, "WebSocket request timeout",
         provider_id: instance_id,
         retriable?: true,
         breaker_penalty?: true,
         category: :timeout
       )}

    :exit, _reason ->
      {:error,
       JError.new(-32_000, "WebSocket connection unavailable",
         provider_id: instance_id,
         retriable?: true,
         breaker_penalty?: false,
         category: :local_capacity_rejection
       )}
  end

  @impl true
  def handle_continue(:start, state), do: start_connecting(state)

  def handle_continue(:connect, %{held: held} = state) when held != nil,
    do: handle_continue(:connect, hold(state, nil))

  def handle_continue(:connect, state) do
    # Check circuit state manually instead of using CircuitBreaker.call
    # This prevents successful connections from resetting the failure count,
    # allowing disconnect failures to accumulate for "accept then drop" patterns
    case CircuitBreaker.get_state(circuit(state)) do
      %{state: :open} ->
        Logger.debug("Circuit breaker open for #{state.endpoint.id}, skipping connect attempt")

        jerr =
          JError.new(-32_000, "Circuit open", provider_id: state.endpoint.id, retriable?: true)

        :telemetry.execute(
          [:lasso, :websocket, :connection_failed],
          %{},
          %{
            provider_id: state.endpoint.id,
            chain_id: state.endpoint.chain_id,
            error_code: jerr.code,
            error_message: jerr.message,
            retriable: true,
            will_reconnect: true
          }
        )

        broadcast_conn_event(state, fn provider_id ->
          {:connection_error, provider_id, jerr}
        end)

        state = schedule_reconnect(state)
        {:noreply, state}

      _ ->
        do_connect(state)
    end
  end

  @default_rate_limit_delay_ms 60_000
  @min_rate_limit_delay_ms 30_000
  @max_rate_limit_delay_ms 300_000
  @refusal_retry_ms 300_000

  defp do_connect(%{connection: connection} = state) when is_pid(connection),
    do: {:noreply, state}

  # One lease covers the physical socket, whichever attached instances use it. A shared
  # socket opens only while the committed publication holds it, with that publication's
  # attached instances and projection. Until then it stays idle, and the next
  # publication's notification connects it.
  defp do_connect(%{provider_capacity: :pending} = state) do
    case committed(state) do
      {:ok, attached, projection} ->
        state = %{state | attached: attached}

        facts = fn ->
          %{
            target: {:instance, lead_instance(state), :ws},
            socket: state.socket_id,
            profile: state.profile,
            projection: projection
          }
        end

        case ProviderCapacity.acquire(:connection, facts) do
          {:ok, lease} ->
            connect_with_lease(state, lease)

          {:deny, retry, _reason} ->
            {:noreply, schedule_reconnect_after(state, retry, :rate_limited)}
        end

      :unpublished ->
        {:noreply, state}
    end
  end

  defp do_connect(state) do
    ws_connection_pid = self()
    connection_generation = generate_connection_id()

    case connect_to_websocket(state.endpoint, ws_connection_pid, connection_generation) do
      {:ok, connection} ->
        # Success - don't report to circuit breaker yet!
        # Recovery will be signaled when connection proves stable (5s)
        state = %{
          state
          | connection: connection,
            connection_id: connection_generation
        }

        {:noreply, state}

      {:error, error} ->
        connect_failed(state, error)
    end
  end

  defp committed(%{profile: @shared_profile, socket_id: socket_id}) do
    case Catalog.snapshot() do
      %{fleet: %{rows: %{{:ws_socket, ^socket_id} => socket}}} = snapshot ->
        {:ok, socket.instances, snapshot[:projection]}

      _ ->
        :unpublished
    end
  end

  defp committed(state), do: {:ok, state.attached, nil}

  defp connect_with_lease(state, lease) do
    do_connect(%{state | provider_capacity: {:ok, lease}})
  catch
    kind, reason ->
      ProviderCapacity.release(lease)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # The client gets the normalized error; the log and telemetry keep the connect failure itself.
  defp connect_failed(state, error) do
    jerr = normalize_connect_error(error, state.endpoint.id, state.configured_values)
    detail = connect_detail(error, state.configured_values)

    Logger.warning(
      "Failed to connect to #{state.endpoint.name} (WebSocket): #{detail} (code=#{inspect(jerr.code)})"
    )

    if jerr.breaker_penalty? do
      _ = CircuitBreaker.report_external_bounded(circuit(state), {:error, jerr})
    end

    :telemetry.execute(
      [:lasso, :websocket, :connection_failed],
      %{},
      %{
        provider_id: state.endpoint.id,
        chain_id: state.endpoint.chain_id,
        error_code: jerr.code,
        error_message: detail,
        retriable: jerr.retriable?,
        will_reconnect: jerr.retriable? or jerr.code == 403
      }
    )

    broadcast_conn_event(state, fn provider_id ->
      {:connection_error, provider_id, jerr}
    end)

    state = schedule_connect_error_recovery(state, jerr)

    {:noreply, release_connection_lease(state)}
  end

  @impl true
  def handle_call(
        {:request, instance, method, params, timeout_ms, provided_id},
        from,
        %{connected: true} = state
      ) do
    # Use provided request_id if available, otherwise generate one
    request_id = provided_id || generate_id()

    message = %{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "method" => method,
      "params" => params || []
    }

    case Jason.encode(message) do
      {:ok, encoded_message} ->
        caller_pid = elem(from, 0)

        dispatch_result = if Process.alive?(caller_pid), do: :ok, else: {:error, :cancelled}

        handle_authorized_request(
          dispatch_result,
          {instance, encoded_message},
          from,
          method,
          params,
          request_id,
          timeout_ms,
          state
        )

      {:error, reason} ->
        jerr =
          ErrorNormalizer.normalize({:encode_error, Exception.message(reason)},
            provider_id: state.endpoint.id,
            transport: :ws
          )

        {:reply, {:error, jerr}, state}
    end
  end

  def handle_call(
        {:request, _instance, _method, _params, _timeout_ms, _request_id},
        _from,
        %{connected: false} = state
      ) do
    jerr =
      ErrorNormalizer.normalize(:not_connected, provider_id: state.endpoint.id, transport: :ws)

    {:reply, {:error, jerr}, state}
  end

  @impl true
  def handle_call({:ws_message, _, _, _, _, _, _} = message, _from, state) do
    {:noreply, next} = handle_info(message, state)
    {:reply, :ok, next}
  end

  def handle_call(
        {:subscription_ingress_refused, connection, generation, upstream_id},
        _from,
        %{connection: connection, connection_id: generation} = state
      ) do
    {:reply, :ok, refuse_subscription(state, upstream_id)}
  end

  def handle_call({:subscription_ingress_refused, _connection, _generation, _id}, _from, state),
    do: {:reply, :ok, state}

  def handle_call(:status, _from, state) do
    legacy_pending = map_size(state.pending_requests)
    transport_pending = map_size(state.transport_pending)
    control_sends = map_size(state.control_sends)

    status = %{
      connected: state.connected,
      connection_stable: state.connection_stable,
      endpoint_id: state.endpoint.id,
      reconnect_attempts: state.reconnect_attempts,
      pending_requests: legacy_pending + transport_pending + control_sends,
      legacy_pending_requests: legacy_pending,
      transport_pending_requests: transport_pending,
      transport_tombstones: count_send_state(state.transport_pending, :tombstone),
      queued_control_sends: control_sends,
      transport_pending_limit: state.transport_pending_limit,
      transport_diagnostics: state.transport_diagnostics,
      last_close: state.last_close
    }

    {:reply, status, state}
  end

  def handle_call(:transport_snapshot, _from, %{connected: true} = state) do
    {:reply, {:ok, {state.connection, state.connection_id}}, state}
  end

  def handle_call(:transport_snapshot, _from, state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call(
        {:authorize_transport, instance, transport_id, owner, deadline_us, encoded},
        _from,
        %{connected: true, connection: connection, connection_id: generation} = state
      )
      when is_binary(encoded) and is_pid(owner) do
    now_us = System.monotonic_time(:microsecond)

    cond do
      now_us >= deadline_us ->
        {:reply, {:error, :deadline}, state}

      not Process.alive?(owner) ->
        {:reply, {:error, :cancelled}, state}

      not UpstreamResponse.transport_id?(transport_id) ->
        {:reply, {:error, :invalid_transport_id}, state}

      Map.has_key?(state.transport_pending, transport_id) ->
        {:reply, {:error, :duplicate_transport_id}, state}

      send_capacity_used(state) >= state.transport_pending_limit ->
        {:reply, {:error, :capacity}, state}

      true ->
        token = make_ref()
        cancel_latch = :atomics.new(1, signed: false)
        monitor = Process.monitor(owner)

        timer =
          Process.send_after(
            self(),
            {:transport_timeout, transport_id, generation, token},
            ceil_milliseconds(deadline_us - now_us)
          )

        pending = %{
          owner: owner,
          owner_monitor: monitor,
          token: token,
          timer: timer,
          generation: generation,
          deadline_us: deadline_us,
          connection: connection,
          cancel_latch: cancel_latch,
          send_state: :queued,
          instance: instance
        }

        next_state =
          %{state | transport_pending: Map.put(state.transport_pending, transport_id, pending)}

        case cast_send(
               next_state,
               instance,
               {:transport, transport_id, token},
               deadline_us,
               cancel_latch,
               {:text, encoded}
             ) do
          :ok ->
            {:reply, {:ok, {connection, generation, token}}, next_state}

          {:error, _reason} ->
            cleanup_send_entry(pending)
            {:reply, {:error, :cancelled}, state}
        end
    end
  end

  def handle_call(
        {:authorize_transport, _instance, _transport_id, _owner, _deadline, _encoded},
        _from,
        state
      ),
      do: {:reply, {:error, :not_connected}, state}

  def handle_call(
        {:register_transport, instance, {connection, generation}, transport_id, owner,
         deadline_us},
        _from,
        %{connected: true, connection: connection, connection_id: generation} = state
      ) do
    remaining_us = deadline_us - System.monotonic_time(:microsecond)

    cond do
      remaining_us <= 0 ->
        {:reply, {:error, :deadline}, state}

      not transport_id_for_generation?(transport_id, generation) ->
        {:reply, {:error, :invalid_transport_id}, state}

      Map.has_key?(state.transport_pending, transport_id) ->
        {:reply, {:error, :duplicate_transport_id}, state}

      send_capacity_used(state) >= state.transport_pending_limit ->
        {:reply, {:error, :capacity}, state}

      true ->
        token = make_ref()
        cancel_latch = :atomics.new(1, signed: false)
        monitor = Process.monitor(owner)
        timeout_ms = ceil_milliseconds(remaining_us)

        timer =
          Process.send_after(
            self(),
            {:transport_timeout, transport_id, generation, token},
            timeout_ms
          )

        pending = %{
          owner: owner,
          owner_monitor: monitor,
          token: token,
          timer: timer,
          generation: generation,
          deadline_us: deadline_us,
          connection: connection,
          cancel_latch: cancel_latch,
          send_state: :registered,
          instance: instance
        }

        {:reply, {:ok, token},
         %{state | transport_pending: Map.put(state.transport_pending, transport_id, pending)}}
    end
  end

  def handle_call(
        {:register_transport, _instance, _snapshot, _id, _owner, _deadline},
        _from,
        state
      ),
      do: {:reply, {:error, :stale_connection}, state}

  def handle_call(
        {:queue_transport, transport_id, generation, token, encoded},
        _from,
        %{connected: true, connection_id: generation} = state
      ) do
    now_us = System.monotonic_time(:microsecond)

    case Map.get(state.transport_pending, transport_id) do
      %{generation: ^generation, token: ^token, send_state: :registered} = pending ->
        cond do
          now_us >= pending.deadline_us ->
            state = cancel_registered_transport(state, transport_id, pending)
            {:reply, {:error, :deadline}, state}

          not Process.alive?(pending.owner) ->
            state = cancel_registered_transport(state, transport_id, pending)
            {:reply, {:error, :cancelled}, state}

          true ->
            pending = %{pending | send_state: :queued}
            state = put_in(state, [:transport_pending, transport_id], pending)

            case cast_send(
                   state,
                   pending.instance,
                   {:transport, transport_id, token},
                   pending.deadline_us,
                   pending.cancel_latch,
                   {:text, encoded}
                 ) do
              :ok ->
                {:reply, :ok, state}

              {:error, _reason} ->
                state = cancel_registered_transport(state, transport_id, pending)
                {:reply, {:error, :cancelled}, state}
            end
        end

      _missing_or_stale ->
        {:reply, {:error, :cancelled}, state}
    end
  end

  def handle_call({:queue_transport, _id, _generation, _token, _encoded}, _from, state),
    do: {:reply, {:error, :stale_connection}, state}

  # An unexpected call or message still stops the connection. It raises outside the clause
  # match, so the crash report's stacktrace carries no arguments.
  def handle_call(request, _from, state),
    do: raise(ArgumentError, "unexpected call: " <> unexpected(request, state))

  @impl true
  def handle_cast({:cancel_transport, transport_id, generation, token}, state) do
    {:noreply, cancel_transport_by_key(state, transport_id, generation, token)}
  end

  defp handle_authorized_request(
         :ok,
         {instance, encoded_message},
         from,
         method,
         params,
         request_id,
         timeout_ms,
         state
       ) do
    caller_pid = elem(from, 0)

    cond do
      not Process.alive?(caller_pid) ->
        {:reply, {:error, cancelled_request_error(state)}, state}

      send_capacity_used(state) >= state.transport_pending_limit ->
        {:reply, {:error, capacity_error(state)}, state}

      Map.has_key?(state.pending_requests, request_id) ->
        {:reply, {:error, capacity_error(state)}, state}

      true ->
        sent_at = System.monotonic_time(:microsecond)
        deadline_us = sent_at + timeout_ms * 1_000
        token = make_ref()
        cancel_latch = :atomics.new(1, signed: false)
        owner_monitor = Process.monitor(caller_pid)

        timer =
          Process.send_after(
            self(),
            {:request_timeout, request_id, state.connection_id, token},
            timeout_ms
          )

        pending = %{
          from: from,
          owner: caller_pid,
          owner_monitor: owner_monitor,
          timer: timer,
          sent_at: sent_at,
          written_at: nil,
          method: method,
          timeout_ms: timeout_ms,
          token: token,
          generation: state.connection_id,
          connection: state.connection,
          deadline_us: deadline_us,
          cancel_latch: cancel_latch,
          send_state: :queued
        }

        state = retire_subscription_delivery(state, method, params)
        state = put_in(state, [:pending_requests, request_id], pending)

        case cast_send(
               state,
               instance,
               {:legacy, request_id, token},
               deadline_us,
               cancel_latch,
               {:text, encoded_message}
             ) do
          :ok ->
            {:noreply, state}

          {:error, reason} ->
            state = remove_legacy_pending(state, request_id, pending)

            {:reply,
             {:error,
              ErrorNormalizer.normalize(reason,
                provider_id: state.endpoint.id,
                transport: :ws
              )}, state}
        end
    end
  end

  defp handle_authorized_request(
         {:error, :cancelled},
         _message,
         _from,
         _method,
         _params,
         _request_id,
         _timeout_ms,
         state
       ) do
    jerr =
      JError.new(-32_008, "WebSocket request cancelled before dispatch",
        provider_id: state.endpoint.id,
        retriable?: true,
        breaker_penalty?: false,
        category: :local_capacity_rejection
      )

    {:reply, {:error, jerr}, state}
  end

  @impl true
  def handle_info({:stream_ingress, token, message}, state) do
    Ingress.consume(token, fn -> handle_info(message, state) end)
  end

  def handle_info(
        {:ws_send_decision, connection, generation, {:transport, transport_id, token}, decision,
         decided_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.transport_pending, transport_id) do
      %{generation: ^generation, token: ^token, send_state: :queued} = pending ->
        case decision do
          :accepted ->
            send(pending.owner, {:ws_transport_send_accepted, token, generation, decided_at_us})

            {:noreply,
             put_in(state, [:transport_pending, transport_id], %{pending | send_state: :accepted})}

          {:rejected, reason} ->
            send(pending.owner, {:ws_transport_send_rejected, token, generation, reason})
            {:noreply, remove_transport_entry(state, transport_id, pending)}
        end

      %{generation: ^generation, token: ^token, send_state: :tombstone} = pending ->
        case decision do
          :accepted -> {:noreply, state}
          {:rejected, _reason} -> {:noreply, remove_transport_entry(state, transport_id, pending)}
        end

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_decision)}
    end
  end

  def handle_info(
        {:ws_send_decision, connection, generation, {:legacy, request_id, token}, decision,
         _decided_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.pending_requests, request_id) do
      %{generation: ^generation, token: ^token, send_state: :queued} = pending ->
        case decision do
          :accepted ->
            :telemetry.execute(
              [:lasso, :websocket, :request, :sent],
              %{},
              %{
                provider_id: state.endpoint.id,
                method: pending.method,
                request_id: request_id,
                timeout_ms: pending.timeout_ms
              }
            )

            {:noreply,
             put_in(state, [:pending_requests, request_id], %{pending | send_state: :accepted})}

          {:rejected, reason} ->
            GenServer.reply(
              pending.from,
              {:error,
               ErrorNormalizer.normalize(reason,
                 provider_id: state.endpoint.id,
                 transport: :ws
               )}
            )

            {:noreply, remove_legacy_pending(state, request_id, pending)}
        end

      %{generation: ^generation, token: ^token, send_state: :tombstone} = pending ->
        case decision do
          :accepted -> {:noreply, state}
          {:rejected, _reason} -> {:noreply, remove_legacy_pending(state, request_id, pending)}
        end

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_decision)}
    end
  end

  def handle_info(
        {:ws_send_decision, connection, generation, {:control, token}, decision, _decided_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.control_sends, token) do
      %{generation: ^generation} = control ->
        case {control.send_state, decision} do
          {:tombstone, :accepted} ->
            {:noreply, state}

          {:tombstone, {:rejected, _reason}} ->
            {:noreply, remove_control_send(state, token, control)}

          {_send_state, :accepted} ->
            {:noreply, put_in(state, [:control_sends, token], %{control | send_state: :accepted})}

          {_send_state, {:rejected, _reason}} ->
            state = remove_control_send(state, token, control)
            {:noreply, handle_control_decision(state, control, decision)}
        end

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_decision)}
    end
  end

  def handle_info({:ws_send_decision, _connection, _generation, _key, _decision, _at}, state) do
    {:noreply, increment_transport_diagnostic(state, :stale_send_decision)}
  end

  def handle_info(
        {:ws_send_written, connection, generation, {:transport, transport_id, token},
         written_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.transport_pending, transport_id) do
      %{generation: ^generation, token: ^token, send_state: :accepted} = pending ->
        send(pending.owner, {:ws_transport_send_confirmed, token, generation, written_at_us})

        {:noreply,
         put_in(state, [:transport_pending, transport_id], %{pending | send_state: :confirmed})}

      %{generation: ^generation, token: ^token, send_state: :tombstone} = pending ->
        {:noreply, remove_transport_entry(state, transport_id, pending)}

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_confirmation)}
    end
  end

  def handle_info(
        {:ws_send_written, connection, generation, {:legacy, request_id, token}, written_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.pending_requests, request_id) do
      %{generation: ^generation, token: ^token, send_state: :accepted} = pending ->
        written = %{pending | send_state: :confirmed, written_at: written_at_us}
        {:noreply, put_in(state, [:pending_requests, request_id], written)}

      %{generation: ^generation, token: ^token, send_state: :tombstone} = pending ->
        {:noreply, remove_legacy_pending(state, request_id, pending)}

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_confirmation)}
    end
  end

  def handle_info(
        {:ws_send_written, connection, generation, {:control, token}, _written_at_us},
        %{connection: connection, connection_id: generation} = state
      ) do
    case Map.get(state.control_sends, token) do
      %{generation: ^generation, send_state: :accepted} = control ->
        state = remove_control_send(state, token, control)
        {:noreply, handle_control_decision(state, control, :accepted)}

      %{generation: ^generation, send_state: :tombstone} = control ->
        {:noreply, remove_control_send(state, token, control)}

      _missing_or_stale ->
        {:noreply, increment_transport_diagnostic(state, :stale_send_confirmation)}
    end
  end

  def handle_info({:ws_send_written, _connection, _generation, _key, _at}, state) do
    {:noreply, increment_transport_diagnostic(state, :stale_send_confirmation)}
  end

  def handle_info(:initial_connect, %{held: {:spread, _}} = state) do
    state = %{state | held: nil}
    unless_asleep(state, fn -> handle_continue(:connect, state) end)
  end

  # A spread timer cancelled after it fired.
  def handle_info(:initial_connect, state), do: {:noreply, state}

  # Only a chain this socket serves counts. A sleep closes the socket once none of its chains
  # is awake. A wake redials only a socket held back because it was asleep, never one parked
  # or waiting to retry; a subscription's wake also skips the startup spread.
  def handle_info({:chain_sleep, key, origin}, state) do
    sleep = sleep_state(state)

    cond do
      key != :all and not serves?(state, key) ->
        {:noreply, state}

      sleep == :asleep and is_pid(state.connection) ->
        close_asleep(state)

      sleep != :awake ->
        {:noreply, state}

      state.held == :asleep and origin != :subscription ->
        start_jittered(hold(state, nil))

      origin == :subscription and state.held not in [nil, :parked] ->
        {:noreply, state, {:continue, :connect}}

      true ->
        {:noreply, state}
    end
  end

  # A reload after an upstream credential fix permits one retry, at the next wake if asleep.
  def handle_info(:fleet_published, %{held: :parked} = state),
    do: handle_info(:fleet_restored, hold(state, nil))

  def handle_info(:fleet_published, state), do: handle_info(:fleet_restored, state)

  # The publisher reconciled its workers without a new publication, so a parked socket stays
  # parked.
  def handle_info(:fleet_restored, state) do
    state = announce_attached(state, SocketSupervisor.attached(state.socket_id, state.attached))
    unless_asleep(state, fn -> fleet_published(state) end)
  end

  def handle_info(
        {:ws_connected, connection, connection_generation},
        %{connection: connection, connection_id: connection_generation} = state
      ) do
    # Reconnect backoff resets only once the connection proves stable (see
    # {:connection_stable}), so a provider that accepts connections and drops them at once
    # keeps backing off.

    connection_id = connection_generation

    :telemetry.execute(
      [:lasso, :websocket, :connected],
      %{},
      %{
        provider_id: state.endpoint.id,
        chain_id: state.endpoint.chain_id,
        reconnect_attempt: state.reconnect_attempts,
        connection_id: connection_id
      }
    )

    # Mark as connected but DON'T reset reconnect_attempts yet.
    # Schedule stability timer - only reset attempts after connection proves stable.
    # This prevents thrashing when providers drop connections immediately after connect.
    state = %{
      state
      | connected: true,
        announced_profiles: MapSet.new(),
        subscription_delivery: %{}
    }

    # Cancel any pending reconnect timer (stale) now that we're connected
    state =
      if state.reconnect_ref do
        Process.cancel_timer(state.reconnect_ref)
        %{state | reconnect_ref: nil}
      else
        state
      end

    # Handle stability based on configured stability_ms:
    # - If 0, consider connection immediately stable (useful for tests)
    # - Otherwise, schedule stability check timer
    state =
      if state.endpoint.stability_ms == 0 do
        broadcast_conn_event(state, fn provider_id ->
          {:ws_stable, provider_id}
        end)

        %{state | reconnect_attempts: 0, connection_stable: true}
      else
        schedule_stability_check(state)
      end

    InstanceEventBus.broadcast(
      Lasso.Topics.ws_conn_instance(state.socket_id),
      {:ws_connected, state.socket_id, connection_id}
    )

    write_ws_status(state, :connected)

    state =
      %{state | attached: []}
      |> announce_attached(state.attached)
      |> announce_connected_profiles()
      |> schedule_heartbeat()

    {:noreply, state}
  end

  def handle_info(
        {:ws_connect_failed, connection, generation, reason},
        %{connection: connection, connection_id: generation, connected: false} = state
      ) do
    connect_failed(%{state | connection: nil}, reason)
  end

  def handle_info({:ws_connect_failed, _connection, _generation, _reason}, state) do
    {:noreply, increment_transport_diagnostic(state, :stale_generation)}
  end

  def handle_info({:ws_connected, _connection, _connection_generation}, state) do
    {:noreply, increment_transport_diagnostic(state, :stale_generation)}
  end

  def handle_info(
        {:ws_message, connection, generation, parsed, raw_bytes, frame_received_at, validated_at},
        %{connection: connection, connection_id: generation} = state
      ) do
    {:noreply,
     route_ws_message(
       state,
       connection,
       generation,
       parsed,
       raw_bytes,
       frame_received_at,
       validated_at
     )}
  end

  def handle_info(
        {:ws_message, _connection, _generation, _parsed, _raw_bytes, _received_at, _validated_at},
        state
      ) do
    {:noreply, increment_transport_diagnostic(state, :stale_generation)}
  end

  def handle_info({:ws_message, _raw_bytes, _frame_received_at}, state) do
    {:noreply, increment_transport_diagnostic(state, :unstamped_frame)}
  end

  def handle_info({:transport_timeout, transport_id, generation, token}, state) do
    case Map.get(state.transport_pending, transport_id) do
      %{generation: ^generation, token: ^token, send_state: :tombstone} ->
        {:noreply, state}

      %{generation: ^generation, token: ^token} = pending ->
        now_us = System.monotonic_time(:microsecond)

        if now_us < pending.deadline_us do
          timer =
            Process.send_after(
              self(),
              {:transport_timeout, transport_id, generation, token},
              ceil_milliseconds(pending.deadline_us - now_us)
            )

          updated = %{pending | timer: timer}

          {:noreply,
           %{state | transport_pending: Map.put(state.transport_pending, transport_id, updated)}}
        else
          case take_eligible_transport_frame(pending, transport_id) do
            {:ok, parsed, raw_bytes, frame_received_at, validated_at} ->
              {:noreply,
               route_ws_message(
                 state,
                 pending.connection,
                 generation,
                 parsed,
                 raw_bytes,
                 frame_received_at,
                 validated_at
               )}

            :none ->
              send(pending.owner, {:ws_transport_timeout, token, generation})
              {:noreply, retire_transport_send(state, transport_id, pending)}
          end
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, owner, _reason}, state) do
    state =
      Enum.reduce(state.transport_pending, state, fn {id, entry}, current_state ->
        if entry.owner_monitor == monitor and entry.owner == owner do
          retire_transport_send(current_state, id, entry)
        else
          current_state
        end
      end)

    state =
      Enum.reduce(state.pending_requests, state, fn {id, entry}, current_state ->
        if entry.owner_monitor == monitor and entry.owner == owner do
          retire_legacy_send(current_state, id, entry)
        else
          current_state
        end
      end)

    {:noreply, state}
  end

  def handle_info({:ws_error, error}, state) do
    Logger.error(
      "WebSocket error: #{ConfiguredValues.inspect_masked(error, state.configured_values)}"
    )

    jerr =
      ErrorNormalizer.normalize(error,
        provider_id: state.endpoint.id,
        configured_values: state.configured_values,
        context: :transport,
        transport: :ws
      )

    broadcast_conn_event(state, fn provider_id ->
      {:connection_error, provider_id, jerr}
    end)

    {:noreply, state}
  end

  def handle_info(
        {:ws_disconnect_event, connection, generation, disconnect_info},
        %{connection: connection, connection_id: generation} = state
      ) do
    handle_info(disconnect_info, state)
  end

  def handle_info({:ws_disconnect_event, _connection, _generation, _disconnect_info}, state) do
    {:noreply, increment_transport_diagnostic(state, :stale_generation)}
  end

  def handle_info({:ws_disconnect, :close_frame, _code, _reason}, %{connected: false} = state) do
    Logger.debug("Ignoring ws_disconnect close_frame (already disconnected)",
      provider_id: state.endpoint.id
    )

    {:noreply, state}
  end

  def handle_info({:ws_disconnect, :close_frame, code, reason}, state) do
    matched = close_match(reason)
    recovery = close_recovery(code, matched, state.connection_stable)

    safe_reason =
      reason |> ConfiguredValues.mask(state.configured_values) |> diagnostic_close_reason()

    Logger.debug("Connection received ws_disconnect close_frame",
      provider_id: state.endpoint.id,
      code: code,
      reason: safe_reason
    )

    # Capture stability before canceling timer
    was_stable = state.connection_stable

    # Cancel timers to prevent race conditions
    state = cancel_stability_timer(state)

    state =
      if state.heartbeat_ref do
        Process.cancel_timer(state.heartbeat_ref)
        %{state | heartbeat_ref: nil}
      else
        state
      end

    had_pending = active_pending?(state)

    jerr =
      ErrorNormalizer.normalize({:ws_close, code, safe_reason},
        provider_id: state.endpoint.id,
        configured_values: state.configured_values,
        transport: :ws
      )

    idle_timeout = idle_timeout_close?(code, reason, was_stable, had_pending)

    # Graceful codes that don't warrant circuit breaker penalty (when connection was stable):
    # 1000 = normal closure, 1001 = going away, 1012 = service restart
    # Note: 1013 (try again later) is NOT graceful - it indicates rate limiting
    is_graceful = graceful_close_code?(code) or idle_timeout

    # Determine if this disconnect warrants circuit breaker penalty:
    # 1. Always penalize if connection wasn't stable (dropped before proving reliable)
    # 2. Penalize if had pending requests (interrupted active traffic)
    # 3. Penalize if non-graceful close code
    should_penalize = not was_stable or had_pending or not is_graceful

    if should_penalize do
      Logger.warning(
        "WebSocket closed: code=#{code}, reason=#{inspect(safe_reason)}, " <>
          "was_stable=#{was_stable}, had_active_traffic=#{had_pending} (provider: #{state.endpoint.id})"
      )
    else
      level = if idle_timeout, do: :debug, else: :info
      Logger.log(level, "WebSocket closed: code=#{code} (provider: #{state.endpoint.id})")
    end

    # Clean up any pending requests
    pending_count = total_pending_count(state)
    state = cleanup_pending_requests(state, jerr)
    state = %{state | connected: false, connection: nil, connection_stable: false}

    # Emit telemetry event
    :telemetry.execute(
      [:lasso, :websocket, :disconnected],
      %{},
      %{
        provider_id: state.endpoint.id,
        chain_id: state.endpoint.chain_id,
        reason: safe_reason,
        code: code,
        matched: matched,
        had_active_traffic: had_pending,
        was_stable: was_stable,
        unexpected: not is_graceful,
        pending_request_count: pending_count
      }
    )

    jerr_with_penalty = %{jerr | breaker_penalty?: should_penalize and jerr.breaker_penalty?}

    circuit_state =
      if should_penalize do
        CircuitBreaker.report_external_bounded(circuit(state), {:error, jerr_with_penalty})
      else
        :not_penalized
      end

    Logger.debug("Circuit breaker state after close frame",
      provider_id: state.endpoint.id,
      circuit_state: circuit_state,
      was_penalized: should_penalize
    )

    broadcast_conn_event(state, fn provider_id ->
      {:ws_closed, provider_id, code, jerr_with_penalty}
    end)

    state =
      if idle_timeout do
        schedule_reconnect(state, :idle_timeout)
      else
        schedule_close_recovery(state, recovery)
      end

    state = %{
      state
      | last_close: %{
          code: code,
          reason: safe_reason,
          matched: matched,
          recovery: if(idle_timeout, do: :idle_timeout, else: recovery),
          reconnect_scheduled?: is_reference(state.reconnect_ref),
          observed_at_ms: System.system_time(:millisecond)
        }
    }

    Logger.log(
      if(recovery in [:terminal, :slow_retry], do: :warning, else: :info),
      "WebSocket close recovery",
      provider_id: state.endpoint.id,
      code: code,
      reason: safe_reason,
      matched: matched,
      recovery: state.last_close.recovery,
      reconnect_scheduled: state.last_close.reconnect_scheduled?
    )

    write_ws_status(state, :disconnected)
    {:noreply, release_connection_lease(state)}
  end

  # Handle unexpected disconnects (network errors, crashes, abrupt TCP close)
  def handle_info({:ws_disconnect, :error, _reason}, %{connected: false} = state) do
    Logger.debug("Ignoring ws_disconnect error (already disconnected)",
      provider_id: state.endpoint.id
    )

    {:noreply, state}
  end

  def handle_info({:ws_disconnect, :error, reason}, state) do
    Logger.debug("Connection received ws_disconnect error",
      provider_id: state.endpoint.id,
      reason: ConfiguredValues.inspect_masked(reason, state.configured_values)
    )

    try do
      # Capture stability before canceling timer
      was_stable = state.connection_stable

      # Cancel timers to prevent race conditions
      state = cancel_stability_timer(state)

      state =
        if state.heartbeat_ref do
          Process.cancel_timer(state.heartbeat_ref)
          %{state | heartbeat_ref: nil}
        else
          state
        end

      had_pending = active_pending?(state)

      jerr =
        ErrorNormalizer.normalize({:ws_disconnect, reason},
          provider_id: state.endpoint.id,
          transport: :ws
        )

      Logger.warning(
        "WebSocket disconnected unexpectedly: #{ConfiguredValues.inspect_masked(reason, state.configured_values)}, " <>
          "was_stable=#{was_stable}, had_active_traffic=#{had_pending} (provider: #{state.endpoint.id})"
      )

      # Clean up any pending requests
      pending_count = total_pending_count(state)
      state = cleanup_pending_requests(state, jerr)
      state = %{state | connected: false, connection: nil, connection_stable: false}

      # Emit telemetry event
      :telemetry.execute(
        [:lasso, :websocket, :disconnected],
        %{},
        %{
          provider_id: state.endpoint.id,
          chain_id: state.endpoint.chain_id,
          reason: reason,
          had_active_traffic: had_pending,
          was_stable: false,
          unexpected: true,
          pending_request_count: pending_count
        }
      )

      # Unexpected disconnects always warrant circuit breaker penalty
      jerr_with_penalty = %{jerr | breaker_penalty?: true}

      Logger.debug("Enqueuing circuit breaker failure",
        provider_id: state.endpoint.id,
        breaker_penalty: jerr_with_penalty.breaker_penalty?
      )

      circuit_state =
        CircuitBreaker.report_external_bounded(circuit(state), {:error, jerr_with_penalty})

      Logger.debug("Circuit breaker state after disconnect",
        provider_id: state.endpoint.id,
        circuit_state: circuit_state
      )

      broadcast_conn_event(state, fn provider_id ->
        {:ws_disconnected, provider_id, jerr_with_penalty}
      end)

      state = schedule_reconnect(state)
      write_ws_status(state, :disconnected)
      {:noreply, release_connection_lease(state)}
    rescue
      e ->
        Logger.error(
          "Error in ws_disconnect error handler: " <>
            ConfiguredValues.inspect_masked(e, state.configured_values)
        )

        reraise e, __STACKTRACE__
    end
  end

  def handle_info(
        {:heartbeat},
        %{connected: true, endpoint: endpoint} = state
      ) do
    case enqueue_control_send(state, :heartbeat, :ping, control_send_timeout_ms()) do
      {:ok, state} ->
        {:noreply, %{state | heartbeat_ref: nil}}

      {:error, reason, state} ->
        :telemetry.execute(
          [:lasso, :websocket, :heartbeat, :failed],
          %{},
          %{provider_id: endpoint.id, reason: reason}
        )

        {:noreply, schedule_heartbeat(%{state | heartbeat_ref: nil})}
    end
  end

  def handle_info({:heartbeat}, %{connected: false} = state) do
    {:noreply, state}
  end

  def handle_info({:control_send_timeout, token, generation}, state) do
    case Map.get(state.control_sends, token) do
      %{generation: ^generation} = control ->
        _ = cancel_latch(control.cancel_latch)
        control = %{control | send_state: :tombstone}
        state = put_in(state, [:control_sends, token], control)

        if is_pid(state.connection) do
          Process.exit(state.connection, :kill)
        end

        {:noreply, state}

      _missing_or_stale ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:send_cleanup_expired, connection, generation, send_key, token, cleanup_expiry_us},
        state
      ) do
    {:noreply,
     expire_send_tombstone(
       state,
       connection,
       generation,
       send_key,
       token,
       cleanup_expiry_us
     )}
  end

  def handle_info({:request_timeout, request_id, generation, token}, state) do
    case Map.get(state.pending_requests, request_id) do
      nil ->
        {:noreply, state}

      %{generation: ^generation, token: ^token, send_state: :tombstone} ->
        {:noreply, state}

      %{generation: ^generation, token: ^token} = pending ->
        now_us = System.monotonic_time(:microsecond)

        if now_us < pending.deadline_us do
          timer =
            Process.send_after(
              self(),
              {:request_timeout, request_id, generation, token},
              ceil_milliseconds(pending.deadline_us - now_us)
            )

          {:noreply, put_in(state, [:pending_requests, request_id, :timer], timer)}
        else
          timeout_ms = div(now_us - pending.sent_at, 1000)

          :telemetry.execute(
            [:lasso, :websocket, :request, :timeout],
            %{timeout_ms: timeout_ms},
            %{
              provider_id: state.endpoint.id,
              method: pending.method,
              request_id: request_id
            }
          )

          GenServer.reply(
            pending.from,
            {:timeout, silent_us(state, pending, now_us),
             JError.new(-32_000, "WebSocket request timeout",
               category: :timeout,
               retriable?: true,
               provider_id: state.endpoint.id
             )}
          )

          {:noreply, retire_legacy_send(state, request_id, pending)}
        end

      _stale_timer ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:reconnect}, %{connected: true} = state) do
    Logger.debug(
      "Reconnect skipped for #{state.endpoint.name} (provider: #{state.endpoint.id}) - already connected"
    )

    {:noreply, %{state | reconnect_ref: nil}}
  end

  def handle_info({:reconnect}, state) do
    Logger.log(
      reconnect_log_level(state.reconnect_attempts),
      "Reconnecting to #{state.endpoint.name} (attempt #{state.reconnect_attempts}, provider: #{state.endpoint.id})"
    )

    # Clear the reconnect timer ref since it's already fired
    state = %{state | reconnect_ref: nil}
    unless_asleep(state, fn -> {:noreply, state, {:continue, :connect}} end)
  end

  def handle_info({:reconnect, :idle_timeout}, %{connected: true} = state) do
    Logger.debug(
      "Idle-timeout reconnect skipped for #{state.endpoint.name} " <>
        "(provider: #{state.endpoint.id}) - already connected"
    )

    {:noreply, %{state | reconnect_ref: nil}}
  end

  def handle_info({:reconnect, :idle_timeout}, state) do
    Logger.debug(
      "Reconnecting after idle timeout to #{state.endpoint.name} " <>
        "(attempt #{state.reconnect_attempts}, provider: #{state.endpoint.id})"
    )

    state = %{state | reconnect_ref: nil}
    unless_asleep(state, fn -> {:noreply, state, {:continue, :connect}} end)
  end

  # Connection has been stable for the grace period - now safe to reset reconnect_attempts
  def handle_info({:connection_stable}, %{connected: true} = state) do
    Logger.debug(
      "Connection stable, resetting reconnect attempts (provider: #{state.endpoint.id})"
    )

    broadcast_conn_event(state, fn provider_id ->
      {:ws_stable, provider_id}
    end)

    {:noreply,
     %{state | reconnect_attempts: 0, stability_timer_ref: nil, connection_stable: true}}
  end

  # Connection was lost before stability timer fired - ignore
  def handle_info({:connection_stable}, state) do
    {:noreply, %{state | stability_timer_ref: nil}}
  end

  # Catch client exits which occur before or after the typed disconnect event.
  def handle_info({:EXIT, pid, reason}, %{connection: pid, connected: true} = state) do
    Logger.debug("WebSocket client process exited",
      provider_id: state.endpoint.id,
      reason: ConfiguredValues.inspect_masked(reason, state.configured_values)
    )

    # Check if we've already handled this disconnect via :ws_disconnect message
    # If connected is still true, we haven't processed the disconnect yet
    # This is a safety net - process the disconnect now
    was_stable = state.connection_stable

    # Cancel timers
    state = cancel_stability_timer(state)

    state =
      if state.heartbeat_ref do
        Process.cancel_timer(state.heartbeat_ref)
        %{state | heartbeat_ref: nil}
      else
        state
      end

    had_pending = active_pending?(state)

    jerr =
      ErrorNormalizer.normalize({:ws_exit, reason},
        provider_id: state.endpoint.id,
        transport: :ws
      )

    Logger.warning(
      "WebSocket client exited unexpectedly (via :EXIT): #{ConfiguredValues.inspect_masked(reason, state.configured_values)}, " <>
        "was_stable=#{was_stable}, had_active_traffic=#{had_pending} (provider: #{state.endpoint.id})"
    )

    # Clean up pending requests
    pending_count = total_pending_count(state)
    state = cleanup_pending_requests(state, jerr)
    state = %{state | connected: false, connection: nil, connection_stable: false}

    :telemetry.execute(
      [:lasso, :websocket, :disconnected],
      %{},
      %{
        provider_id: state.endpoint.id,
        chain_id: state.endpoint.chain_id,
        reason: {:exit, reason},
        had_active_traffic: had_pending,
        was_stable: was_stable,
        unexpected: true,
        pending_request_count: pending_count
      }
    )

    # Always penalize circuit breaker for unexpected exits
    jerr_with_penalty = %{jerr | breaker_penalty?: true}

    circuit_state =
      CircuitBreaker.report_external_bounded(circuit(state), {:error, jerr_with_penalty})

    Logger.debug("Circuit breaker state after WebSocket client exit",
      provider_id: state.endpoint.id,
      circuit_state: circuit_state
    )

    broadcast_conn_event(state, fn provider_id ->
      {:ws_disconnected, provider_id, jerr_with_penalty}
    end)

    state = schedule_reconnect(state)
    write_ws_status(state, :disconnected)
    {:noreply, release_connection_lease(state)}
  end

  # Typed failures clear the client first; this exit belongs to a pending handshake.
  def handle_info({:EXIT, pid, reason}, %{connection: pid, connected: false} = state) do
    connect_failed(%{state | connection: nil}, reason)
  end

  # Handle supervisor shutdown signals - propagate cleanly
  def handle_info({:EXIT, _from, :shutdown}, state) do
    {:stop, :shutdown, state}
  end

  def handle_info({:EXIT, _from, {:shutdown, reason}}, state) do
    {:stop, {:shutdown, reason}, state}
  end

  # Rapid reconnects can leave an exit signal from an older client generation.
  def handle_info({:EXIT, _pid, reason}, state) do
    Logger.debug("Received EXIT from old/unknown process",
      provider_id: state.endpoint.id,
      reason: ConfiguredValues.inspect_masked(reason, state.configured_values)
    )

    {:noreply, state}
  end

  def handle_info(message, state),
    do: raise(ArgumentError, "unexpected message: " <> unexpected(message, state))

  defp unexpected(term, state),
    do: ConfiguredValues.inspect_masked(term, state.configured_values)

  # A crash report shows the socket's identity and connection status, and its last message and
  # exit reason with the configured values replaced.
  @impl true
  def format_status(%{state: %{configured_values: values} = state} = status) do
    Map.new(status, fn
      {:state, _state} ->
        {:state, status_state(state)}

      {key, value} when key in [:message, :reason, :log] ->
        {key, ConfiguredValues.mask(value, values)}

      entry ->
        entry
    end)
  end

  def format_status(status), do: status

  defp status_state(state) do
    state
    |> Map.take([
      :socket_id,
      :profile,
      :connected,
      :connection_id,
      :connection_stable,
      :last_close
    ])
    |> Map.put(:endpoint, Map.take(state.endpoint, [:id, :name, :chain_id, :chain_name]))
  end

  @impl true
  def terminate(reason, state) do
    Logger.info(
      "Terminating WebSocket connection #{state.endpoint.id}, reason: #{ConfiguredValues.inspect_masked(reason, state.configured_values)}"
    )

    if is_pid(state.connection), do: Process.exit(state.connection, :shutdown)

    # Clean up timers
    if state.heartbeat_ref do
      Process.cancel_timer(state.heartbeat_ref)
    end

    if state.reconnect_ref do
      Process.cancel_timer(state.reconnect_ref)
    end

    with {:spread, timer} <- state.held, do: Process.cancel_timer(timer)

    if state.stability_timer_ref do
      Process.cancel_timer(state.stability_timer_ref)
    end

    # Notify of disconnection via typed events
    terminated_error =
      JError.new(-32_000, "terminated", provider_id: state.endpoint.id, retriable?: false)

    broadcast_conn_event(state, fn provider_id ->
      {:ws_disconnected, provider_id, terminated_error}
    end)

    write_ws_status(state, :disconnected)

    :ok
  after
    release_connection_lease(state)
  end

  defp release_connection_lease(%{provider_capacity: {:ok, lease}} = state) do
    ProviderCapacity.release(lease)
    %{state | provider_capacity: :pending}
  end

  defp release_connection_lease(state), do: state

  # WebSocket event handlers - these are now handled by WSHandler
  # and communicated back via messages

  # Private functions

  defp handle_response_success(id, resp, state) do
    case Map.get(state.pending_requests, id) do
      nil ->
        {:noreply, state}

      %{send_state: :tombstone} = pending ->
        {:noreply, remove_legacy_pending(state, id, pending)}

      pending ->
        duration_ms = div(System.monotonic_time(:microsecond) - pending.sent_at, 1000)

        emit_completion_telemetry(state.endpoint.id, pending.method, id, :success, duration_ms)
        state = update_subscription_delivery(state, pending, resp)
        GenServer.reply(pending.from, {:ok, resp})

        {:noreply, remove_legacy_pending(state, id, pending)}
    end
  end

  defp handle_response_error(id, jerr, state) do
    case Map.get(state.pending_requests, id) do
      nil ->
        {:noreply, state}

      %{send_state: :tombstone} = pending ->
        {:noreply, remove_legacy_pending(state, id, pending)}

      pending ->
        duration_ms = div(System.monotonic_time(:microsecond) - pending.sent_at, 1000)

        resolution =
          ErrorClassifier.resolve(jerr.code, jerr.message,
            data: jerr.data,
            provider_id: state.endpoint.id,
            profile: state.endpoint.profile,
            chain_id: state.endpoint.chain_id
          )

        %{category: category, retriable?: retriable?, breaker_penalty?: breaker_penalty?} =
          resolution

        enriched = %{
          jerr
          | provider_id: state.endpoint.id,
            transport: :ws,
            category: category,
            retriable?: retriable?,
            breaker_penalty?: breaker_penalty?,
            resolution: resolution
        }

        emit_completion_telemetry(state.endpoint.id, pending.method, id, :error, duration_ms)
        GenServer.reply(pending.from, {:replied, enriched})

        {:noreply, remove_legacy_pending(state, id, pending)}
    end
  end

  defp handle_notification(
         %Response.Notification{method: "eth_subscription"} = notification,
         state
       ) do
    sub_id = Response.Notification.subscription_id(notification)
    payload = Response.Notification.result(notification)
    received_at = System.monotonic_time(:millisecond)

    {:noreply, broadcast_subscription_event(state, sub_id, payload, received_at)}
  end

  defp handle_notification(%Response.Notification{method: method}, state) do
    Logger.debug("Received unhandled notification method: #{method}",
      provider_id: state.endpoint.id
    )

    {:noreply, state}
  end

  defp handle_non_response_message(raw_bytes, state) do
    case Jason.decode(raw_bytes) do
      {:ok, decoded} ->
        {:ok, new_state} = handle_websocket_message(decoded, state)
        {:noreply, new_state}

      {:error, reason} ->
        Logger.error(
          "Failed to decode WebSocket message: #{ConfiguredValues.inspect_masked(reason, state.configured_values)}"
        )

        {:noreply, state}
    end
  end

  defp emit_completion_telemetry(provider_id, method, request_id, status, duration_ms) do
    :telemetry.execute(
      [:lasso, :websocket, :request, :completed],
      %{duration_ms: duration_ms},
      %{provider_id: provider_id, method: method, request_id: request_id, status: status}
    )

    :telemetry.execute(
      [:lasso, :ws, :request, :io],
      %{io_ms: duration_ms},
      %{provider_id: provider_id, method: method, request_id: request_id}
    )
  end

  defp normalize_connect_error(%JError{} = jerr, _endpoint_id, _values), do: jerr

  defp normalize_connect_error(other, id, values),
    do: JError.from(other, provider_id: id, configured_values: values, transport: :ws)

  defp connect_detail(%JError{message: message}, values),
    do: ConfiguredValues.mask(message, values)

  defp connect_detail(reason, values), do: ConfiguredValues.inspect_masked(reason, values)

  defp connect_to_websocket(endpoint, parent_pid, connection_generation) do
    opts = [
      connection_id: endpoint.id,
      connection_generation: connection_generation,
      extra_headers: endpoint.headers,
      async_connect: true
    ]

    ws_client().start_link(
      endpoint.ws_url,
      Handler,
      %{
        endpoint: endpoint,
        parent: parent_pid,
        connection_generation: connection_generation
      },
      opts
    )
  end

  defp schedule_heartbeat(state) do
    if state.heartbeat_ref do
      Process.cancel_timer(state.heartbeat_ref)
    end

    ref = Process.send_after(self(), {:heartbeat}, state.endpoint.heartbeat_interval)
    %{state | heartbeat_ref: ref}
  end

  defp schedule_stability_check(state) do
    state = cancel_stability_timer(state)
    ref = Process.send_after(self(), {:connection_stable}, state.endpoint.stability_ms)
    %{state | stability_timer_ref: ref}
  end

  defp cancel_stability_timer(state) do
    if state.stability_timer_ref do
      Process.cancel_timer(state.stability_timer_ref)
      %{state | stability_timer_ref: nil}
    else
      state
    end
  end

  defp schedule_reconnect_after(state, delay, reason) do
    state = cancel_pending_reconnect(state)

    :telemetry.execute(
      [:lasso, :websocket, :reconnect_scheduled],
      %{delay_ms: delay},
      %{
        provider_id: state.endpoint.id,
        attempt: state.reconnect_attempts,
        max_attempts: state.endpoint.max_reconnect_attempts,
        reason: reason
      }
    )

    ref = Process.send_after(self(), {:reconnect}, delay)
    write_ws_status(state, :reconnecting)
    %{state | reconnect_ref: ref}
  end

  # A 403 can be a provider's bot check or IP rule, which can lift with nothing changed here.
  # The slow pace keeps a refusal that never lifts to about 11 dials an hour.
  defp schedule_connect_error_recovery(state, %JError{code: 403}),
    do: schedule_refusal_retry(state)

  defp schedule_connect_error_recovery(state, %JError{retriable?: false}), do: state

  defp schedule_connect_error_recovery(state, %JError{category: :rate_limit} = error) do
    schedule_reconnect_after(state, rate_limit_delay(error), :rate_limited)
  end

  defp schedule_connect_error_recovery(state, %JError{retriable?: true}),
    do: schedule_reconnect(state)

  defp schedule_refusal_retry(state) do
    base = Application.get_env(:lasso, :ws_refusal_retry_ms, @refusal_retry_ms)
    delay = base + :rand.uniform(max(div(base, 10), 1))
    schedule_reconnect_after(state, delay, :refused)
  end

  # Connection recovery is distinct from whether a failed RPC may be retried.
  # A too-large message, for example, must not permanently park future WS traffic.
  defp schedule_close_recovery(state, :terminal),
    do: state |> cancel_pending_reconnect() |> hold(:parked)

  defp schedule_close_recovery(state, :rate_limited),
    do: schedule_reconnect_after(state, @default_rate_limit_delay_ms, :rate_limited)

  defp schedule_close_recovery(state, :slow_retry), do: schedule_refusal_retry(state)

  defp schedule_close_recovery(state, :reconnect),
    do: schedule_reconnect(state)

  # 1013 is the provider asking for a later try, so it waits even when its reason names a key.
  # The caller reconnects without this wait when `idle_timeout_close?/4` matches.
  defp close_recovery(1013, _matched, _stable), do: :rate_limited
  defp close_recovery(code, :auth, _stable) when code in [1003, 1008], do: :terminal
  defp close_recovery(code, :capacity, _stable) when code in [1003, 1008], do: :rate_limited
  defp close_recovery(code, :unmatched, _stable) when code in [1003, 1008], do: :slow_retry
  defp close_recovery(code, _matched, _stable) when code in [1002, 1007, 1010], do: :terminal

  # An application-code slow-down waits only when the socket never passed the stability
  # mark; after it, reconnecting at once keeps subscriptions on a lone provider alive.
  defp close_recovery(code, matched, stable) when code >= 3000 do
    cond do
      matched == :auth -> :terminal
      not stable and (code == 4429 or matched == :capacity) -> :rate_limited
      true -> :reconnect
    end
  end

  defp close_recovery(_code, _matched, _stable), do: :reconnect

  # Which list of provider wordings a close reason is on. A credential refusal wins when the
  # reason also names a limit.
  defp close_match(reason) do
    cond do
      authentication_close?(reason) -> :auth
      capacity_close?(reason) -> :capacity
      true -> :unmatched
    end
  end

  defp capacity_close?(reason) when is_binary(reason) and byte_size(reason) <= 123 do
    Regex.match?(
      ~r/rate.?limit|limit.?exceeded|too many|connection.?limit|capacity|overload|throttl/i,
      reason
    )
  end

  defp capacity_close?(_reason), do: false

  defp authentication_close?(reason) when is_binary(reason) and byte_size(reason) <= 123 do
    Regex.match?(
      ~r/unauthori[sz]ed|forbidden|(?:authentication|authorization|auth) (?:failed|denied|rejected|required)|(?:invalid|expired|missing) (?:api.?key|(?:api.?)?token)|(?:api.?key|token) (?:is )?(?:missing|required)|access denied/i,
      reason
    )
  end

  defp authentication_close?(_reason), do: false

  defp diagnostic_close_reason(reason) when is_binary(reason) and byte_size(reason) <= 123 do
    if String.valid?(reason) do
      text =
        if Regex.match?(
             ~r/key|token|auth|bearer|basic|pass|secret|credential/iu,
             reason
           ) do
          case close_match(reason) do
            :auth -> "Authentication refusal (credential details redacted)"
            :capacity -> "Capacity refusal (credential details redacted)"
            :unmatched -> "Credential-bearing close reason redacted"
          end
        else
          reason
          |> Lasso.URLMask.mask_in_string()
          |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
          |> String.replace(~r/[A-Za-z0-9_=-]{20,}/u, "[REDACTED]")
        end

      # Redaction can expand short values. Keep the final fact within the frame's
      # reason bound without splitting a UTF-8 character.
      case :unicode.characters_to_binary(binary_part(text, 0, min(byte_size(text), 123))) do
        text when is_binary(text) -> text
        {:incomplete, text, _rest} -> text
      end
    else
      "invalid close reason"
    end
  end

  defp diagnostic_close_reason(_reason), do: "invalid or oversized close reason"

  defp rate_limit_delay(%JError{data: data}) when is_map(data) do
    data
    |> Map.get(:retry_after_ms, Map.get(data, "retry_after_ms", @default_rate_limit_delay_ms))
    |> clamp_rate_limit_delay()
  end

  defp rate_limit_delay(_error), do: @default_rate_limit_delay_ms

  defp clamp_rate_limit_delay(delay) when is_integer(delay) do
    delay
    |> max(@min_rate_limit_delay_ms)
    |> min(@max_rate_limit_delay_ms)
  end

  defp clamp_rate_limit_delay(_delay), do: @default_rate_limit_delay_ms

  defp schedule_reconnect(state), do: schedule_reconnect(state, :default)

  defp schedule_reconnect(state, reason) do
    state = cancel_pending_reconnect(state)
    max_attempts = state.endpoint.max_reconnect_attempts

    if max_attempts == :infinity or state.reconnect_attempts < max_attempts do
      delay = Reconnect.delay(state.endpoint.reconnect_interval, state.reconnect_attempts)
      total_delay = Reconnect.wait(delay, :rand.uniform(delay + 1) - 1)
      max_label = if max_attempts == :infinity, do: "", else: "/#{max_attempts}"

      Logger.log(
        reconnect_log_level(state.reconnect_attempts, reason),
        "Scheduling reconnect for #{state.endpoint.name} (attempt #{state.reconnect_attempts + 1}#{max_label}) in #{total_delay}ms"
      )

      metadata =
        %{
          provider_id: state.endpoint.id,
          attempt: state.reconnect_attempts + 1,
          max_attempts: max_attempts
        }
        |> maybe_put_reconnect_reason(reason)

      :telemetry.execute(
        [:lasso, :websocket, :reconnect_scheduled],
        %{delay_ms: total_delay},
        metadata
      )

      broadcast_conn_event(state, fn provider_id ->
        {:ws_reconnecting, provider_id, state.reconnect_attempts + 1}
      end)

      message = if reason == :idle_timeout, do: {:reconnect, :idle_timeout}, else: {:reconnect}
      ref = Process.send_after(self(), message, total_delay)

      new_state = %{
        state
        | reconnect_attempts: state.reconnect_attempts + 1,
          reconnect_ref: ref
      }

      write_ws_status(new_state, :reconnecting)
      new_state
    else
      # Max attempts reached - continue with extended backoff (5 minutes)
      # This ensures we keep probing so circuit breaker can eventually recover
      extended_delay_ms = 5 * 60 * 1000
      jitter = :rand.uniform(30_000)

      Logger.warning(
        "Max reconnection attempts (#{max_attempts}) reached for #{state.endpoint.name}, " <>
          "continuing with extended backoff (#{div(extended_delay_ms, 60_000)}min)"
      )

      # Emit telemetry event (keeping for observability, but we continue)
      :telemetry.execute(
        [:lasso, :websocket, :reconnect_exhausted],
        %{},
        %{
          provider_id: state.endpoint.id,
          attempts: state.reconnect_attempts,
          max_attempts: max_attempts,
          extended_backoff: true
        }
      )

      # Broadcast reconnection attempt
      broadcast_conn_event(state, fn provider_id ->
        {:ws_reconnecting, provider_id, state.reconnect_attempts + 1}
      end)

      ref = Process.send_after(self(), {:reconnect}, extended_delay_ms + jitter)
      # Keep reconnect_attempts incrementing so we stay in extended backoff mode
      new_state = %{
        state
        | reconnect_attempts: state.reconnect_attempts + 1,
          reconnect_ref: ref
      }

      write_ws_status(new_state, :reconnecting)
      new_state
    end
  end

  defp cleanup_pending_requests(state, error) do
    pending_count = total_pending_count(state)

    if pending_count > 0 do
      # Emit telemetry for production visibility (metrics)
      :telemetry.execute(
        [:lasso, :websocket, :pending_cleanup],
        %{count: 1, pending_count: pending_count},
        %{provider_id: state.endpoint.id}
      )

      # Single aggregate log instead of per-request
      Logger.debug("Cleaning up #{pending_count} pending requests due to disconnect",
        provider: state.endpoint.id
      )

      Enum.each(state.pending_requests, fn {_id, req_info} ->
        _ = cancel_latch(req_info.cancel_latch)
        cleanup_send_entry(req_info)

        if req_info.send_state != :tombstone do
          GenServer.reply(req_info.from, {:error, error})
        end
      end)

      state
      |> Map.put(:pending_requests, %{})
      |> cleanup_transport_pending(error)
      |> cleanup_control_sends()
    else
      state
      |> cleanup_transport_pending(error)
      |> cleanup_control_sends()
    end
  end

  defp cleanup_transport_pending(state, error) do
    Enum.each(state.transport_pending, fn {_id, pending} ->
      _ = cancel_latch(pending.cancel_latch)
      cleanup_send_entry(pending)

      if pending.send_state != :tombstone do
        send(
          pending.owner,
          {:ws_transport_disconnected, pending.token, pending.generation, error}
        )
      end
    end)

    %{state | transport_pending: %{}}
  end

  defp route_ws_message(
         state,
         connection,
         generation,
         parsed,
         raw_bytes,
         frame_received_at,
         validated_at
       )
       when is_binary(raw_bytes) and is_integer(frame_received_at) and is_integer(validated_at) do
    case parsed do
      {:transport, %Validated{id: transport_id} = validated} ->
        route_transport_id(
          replied(state),
          connection,
          generation,
          transport_id,
          {:ok, validated},
          raw_bytes,
          frame_received_at,
          validated_at
        )

      {:transport_invalid, transport_id, reason} ->
        route_transport_id(
          replied(state),
          connection,
          generation,
          transport_id,
          {:invalid, reason},
          raw_bytes,
          frame_received_at,
          validated_at
        )

      :legacy ->
        legacy_ws_state(raw_bytes, state)

      {:unattributable, _reason} ->
        increment_transport_diagnostic(state, :unattributable_frame)
    end
  end

  defp route_ws_message(
         state,
         _connection,
         _generation,
         _parsed,
         _raw_bytes,
         _frame_received_at,
         _validated_at
       ),
       do: increment_transport_diagnostic(state, :invalid_frame_stamp)

  defp route_transport_id(
         state,
         connection,
         generation,
         transport_id,
         validation,
         raw_bytes,
         frame_received_at,
         validated_at
       ) do
    case Map.get(state.transport_pending, transport_id) do
      %{
        generation: ^generation,
        connection: ^connection,
        send_state: send_state
      } = pending
      when send_state != :tombstone ->
        cleanup_send_entry(pending)

        send(
          pending.owner,
          {:ws_transport_response, pending.token, generation, connection, validation, raw_bytes,
           frame_received_at, validated_at}
        )

        %{state | transport_pending: Map.delete(state.transport_pending, transport_id)}

      %{generation: ^generation, connection: ^connection} = pending ->
        state
        |> remove_transport_entry(transport_id, pending)
        |> increment_transport_diagnostic(:late_or_uncorrelated_response)

      _missing_or_stale ->
        increment_transport_diagnostic(state, :late_or_uncorrelated_response)
    end
  end

  # A late reply counts too: it shows the provider still working through the socket's requests.
  defp replied(state), do: %{state | last_reply_us: System.monotonic_time(:microsecond)}

  # How long the provider has had a written request without replying to any on the socket.
  defp silent_us(%{last_reply_us: reply_us}, %{sent_at: sent_at_us}, _now_us)
       when is_integer(reply_us) and reply_us >= sent_at_us,
       do: 0

  defp silent_us(_state, %{written_at: nil}, _now_us), do: 0
  defp silent_us(_state, %{written_at: written_at_us}, now_us), do: now_us - written_at_us

  defp legacy_ws_state(raw_bytes, state) do
    case handle_legacy_ws_message(raw_bytes, state) do
      {:noreply, new_state} -> new_state
    end
  end

  defp take_eligible_transport_frame(pending, transport_id) do
    connection = pending.connection
    generation = pending.generation
    deadline_us = pending.deadline_us

    receive do
      {:"$gen_call", from,
       {:ws_message, ^connection, ^generation,
        {:transport, %Validated{id: ^transport_id}} = parsed, raw_bytes, frame_received_at,
        validated_at}}
      when is_binary(raw_bytes) and is_integer(frame_received_at) and is_integer(validated_at) and
             validated_at < deadline_us ->
        GenServer.reply(from, :ok)
        {:ok, parsed, raw_bytes, frame_received_at, validated_at}

      {:"$gen_call", from,
       {:ws_message, ^connection, ^generation,
        {:transport_invalid, ^transport_id, _reason} = parsed, raw_bytes, frame_received_at,
        validated_at}}
      when is_binary(raw_bytes) and is_integer(frame_received_at) and is_integer(validated_at) and
             validated_at < deadline_us ->
        GenServer.reply(from, :ok)
        {:ok, parsed, raw_bytes, frame_received_at, validated_at}

      {:ws_message, ^connection, ^generation,
       {:transport, %Validated{id: ^transport_id}} = parsed, raw_bytes, frame_received_at,
       validated_at}
      when is_binary(raw_bytes) and is_integer(frame_received_at) and is_integer(validated_at) and
             validated_at < deadline_us ->
        {:ok, parsed, raw_bytes, frame_received_at, validated_at}

      {:ws_message, ^connection, ^generation,
       {:transport_invalid, ^transport_id, _reason} = parsed, raw_bytes, frame_received_at,
       validated_at}
      when is_binary(raw_bytes) and is_integer(frame_received_at) and is_integer(validated_at) and
             validated_at < deadline_us ->
        {:ok, parsed, raw_bytes, frame_received_at, validated_at}
    after
      0 -> :none
    end
  end

  defp increment_transport_diagnostic(state, reason) do
    diagnostics =
      Map.update(state.transport_diagnostics, reason, 1, fn count ->
        min(count + 1, @max_diagnostic_count)
      end)

    %{state | transport_diagnostics: diagnostics}
  end

  defp transport_id_for_generation?(transport_id, generation)
       when is_binary(transport_id) and is_binary(generation) do
    UpstreamResponse.transport_id?(transport_id) and
      String.starts_with?(transport_id, "lasso-#{generation}-")
  end

  defp transport_id_for_generation?(_transport_id, _generation), do: false

  defp ceil_milliseconds(remaining_us) when remaining_us > 0,
    do: div(remaining_us + 999, 1_000)

  defp ceil_milliseconds(_remaining_us), do: 0

  defp handle_legacy_ws_message(raw_bytes, state) do
    case Response.from_bytes(raw_bytes) do
      {:ok, %Response.Success{id: nil}} ->
        handle_non_response_message(raw_bytes, state)

      {:ok, %Response.Success{id: id} = resp} ->
        handle_response_success(id, resp, replied(state))

      {:ok, %Response.Error{id: id, error: jerr}} ->
        handle_response_error(id, jerr, replied(state))

      {:ok, %Response.Notification{} = notification} ->
        handle_notification(notification, state)

      {:error, _parse_reason} ->
        handle_non_response_message(raw_bytes, state)
    end
  end

  defp cancel_transport_by_key(state, transport_id, generation, token) do
    case Map.get(state.transport_pending, transport_id) do
      %{generation: ^generation, token: ^token} = pending ->
        retire_transport_send(state, transport_id, pending)

      _ ->
        state
    end
  end

  defp cancel_registered_transport(state, transport_id, pending) do
    _ = cancel_latch(pending.cancel_latch)
    remove_transport_entry(state, transport_id, pending)
  end

  defp retire_transport_send(state, transport_id, %{send_state: :registered} = pending),
    do: cancel_registered_transport(state, transport_id, pending)

  defp retire_transport_send(state, transport_id, %{send_state: :queued} = pending) do
    _ = cancel_latch(pending.cancel_latch)
    tombstone_transport_send(state, transport_id, pending)
  end

  defp retire_transport_send(state, transport_id, %{send_state: :accepted} = pending),
    do: tombstone_transport_send(state, transport_id, pending)

  defp retire_transport_send(state, transport_id, pending),
    do: remove_transport_entry(state, transport_id, pending)

  defp retire_legacy_send(state, request_id, %{send_state: :queued} = pending) do
    _ = cancel_latch(pending.cancel_latch)
    tombstone_legacy_send(state, request_id, pending)
  end

  defp retire_legacy_send(state, request_id, %{send_state: :accepted} = pending),
    do: tombstone_legacy_send(state, request_id, pending)

  defp retire_legacy_send(state, request_id, pending),
    do: remove_legacy_pending(state, request_id, pending)

  defp tombstone_transport_send(state, transport_id, pending) do
    cleanup_send_entry(pending)

    put_in(
      state,
      [:transport_pending, transport_id],
      tombstone(pending, {:transport, transport_id})
    )
  end

  defp tombstone_legacy_send(state, request_id, pending) do
    cleanup_send_entry(pending)

    put_in(
      state,
      [:pending_requests, request_id],
      tombstone(pending, {:legacy, request_id})
    )
  end

  defp tombstone(pending, send_key) do
    cleanup_expiry_us =
      System.monotonic_time(:microsecond) + send_cleanup_ms() * 1_000

    cleanup_timer =
      Process.send_after(
        self(),
        {:send_cleanup_expired, pending.connection, pending.generation, send_key, pending.token,
         cleanup_expiry_us},
        send_cleanup_ms()
      )

    Map.merge(pending, %{
      from: nil,
      owner: nil,
      owner_monitor: nil,
      timer: cleanup_timer,
      cleanup_expiry_us: cleanup_expiry_us,
      send_state: :tombstone
    })
  end

  defp expire_send_tombstone(
         state,
         connection,
         generation,
         send_key,
         token,
         cleanup_expiry_us
       ) do
    case tombstone_entry(state, send_key) do
      %{
        connection: ^connection,
        generation: ^generation,
        token: ^token,
        cleanup_expiry_us: ^cleanup_expiry_us,
        send_state: :tombstone
      } = pending ->
        now_us = System.monotonic_time(:microsecond)

        if now_us < cleanup_expiry_us do
          timer =
            Process.send_after(
              self(),
              {:send_cleanup_expired, connection, generation, send_key, token, cleanup_expiry_us},
              ceil_milliseconds(cleanup_expiry_us - now_us)
            )

          put_tombstone_entry(state, send_key, %{pending | timer: timer})
        else
          terminate_connection_generation(state, connection, generation)
        end

      _missing_or_stale ->
        state
    end
  end

  defp tombstone_entry(state, {:transport, transport_id}),
    do: Map.get(state.transport_pending, transport_id)

  defp tombstone_entry(state, {:legacy, request_id}),
    do: Map.get(state.pending_requests, request_id)

  defp put_tombstone_entry(state, {:transport, transport_id}, pending),
    do: put_in(state, [:transport_pending, transport_id], pending)

  defp put_tombstone_entry(state, {:legacy, request_id}, pending),
    do: put_in(state, [:pending_requests, request_id], pending)

  defp terminate_connection_generation(
         %{connection: connection, connection_id: generation} = state,
         connection,
         generation
       )
       when is_pid(connection) do
    Process.exit(connection, :kill)
    increment_transport_diagnostic(state, :send_cleanup_expired)
  end

  defp terminate_connection_generation(state, _connection, _generation), do: state

  defp remove_transport_entry(state, transport_id, pending) do
    cleanup_send_entry(pending)
    %{state | transport_pending: Map.delete(state.transport_pending, transport_id)}
  end

  defp remove_legacy_pending(state, request_id, pending) do
    cleanup_send_entry(pending)
    %{state | pending_requests: Map.delete(state.pending_requests, request_id)}
  end

  defp cleanup_send_entry(pending) do
    if is_reference(pending[:timer]), do: Process.cancel_timer(pending.timer)

    if is_reference(pending[:owner_monitor]),
      do: Process.demonitor(pending.owner_monitor, [:flush])
  end

  defp cancel_latch(latch) do
    case :atomics.compare_exchange(latch, 1, 0, 1) do
      value when value in [:ok, 0, 1] -> :cancelled
      2 -> :accepted
    end
  rescue
    ArgumentError -> :cancelled
  end

  defp current_request_budget(instance_id) do
    case Catalog.get_instance(instance_id) do
      {:ok, config} -> Map.get(config, :request_budget_handle)
      _ -> nil
    end
  end

  defp cast_send(state, instance, send_key, deadline_us, cancel_latch, frame) do
    message =
      case current_request_budget(instance) do
        nil ->
          {:send_if_live, state.connection_id, send_key, deadline_us, cancel_latch, frame}

        bucket ->
          {:send_if_live, state.connection_id, send_key, deadline_us, cancel_latch, frame, bucket}
      end

    ws_client().cast(state.connection, message)
  catch
    :exit, _reason -> {:error, :connection_down}
  end

  defp enqueue_control_send(state, kind, frame, timeout_ms) do
    cond do
      not state.connected or not is_pid(state.connection) ->
        {:error, :not_connected, state}

      send_capacity_used(state) >= state.transport_pending_limit ->
        {:error, :capacity, state}

      true ->
        token = make_ref()
        latch = :atomics.new(1, signed: false)
        deadline_us = System.monotonic_time(:microsecond) + timeout_ms * 1_000

        timer =
          Process.send_after(
            self(),
            {:control_send_timeout, token, state.connection_id},
            timeout_ms
          )

        control = %{
          kind: kind,
          generation: state.connection_id,
          cancel_latch: latch,
          timer: timer,
          send_state: :queued
        }

        state = put_in(state, [:control_sends, token], control)

        case cast_send(state, lead_instance(state), {:control, token}, deadline_us, latch, frame) do
          :ok -> {:ok, state}
          {:error, reason} -> {:error, reason, remove_control_send(state, token, control)}
        end
    end
  end

  defp remove_control_send(state, token, control) do
    if is_reference(control.timer), do: Process.cancel_timer(control.timer)
    %{state | control_sends: Map.delete(state.control_sends, token)}
  end

  defp cleanup_control_sends(state) do
    Enum.each(state.control_sends, fn {_token, control} ->
      _ = cancel_latch(control.cancel_latch)
      if is_reference(control.timer), do: Process.cancel_timer(control.timer)
    end)

    %{state | control_sends: %{}}
  end

  defp handle_control_decision(state, %{kind: :heartbeat}, :accepted) do
    :telemetry.execute(
      [:lasso, :websocket, :heartbeat, :sent],
      %{},
      %{provider_id: state.endpoint.id}
    )

    schedule_heartbeat(state)
  end

  defp handle_control_decision(state, %{kind: :heartbeat}, {:rejected, reason}) do
    :telemetry.execute(
      [:lasso, :websocket, :heartbeat, :failed],
      %{},
      %{provider_id: state.endpoint.id, reason: reason}
    )

    schedule_heartbeat(state)
  end

  defp handle_control_decision(state, _control, _decision), do: state

  defp count_send_state(pending, send_state) do
    Enum.count(pending, fn {_id, entry} -> entry.send_state == send_state end)
  end

  defp send_capacity_used(state) do
    map_size(state.pending_requests) + map_size(state.transport_pending) +
      map_size(state.control_sends)
  end

  defp control_send_timeout_ms do
    case Application.get_env(:lasso, :ws_control_send_timeout_ms, 5_000) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _invalid -> 5_000
    end
  end

  defp send_cleanup_ms do
    case Application.get_env(:lasso, :ws_send_cleanup_ms, @default_send_cleanup_ms) do
      timeout when is_integer(timeout) and timeout >= 0 -> timeout
      _invalid -> @default_send_cleanup_ms
    end
  end

  defp capacity_error(state) do
    JError.new(-32_008, "WebSocket pending capacity exhausted",
      provider_id: state.endpoint.id,
      retriable?: true,
      breaker_penalty?: false,
      category: :local_capacity_rejection
    )
  end

  defp cancelled_request_error(state) do
    JError.new(-32_008, "WebSocket request cancelled before dispatch",
      provider_id: state.endpoint.id,
      retriable?: true,
      breaker_penalty?: false,
      category: :local_capacity_rejection
    )
  end

  defp active_pending?(state) do
    total_pending_count(state) > 0
  end

  defp total_pending_count(state), do: send_capacity_used(state)

  # Provider-emitted JSON-RPC error without correlation id -> treat as connection-level
  defp handle_websocket_message(
         %{"jsonrpc" => "2.0", "error" => %{"code" => code, "message" => msg}} = message,
         state
       ) do
    if Map.has_key?(message, "id") do
      # Not our clause; fall through to generic handler
      {:ok, state}
    else
      jerr =
        ErrorNormalizer.normalize(message,
          provider_id: state.endpoint.id,
          profile: state.endpoint.profile,
          chain_id: state.endpoint.chain_id,
          context: :jsonrpc,
          transport: :ws
        )

      broadcast_conn_event(state, fn provider_id ->
        {:connection_error, provider_id, jerr}
      end)

      # Proactively close on timeout-like provider errors to force clean reconnect
      state =
        if (is_integer(code) and code == -32_701) or
             (is_binary(msg) and String.contains?(String.downcase(msg), "timeout")) do
          case enqueue_control_send(
                 state,
                 :provider_timeout_close,
                 {:close, 1013, "connection timeout"},
                 control_send_timeout_ms()
               ) do
            {:ok, state} -> state
            {:error, _reason, state} -> state
          end
        else
          state
        end

      {:ok, state}
    end
  end

  defp handle_websocket_message(message, state) do
    Logger.debug(
      "Received unexpected message from #{state.endpoint.id}: " <>
        ConfiguredValues.inspect_masked(message, state.configured_values)
    )

    {:ok, state}
  end

  defp generate_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  # WebSocket close codes that indicate graceful/expected disconnection
  # These should NOT trigger circuit breaker penalties:
  # - 1000: Normal closure (clean shutdown)
  # - 1001: Going away (server shutting down, browser navigating away)
  # - 1012: Service restart (server restarting, will be back soon)
  #
  # Close codes that SHOULD trigger penalties (not in this list):
  # - 1002: Protocol error
  # - 1003: Unsupported data (sometimes used for rate limits)
  # - 1006: Abnormal closure (no close frame received)
  # - 1008: Policy violation (often rate limit or connection limit exceeded)
  # - 1011: Server error
  # - 1013: Try again later (explicit rate limiting)
  defp graceful_close_code?(code) when code in [1000, 1001, 1012], do: true
  defp graceful_close_code?(_code), do: false

  defp idle_timeout_close?(1013, reason, true, false) when is_binary(reason) do
    reason
    |> String.trim()
    |> String.downcase()
    |> String.contains?("connection timeout exceeded")
  end

  defp idle_timeout_close?(_code, _reason, _was_stable, _had_pending), do: false

  # Generate unique connection ID for tracking connection instances
  # Used to detect stale subscriptions after reconnect
  defp generate_connection_id do
    "conn_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
  end

  defp cancel_pending_reconnect(state) do
    if state.reconnect_ref do
      Process.cancel_timer(state.reconnect_ref)
      %{state | reconnect_ref: nil}
    else
      state
    end
  end

  defp reconnect_log_level(attempts) do
    if attempts < @reconnect_log_threshold, do: :info, else: :debug
  end

  defp reconnect_log_level(_attempts, :idle_timeout), do: :debug
  defp reconnect_log_level(attempts, _reason), do: reconnect_log_level(attempts)

  defp maybe_put_reconnect_reason(metadata, :idle_timeout),
    do: Map.put(metadata, :reason, :idle_timeout)

  defp maybe_put_reconnect_reason(metadata, _reason), do: metadata

  @doc "Names the physical WebSocket a published instance attaches to."
  @spec via_instance_name(String.t()) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_instance_name(instance_id) when is_binary(instance_id),
    do: via_socket(Catalog.ws_socket_id(instance_id))

  @doc "Names a physical WebSocket by its socket ID."
  @spec via_socket(String.t() | nil) :: {:via, Registry, {Lasso.Registry, term()}}
  def via_socket(socket_id),
    do: {:via, Registry, {Lasso.Registry, {:ws_conn_instance, socket_id}}}

  defp lead_instance(state), do: List.first(state.attached, state.socket_id)

  defp circuit(state), do: {state.socket_id, :ws}

  # Instances attached to a connected socket since the last announcement learn it is up.
  defp announce_attached(state, attached) do
    for instance <- attached -- state.attached,
        state.connected and instance != state.socket_id do
      InstanceEventBus.broadcast(
        Lasso.Topics.ws_conn_instance(instance),
        {:ws_connected, instance, state.connection_id}
      )
    end

    %{state | attached: attached}
  end

  defp endpoint_instance_id(%Endpoint{profile: @shared_profile, id: instance_id}), do: instance_id

  defp endpoint_instance_id(%Endpoint{profile: profile, chain_id: chain_id, id: provider_id})
       when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and
              is_binary(provider_id) do
    Catalog.lookup_instance_id(profile, chain_id, provider_id) || "#{chain_id}:#{provider_id}"
  end

  defp announce_connected_profiles(state) do
    refs = MapSet.new(profile_provider_refs(state))

    for {profile, provider_id} <- MapSet.difference(refs, state.announced_profiles) do
      InstanceEventBus.broadcast(
        Lasso.Topics.ws_connection(profile, state.endpoint.chain_id),
        {:ws_connected, provider_id, state.connection_id}
      )
    end

    %{state | announced_profiles: refs}
  end

  defp broadcast_conn_event(state, event_builder) when is_function(event_builder, 1) do
    for {profile, provider_id} <- profile_provider_refs(state) do
      InstanceEventBus.broadcast(
        Lasso.Topics.ws_connection(profile, state.endpoint.chain_id),
        event_builder.(provider_id)
      )
    end

    for id <- Enum.uniq([state.socket_id | state.attached]) do
      InstanceEventBus.broadcast(Lasso.Topics.ws_conn_instance(id), event_builder.(id))
    end
  end

  defp broadcast_subscription_event(state, sub_id, payload, received_at) do
    case Map.get(state.subscription_delivery, sub_id) do
      :live ->
        case Ingress.send(
               InstanceSubscriptionManager.via_socket(state.socket_id),
               {:subscription_event, state.socket_id, sub_id, payload, received_at}
             ) do
          :ok -> state
          {:error, _} -> refuse_subscription(state, sub_id)
        end

      _ ->
        state
    end
  end

  defp refuse_subscription(state, upstream_id) do
    case Map.get(state.subscription_delivery, upstream_id) do
      :live ->
        send_subscription_loss(state, upstream_id)
        %{state | subscription_delivery: Map.delete(state.subscription_delivery, upstream_id)}

      _ ->
        state
    end
  end

  defp send_subscription_loss(state, upstream_id) do
    GenServer.cast(
      InstanceSubscriptionManager.via_socket(state.socket_id),
      {:subscription_ingress_refused, state.connection_id, upstream_id}
    )
  end

  defp retire_subscription_delivery(state, "eth_unsubscribe", [id | _]),
    do: %{state | subscription_delivery: Map.delete(state.subscription_delivery, id)}

  defp retire_subscription_delivery(state, _method, _params), do: state

  defp update_subscription_delivery(state, %{method: "eth_subscribe"}, response) do
    case Response.Success.decode_result(response) do
      {:ok, upstream_id} ->
        put_in(state.subscription_delivery[upstream_id], :live)

      _ ->
        state
    end
  end

  defp update_subscription_delivery(state, _pending, _response), do: state

  defp profile_provider_refs(%{
         profile: @shared_profile,
         endpoint: %Endpoint{chain_id: chain_id},
         attached: attached
       }) do
    Enum.flat_map(attached, fn instance_id ->
      case Catalog.get_instance_refs(instance_id) do
        [] ->
          [{"public", instance_id}]

        refs ->
          Enum.map(refs, fn profile ->
            {profile,
             Catalog.reverse_lookup_provider_id(profile, chain_id, instance_id) || instance_id}
          end)
      end
    end)
  rescue
    _ -> Enum.map(attached, &{"public", &1})
  end

  defp profile_provider_refs(%{profile: profile, endpoint: endpoint})
       when is_binary(profile) and is_binary(endpoint.id) do
    [{profile, endpoint.id}]
  end

  # Stored once under the socket ID; `InstanceState.read_ws_status/1` resolves an
  # attached instance to its socket.
  defp write_ws_status(state, status) do
    :ets.insert(:lasso_instance_state, {
      {:ws_status, state.socket_id},
      %{
        status: status,
        reconnect_attempts: state.reconnect_attempts,
        grace_until_ms: nil,
        last_event_ms: System.system_time(:millisecond),
        last_close: state.last_close
      }
    })
  rescue
    ArgumentError -> :ok
  end

  defp ws_client do
    Application.get_env(:lasso, :ws_client_module, Client)
  end
end
