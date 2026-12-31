defmodule Lasso.RPC.Transport.HTTP.Client.Finch do
  @moduledoc """
  HTTP client adapter using Finch.
  """

  @behaviour Lasso.RPC.Transport.HTTP.Client

  alias Lasso.Core.Support.ErrorNormalizer
  alias Lasso.Core.Transport.{AttemptProtocol, UpstreamAdmission, UpstreamResponse}
  alias Lasso.Core.Transport.HTTP.{Dial, DispatchTracker}
  alias Lasso.Providers.ProviderHeaders
  alias Lasso.RPC.{ExecutionEnvelope, PreparedRequest}
  alias LassoCore.Attempt.{Http, Reply}
  alias LassoCore.Classify.RetryAfter

  @minimum_timeout_us 1_000

  @impl true
  def deferred_dispatch?, do: true

  @doc """
  Executes and consumes non-routing HTTP work while its response lease remains held.

  With an `:attempt_dispatch` context, `AttemptProtocol.dispatch_state/1` reads
  `:confirmed` once the request was written. An unavailable dispatch tracker
  leaves the context unconfirmed and never stops the request.
  """
  @spec bounded_request(Finch.Request.t(), keyword(), (term() -> term())) :: term()
  def bounded_request(%Finch.Request{} = request, opts, consumer)
      when is_list(opts) and is_function(consumer, 1) do
    timeout_ms = Keyword.get(opts, :timeout, Keyword.get(opts, :receive_timeout, 30_000))
    deadline_us = Keyword.get(opts, :deadline_us) || deadline_from_timeout(timeout_ms)
    finch_name = Keyword.get(opts, :finch_name, Lasso.Finch)
    {context, tracker_token} = bounded_dispatch(Keyword.get(opts, :attempt_dispatch))

    request =
      %{request | headers: put_identity_encoding(request.headers)}
      |> Finch.Request.put_private(:lasso_attempt, context)
      |> mark_literal()

    with {:ok, request_options} <- request_options(deadline_us, nil, opts),
         {:ok, lease} <- acquire_admission(request, nil, opts) do
      try do
        case UpstreamAdmission.admit_budget(Keyword.get(opts, :request_budget), :http) do
          :ok ->
            request
            |> stream_request(
              finch_name,
              request_options,
              deadline_us,
              lease,
              context,
              tracker_token
            )
            |> consume(consumer)

          {:error, reason} ->
            {:error, reason}
        end
      after
        UpstreamAdmission.release(lease, :bounded_request_finished)
      end
    end
  end

  defp bounded_dispatch(nil), do: {nil, nil}

  defp bounded_dispatch(context) do
    case DispatchTracker.ready_token() do
      {:ok, token} -> {context, token}
      {:error, :unavailable} -> {nil, nil}
    end
  end

  # A refused dial sent nothing, so like the other local refusals it skips the consumer.
  defp consume({:error, %Finch.TransportError{reason: :dial_refused}}, _consumer),
    do: {:error, :dial_refused}

  defp consume(result, consumer), do: consumer.(result)

  @doc false
  @spec prepare_provider(map()) :: map()
  def prepare_provider(%{url: url} = provider) do
    {url, _auth} = ProviderHeaders.split_url(url)
    template = :post |> Finch.build(url, bounded_headers(provider), nil) |> mark_literal()
    Map.put(provider, :lasso_finch_template, template)
  rescue
    _error -> provider
  end

  @impl true
  def request(%{url: url} = provider, method, params, opts) do
    request_id = Keyword.get(opts, :request_id) || generate_id()
    timeout_ms = Keyword.get(opts, :timeout, 30_000)
    deadline_us = Keyword.get(opts, :deadline_us) || deadline_from_timeout(timeout_ms)
    finch_name = Keyword.get(opts, :finch_name, Lasso.Finch)
    context = Keyword.get(opts, :attempt_dispatch)

    body = %{"jsonrpc" => "2.0", "method" => method, "params" => params, "id" => request_id}

    with {:ok, json} <- encode_body(body, context) do
      opts = Keyword.put(opts, :method_class, ExecutionEnvelope.classify(method))
      request_encoded(provider, url, json, context, deadline_us, finch_name, opts)
    end
  end

  @impl true
  def request_prepared(
        %{url: url} = provider,
        %PreparedRequest{encoded: encoded, method: method},
        opts
      ) do
    timeout_ms = Keyword.get(opts, :timeout, 30_000)
    deadline_us = Keyword.get(opts, :deadline_us) || deadline_from_timeout(timeout_ms)
    finch_name = Keyword.get(opts, :finch_name, Lasso.Finch)
    context = Keyword.get(opts, :attempt_dispatch)

    opts = Keyword.put(opts, :method_class, ExecutionEnvelope.classify(method))
    request_encoded(provider, url, encoded, context, deadline_us, finch_name, opts)
  end

  defp request_encoded(provider, url, encoded, context, deadline_us, finch_name, opts) do
    with {:ok, request} <-
           build_request(provider, url, encoded, context),
         {:ok, tracker_token} <- tracker_token(context) do
      request = %{request | headers: Lasso.Observability.Tracing.inject(request.headers)}
      opts = Keyword.put(opts, :request_budget, Map.get(provider, :request_budget_handle))
      run_request(request, finch_name, deadline_us, context, tracker_token, opts)
    end
  end

  defp encode_body(body, context) do
    case Jason.encode(body) do
      {:ok, json} ->
        {:ok, json}

      {:error, reason} ->
        AttemptProtocol.predispatch_failure(context, :encode_error)
        {:error, {:encode_error, Exception.message(reason)}}
    end
  end

  defp build_request(%{lasso_finch_template: %Finch.Request{} = template}, _url, json, context) do
    request = %{
      template
      | body: json,
        private: Map.put(template.private, :lasso_attempt, context)
    }

    {:ok, request}
  end

  defp build_request(provider, url, json, context) do
    {url, _auth} = ProviderHeaders.split_url(url)

    request =
      :post
      |> Finch.build(url, bounded_headers(provider), json)
      |> Finch.Request.put_private(:lasso_attempt, context)
      |> mark_literal()

    {:ok, request}
  rescue
    error ->
      AttemptProtocol.predispatch_failure(context, :request_build_error)
      {:error, {:request_build_error, Exception.message(error)}}
  end

  # OTP dials an IP-literal host without the dial module, so with a resolver set its send
  # task asks the resolver first, on every send.
  defp mark_literal(%Finch.Request{host: host} = request) do
    if Dial.literal?(host),
      do: Finch.Request.put_private(request, :lasso_dial_literal, true),
      else: request
  end

  defp tracker_token(nil), do: {:ok, nil}

  defp tracker_token(context) do
    case DispatchTracker.ready_token() do
      {:ok, token} ->
        {:ok, token}

      {:error, :unavailable} ->
        AttemptProtocol.predispatch_failure(context, :tracker_unavailable)
        {:error, {:local_capacity_rejection, :dispatch_tracker_unavailable}}
    end
  end

  defp request_options(deadline_us, context, opts) do
    monotonic_now =
      Keyword.get(opts, :monotonic_now_fun, fn -> System.monotonic_time(:microsecond) end)

    remaining_us = deadline_us - monotonic_now.()

    if remaining_us >= @minimum_timeout_us do
      remaining_ms = div(remaining_us, 1_000)

      {:ok,
       [
         pool_timeout: remaining_ms,
         receive_timeout: remaining_ms,
         request_timeout: remaining_ms
       ]}
    else
      send_start_error(:deadline_expired, context)
    end
  end

  defp run_request(request, finch_name, deadline_us, context, tracker_token, opts) do
    case acquire_admission(request, context, opts) do
      {:ok, lease} ->
        result =
          run_admitted_request(
            request,
            finch_name,
            deadline_us,
            context,
            tracker_token,
            opts,
            lease
          )

        case result do
          {:ok, {:raw, _body, ^lease, _status, _stated_ms}} = retained ->
            retained

          {:ok, {:raw, _body, ^lease}} = retained ->
            retained

          other ->
            UpstreamAdmission.release(lease, :request_finished)
            other
        end

      {:error, reason} ->
        AttemptProtocol.predispatch_failure(context, :local)
        {:error, {:local_capacity_rejection, reason}}
    end
  end

  defp run_admitted_request(request, finch_name, deadline_us, context, tracker_token, opts, lease) do
    DispatchTracker.begin_attempt(context, tracker_token)

    case request_options(deadline_us, context, opts) do
      {:ok, request_options} ->
        with :ok <- final_deadline_gate(deadline_us, context, opts),
             :ok <-
               UpstreamAdmission.admit_budget(
                 Keyword.get(opts, :request_budget),
                 :http
               ),
             :ok <- DispatchTracker.open_send(context, tracker_token) do
          io_start_us = System.monotonic_time(:microsecond)

          outcome =
            try do
              {:returned,
               finch_request(
                 request,
                 finch_name,
                 request_options,
                 deadline_us,
                 opts,
                 lease,
                 context,
                 tracker_token
               )}
            rescue
              error -> {:raised, error}
            catch
              kind, reason -> {:caught, kind, reason}
            end

          dispatch_state = DispatchTracker.attempt_state(context)

          tracker_healthy? =
            is_nil(context) or dispatch_state != :not_started or
              DispatchTracker.session_healthy?(tracker_token)

          DispatchTracker.clear_attempt(context)
          io_duration_us = max(System.monotonic_time(:microsecond) - io_start_us, 0)

          handle_request_outcome(
            {outcome, dispatch_state, tracker_healthy?},
            context,
            lease,
            io_duration_us,
            Keyword.get(opts, :method_class)
          )
        else
          {:error, reason} ->
            DispatchTracker.clear_attempt(context)
            send_start_error(reason, context)
        end

      {:error, _reason} = error ->
        DispatchTracker.clear_attempt(context)
        error
    end
  end

  defp final_deadline_gate(deadline_us, _context, opts) do
    monotonic_now =
      Keyword.get(opts, :monotonic_now_fun, fn -> System.monotonic_time(:microsecond) end)

    if monotonic_now.() < deadline_us, do: :ok, else: {:error, :deadline_expired}
  end

  defp send_start_error(reason, context) do
    {failure, error} = Http.start_refusal(reason)
    AttemptProtocol.predispatch_failure(context, failure)
    {:error, error}
  end

  defp finch_request(
         request,
         finch_name,
         request_options,
         deadline_us,
         opts,
         lease,
         context,
         tracker_token
       ) do
    case Keyword.get(opts, :request_fun) do
      nil ->
        stream_request(
          request,
          finch_name,
          request_options,
          deadline_us,
          lease,
          context,
          tracker_token
        )

      request_fun when is_function(request_fun, 3) ->
        case request_fun.(request, finch_name, request_options) do
          {:ok, %Finch.Response{body: body} = response} when is_binary(body) ->
            case UpstreamAdmission.reserve_response(lease, byte_size(body), 2) do
              :ok -> {:ok, response}
              {:error, reason} -> {:error, {:response_limit, reason}}
            end

          other ->
            other
        end
    end
  end

  defp stream_request(
         request,
         finch_name,
         request_options,
         deadline_us,
         lease,
         context,
         tracker_token
       ) do
    response_limit = UpstreamAdmission.response_limit(lease.admission)

    initial = %{
      body: [],
      error: nil,
      headers: [],
      status: nil,
      trailers: []
    }

    stream_fun = fn
      {:status, status}, acc ->
        {:cont, %{acc | status: status}}

      {:headers, headers}, acc ->
        case validate_response_headers(headers, response_limit) do
          :ok ->
            {:cont, %{acc | headers: acc.headers ++ headers}}

          {:error, reason} ->
            _ = UpstreamAdmission.reject_response(lease, reason)
            {:halt, %{acc | error: reason}}
        end

      {:data, data}, acc ->
        case UpstreamAdmission.reserve_response(lease, byte_size(data), 2) do
          :ok -> {:cont, %{acc | body: [data | acc.body]}}
          {:error, reason} -> {:halt, %{acc | error: reason}}
        end

      {:trailers, trailers}, acc ->
        {:cont, %{acc | trailers: acc.trailers ++ trailers}}
    end

    case stream_with_deadline(
           request,
           finch_name,
           initial,
           stream_fun,
           request_options,
           deadline_us,
           context,
           tracker_token
         ) do
      {:ok, %{error: nil} = acc} ->
        {:ok,
         %Finch.Response{
           status: acc.status,
           headers: acc.headers,
           body: acc.body |> Enum.reverse() |> IO.iodata_to_binary(),
           trailers: acc.trailers
         }}

      {:ok, %{error: reason}} ->
        {:error, {:response_limit, reason}}

      {:error, error, %{error: nil}} ->
        {:error, error}

      {:error, _error, %{error: reason}} ->
        {:error, {:response_limit, reason}}
    end
  end

  # Finch 0.23 can check a still-open HTTP/1 connection back into its pool after
  # Mint 1.11 reports a receive timeout. Its unfinished response can then be
  # mistaken for the next request's response. So Finch gets no receive timeout, and
  # only our kill of the checkout owner at the deadline ends a request, however
  # late that kill runs, which discards the checkout.
  # The wait ends at or after the absolute deadline, so an attempt silent until
  # its cutoff is stamped as ending there, which the attempt owner judges a deadline.
  defp stream_with_deadline(
         request,
         finch_name,
         initial,
         stream_fun,
         request_options,
         deadline_us,
         context,
         tracker_token
       ) do
    finch_options =
      Keyword.merge(request_options, receive_timeout: :infinity, request_timeout: :infinity)

    task =
      Task.async(
        Lasso.Observability.Tracing.wrap(fn ->
          DispatchTracker.inherit_attempt(context, tracker_token)

          outcome =
            try do
              {:returned,
               case request do
                 %Finch.Request{private: %{lasso_dial_literal: true}} ->
                   stream_literal(request, finch_name, initial, stream_fun, finch_options)

                 _private ->
                   Finch.stream_while(request, finch_name, initial, stream_fun, finch_options)
               end}
            rescue
              error -> {:raised, error, __STACKTRACE__}
            catch
              kind, reason -> {:caught, kind, reason, __STACKTRACE__}
            end

          {outcome, DispatchTracker.attempt_state(context)}
        end)
      )

    wait_ms = max(-Integer.floor_div(System.monotonic_time(:microsecond) - deadline_us, 1_000), 0)

    case Task.yield(task, wait_ms) do
      {:ok, {{:returned, result}, state}} ->
        DispatchTracker.merge_attempt(context, state)
        result

      {:ok, {{:raised, error, stacktrace}, state}} ->
        DispatchTracker.merge_attempt(context, state)
        reraise error, stacktrace

      {:ok, {{:caught, kind, reason, stacktrace}, state}} ->
        DispatchTracker.merge_attempt(context, state)
        :erlang.raise(kind, reason, stacktrace)

      nil ->
        _ = Task.shutdown(task, :brutal_kill)
        DispatchTracker.merge_attempt(context, AttemptProtocol.dispatch_state(context))
        {:error, Finch.TransportError.exception(reason: :timeout), initial}
    end
  end

  defp stream_literal(request, finch_name, initial, stream_fun, finch_options) do
    case Dial.permit_literal(request.host) do
      :ok -> Finch.stream_while(request, finch_name, initial, stream_fun, finch_options)
      {:error, :dial_refused} -> {:error, %Finch.TransportError{reason: :dial_refused}, initial}
    end
  end

  defp acquire_admission(request, context, opts) do
    capacity_key = {request.scheme, String.downcase(request.host), request.port}

    upstream_instance_id =
      case Keyword.get(opts, :upstream_instance_id) do
        instance_id when is_binary(instance_id) -> instance_id
        _missing -> unscoped_instance_id(capacity_key)
      end

    metadata = %{
      method_class: Keyword.get(opts, :method_class, :system),
      transport: :http,
      tracked_attempt?: not is_nil(context)
    }

    UpstreamAdmission.acquire(capacity_key, upstream_instance_id,
      admission: Keyword.get(opts, :admission, UpstreamAdmission),
      metadata: metadata
    )
  end

  defp unscoped_instance_id(capacity_key) do
    suffix =
      capacity_key
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    "unscoped-http:#{suffix}"
  end

  defp validate_response_headers(headers, response_limit) do
    content_encodings = header_values(headers, "content-encoding")

    content_lengths =
      headers |> header_values("content-length") |> split_header_tokens()

    transfer_encodings =
      headers |> header_values("transfer-encoding") |> split_header_tokens()

    cond do
      Enum.any?(content_encodings, &(String.downcase(String.trim(&1)) not in ["", "identity"])) ->
        {:error, :compressed_response}

      transfer_encodings not in [[], ["chunked"]] ->
        {:error, :compressed_response}

      transfer_encodings != [] and content_lengths != [] ->
        {:error, :ambiguous_framing}

      true ->
        validate_content_lengths(content_lengths, response_limit)
    end
  end

  defp validate_content_lengths(lengths, response_limit) do
    Enum.reduce_while(lengths, {:ok, nil}, fn value, {:ok, expected} ->
      case Integer.parse(value) do
        {length, ""} when length >= 0 and length <= response_limit ->
          if expected in [nil, length],
            do: {:cont, {:ok, length}},
            else: {:halt, {:error, :conflicting_content_length}}

        {length, ""} when length > response_limit ->
          {:halt, {:error, :response_too_large}}

        _malformed ->
          {:halt, {:error, :malformed_content_length}}
      end
    end)
    |> case do
      {:ok, _length} -> :ok
      error -> error
    end
  end

  defp split_header_tokens(values) do
    Enum.flat_map(values, fn value ->
      value
      |> :binary.split(",", [:global])
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    end)
  end

  defp content_type(headers) do
    case header_values(headers, "content-type") do
      [value | _] -> String.slice(value, 0, 100)
      [] -> nil
    end
  end

  defp header_values(headers, wanted_name) do
    Enum.flat_map(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == wanted_name, do: [value], else: []

      _invalid ->
        []
    end)
  end

  defp handle_request_outcome(
         {{:returned, {:ok, %Finch.Response{status: status, body: body, headers: headers}}},
          _state, _healthy?},
         context,
         lease,
         io_duration_us,
         method_class
       ) do
    case handle_response(status, body, headers) do
      {:error, reason} = error ->
        if Http.answer_owner(method_class) == :transport,
          do: report(context, Http.failed_report(failed_answer(reason), io_duration_us))

        error

      {:ok, {:raw, raw_body}} ->
        case Http.retention(tracking(context), status) do
          :plain ->
            {:ok, {:raw, raw_body}}

          :leased_with_status ->
            {:ok, {:raw, raw_body, lease, status, ErrorNormalizer.retry_after_ms(headers, nil)}}

          :leased ->
            case ErrorNormalizer.retry_after_ms(headers, nil) do
              nil -> {:ok, {:raw, raw_body, lease}}
              stated_wait_ms -> {:ok, {:raw, raw_body, lease, nil, stated_wait_ms}}
            end
        end
    end
  end

  defp handle_request_outcome(
         {{:returned, {:error, {:response_limit, reason}}}, _state, _healthy?},
         context,
         _lease,
         io_duration_us,
         _method_class
       ) do
    report(context, Reply.limit_report(io_duration_us))
    {:error, {:response_limit, reason}}
  end

  # A refused dial opened no connection, whatever the dispatch tracker reports.
  defp handle_request_outcome(
         {{:returned, {:error, %Finch.TransportError{reason: :dial_refused} = error}}, _state,
          _healthy?},
         context,
         _lease,
         _io_duration_us,
         _method_class
       ) do
    AttemptProtocol.predispatch_failure(context, :dial_refused)
    normalize_finch_error(error)
  end

  defp handle_request_outcome(
         {{:returned, {:error, %Finch.TransportError{reason: reason} = error}}, :not_started,
          true},
         %AttemptProtocol.Context{} = context,
         _lease,
         _io_duration_us,
         _method_class
       ) do
    AttemptProtocol.predispatch_failure(context, Http.connect_reason(reason))
    normalize_finch_error(error)
  end

  defp handle_request_outcome(
         {{:returned, {:error, reason}}, dispatch_state, tracker_healthy?},
         context,
         _lease,
         _io_duration_us,
         _method_class
       ) do
    certainty = Http.certainty(dispatch_state, tracker_healthy?)
    report(context, Http.failure_report(certainty, wire_error(reason)))
    normalize_finch_error(reason)
  end

  defp handle_request_outcome(
         {{:raised, error}, dispatch_state, tracker_healthy?},
         context,
         _lease,
         _io_duration_us,
         _method_class
       ) do
    certainty = Http.certainty(dispatch_state, tracker_healthy?)
    report(context, Http.failure_report(certainty, wire_error(error)))
    {:error, Http.crash_error(:raised, certainty)}
  end

  defp handle_request_outcome(
         {{:caught, _kind, reason}, dispatch_state, tracker_healthy?},
         context,
         _lease,
         _io_duration_us,
         _method_class
       ) do
    certainty = Http.certainty(dispatch_state, tracker_healthy?)
    report(context, Http.failure_report(certainty, wire_error(reason)))
    {:error, Http.crash_error(:caught, certainty)}
  end

  defp tracking(nil), do: :untracked
  defp tracking(_context), do: :tracked

  defp report(context, {:predispatch, reason}),
    do: AttemptProtocol.predispatch_failure(context, reason)

  defp report(context, {:terminal, kind, fields}),
    do: AttemptProtocol.terminal(context, kind, fields)

  defp failed_answer({:rate_limit, payload}) do
    stated = Map.get(payload, :retry_after_ms)

    case RetryAfter.asked_rest(:rate_limit, stated, payload[:status], nil, payload[:message]) do
      nil -> {:rate_limit, :none}
      retry_after_ms -> {:rate_limit, {:some, retry_after_ms}}
    end
  end

  defp failed_answer({class, %{status: status}}), do: {class, status}

  defp wire_error(%Finch.TransportError{reason: reason}), do: {:transport_error, reason}
  defp wire_error(%Finch.HTTPError{}), do: :http_error
  defp wire_error(_error), do: :other

  defp normalize_finch_error(%Finch.TransportError{reason: :timeout}), do: {:error, :timeout}

  defp normalize_finch_error(%Finch.TransportError{reason: :dial_refused}),
    do: {:error, {:local_capacity_rejection, :dial_refused}}

  defp normalize_finch_error(%Finch.TransportError{reason: reason}),
    do: {:error, {:network_error, reason}}

  defp normalize_finch_error(%Finch.Error{reason: reason}),
    do: {:error, {:local_capacity_rejection, reason}}

  defp normalize_finch_error(%Finch.HTTPError{}),
    do: {:error, {:network_error, :http_protocol_error}}

  defp normalize_finch_error(reason), do: {:error, reason}

  defp bounded_error_message(message) do
    prefix = binary_part(message, 0, min(byte_size(message), 1_000))

    case :unicode.characters_to_binary(prefix, :utf8, :utf8) do
      bytes when is_binary(bytes) -> :binary.copy(bytes)
      {_status, bytes, _rest} -> :binary.copy(bytes)
    end
  end

  defp handle_response(status, body, headers) do
    case Http.status(status) do
      :rate_limited -> {:error, {:rate_limit, rate_limit_payload(status, body, headers)}}
      :success -> {:ok, {:raw, body}}
      :check_body -> failed_response(status, body, headers)
    end
  end

  defp rate_limit_payload(status, body, headers) do
    error =
      case UpstreamResponse.parse_unary(body) do
        {:ok, %UpstreamResponse.Validated{kind: :error} = error} -> error
        _other -> nil
      end

    payload =
      case error do
        nil ->
          %{status: status}

        error ->
          %{
            status: status,
            code: error.error_code,
            message: bounded_error_message(error.error_message)
          }
      end

    case ErrorNormalizer.retry_after_ms(headers, error) do
      nil -> payload
      delay -> Map.put(payload, :retry_after_ms, delay)
    end
  end

  defp failed_response(status, body, headers) do
    case UpstreamResponse.parse_unary(body) do
      {:ok, %UpstreamResponse.Validated{kind: :error}} ->
        {:ok, {:raw, body}}

      _not_json_rpc_error ->
        {:error,
         {Http.failed_status(status),
          %{status: status, body: body, content_type: content_type(headers)}}}
    end
  end

  defp bounded_headers(provider) do
    provider
    |> ProviderHeaders.build()
    |> put_identity_encoding()
  end

  defp put_identity_encoding(headers) do
    Enum.reject(headers, fn {name, _value} ->
      String.downcase(to_string(name)) == "accept-encoding"
    end) ++ [{"accept-encoding", "identity"}]
  end

  defp deadline_from_timeout(timeout_ms),
    do: System.monotonic_time(:microsecond) + timeout_ms * 1_000

  defp generate_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
end
