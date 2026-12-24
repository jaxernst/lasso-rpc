defmodule Lasso.RPC.Transports.HTTP do
  @moduledoc """
  HTTP transport implementation for RPC requests.

  Handles HTTP-based JSON-RPC requests with proper error normalization
  and provider-specific configuration handling. Implements the new Transport
  behaviour for transport-agnostic request routing.
  """

  @behaviour Lasso.RPC.Transport

  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.Core.Support.{ErrorClassifier, ErrorNormalizer, TransactionOutcome}

  alias Lasso.Core.Transport.{
    AttemptProtocol,
    LogFilterCheck,
    UpstreamAdmission,
    UpstreamResponse
  }

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{ExecutionEnvelope, PreparedRequest}
  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Transport.HTTP.Client, as: HttpClient
  alias LassoCore.Attempt.{Http, Reply}
  alias LassoCore.Classify.RetryAfter

  @response_heap_tuning_key {__MODULE__, :response_heap_tuning_enabled}
  @response_validation_min_heap_size 4_185

  # Channel is the provider configuration for HTTP (stateless)
  @type channel :: %{url: String.t(), provider_id: String.t(), config: map()}

  # New Transport behaviour implementation

  @impl true
  def open(provider_config, opts \\ []) do
    provider_id = Keyword.get(opts, :provider_id, Map.get(provider_config, :id, "unknown"))
    profile = Keyword.get(opts, :profile, Map.get(provider_config, :profile))
    chain_id = Keyword.get(opts, :chain_id, Map.get(provider_config, :chain_id))
    instance_id = Keyword.get(opts, :instance_id)

    case get_http_url(provider_config) do
      nil ->
        {:error,
         JError.new(-32_000, "No HTTP URL configured for provider",
           provider_id: provider_id,
           retriable?: false
         )}

      url ->
        channel = %{
          url: url,
          provider_id: provider_id,
          instance_id: instance_id,
          profile: profile,
          chain_id: chain_id,
          provider_capabilities: Map.get(provider_config, :capabilities),
          config: provider_config,
          configured_values: ConfiguredValues.of(provider_config),
          request_config: HttpClient.prepare_provider(provider_config)
        }

        {:ok, channel}
    end
  end

  @impl true
  def healthy?(%{url: url}) when is_binary(url), do: true
  def healthy?(_), do: false

  @impl true
  def capabilities(_channel) do
    %{
      unary?: true,
      subscriptions?: false,
      # HTTP supports all methods by default
      methods: :all
    }
  end

  @impl true
  def request(channel, rpc_request, timeout \\ 30_000) do
    method = Map.get(rpc_request, "method")
    params = Map.get(rpc_request, "params", [])
    request_id = Map.get(rpc_request, "id")

    perform_request(
      Map.merge(channel, %{
        method: method,
        log_filter: PreparedRequest.log_filter(method, params)
      }),
      request_id,
      request_id,
      timeout,
      fn provider_config, options ->
        HttpClient.request(provider_config, method, params, options)
      end
    )
  end

  @impl true
  def request_prepared(channel, %PreparedRequest{} = prepared, timeout) do
    perform_request(
      Map.merge(channel, %{method: prepared.method, log_filter: prepared.log_filter}),
      prepared.transport_id,
      prepared.client_id,
      timeout,
      fn provider_config, options ->
        HttpClient.request_prepared(provider_config, prepared, options)
      end
    )
  end

  defp perform_request(
         %{provider_id: provider_id, config: provider_config} = channel,
         upstream_id,
         client_id,
         timeout,
         request_fun
       ) do
    io_start_us = System.monotonic_time(:microsecond)
    dispatch_context = AttemptProtocol.context()
    deadline_us = request_deadline_us(io_start_us, timeout, AttemptProtocol.deadline_us())

    request_config = Map.get(channel, :request_config, provider_config)

    result =
      case request_fun.(request_config,
             request_id: upstream_id,
             timeout: timeout,
             deadline_us: deadline_us,
             upstream_instance_id: Map.get(channel, :instance_id),
             attempt_dispatch: dispatch_context
           ) do
        {:ok, {:raw, raw_bytes}} ->
          validate_received_response(
            raw_bytes,
            nil,
            channel,
            {upstream_id, client_id},
            dispatch_context,
            deadline_us,
            io_start_us
          )

        {:ok, {:raw, raw_bytes, lease}} ->
          validate_received_response(
            raw_bytes,
            lease,
            channel,
            {upstream_id, client_id},
            dispatch_context,
            deadline_us,
            io_start_us
          )

        {:ok, {:raw, raw_bytes, lease, status, stated_ms}} ->
          validate_received_response(
            raw_bytes,
            lease,
            channel,
            {upstream_id, client_id},
            dispatch_context,
            deadline_us,
            io_start_us,
            {status, stated_ms}
          )

        {:error, reason} ->
          error =
            normalize_transport(reason, channel,
              provider_id: provider_id,
              profile: Map.get(channel, :profile),
              chain_id: Map.get(channel, :chain_id),
              provider_capabilities: Map.get(channel, :provider_capabilities),
              configured_values: Map.get(channel, :configured_values, []),
              context: :transport,
              transport: :http
            )

          commit_rejection_response(reason, error, channel, dispatch_context, io_start_us)
          {:error, error}
      end

    # Calculate I/O latency
    io_ms = div(System.monotonic_time(:microsecond) - io_start_us, 1000)

    # Return latency as third tuple element for both success and error
    case result do
      {:ok, response} ->
        {:ok, response, io_ms}

      {:error, reason} ->
        {:error, reason, io_ms}
    end
  end

  defp validate_received_response(
         raw_bytes,
         lease,
         channel,
         {upstream_id, client_id},
         dispatch_context,
         deadline_us,
         io_start_us,
         {http_status, header_wait_ms} \\ {nil, nil}
       ) do
    received_at_us = System.monotonic_time(:microsecond)
    tune_response_heap()

    log_filter = Map.get(channel, :log_filter, :none)

    {validation, validated_at_us} =
      case UpstreamResponse.parse_unary(raw_bytes, LassoCore.LogFilter.summary(log_filter)) do
        {:ok, validated} ->
          reply = UpstreamResponse.finalize_unary(validated, raw_bytes, upstream_id, client_id)
          validated_at_us = System.monotonic_time(:microsecond)

          checked =
            LogFilterCheck.check(reply, validated.log_rows, log_filter, %{
              provider_id: channel.provider_id,
              chain_id: Map.get(channel, :chain_id),
              transport: :http
            })

          {checked, validated_at_us}

        rejected ->
          {UpstreamResponse.rejection(rejected), System.monotonic_time(:microsecond)}
      end

    settle_raw_response(%{
      validation: validation,
      http_status: http_status,
      header_wait_ms: header_wait_ms,
      raw_bytes: raw_bytes,
      response_lease: lease,
      method: Map.get(channel, :method),
      provider_id: channel.provider_id,
      profile: Map.get(channel, :profile),
      chain_id: Map.get(channel, :chain_id),
      provider_capabilities: Map.get(channel, :provider_capabilities),
      dispatch_context: dispatch_context,
      deadline_us: deadline_us,
      io_duration_us: max(received_at_us - io_start_us, 0),
      validated_at_us: validated_at_us
    })
  end

  defp commit_rejection_response({kind, _payload}, error, %{method: method}, context, started) do
    if Http.upstream_answer?(kind) and
         Http.answer_owner(ExecutionEnvelope.classify(method)) == :normalized,
       do: commit_application_response(error, context, started),
       else: :ok
  end

  defp commit_rejection_response(_, _, _, _, _), do: :ok

  defp commit_application_response(error, context, started) do
    report(
      context,
      Http.normalized_report(
        error.code,
        error.category,
        max(System.monotonic_time(:microsecond) - started, 0),
        retry_after(error)
      )
    )
  end

  defp refusal_rest(jerr, header_wait_ms) do
    (header_wait_ms || RetryAfter.from_body(%{error_data: jerr.data, error_message: jerr.message}))
    |> RetryAfter.refusal_rest(jerr.http_status, jerr.message)
  end

  defp retry_after(%JError{} = error) do
    case TransactionOutcome.retry_after(error) do
      delay when is_integer(delay) and delay >= 0 -> {:some, delay}
      _none -> :none
    end
  end

  defp retry_after(_error), do: :none

  defp report(context, {:terminal, kind, fields}),
    do: AttemptProtocol.terminal(context, kind, fields)

  defp report_at(context, {:terminal, kind, fields}, event_us),
    do: AttemptProtocol.terminal_at(context, kind, fields, event_us)

  defp normalize_transport(reason, %{method: "eth_sendRawTransaction"}, opts),
    do: TransactionOutcome.transport_error(reason, opts)

  defp normalize_transport(reason, _channel, opts), do: ErrorNormalizer.normalize(reason, opts)

  @impl true
  def subscribe(_channel, _rpc_request, _handler_pid) do
    # HTTP doesn't support subscriptions
    {:error, :unsupported_method}
  end

  @impl true
  def unsubscribe(_channel, _subscription_ref) do
    # HTTP doesn't support subscriptions
    {:error, :unsupported_method}
  end

  @impl true
  def close(_channel) do
    # HTTP channels are stateless
    :ok
  end

  @doc false
  @spec configure_response_heap_tuning(boolean()) :: :ok
  def configure_response_heap_tuning(enabled) when is_boolean(enabled) do
    :persistent_term.put(@response_heap_tuning_key, enabled)
  end

  @doc false
  @spec response_heap_tuning_enabled?() :: boolean()
  def response_heap_tuning_enabled? do
    :persistent_term.get(@response_heap_tuning_key, false)
  end

  @doc false
  @spec tune_response_heap() :: :ok
  def tune_response_heap do
    if response_heap_tuning_enabled?() do
      Process.flag(:min_heap_size, @response_validation_min_heap_size)
    end

    :ok
  end

  # Private functions

  defp get_http_url(provider_config) do
    Map.get(provider_config, :url) || Map.get(provider_config, :http_url)
  end

  defp request_deadline_us(started_at_us, timeout, decision_deadline_us)
       when is_integer(timeout) and timeout >= 0 and is_integer(decision_deadline_us),
       do: Reply.request_deadline(started_at_us, timeout, {:some, decision_deadline_us})

  defp request_deadline_us(started_at_us, timeout, nil)
       when is_integer(timeout) and timeout >= 0,
       do: Reply.request_deadline(started_at_us, timeout, :none)

  defp settle_raw_response(%{validated_at_us: validated_at_us, deadline_us: deadline_us} = input) do
    case Reply.before_cutoff(validated_at_us, deadline_us) do
      :expired -> settle_late_response(input)
      :in_time -> settle_validated_response(input)
    end
  end

  defp settle_late_response(input) do
    {release, report} = Http.expired_answer()
    release_response_lease(input, release)
    report_at(input.dispatch_context, report, input.validated_at_us)

    {:error,
     ErrorNormalizer.normalize(:timeout,
       provider_id: input.provider_id,
       context: :transport,
       transport: :http
     )}
  end

  defp settle_validated_response(%{validation: {:ok, response}} = input) do
    case retain_response_lease(response, input) do
      {:ok, response} ->
        report_at(
          input.dispatch_context,
          Reply.retained_report(:success, input.io_duration_us),
          input.validated_at_us
        )

        {:ok, response}

      {:error, reason} ->
        refuse_retention(input, :success)

        {:error,
         ErrorNormalizer.normalize({:response_limit, reason},
           provider_id: input.provider_id,
           context: :transport,
           transport: :http
         )}
    end
  end

  defp settle_validated_response(%{validation: {:error, %JError{} = jerr}} = input) do
    resolution =
      resolve_error(input, jerr.code, jerr.message,
        data: jerr.data,
        http_status: input.http_status,
        provider_id: input.provider_id,
        profile: Map.get(input, :profile),
        chain_id: Map.get(input, :chain_id),
        provider_capabilities: Map.get(input, :provider_capabilities),
        emit?: false
      )

    jerr = %{
      jerr
      | provider_id: input.provider_id,
        http_status: input.http_status,
        source: :jsonrpc,
        transport: :http,
        category: resolution.category,
        retriable?: resolution.retriable?,
        breaker_penalty?: resolution.breaker_penalty?,
        resolution: resolution
    }

    case retain_response_lease(jerr, input) do
      {:ok, jerr} ->
        :ok = observe_error(resolution, jerr.message, jerr.data)

        report_at(
          input.dispatch_context,
          Reply.retained_report(
            {:error, jerr.code, resolution.control_category,
             if(resolution.control_category == :rate_limit,
               do: refusal_rest(jerr, Map.get(input, :header_wait_ms))
             )},
            input.io_duration_us
          ),
          input.validated_at_us
        )

        {:error, jerr}

      {:error, reason} ->
        refuse_retention(input, :error)

        {:error,
         ErrorNormalizer.normalize({:response_limit, reason},
           provider_id: input.provider_id,
           context: :transport,
           transport: :http
         )}
    end
  end

  defp settle_validated_response(%{validation: {:invalid, parse_reason}} = input) do
    {release, report} = Http.invalid_answer(parse_reason, input.io_duration_us)
    release_response_lease(input, release)
    report_at(input.dispatch_context, report, input.validated_at_us)

    {:error,
     JError.new(-32_700, "Invalid JSON-RPC response format",
       data: %{reason: parse_reason, raw_bytes_size: byte_size(input.raw_bytes)},
       provider_id: input.provider_id,
       source: :transport,
       transport: :http,
       category: :server_error,
       retriable?: true,
       breaker_penalty?: true
     )}
  end

  defp refuse_retention(input, answer) do
    {release, report} = Http.refused_answer(answer, input.io_duration_us)
    release_response_lease(input, release)
    report_at(input.dispatch_context, report, input.validated_at_us)
  end

  defp resolve_error(%{method: "eth_sendRawTransaction"}, code, message, opts),
    do: TransactionOutcome.resolve(code, message, opts)

  defp resolve_error(_input, code, message, opts),
    do: ErrorClassifier.resolve(code, message, opts)

  defp observe_error(%{classification_path: :transaction_outcome}, _message, _data), do: :ok

  defp observe_error(resolution, message, data),
    do: ErrorClassifier.observe(resolution, message, data)

  defp retain_response_lease(response, %{response_lease: nil}), do: {:ok, response}

  defp retain_response_lease(response, %{response_lease: lease} = input) do
    owner =
      case input.dispatch_context do
        %AttemptProtocol.Context{owner: owner} -> owner
        _untracked -> self()
      end

    Capacity.retain(response, lease, owner, byte_size(input.raw_bytes))
  end

  defp release_response_lease(%{response_lease: nil}, _reason), do: :ok

  defp release_response_lease(%{response_lease: lease}, reason),
    do: UpstreamAdmission.release(lease, reason)
end
