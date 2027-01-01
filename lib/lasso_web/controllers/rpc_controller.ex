defmodule LassoWeb.RPCController do
  @moduledoc """
  Ethereum JSON-RPC controller providing endpoints for blockchain interactions.

  This controller acts as a smart proxy that:
  - Forwards read-only RPC requests a provider based on a selected strategy
  - Routes requests based on real-time performance benchmarks
  - Provides automatic failover to healthy providers
  - Rejects subscription requests (use WebSocket for real-time events)

  Supported methods:
  - eth_getLogs: Historical log queries
  - eth_getBlockByNumber: Block data retrieval
  - eth_blockNumber: Latest block number
  - eth_chainId: Chain identification
  - eth_getBalance: Account balance queries
  - eth_getTransactionCount: Account nonce
  - eth_getCode: Contract code
  - eth_call: Contract read calls
  - eth_estimateGas: Gas estimation
  - eth_gasPrice: Current gas price
  - eth_maxPriorityFeePerGas: EIP-1559 fee data
  - eth_feeHistory: Historical fee data
  """

  use LassoWeb, :controller
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Config.MethodConstraints
  alias Lasso.Config.MethodPolicy
  alias Lasso.Config.ProfileValidator
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.RequestValidator
  alias Lasso.RPC.RequestOptions.Builder, as: RequestOptionsBuilder
  alias Lasso.RPC.{ReplyProjection, RequestOutcome, RequestPipeline}
  alias Lasso.RPC.Response
  alias Lasso.RPC.Strategies.Registry, as: StrategyRegistry
  alias LassoWeb.Plugs.ObservabilityPlug
  alias LassoWeb.Plugs.RequestTimingPlug
  alias LassoWeb.RPC.{BatchResult, Helpers}
  alias LassoWeb.RPCController.BatchExecutor

  @jsonrpc_version "2.0"

  @type transport :: :http | :ws | :both

  @doc """
  Handle JSON-RPC requests for any supported chain.
  """
  @spec rpc(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc(conn, %{"chain_id" => chain_id} = params) do
    case chain_id do
      nil ->
        Logger.error("Missing chain_id parameter", params: inspect(params))

        error = JError.new(-32_602, "Missing chain_id parameter")
        Helpers.reject_http_body(put_status(conn, :bad_request), error)

        conn
        |> put_status(:bad_request)
        |> json(JError.to_response(error, nil))

      chain_id ->
        profile = routing_profile(conn)
        provider_override = extract_provider_override(conn, [])

        with {:ok, resolved_chain_id} <- resolve_chain(profile, chain_id),
             :ok <- validate_provider_override(profile, resolved_chain_id, provider_override) do
          requested_strategy = strategy_from(conn, params)

          conn =
            conn
            |> assign(:requested_provider_strategy, requested_strategy)
            |> assign(:provider_strategy, requested_strategy)
            |> assign(:resolved_provider_override, provider_override)

          handle_chain_rpc(conn, resolved_chain_id)
        else
          {:error, reason} ->
            error = JError.new(-32_602, "Unsupported chain: #{reason}")
            Helpers.reject_http_body(put_status(conn, :bad_request), error)

            conn
            |> put_status(:bad_request)
            |> json(JError.to_response(error, nil))
        end
    end
  end

  @spec rpc_base(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_base(conn, params) do
    rpc_with_strategy(conn, params, StrategyRegistry.default_strategy())
  end

  @spec rpc_fastest(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_fastest(conn, params) do
    rpc_with_strategy(conn, params, :fastest)
  end

  @spec rpc_load_balanced(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_load_balanced(conn, params), do: rpc_with_strategy(conn, params, :load_balanced)
  @spec rpc_balanced_fast(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_balanced_fast(conn, params), do: rpc_with_strategy(conn, params, :balanced_fast)
  @spec rpc_priority(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_priority(conn, params), do: rpc_with_strategy(conn, params, :priority)

  defp rpc_with_strategy(conn, params, strategy_atom) do
    conn
    |> assign(:provider_strategy, strategy_atom)
    |> rpc(params)
  end

  @spec rpc_provider_override(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def rpc_provider_override(
        conn,
        %{"provider_id" => provider_id, "chain_id" => chain_id} = params
      ) do
    handle_provider_override_rpc(conn, params, chain_id, provider_id)
  end

  defp handle_provider_override_rpc(conn, params, chain_id, provider_id) do
    params_with_override =
      Map.merge(params, %{
        "chain_id" => chain_id,
        "provider_override" => provider_id
      })

    rpc(conn, params_with_override)
  end

  defp handle_chain_rpc(conn, chain_id) do
    conn = assign(conn, :outcome_op_id, Helpers.http_op_id(conn))
    body = Map.get(conn.params, "_json", conn.params)

    case body do
      requests when is_list(requests) ->
        handle_json_rpc_batch(conn, requests, chain_id)

      request when is_map(request) ->
        handle_json_rpc(conn, request, chain_id)

      _ ->
        error = JError.new(-32_600, "Invalid Request")
        Helpers.reject_http_body(conn, error, chain_id)
        json(conn, JError.to_response(error, nil))
    end
  end

  defp handle_json_rpc(conn, params, chain) do
    case validate_json_rpc_request(params) do
      {:ok, request} ->
        request
        |> process_json_rpc_request(chain, conn)
        |> reply_single(conn, request, chain, Map.get(request, "id"))

      {:invalid, error, response_id} ->
        reply_single({:error, error}, conn, params, chain, response_id)
    end
  end

  defp reply_single(result, conn, request, chain, id) do
    outcome = note_single(result, conn, request, chain)
    ctx = result_context(result)

    if notification_request?(request) do
      conn
      |> maybe_inject_observability_metadata(ctx)
      |> send_resp(204, "")
    else
      reply = reply_value(result)
      projected = ReplyProjection.project(reply, outcome, id, conn.path_params["profile"])
      ctx = RequestOutcome.projected_context(ctx, reply, projected)

      conn
      |> maybe_inject_observability_metadata(ctx)
      |> then(&send_single(projected, &1, id, ctx))
    end
  after
    release_response_capacity(result, release_reason(result, request))
  end

  defp result_context({_status, _value, ctx}), do: ctx
  defp result_context(_result), do: nil

  defp reply_value({:ok, value, _ctx}), do: value
  defp reply_value({:error, error, _ctx}), do: JError.from(error)
  defp reply_value({:error, error}), do: JError.from(error)

  defp release_reason({:ok, _value, _ctx}, request),
    do: if(notification_request?(request), do: :notification, else: :sent)

  defp release_reason(_error, _request), do: :error_sent

  defp send_single(%Response.Success{raw_bytes: bytes} = response, conn, _id, ctx) do
    bytes =
      case conn.assigns[:include_meta] do
        :body -> ObservabilityPlug.enrich_success(response, ctx)
        _mode -> bytes
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, bytes)
  end

  defp send_single(%JError{} = error, conn, id, ctx),
    do: send_json(conn, JError.to_response(error, id), ctx)

  defp send_single(result, conn, id, ctx),
    do: send_json(conn, %{jsonrpc: @jsonrpc_version, result: result, id: id}, ctx)

  defp send_json(conn, body, ctx) do
    case conn.assigns[:include_meta] do
      :body -> json(conn, ObservabilityPlug.enrich_response_body(body, ctx))
      _mode -> json(conn, body)
    end
  end

  defp notification_request?(request) when is_map(request) do
    RequestValidator.notification?(request)
  end

  defp notification_request?(_request), do: false

  defp handle_json_rpc_batch(conn, requests, chain) do
    cond do
      requests == [] ->
        error = JError.new(-32_600, "Invalid Request")
        Helpers.reject_http_body(conn, error, chain)
        json(conn, JError.to_response(error, nil))

      # Under status 200, ethers reports a missing response for each call. viem retries a 413.
      length(requests) > Helpers.max_batch_requests() ->
        error = Helpers.batch_too_large(length(requests))
        conn = put_status(conn, 400)
        Helpers.reject_http_body(conn, error, chain)
        json(conn, JError.to_response(error, nil))

      true ->
        execute_json_rpc_batch(conn, requests, chain)
    end
  end

  defp execute_json_rpc_batch(conn, requests, chain) do
    started_at_us = RequestTimingPlug.get_start_time(conn) || System.monotonic_time(:microsecond)

    {immediate, forwarded} =
      requests
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {request, index}, {ready, pending} ->
        case prepare_batch_item(request, index, chain, conn, started_at_us) do
          {:immediate, item, result} ->
            {[{item, result} | ready], pending}

          {:forward, item} ->
            {ready, [item | pending]}
        end
      end)

    forwarded = Enum.reverse(forwarded)

    if forwarded != [],
      do: keep_open(conn, forwarded |> Enum.map(& &1.opts.timeout_ms) |> Enum.max())

    executed =
      case forwarded do
        [] ->
          []

        items ->
          items
          |> BatchExecutor.run(&execute_batch_item/2)
          |> Map.fetch!(:items)
      end

    settlement = Helpers.http_outcome_context(conn, chain)
    requested_profile = conn.path_params["profile"]

    {responses, discarded} =
      immediate
      |> Enum.concat(executed)
      |> Enum.sort_by(fn {item, _} -> item.index end)
      |> Enum.map(fn {item, result} ->
        BatchResult.finish(item, result, settlement, requested_profile)
      end)
      |> Enum.split_with(& &1.respond?)

    Enum.each(discarded, &release_response_capacity(&1.response, :notification))

    if RequestOutcome.configured?() do
      Enum.each(responses ++ discarded, &RequestOutcome.publish(&1.outcome))
    end

    conn = ObservabilityPlug.inject_batch_metadata(conn, Enum.map(responses, & &1.context))

    if responses == [] do
      send_resp(conn, 204, "")
    else
      send_batch_response(conn, responses)
    end
  end

  # Convert Response struct or map to JSON-encodable map
  defp response_to_map(%Response.Success{id: id, raw_bytes: bytes}, _req_id) do
    # Decode to get the full response map
    case Jason.decode(bytes) do
      {:ok, decoded} ->
        decoded

      {:error, _} ->
        %{
          "jsonrpc" => "2.0",
          "id" => id,
          "error" => %{"code" => -32_700, "message" => "Internal decode error"}
        }
    end
  end

  defp response_to_map(%Response.Error{id: id, error: jerr}, _req_id) do
    JError.to_response(jerr, id)
  end

  defp response_to_map(map, _req_id) when is_map(map), do: map

  defp prepare_batch_item(request, index, chain, conn, started_at_us) do
    case validate_json_rpc_request(request) do
      {:ok, normalized} ->
        item = %{
          index: index,
          method: normalized["method"],
          request_id: Map.get(normalized, "id"),
          respond?: Map.has_key?(normalized, "id")
        }

        prepare_valid_batch_item(item, normalized, chain, conn, started_at_us)

      {:invalid, error, response_id} ->
        item = %{
          index: index,
          method: request_method(request),
          request_id: response_id,
          respond?: not notification_request?(request)
        }

        {:immediate, item, {:error, error}}
    end
  end

  defp prepare_valid_batch_item(item, %{"method" => method} = request, chain, conn, started_at_us) do
    params = Map.get(request, "params", []) || []

    cond do
      method == "eth_chainId" and params == [] and not provider_override_requested?(conn) ->
        {:immediate, item, local_chain_id_result(item.request_id, chain, conn, index: item.index)}

      MethodConstraints.ws_only?(method) ->
        ws_path = "/ws" <> conn.request_path

        error =
          JError.new(
            -32_601,
            "Method not supported over HTTP. Use WebSocket connection for subscriptions.",
            data: %{websocket_url: ws_path}
          )

        {:immediate, item, {:error, error}}

      MethodConstraints.disallowed?(method) ->
        {:immediate, item, {:error, JError.new(-32_601, "Method not supported by proxy")}}

      true ->
        opts =
          build_request_options(conn, chain, method, item.request_id,
            jsonrpc_id_present?: item.respond?
          )

        {:forward,
         Map.merge(item, %{
           chain: chain,
           arrived_us: started_at_us,
           timeout_ms: method_timeout_ms(conn, chain, method),
           client_timeout_ms: client_timeout_ms(conn),
           method: method,
           opts: %{opts | batch_item?: true, batch_position: item.index},
           params: params
         })}
    end
  end

  # The pipeline counts its timeout from the batch's arrival. Rounded up, since the scope's
  # deadline is the exact one.
  defp execute_batch_item(item, scope) do
    timeout_ms = div(ExecutionScope.deadline_us(scope) - item.arrived_us + 999, 1_000)

    RequestPipeline.execute_owned(
      scope,
      item.chain,
      item.method,
      item.params,
      %{
        item.opts
        | timeout_ms: timeout_ms,
          client_deadline?: item.client_deadline?,
          short_deadline?: item.short_deadline?
      }
    )
  end

  defp local_chain_id_result(request_id, chain_id, conn, opts \\ [])
       when is_integer(chain_id) and chain_id > 0 do
    profile = routing_profile(conn)

    case Lasso.RPC.Selection.capture(
           profile,
           chain_id,
           conn.assigns[:profile_admission] || ConfigStore.profile_admission(profile)
         ) do
      {:unavailable, %{catalog_status: :profile_not_found}} ->
        {:error, ProfileValidator.unknown_profile(profile)}

      _ ->
        local_chain_id_success(request_id, chain_id, conn, opts)
    end
  end

  defp local_chain_id_success(request_id, chain_id, conn, opts) do
    raw_bytes =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => request_id,
        "result" => Lasso.JSONRPC.Quantity.encode(chain_id)
      })

    request_opts = RequestOptionsBuilder.from_conn(conn, "eth_chainId")
    request_opts = %{request_opts | batch_position: opts[:index]}
    ctx = Lasso.RPC.RequestContext.new(chain_id, "eth_chainId", [], request_opts)
    ctx = %{ctx | opts: request_opts, status: :success}

    ctx = %{
      ctx
      | outcome: RequestOutcome.finish(ctx, RequestOutcome.local_terminal(:local_success, nil))
    }

    {:ok, %Response.Success{id: request_id, jsonrpc: "2.0", raw_bytes: raw_bytes}, ctx}
  end

  defp note_single({_, _, %{outcome: outcome}}, conn, _request, _chain) do
    outcome = RequestOutcome.put_admitted_profile(outcome, conn.assigns[:profile_id])
    RequestOutcome.publish(outcome)
    outcome
  end

  defp note_single({:error, error}, conn, request, chain) do
    if RequestOutcome.configured?() do
      error = JError.from(error)
      {ending, attempts} = BatchResult.local_terminal(error)

      facts =
        conn
        |> Helpers.http_outcome_context(chain)
        |> Map.merge(%{method: request_method(request), attempts: attempts})

      outcome = RequestOutcome.local(ending, error, facts)
      RequestOutcome.publish(outcome)
      outcome
    end
  end

  defp request_method(%{"method" => method}) when is_binary(method), do: method
  defp request_method(_), do: nil

  defp send_batch_response(conn, responses) do
    write_batch(conn, responses, conn.assigns[:include_meta])
  after
    Enum.each(responses, &release_response_capacity(&1.response, :batch_sent))
  end

  defp write_batch(conn, responses, :body) do
    entries =
      Enum.map(responses, &body_entry(&1.response, &1.request_id, &1.context))

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, ["[", Enum.intersperse(entries, ","), "]"])
  end

  defp write_batch(conn, responses, _include_meta) do
    items = Enum.map(responses, & &1.response)
    request_ids = Enum.map(responses, & &1.request_id)

    if Enum.all?(items, &(match?(%Response.Success{}, &1) or match?(%Response.Error{}, &1))) do
      case Response.Batch.build(items, request_ids) do
        {:ok, batch} ->
          {:ok, bytes} = Response.Batch.to_bytes(batch)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, bytes)

        {:error, _reason} ->
          json(conn, Enum.zip_with(items, request_ids, &response_to_map/2))
      end
    else
      json(conn, Enum.zip_with(items, request_ids, &response_to_map/2))
    end
  end

  defp body_entry(%Response.Success{} = response, _request_id, context),
    do: ObservabilityPlug.enrich_success(response, context)

  defp body_entry(response, request_id, context) do
    response
    |> response_to_map(request_id)
    |> ObservabilityPlug.enrich_response_body(context)
    |> Jason.encode!()
  end

  defp release_response_capacity(response, reason),
    do: Response.Capacity.release(response, reason)

  defp validate_json_rpc_request(request), do: RequestValidator.validate(request)

  defp process_json_rpc_request(
         %{"method" => "eth_chainId", "params" => []} = request,
         chain_id,
         conn
       )
       when is_integer(chain_id) and chain_id > 0 do
    req_id = Map.get(request, "id")
    id_present? = Map.has_key?(request, "id")

    if provider_override_requested?(conn) do
      forward_rpc_request(chain_id, "eth_chainId", Map.get(request, "params", []),
        conn: conn,
        jsonrpc_id: req_id,
        jsonrpc_id_present?: id_present?
      )
    else
      local_chain_id_result(req_id, chain_id, conn)
    end
  end

  # Reject WS-only methods over HTTP
  defp process_json_rpc_request(%{"method" => method} = req, chain, conn) do
    params = Map.get(req, "params", []) || []

    cond do
      MethodConstraints.ws_only?(method) ->
        ws_path = "/ws" <> conn.request_path

        {:error,
         JError.new(
           -32_601,
           "Method not supported over HTTP. Use WebSocket connection for subscriptions.",
           data: %{websocket_url: ws_path}
         )}

      MethodConstraints.disallowed?(method) ->
        {:error, JError.new(-32_601, "Method not supported by proxy")}

      true ->
        Logger.debug("Forwarding RPC method", method: method, chain: chain)

        forward_rpc_request(chain, method, params,
          conn: conn,
          jsonrpc_id: Map.get(req, "id"),
          jsonrpc_id_present?: Map.has_key?(req, "id")
        )
    end
  end

  defp forward_rpc_request(chain, method, params, opts) when is_list(opts) do
    conn = Keyword.get(opts, :conn)
    jsonrpc_id = Keyword.get(opts, :jsonrpc_id)
    request_options = build_request_options(conn, chain, method, jsonrpc_id, opts)
    keep_open(conn, request_options.timeout_ms)

    RequestPipeline.execute_via_channels(chain, method, params, request_options)
  end

  # Cowboy closes an HTTP/1.1 connection that receives nothing for 60 s, even while a request
  # runs. A request allowed close to that or longer raises the limit for its own stream once
  # its body is read; Cowboy restores the limit when the stream ends. HTTP/2 ignores this.
  @idle_timeout_ms 60_000
  @idle_margin_ms 5_000
  defp keep_open(%Plug.Conn{adapter: {Plug.Cowboy.Conn, req}}, timeout_ms)
       when timeout_ms + @idle_margin_ms > @idle_timeout_ms,
       do: :cowboy_req.cast({:set_options, %{idle_timeout: timeout_ms + @idle_margin_ms}}, req)

  defp keep_open(_conn, _timeout_ms), do: :ok

  defp build_request_options(conn, chain, method, jsonrpc_id, opts) do
    transport_override = extract_transport_override(conn, method)

    {timeout_ms, client_deadline?} =
      Helpers.request_timeout(method_timeout_ms(conn, chain, method), client_timeout_ms(conn))

    RequestOptionsBuilder.from_conn(conn, method,
      strategy: extract_strategy(Keyword.put_new(opts, :conn, conn)),
      provider_override: extract_provider_override(conn, opts),
      failover_on_override: Keyword.get(opts, :failover_on_override, false),
      transport: transport_override,
      timeout_ms: timeout_ms,
      client_deadline?: client_deadline?,
      short_deadline?: client_deadline?,
      jsonrpc_id: jsonrpc_id,
      jsonrpc_id_present?: Keyword.get(opts, :jsonrpc_id_present?, true)
    )
  end

  defp method_timeout_ms(conn, chain, method),
    do: MethodPolicy.timeout_for(method, routing_profile(conn), chain)

  # `conn.params` holds the JSON-RPC body too, so the parameter is read from the query alone.
  defp client_timeout_ms(conn) do
    Helpers.parse_timeout_ms(conn.query_params["timeout_ms"]) ||
      conn
      |> get_req_header("x-lasso-timeout-ms")
      |> List.first()
      |> Helpers.parse_timeout_ms()
  end

  defp extract_strategy(opts) do
    case Keyword.get(opts, :strategy) do
      nil ->
        case Keyword.get(opts, :conn) do
          %Plug.Conn{assigns: %{provider_strategy: s}} when not is_nil(s) -> s
          _ -> StrategyRegistry.default_strategy()
        end

      s ->
        s
    end
  end

  defp strategy_from(conn, params) do
    conn.private[:lasso_effective_strategy] ||
      conn.assigns[:requested_provider_strategy] ||
      conn.assigns[:provider_strategy] ||
      Helpers.normalize_strategy_token(params["strategy"]) ||
      StrategyRegistry.default_strategy()
  end

  # Determine provider override from opts, params, or header.
  defp extract_provider_override(%Plug.Conn{} = conn, opts) do
    case Map.fetch(conn.assigns, :resolved_provider_override) do
      {:ok, provider_override} -> provider_override
      :error -> resolve_provider_override(conn, opts)
    end
  end

  defp resolve_provider_override(conn, opts) do
    with_opt =
      case Keyword.get(opts, :provider_override) do
        provider_id when is_binary(provider_id) -> provider_id
        _other -> nil
      end

    with_param =
      case conn.params do
        %{"provider_override" => pid} when is_binary(pid) -> pid
        %{"provider_id" => pid} when is_binary(pid) -> pid
        %{"provider" => pid} when is_binary(pid) -> pid
        _ -> nil
      end

    with_header =
      conn
      |> get_req_header("x-lasso-provider")
      |> List.first()

    with_opt || with_param || with_header
  end

  # Determine transport override from request preferences while respecting policy.
  defp extract_transport_override(%Plug.Conn{} = conn, method) do
    case MethodConstraints.required_transport_for(method) do
      :ws -> :ws
      nil -> resolve_transport_preference(conn)
    end
  end

  defp resolve_transport_preference(conn) do
    preference_from_params(conn) || preference_from_headers(conn)
  end

  defp preference_from_params(%{params: %{"transport" => "http"}}), do: :http
  defp preference_from_params(%{params: %{"transport" => "ws"}}), do: :ws
  defp preference_from_params(_), do: nil

  defp preference_from_headers(conn) do
    case get_req_header(conn, "x-lasso-transport") do
      ["http" | _] -> :http
      ["ws" | _] -> :ws
      _ -> nil
    end
  end

  defp routing_profile(conn) do
    conn.assigns[:profile_id] || conn.assigns[:profile_slug] || ProfileValidator.default_profile()
  end

  defp resolve_chain(profile, chain_identifier) when is_binary(chain_identifier) do
    case ConfigStore.lookup_chain_id_in_profile(profile, chain_identifier) do
      {:ok, chain_id} ->
        {:ok, chain_id}

      :not_found ->
        {:error, "Unknown chain '#{chain_identifier}' in profile '#{profile}'"}
    end
  end

  defp validate_provider_override(profile, chain_id, provider_override) do
    case provider_override do
      nil ->
        :ok

      provider_id ->
        case ConfigStore.get_provider(profile, chain_id, provider_id) do
          {:ok, _provider} ->
            :ok

          {:error, :not_found} ->
            {:error, "Provider '#{provider_id}' is not configured for this chain"}
        end
    end
  end

  defp provider_override_requested?(conn), do: not is_nil(extract_provider_override(conn, []))

  defp maybe_inject_observability_metadata(conn, ctx) do
    case conn.assigns[:include_meta] do
      :headers when not is_nil(ctx) ->
        ObservabilityPlug.inject_metadata(conn, ctx)

      _ ->
        conn
    end
  end
end
