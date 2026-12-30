defmodule Lasso.RPC.Transport.WebSocket.Client do
  @moduledoc false

  use GenServer

  alias Lasso.Core.Transport.OriginResolver
  alias Lasso.Providers.ProviderHeaders

  @default_connect_timeout 10_000
  @default_attempt_timeout 2_000
  @default_message_limit 16 * 1_024 * 1_024
  @forbidden_headers ~w[host connection upgrade sec-websocket-accept sec-websocket-extensions sec-websocket-key sec-websocket-protocol sec-websocket-version]

  defstruct [
    :conn,
    :request_ref,
    :websocket,
    :handler,
    :handler_state,
    :owner_monitor,
    # Started by the sync start_link: the frames that came with the 101 and any socket
    # messages wait here until the caller has linked, so the client can't stop before then.
    :until_linked,
    frame_limit: {<<>>, 0, 0, false}
  ]

  @spec start_link(String.t(), module(), term(), keyword()) :: GenServer.on_start()
  def start_link(url, handler, handler_state, opts \\ []) do
    if Keyword.get(opts, :async_connect, false) do
      GenServer.start_link(__MODULE__, {:async_connect, url, handler, handler_state, opts})
    else
      with {:ok, pid} <- GenServer.start(__MODULE__, {url, handler, handler_state, opts}),
           {:ok, pid} <- link_started_process(pid) do
        GenServer.cast(pid, {__MODULE__, :linked})
        {:ok, pid}
      end
    end
  end

  @spec cast(pid(), term()) :: :ok
  def cast(pid, message), do: GenServer.cast(pid, message)

  @impl true
  def init({:async_connect, url, handler, handler_state, opts}) do
    state = %__MODULE__{
      handler: handler,
      handler_state: handler_state,
      owner_monitor: monitor_owner(handler_state, opts)
    }

    {:ok, state, {:continue, {:connect, url, opts}}}
  end

  def init({url, handler, handler_state, opts}) do
    with {:ok, connection} <- connect(url, opts),
         {:ok, handler_state} <- handler.handle_connect(%{}, handler_state) do
      owner_monitor = monitor_owner(handler_state, opts)

      {:ok,
       struct!(__MODULE__,
         conn: connection.conn,
         request_ref: connection.request_ref,
         websocket: connection.websocket,
         handler: handler,
         handler_state: handler_state,
         owner_monitor: owner_monitor,
         until_linked: {connection.early_data, []}
       )}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue({:connect, url, opts}, state) do
    with {:ok, connection} <- connect(url, opts),
         {:ok, handler_state} <- state.handler.handle_connect(%{}, state.handler_state) do
      handle_continue(
        {:early_frames, connection.early_data},
        %{
          state
          | conn: connection.conn,
            request_ref: connection.request_ref,
            websocket: connection.websocket,
            handler_state: handler_state
        }
      )
    else
      {:error, reason} ->
        state.handler.handle_connect_error(reason, state.handler_state)
        {:stop, :normal, state}
    end
  end

  # Frames the server sent in the same read as its 101 response, decoded after the handler
  # has heard of the connection, so they keep their order.
  def handle_continue({:early_frames, <<>>}, state), do: {:noreply, state}

  def handle_continue({:early_frames, data}, state),
    do: process_responses([{:data, state.request_ref, data}], state)

  @impl true
  def handle_cast({__MODULE__, :linked}, %{until_linked: {early, held}} = state) do
    first = handle_continue({:early_frames, early}, %{state | until_linked: nil})

    Enum.reduce_while(Enum.reverse(held), first, fn
      message, {:noreply, state} -> {:cont, handle_info(message, state)}
      _message, stop -> {:halt, stop}
    end)
  end

  def handle_cast({__MODULE__, :linked}, state), do: {:noreply, state}

  def handle_cast(message, state) do
    state.handler.handle_cast(message, state.handler_state)
    |> apply_handler_result(state)
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{owner_monitor: monitor} = state) do
    {:stop, :normal, state}
  end

  def handle_info(message, %{until_linked: {early, held}} = state),
    do: {:noreply, %{state | until_linked: {early, [message | held]}}}

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} ->
        process_responses(responses, %{state | conn: conn})

      {:error, conn, reason, responses} ->
        case process_responses(responses, %{state | conn: conn}) do
          {:noreply, state} -> disconnect(state, {:error, reason})
          other -> other
        end

      :unknown ->
        state.handler.handle_info(message, state.handler_state)
        |> apply_handler_result(state)
    end
  end

  # A crash report shows a pending connect without its URL and headers.
  @impl true
  def format_status(%{message: {:continue, {:connect, _url, _opts}}} = status),
    do: %{status | message: {:continue, :connect}}

  def format_status(status), do: status

  @impl true
  def terminate(_reason, state) do
    if state.owner_monitor, do: Process.demonitor(state.owner_monitor, [:flush])
    if state.conn, do: Mint.HTTP.close(state.conn)
    :ok
  end

  defp connect(url, opts) do
    resolver =
      Keyword.get_lazy(opts, :resolver, fn ->
        Application.get_env(
          :lasso,
          :custom_origin_resolver,
          &OriginResolver.resolve_addresses/1
        )
      end)

    timeout = Keyword.get(opts, :connect_timeout, @default_connect_timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    headers = Keyword.get(opts, :extra_headers, [])
    {clean_url, auth} = ProviderHeaders.split_url(url)

    with :ok <- ProviderHeaders.validate_url_auth(%{ws_url: url, headers: headers}),
         {:ok, uri} <- parse_url(clean_url),
         {:ok, addresses} <- resolve(uri.host, resolver) do
      addresses
      |> order_addresses(opts)
      |> connect_addresses(uri, Keyword.put(opts, :extra_headers, headers ++ auth), deadline, nil)
    else
      {:error, {:network_error, _reason} = error} -> {:error, error}
      {:error, {:local_capacity_rejection, :dial_refused} = refused} -> {:error, refused}
      {:error, reason} -> {:error, {:network_error, reason}}
      _other -> {:error, {:network_error, :invalid_resolver_result}}
    end
  end

  # A resolver refusal is the host's own decision, as for an HTTP dial, so it never
  # counts against the upstream.
  defp resolve(host, resolver) do
    case OriginResolver.resolve(host, resolver) do
      {:ok, addresses} -> {:ok, addresses}
      {:error, _reason} -> {:error, {:local_capacity_rejection, :dial_refused}}
    end
  end

  defp parse_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil} = uri
      when scheme in ["ws", "wss"] and is_binary(host) and host != "" ->
        {:ok, uri}

      _other ->
        {:error, {:network_error, :invalid_websocket_url}}
    end
  end

  defp order_addresses(addresses, opts) do
    addresses = Enum.sort(addresses)

    case Keyword.get(opts, :address_orderer) do
      orderer when is_function(orderer, 1) ->
        orderer.(addresses)

      _other ->
        selector = {
          Keyword.get(opts, :connection_id),
          Application.get_env(:lasso, :node_id),
          Keyword.get(opts, :connection_generation)
        }

        rotate(addresses, :erlang.phash2(selector, length(addresses)))
    end
  end

  defp rotate(addresses, 0), do: addresses
  defp rotate(addresses, offset), do: Enum.drop(addresses, offset) ++ Enum.take(addresses, offset)

  defp connect_addresses([], _uri, _opts, _deadline, nil),
    do: {:error, {:network_error, :connection_failed}}

  defp connect_addresses(
         [],
         _uri,
         _opts,
         _deadline,
         {:ws_upgrade_error, _status, _headers} = error
       ),
       do: {:error, error}

  defp connect_addresses([], _uri, _opts, _deadline, last_error),
    do: {:error, {:network_error, last_error}}

  defp connect_addresses([address | rest], uri, opts, deadline, _last_error) do
    case connect_address(address, uri, opts, deadline) do
      {:ok, _connection} = success ->
        success

      {:error, {:ws_upgrade_error, status, _headers}} = error
      when status in 400..499 and status != 408 ->
        error

      {:error, reason} ->
        connect_addresses(rest, uri, opts, deadline, reason)
    end
  end

  defp connect_address(address, uri, opts, deadline) do
    with {:ok, timeout} <- remaining_timeout(deadline),
         {:ok, conn} <-
           Mint.HTTP.connect(http_scheme(uri.scheme), address, port(uri),
             hostname: uri.host,
             protocols: [:http1],
             transport_opts: [
               timeout:
                 min(
                   timeout,
                   Keyword.get(opts, :connect_attempt_timeout, @default_attempt_timeout)
                 )
             ]
           ),
         {:ok, conn, request_ref} <-
           Mint.WebSocket.upgrade(
             websocket_scheme(uri.scheme),
             conn,
             request_path(uri),
             safe_headers(Keyword.get(opts, :extra_headers, []))
           ) do
      await_upgrade(conn, request_ref, deadline, {nil, [], []})
    else
      {:error, conn, reason} ->
        Mint.HTTP.close(conn)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp await_upgrade(conn, request_ref, deadline, acc) do
    case remaining_timeout(deadline) do
      {:ok, timeout} ->
        receive do
          message ->
            case Mint.WebSocket.stream(conn, message) do
              {:ok, conn, responses} ->
                case collect_upgrade(responses, request_ref, acc) do
                  {:continue, acc} ->
                    await_upgrade(conn, request_ref, deadline, acc)

                  {:done, acc} ->
                    finish_upgrade(conn, request_ref, acc)

                  {:error, reason} ->
                    Mint.HTTP.close(conn)
                    {:error, reason}
                end

              {:error, conn, reason, _responses} ->
                Mint.HTTP.close(conn)
                {:error, reason}

              :unknown ->
                await_upgrade(conn, request_ref, deadline, acc)
            end
        after
          timeout ->
            Mint.HTTP.close(conn)
            {:error, :connection_timeout}
        end

      {:error, reason} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end

  # The bytes after a 101 response belong to the WebSocket, so data in the same read as the
  # upgrade is kept for the connection's first frames. The body of a refused upgrade is dropped.
  defp collect_upgrade(responses, request_ref, acc) do
    Enum.reduce_while(responses, {:continue, acc}, fn
      {:status, ^request_ref, status}, {:continue, {_old, headers, data}} ->
        {:cont, {:continue, {status, headers, data}}}

      {:headers, ^request_ref, headers}, {:continue, {status, existing, data}} ->
        {:cont, {:continue, {status, existing ++ headers, data}}}

      {:data, ^request_ref, chunk}, {:continue, {101, headers, data}} ->
        {:cont, {:continue, {101, headers, [data, chunk]}}}

      {:done, ^request_ref}, {:continue, acc} ->
        {:halt, {:done, acc}}

      {:error, ^request_ref, reason}, _state ->
        {:halt, {:error, reason}}

      _response, state ->
        {:cont, state}
    end)
  end

  defp finish_upgrade(conn, request_ref, {status, headers, data}) when is_integer(status) do
    case Mint.WebSocket.new(conn, request_ref, status, headers) do
      {:ok, conn, websocket} ->
        {:ok,
         %{
           conn: conn,
           request_ref: request_ref,
           websocket: websocket,
           early_data: IO.iodata_to_binary(data)
         }}

      {:error, conn, %Mint.WebSocket.UpgradeFailureError{} = error} ->
        Mint.HTTP.close(conn)
        {:error, {:ws_upgrade_error, error.status_code, safe_response_headers(error.headers)}}

      {:error, conn, reason} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end

  defp finish_upgrade(conn, _request_ref, _acc) do
    Mint.HTTP.close(conn)
    {:error, :invalid_upgrade_response}
  end

  defp process_responses(responses, state) do
    Enum.reduce_while(responses, {:noreply, state}, fn
      {:data, request_ref, data}, {:noreply, %{request_ref: request_ref} = state} ->
        case decode_frames(data, state) do
          {:noreply, _state} = result -> {:cont, result}
          stop -> {:halt, stop}
        end

      {:error, request_ref, reason}, {:noreply, %{request_ref: request_ref} = state} ->
        {:halt, disconnect(state, {:error, reason})}

      _response, result ->
        {:cont, result}
    end)
  end

  defp decode_frames(data, state) do
    limit = Application.get_env(:lasso, :upstream_response_byte_limit, @default_message_limit)

    with {:ok, frame_limit} <- check_frame_limit(data, state.frame_limit, limit),
         {:ok, websocket, frames} <- Mint.WebSocket.decode(state.websocket, data),
         false <- oversized_decoded_message?(frames, limit) do
      dispatch_frames(frames, %{state | websocket: websocket, frame_limit: frame_limit})
    else
      :message_too_large ->
        disconnect(state, {:error, :message_too_large})

      true ->
        disconnect(state, {:error, :message_too_large})

      {:error, websocket, reason} ->
        disconnect(%{state | websocket: websocket}, {:error, reason})
    end
  end

  defp check_frame_limit(<<>>, state, _limit), do: {:ok, state}

  defp check_frame_limit(data, {header, 0, fragment_bytes, _reset?}, limit) do
    case complete_frame_header(header, data) do
      {:more, header} ->
        {:ok, {header, 0, fragment_bytes, false}}

      {:ok, opcode, final?, payload_bytes, rest} ->
        message_bytes = if opcode == 0, do: fragment_bytes + payload_bytes, else: payload_bytes

        if payload_bytes > limit or (opcode in [0, 1, 2] and message_bytes > limit) do
          :message_too_large
        else
          {fragment_bytes, reset?} = fragment_state(opcode, final?, message_bytes, fragment_bytes)
          fragment_bytes = if payload_bytes == 0 and reset?, do: 0, else: fragment_bytes
          reset? = reset? and payload_bytes > 0
          check_frame_limit(rest, {<<>>, payload_bytes, fragment_bytes, reset?}, limit)
        end
    end
  end

  defp check_frame_limit(data, {header, remaining, fragment_bytes, reset?}, limit) do
    consumed = min(byte_size(data), remaining)
    rest = binary_part(data, consumed, byte_size(data) - consumed)
    remaining = remaining - consumed

    if remaining == 0 do
      fragment_bytes = if reset?, do: 0, else: fragment_bytes
      check_frame_limit(rest, {header, 0, fragment_bytes, false}, limit)
    else
      {:ok, {header, remaining, fragment_bytes, reset?}}
    end
  end

  defp complete_frame_header(header, data) do
    {header, data} = take_header_bytes(header, data, 2)

    if byte_size(header) < 2 do
      {:more, header}
    else
      <<_final::1, _reserved::3, _opcode::4, masked::1, payload_length::7, _rest::binary>> =
        header

      extended_bytes =
        if payload_length == 126, do: 2, else: if(payload_length == 127, do: 8, else: 0)

      header_bytes = 2 + extended_bytes + if(masked == 1, do: 4, else: 0)
      {header, data} = take_header_bytes(header, data, header_bytes)

      if byte_size(header) < header_bytes do
        {:more, header}
      else
        parse_frame_header(header, data, extended_bytes)
      end
    end
  end

  defp take_header_bytes(header, data, wanted_bytes) do
    take = min(max(wanted_bytes - byte_size(header), 0), byte_size(data))
    <<piece::binary-size(take), rest::binary>> = data
    {header <> piece, rest}
  end

  defp parse_frame_header(
         <<final::1, _reserved::3, opcode::4, _masked::1, payload_length::7, rest::binary>>,
         data,
         extended_bytes
       ) do
    payload_bytes =
      case {payload_length, extended_bytes} do
        {length, 0} -> length
        {126, 2} -> :binary.decode_unsigned(binary_part(rest, 0, 2))
        {127, 8} -> :binary.decode_unsigned(binary_part(rest, 0, 8))
      end

    {:ok, opcode, final == 1, payload_bytes, data}
  end

  defp fragment_state(opcode, final?, message_bytes, prior_fragment_bytes) do
    cond do
      opcode in [1, 2] and not final? -> {message_bytes, false}
      opcode == 0 and not final? -> {message_bytes, false}
      opcode == 0 and final? -> {message_bytes, true}
      opcode in [1, 2] -> {0, false}
      true -> {prior_fragment_bytes, false}
    end
  end

  defp oversized_decoded_message?(frames, limit) do
    Enum.any?(frames, fn
      {:text, bytes} when is_binary(bytes) -> byte_size(bytes) > limit
      {:binary, bytes} when is_binary(bytes) -> byte_size(bytes) > limit
      _other -> false
    end)
  end

  defp dispatch_frames(frames, state) do
    frames =
      if Enum.any?(frames, &match?({:close, _, _}, &1)),
        do: Enum.reject(frames, &match?({:ping, _}, &1)),
        else: frames

    Enum.reduce_while(frames, {:noreply, state}, fn
      {:ping, payload}, {:noreply, state} ->
        case write_frame({:pong, payload}, state) do
          {:ok, state} -> {:cont, {:noreply, state}}
          {:error, reason, state} -> {:halt, disconnect(state, {:error, reason})}
        end

      {:pong, _payload}, result ->
        {:cont, result}

      {:close, code, reason}, {:noreply, state} ->
        state = acknowledge_close(code, reason, state)
        {:halt, disconnect(state, {:remote, code || 1_000, reason || ""})}

      {:error, reason}, {:noreply, state} ->
        {:halt, disconnect(state, {:error, reason})}

      frame, {:noreply, state} ->
        case state.handler.handle_frame(frame, state.handler_state)
             |> apply_handler_result(state) do
          {:noreply, _state} = result -> {:cont, result}
          stop -> {:halt, stop}
        end
    end)
  end

  defp apply_handler_result({:ok, handler_state}, state),
    do: {:noreply, %{state | handler_state: handler_state}}

  defp apply_handler_result({:reply, frame, handler_state}, state) do
    state = %{state | handler_state: handler_state}

    case write_frame(frame, state) do
      {:ok, state} -> {:noreply, state}
      {:error, reason, state} -> disconnect(state, {:error, reason})
    end
  end

  defp apply_handler_result({:close, handler_state}, state) do
    state = %{state | handler_state: handler_state}

    case write_frame(:close, state) do
      {:ok, state} -> disconnect(state, {:local, :normal})
      {:error, reason, state} -> disconnect(state, {:error, reason})
    end
  end

  defp write_frame(frame, state) do
    case Mint.WebSocket.encode(state.websocket, frame) do
      {:ok, websocket, data} ->
        case Mint.WebSocket.stream_request_body(state.conn, state.request_ref, data) do
          {:ok, conn} ->
            {:ok, %{state | conn: conn, websocket: websocket}}

          {:error, conn, reason} ->
            {:error, reason, %{state | conn: conn, websocket: websocket}}
        end

      {:error, websocket, reason} ->
        {:error, reason, %{state | websocket: websocket}}
    end
  end

  defp acknowledge_close(code, reason, state) do
    case write_frame({:close, code || 1_000, reason || ""}, state) do
      {:ok, state} -> state
      {:error, _reason, state} -> state
    end
  end

  defp disconnect(state, reason) do
    handler_state =
      case state.handler.handle_disconnect(%{reason: reason}, state.handler_state) do
        {:ok, handler_state} -> handler_state
        _other -> state.handler_state
      end

    {:stop, :normal, %{state | handler_state: handler_state}}
  end

  defp monitor_owner(handler_state, opts) do
    owner =
      Keyword.get(opts, :owner) ||
        if(is_map(handler_state), do: Map.get(handler_state, :parent), else: nil)

    if is_pid(owner), do: Process.monitor(owner)
  end

  defp safe_headers(headers) do
    Enum.flat_map(headers, fn
      {name, value} when (is_binary(name) or is_atom(name)) and not is_nil(value) ->
        name = name |> to_string() |> String.downcase()

        if name in @forbidden_headers do
          []
        else
          [{name, to_string(value)}]
        end

      _other ->
        []
    end)
  end

  defp safe_response_headers(headers) do
    headers
    |> List.flatten()
    |> Enum.filter(fn {name, _value} -> String.downcase(name) == "retry-after" end)
  end

  defp request_path(%URI{path: path, query: nil}), do: normalize_path(path)
  defp request_path(%URI{path: path, query: query}), do: normalize_path(path) <> "?" <> query
  defp normalize_path(path) when path in [nil, ""], do: "/"
  defp normalize_path(path), do: path

  defp http_scheme("ws"), do: :http
  defp http_scheme("wss"), do: :https
  defp websocket_scheme("ws"), do: :ws
  defp websocket_scheme("wss"), do: :wss
  defp port(%URI{port: port}) when is_integer(port), do: port
  defp port(%URI{scheme: "ws"}), do: 80
  defp port(%URI{scheme: "wss"}), do: 443

  defp remaining_timeout(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 -> {:ok, remaining}
      _expired -> {:error, :connection_timeout}
    end
  end

  defp link_started_process(pid) do
    Process.link(pid)
    {:ok, pid}
  rescue
    ArgumentError -> {:error, :connection_closed}
  catch
    :exit, :noproc -> {:error, :connection_closed}
  end
end
