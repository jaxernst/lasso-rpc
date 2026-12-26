defmodule Lasso.RPC.Transports.WebSocket do
  @moduledoc """
  WebSocket transport implementation for RPC requests and subscriptions.

  Handles WebSocket-based JSON-RPC requests including both unary requests
  (single request/response) and streaming subscriptions with proper connection
  management and error normalization. Implements the new Transport behaviour
  for transport-agnostic request routing.

  Outbound frames use a one-way client cast guarded by the connection generation,
  absolute decision cutoff, and a shared cancellation latch. Cast acceptance opens
  an indeterminate send phase. A same-process acknowledgement after the socket write
  proves dispatch; a correlated response remains independently sufficient proof.
  """

  @behaviour Lasso.RPC.Transport

  require Logger
  alias Lasso.Core.Support.{ErrorClassifier, ErrorNormalizer}

  alias Lasso.Core.Transport.{
    AttemptProtocol,
    LogFilterCheck,
    UpstreamAdmission,
    UpstreamResponse
  }

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.RPC.{ExecutionEnvelope, PreparedRequest, Response}
  alias Lasso.RPC.Transport.WebSocket.Connection, as: WSConnection
  alias LassoCore.Attempt.{Reply, Websocket}
  alias LassoCore.Classify.RetryAfter

  # Channel represents a WebSocket connection
  @type channel :: %{
          profile: String.t(),
          chain: String.t(),
          ws_url: String.t(),
          provider_id: String.t(),
          instance_id: String.t(),
          socket_id: String.t(),
          connection_pid: pid(),
          config: map()
        }

  # New Transport behaviour implementation

  @impl true
  def open(provider_config, opts \\ []) do
    provider_id = Keyword.get(opts, :provider_id, Map.get(provider_config, :id, "unknown"))
    profile = Keyword.get(opts, :profile, Map.get(provider_config, :profile))
    chain_id = Keyword.get(opts, :chain_id, Map.get(provider_config, :chain_id))

    case get_ws_url(provider_config) do
      nil ->
        {:error,
         JError.new(-32_000, "No WebSocket URL configured for provider",
           provider_id: provider_id,
           retriable?: false
         )}

      ws_url ->
        instance_id =
          Keyword.get_lazy(opts, :instance_id, fn ->
            resolve_instance_id(profile, chain_id, provider_id)
          end)

        socket_id = Catalog.ws_socket_id(instance_id)
        connection_pid = GenServer.whereis(WSConnection.via_socket(socket_id))

        case connection_pid do
          nil ->
            {:error,
             JError.new(-32_000, "WebSocket connection not available",
               provider_id: provider_id,
               retriable?: true
             )}

          connection_pid when is_pid(connection_pid) ->
            open_connected_channel(
              connection_pid,
              {instance_id, socket_id},
              profile,
              chain_id,
              ws_url,
              provider_id,
              provider_config
            )
        end
    end
  end

  @impl true
  def healthy?(%{connection_pid: pid, instance_id: instance_id})
      when is_pid(pid) and is_binary(instance_id) do
    Process.alive?(pid) and connected?(instance_id)
  end

  def healthy?(_), do: false

  defp open_connected_channel(
         connection_pid,
         {instance_id, socket_id},
         profile,
         chain_id,
         ws_url,
         provider_id,
         provider_config
       ) do
    if connected?(instance_id) do
      {:ok,
       %{
         profile: profile,
         chain_id: chain_id,
         ws_url: ws_url,
         provider_id: provider_id,
         instance_id: instance_id,
         socket_id: socket_id,
         connection_pid: connection_pid,
         config: provider_config
       }}
    else
      {:error,
       JError.new(-32_000, "WebSocket connection not available",
         provider_id: provider_id,
         retriable?: true
       )}
    end
  end

  defp connected?(instance_id) do
    InstanceState.read_ws_status(instance_id).status == :connected
  end

  @impl true
  def capabilities(_channel) do
    %{
      unary?: true,
      subscriptions?: true,
      # WebSocket supports all methods by default
      methods: :all
    }
  end

  @impl true
  def request(channel, rpc_request, timeout \\ 30_000) do
    method = Map.get(rpc_request, "method")
    params = Map.get(rpc_request, "params", [])
    request_id = Map.get(rpc_request, "id")

    io_start_us = System.monotonic_time(:microsecond)

    context = AttemptProtocol.context()

    deadline_us = request_deadline_us(io_start_us, timeout)

    result =
      transport_request(
        channel,
        method,
        params,
        request_id,
        context,
        deadline_us,
        Map.put(classification_context(channel), :method, method)
      )

    io_ms = div(System.monotonic_time(:microsecond) - io_start_us, 1000)

    case result do
      {:ok, response} -> {:ok, response, io_ms}
      {:error, reason} -> {:error, reason, io_ms}
    end
  end

  @impl true
  def request_prepared(channel, %PreparedRequest{} = prepared, timeout) do
    %{instance_id: instance_id, socket_id: socket_id, provider_id: provider_id} = channel
    io_start_us = System.monotonic_time(:microsecond)
    context = AttemptProtocol.context()
    deadline_us = request_deadline_us(io_start_us, timeout)

    result =
      authorize_transport_request(%{
        instance_id: instance_id,
        socket_id: socket_id,
        provider_id: provider_id,
        transport_id: prepared.transport_id,
        method: prepared.method,
        encoded: prepared.encoded,
        client_id: prepared.client_id,
        context: context,
        deadline_us: deadline_us,
        classification_context:
          Map.put(classification_context(channel), :method, prepared.method),
        log_filter: prepared.log_filter
      })

    io_ms = div(System.monotonic_time(:microsecond) - io_start_us, 1000)

    case result do
      {:ok, response} -> {:ok, response, io_ms}
      {:error, reason} -> {:error, reason, io_ms}
    end
  end

  defp transport_request(
         %{instance_id: instance_id, socket_id: socket_id, provider_id: provider_id},
         method,
         params,
         client_id,
         context,
         deadline_us,
         classification_context
       ) do
    transport_id = generate_transport_id()

    case Jason.encode(%{
           "jsonrpc" => "2.0",
           "id" => transport_id,
           "method" => method,
           "params" => params || []
         }) do
      {:ok, encoded} ->
        authorize_transport_request(%{
          instance_id: instance_id,
          socket_id: socket_id,
          provider_id: provider_id,
          transport_id: transport_id,
          method: method,
          encoded: encoded,
          client_id: client_id,
          context: context,
          deadline_us: deadline_us,
          classification_context: classification_context,
          log_filter: PreparedRequest.log_filter(method, params)
        })

      {:error, reason} ->
        AttemptProtocol.predispatch_failure(context, :encode_error)
        {:error, normalize_ws_error(reason, provider_id)}
    end
  end

  defp request_deadline_us(io_start_us, timeout) do
    attempt_deadline =
      case AttemptProtocol.deadline_us() do
        nil -> :none
        lifecycle_deadline_us -> {:some, lifecycle_deadline_us}
      end

    Reply.request_deadline(io_start_us, timeout, attempt_deadline)
  end

  defp authorize_transport_request(
         %{
           instance_id: instance_id,
           method: method,
           context: context
         } = input
       ) do
    case UpstreamAdmission.acquire({:ws, instance_id}, instance_id,
           metadata: %{
             method_class: ExecutionEnvelope.classify(method),
             tracked_attempt?: not is_nil(context),
             transport: :ws
           }
         ) do
      {:ok, lease} ->
        result = do_authorize_transport_request(Map.put(input, :response_lease, lease))

        case result do
          {:ok, %Response.Success{capacity_lease: ^lease}} = retained ->
            retained

          {:error, %JError{capacity_lease: ^lease}} = retained ->
            retained

          other ->
            UpstreamAdmission.release(lease, :request_finished)
            other
        end

      {:error, reason} ->
        AttemptProtocol.predispatch_failure(context, :local)
        {:error, normalize_ws_error({:local_capacity_rejection, reason}, input.provider_id)}
    end
  end

  defp do_authorize_transport_request(%{
         instance_id: instance_id,
         socket_id: socket_id,
         provider_id: provider_id,
         method: _method,
         transport_id: transport_id,
         encoded: encoded,
         client_id: client_id,
         context: context,
         deadline_us: deadline_us,
         classification_context: classification_context,
         log_filter: log_filter,
         response_lease: response_lease
       }) do
    with :ok <- AttemptProtocol.send_started(context),
         send_started_us = System.monotonic_time(:microsecond),
         :in_time <- Reply.before_cutoff(send_started_us, deadline_us),
         {:ok, {connection, generation, token}} <-
           WSConnection.authorize_transport(
             socket_id,
             instance_id,
             transport_id,
             self(),
             deadline_us,
             encoded,
             call_timeout_ms(deadline_us)
           ) do
      await_transport_response(%{
        token: token,
        generation: generation,
        transport_id: transport_id,
        client_id: client_id,
        provider_id: provider_id,
        context: context,
        deadline_us: deadline_us,
        classification_context: classification_context,
        log_filter: log_filter,
        response_lease: response_lease,
        started_us: send_started_us,
        connection: connection,
        certainty: :indeterminate
      })
    else
      :expired ->
        record_send_failure(context, :deadline)
        {:error, normalize_start_error(:deadline, provider_id)}

      {:error, :deadline_expired} ->
        record_send_failure(context, :deadline)
        {:error, normalize_start_error(:deadline, provider_id)}

      {:error, :owner_down} ->
        record_send_failure(context, :owner_down)
        {:error, normalize_start_error(:owner_down, provider_id)}

      {:error, reason} ->
        record_send_failure(context, reason)
        {:error, normalize_start_error(reason, provider_id)}
    end
  end

  defp normalize_start_error(:owner_down, provider_id) do
    JError.new(-32_000, "WebSocket attempt owner ended before send",
      provider_id: provider_id,
      transport: :ws,
      category: :cancelled,
      retriable?: false,
      breaker_penalty?: false
    )
  end

  defp normalize_start_error(reason, provider_id), do: normalize_ws_error(reason, provider_id)

  defp await_transport_response(%{
         token: token,
         generation: generation,
         transport_id: transport_id,
         client_id: client_id,
         provider_id: provider_id,
         context: context,
         deadline_us: deadline_us,
         classification_context: classification_context,
         log_filter: log_filter,
         response_lease: response_lease,
         started_us: started_us,
         connection: connection,
         certainty: certainty
       }) do
    receive do
      {:ws_transport_send_accepted, ^token, ^generation, accepted_at_us} ->
        await_transport_response(%{
          token: token,
          generation: generation,
          transport_id: transport_id,
          client_id: client_id,
          provider_id: provider_id,
          context: context,
          deadline_us: deadline_us,
          classification_context: classification_context,
          log_filter: log_filter,
          response_lease: response_lease,
          started_us: accepted_at_us,
          connection: connection,
          certainty: certainty
        })

      {:ws_transport_send_confirmed, ^token, ^generation, written_at_us} ->
        AttemptProtocol.observe_at(context, :send_confirmed, written_at_us, %{})

        await_transport_response(%{
          token: token,
          generation: generation,
          transport_id: transport_id,
          client_id: client_id,
          provider_id: provider_id,
          context: context,
          deadline_us: deadline_us,
          classification_context: classification_context,
          log_filter: log_filter,
          response_lease: response_lease,
          started_us: started_us,
          connection: connection,
          certainty: :dispatched
        })

      {:ws_transport_send_rejected, ^token, ^generation, reason} ->
        record_send_failure(context, reason)
        {:error, normalize_start_error(reason, provider_id)}

      {:ws_transport_response, ^token, ^generation, ^connection, validation, raw_bytes,
       received_at_us, validated_at_us} ->
        case Reply.before_cutoff(validated_at_us, deadline_us) do
          :in_time ->
            io_duration_us = max(received_at_us - started_us, 0)

            case UpstreamAdmission.reserve_response(response_lease, byte_size(raw_bytes), 2) do
              :ok ->
                settle_validated_response(%{
                  validation: validation,
                  raw_bytes: raw_bytes,
                  transport_id: transport_id,
                  client_id: client_id,
                  context: context,
                  provider_id: provider_id,
                  classification_context: classification_context,
                  log_filter: log_filter,
                  response_lease: response_lease,
                  io_duration_us: io_duration_us,
                  validated_at_us: validated_at_us
                })

              {:error, reason} ->
                report_at(context, Reply.limit_report(io_duration_us), validated_at_us)
                {:error, normalize_ws_error({:response_limit, reason}, provider_id)}
            end

          :expired ->
            report(context, Reply.late_report())
            {:error, normalize_ws_error(:timeout, provider_id)}
        end

      {:ws_transport_timeout, ^token, ^generation} ->
        report(context, Websocket.lost_report(:timeout, certainty))
        {:error, normalize_ws_error(:timeout, provider_id)}

      {:ws_transport_disconnected, ^token, ^generation, reason} ->
        report(context, Websocket.lost_report(:disconnected, certainty))
        {:error, normalize_ws_error(reason, provider_id)}
    end
  end

  defp settle_validated_response(%{
         validation: validation,
         raw_bytes: raw_bytes,
         transport_id: transport_id,
         client_id: client_id,
         context: context,
         provider_id: provider_id,
         classification_context: classification_context,
         log_filter: log_filter,
         response_lease: response_lease,
         io_duration_us: io_duration_us,
         validated_at_us: validated_at_us
       }) do
    finalized =
      case validation do
        {:ok, validated} ->
          validated
          |> UpstreamResponse.finalize_unary(raw_bytes, transport_id, client_id)
          |> LogFilterCheck.check(validated.log_rows, log_filter, %{
            provider_id: provider_id,
            chain_id: Map.get(classification_context, :chain_id),
            transport: :ws
          })

        {:invalid, reason} ->
          {:invalid, reason}
      end

    case finalized do
      {:ok, response} ->
        case retain_response(response, response_lease, context, byte_size(raw_bytes)) do
          {:ok, retained_response} ->
            report_at(context, Reply.retained_report(:success, io_duration_us), validated_at_us)
            {:ok, retained_response}

          {:error, reason} ->
            report_at(context, Reply.limit_report(io_duration_us), validated_at_us)

            {:error, normalize_ws_error({:response_limit, reason}, provider_id)}
        end

      {:error, %JError{} = error} ->
        resolution =
          resolve_error(
            error.code,
            error.message,
            [data: error.data, provider_id: provider_id, emit?: false] ++
              Map.to_list(classification_context)
          )

        error = %{
          error
          | provider_id: provider_id,
            transport: :ws,
            category: resolution.category,
            retriable?: resolution.retriable?,
            breaker_penalty?: resolution.breaker_penalty?,
            resolution: resolution
        }

        case retain_response(error, response_lease, context, byte_size(raw_bytes)) do
          {:ok, error} ->
            :ok = observe_error(resolution, error.message, error.data)

            report_at(
              context,
              Reply.retained_report(
                {:error, error.code, resolution.control_category,
                 RetryAfter.asked_rest(
                   resolution.control_category,
                   nil,
                   nil,
                   error.data,
                   error.message
                 )},
                io_duration_us
              ),
              validated_at_us
            )

            {:error, error}

          {:error, reason} ->
            report_at(context, Reply.limit_report(io_duration_us), validated_at_us)

            {:error, normalize_ws_error({:response_limit, reason}, provider_id)}
        end

      {:invalid, reason} ->
        report_at(context, Reply.invalid_report(reason, io_duration_us), validated_at_us)

        {:error,
         JError.new(-32_700, "Invalid JSON-RPC response",
           provider_id: provider_id,
           transport: :ws,
           category: :server_error,
           retriable?: true,
           breaker_penalty?: true,
           data: %{reason: reason}
         )}
    end
  end

  defp retain_response(response, lease, context, wire_bytes) do
    owner =
      case context do
        %AttemptProtocol.Context{owner: owner} -> owner
        _ -> self()
      end

    Response.Capacity.retain(response, lease, owner, wire_bytes)
  end

  defp record_send_failure(context, reason), do: report(context, Websocket.send_failure(reason))

  defp report(context, {:predispatch, reason}),
    do: AttemptProtocol.predispatch_failure(context, reason)

  defp report(context, {:terminal, kind, fields}),
    do: AttemptProtocol.terminal(context, kind, fields)

  defp report_at(context, {:terminal, kind, fields}, event_us),
    do: AttemptProtocol.terminal_at(context, kind, fields, event_us)

  defp normalize_ws_error({:upstream_request_budget_exhausted, _} = reason, provider_id),
    do: ErrorNormalizer.normalize(reason, provider_id: provider_id, transport: :ws)

  defp normalize_ws_error(:capacity, provider_id) do
    JError.new(-32_008, "WebSocket transport admission unavailable",
      provider_id: provider_id,
      transport: :ws,
      category: :local_capacity_rejection,
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: :capacity}
    )
  end

  defp normalize_ws_error(:deadline, provider_id),
    do:
      ErrorNormalizer.normalize(:timeout,
        provider_id: provider_id,
        context: :transport,
        transport: :ws
      )

  defp normalize_ws_error(reason, provider_id) do
    ErrorNormalizer.normalize(reason,
      provider_id: provider_id,
      context: :transport,
      transport: :ws
    )
  end

  defp call_timeout_ms(deadline_us), do: Websocket.call_timeout_ms(remaining_us(deadline_us))

  defp remaining_us(deadline_us),
    do: max(deadline_us - System.monotonic_time(:microsecond), 0)

  defp generate_transport_id do
    sequence = System.unique_integer([:positive, :monotonic])
    "lasso-#{sequence}"
  end

  defp resolve_error(code, message, opts) do
    if opts[:method] == "eth_sendRawTransaction",
      do: Lasso.Core.Support.TransactionOutcome.resolve(code, message, opts),
      else: ErrorClassifier.resolve(code, message, opts)
  end

  defp observe_error(%{classification_path: :transaction_outcome}, _message, _data), do: :ok

  defp observe_error(resolution, message, data),
    do: ErrorClassifier.observe(resolution, message, data)

  defp classification_context(channel) do
    provider_config = Map.get(channel, :config, %{})

    %{
      profile: Map.get(channel, :profile),
      chain_id: Map.get(channel, :chain_id),
      provider_capabilities: Map.get(provider_config, :capabilities)
    }
  end

  @impl true
  def subscribe(channel, rpc_request, handler_pid) when is_pid(handler_pid) do
    %{instance_id: instance_id, socket_id: socket_id, provider_id: provider_id} = channel

    method = Map.get(rpc_request, "method")
    params = Map.get(rpc_request, "params", [])

    case method do
      "eth_subscribe" ->
        case WSConnection.request(
               socket_id,
               instance_id,
               method,
               params,
               30_000
             ) do
          {:ok, %Response.Success{} = response} ->
            case Response.Success.decode_result(response) do
              {:ok, subscription_id} ->
                # Return a subscription reference with the upstream subscription ID
                {:ok, {provider_id, subscription_id, handler_pid}}

              {:error, reason} ->
                {:error, {:decode_failed, reason}}
            end

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :unsupported_method}
    end
  end

  @impl true
  def unsubscribe(_channel, {provider_id, topic, _handler_pid}) do
    # In a full implementation, we'd send an eth_unsubscribe message
    # For now, we'll just return ok since the existing system
    # doesn't have explicit unsubscribe support
    Logger.debug("WebSocket unsubscribe", provider: provider_id, topic: topic)
    :ok
  end

  def unsubscribe(_channel, _subscription_ref) do
    {:error, :invalid_subscription_ref}
  end

  @impl true
  def close(channel) do
    %{connection_pid: connection_pid} = channel
    # We don't actually close the connection since it might be shared
    # In a full implementation with connection pools, we'd decrement reference count
    Logger.debug("WebSocket channel close requested", connection: inspect(connection_pid))
    :ok
  end

  # Private functions

  defp resolve_instance_id(profile, chain, provider_id) do
    Catalog.lookup_instance_id(profile, chain, provider_id) || "#{chain}:#{provider_id}"
  end

  defp get_ws_url(provider_config) do
    Map.get(provider_config, :ws_url)
  end
end
