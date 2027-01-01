defmodule LassoWeb.RPC.Helpers do
  @moduledoc """
  Shared helper functions for RPC handling across HTTP and WebSocket transports.

  This module provides common utilities used by both `LassoWeb.RPCController`
  and `LassoWeb.RPCSocket` to eliminate duplication and ensure consistency
  across transport layers.
  """

  alias Lasso.Config.ConfigStore
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{BoundedIdentifier, RequestOutcome}

  @spec max_batch_requests() :: pos_integer()
  def max_batch_requests, do: Application.get_env(:lasso, :max_batch_requests, 100)

  @doc "The error for a batch of `count` items, more than `max_batch_requests/0` allows."
  @spec batch_too_large(pos_integer()) :: JError.t()
  def batch_too_large(count) do
    limit = max_batch_requests()

    JError.new(
      -32_600,
      "This batch has #{count} calls; the limit is #{limit}. Send at most #{limit} calls " <>
        "per batch (ethers: batchMaxCount, viem: batchSize).",
      data: %{max_batch_size: limit},
      category: :invalid_request
    )
  end

  @spec reject_http_body(Plug.Conn.t(), JError.t(), pos_integer() | nil) :: :ok
  def reject_http_body(conn, error, chain_id \\ nil) do
    if RequestOutcome.configured?() do
      facts = http_outcome_context(conn, chain_id)
      limit = max_batch_requests()

      case Map.get(conn.params, "_json", conn.params) do
        batch when is_list(batch) and (batch == [] or length(batch) > limit) ->
          publish_envelope(facts, conn.status || 200, error.code, error.category)

        [_ | _] = batch ->
          for {item, index} <- Enum.with_index(batch),
              do: publish_rejected_item(item, index, facts, error)

        item ->
          publish_rejected_item(item, nil, facts, error)
      end
    end

    :ok
  end

  @doc false
  @spec reject_http_envelope(Plug.Conn.t(), pos_integer(), integer() | nil, atom()) :: :ok
  def reject_http_envelope(
        %Plug.Conn{method: "POST", request_path: "/rpc/" <> _} = conn,
        status,
        code,
        category
      ) do
    if RequestOutcome.configured?() do
      publish_envelope(http_outcome_context(conn, nil), status, code, category)
    else
      :ok
    end
  end

  def reject_http_envelope(_conn, _status, _code, _category), do: :ok

  @doc false
  @spec http_op_id(Plug.Conn.t()) :: binary() | nil
  def http_op_id(%Plug.Conn{assigns: %{outcome_op_id: id}}), do: id

  def http_op_id(conn) do
    id =
      List.first(Plug.Conn.get_resp_header(conn, "x-request-id")) ||
        Logger.metadata()[:request_id]

    BoundedIdentifier.encode_optional(id)
  end

  @doc false
  def actor_scope(conn), do: RequestOutcome.actor_scope(conn.private[:lasso_actor_scope])

  @doc false
  @spec http_outcome_context(Plug.Conn.t(), pos_integer() | nil) :: map()
  def http_outcome_context(conn, chain_id) do
    %{
      op_id: http_op_id(conn),
      chain_id: chain_id,
      actor_scope: actor_scope(conn),
      ingress_transport: :http
    }
    |> RequestOutcome.put_admitted_profile(conn.assigns[:profile_id])
  end

  defp publish_envelope(facts, status, code, category) do
    RequestOutcome.envelope(facts.op_id, status, code, category)
    |> Map.merge(Map.take(facts, [:actor_scope, :service_profile, :effective_profile]))
    |> RequestOutcome.publish()
  end

  defp publish_rejected_item(item, index, facts, error) do
    method =
      case item do
        %{"method" => method} when is_binary(method) -> method
        _ -> nil
      end

    facts = Map.merge(facts, %{batch_position: index, method: method})
    RequestOutcome.publish(RequestOutcome.local(:local_error, error, facts))
  end

  @doc """
  Normalizes strategy tokens from params/routes into strategy atoms.
  """
  @spec normalize_strategy_token(String.t() | nil) ::
          :load_balanced | :balanced_fast | :fastest | :priority | nil
  def normalize_strategy_token("fastest"), do: :fastest
  def normalize_strategy_token("load-balanced"), do: :load_balanced
  def normalize_strategy_token("load_balanced"), do: :load_balanced
  def normalize_strategy_token("round-robin"), do: :load_balanced
  def normalize_strategy_token("round_robin"), do: :load_balanced
  def normalize_strategy_token("balanced-fast"), do: :balanced_fast
  def normalize_strategy_token("balanced_fast"), do: :balanced_fast
  def normalize_strategy_token("latency-weighted"), do: :balanced_fast
  def normalize_strategy_token("latency_weighted"), do: :balanced_fast
  def normalize_strategy_token("priority"), do: :priority
  def normalize_strategy_token(_), do: nil

  @doc "Reads a client's timeout in whole milliseconds; anything but a positive integer is ignored."
  @spec parse_timeout_ms(term()) :: pos_integer() | nil
  def parse_timeout_ms(value) when is_binary(value) do
    case Integer.parse(value) do
      {ms, ""} when ms > 0 -> ms
      _ -> nil
    end
  end

  def parse_timeout_ms(_value), do: nil

  @doc """
  The timeout a request runs with, and whether the client's shortened it. A client's timeout
  never extends the method's, `method_ms`.
  """
  @spec request_timeout(non_neg_integer(), pos_integer() | nil) :: {non_neg_integer(), boolean()}
  def request_timeout(method_ms, client_ms) do
    if is_integer(client_ms) and client_ms < method_ms,
      do: {client_ms, true},
      else: {method_ms, false}
  end

  @doc "The reply when a client's own timeout ends a request that no provider attempt was timing."
  @spec client_timeout_error() :: JError.t()
  def client_timeout_error do
    JError.new(-32_007, "Request timeout",
      category: :timeout,
      retriable?: true,
      breaker_penalty?: false,
      data: %{reason: :deadline_expired}
    )
  end

  @doc """
  Gets the hexadecimal chain ID for a given chain name.

  Looks up the chain configuration and formats the chain ID as a hex string
  with "0x" prefix, as required by the Ethereum JSON-RPC specification.

  ## Parameters

    - `chain_name` - The name of the chain (e.g., "ethereum", "polygon")

  ## Returns

    - `{:ok, chain_id}` - Success with hex-formatted chain ID (e.g., "0x1")
    - `{:error, reason}` - Error if chain is not configured

  ## Examples

      iex> LassoWeb.RPC.Helpers.get_chain_id("public", "ethereum")
      {:ok, "0x1"}

      iex> LassoWeb.RPC.Helpers.get_chain_id("public", "unknown")
      {:error, "Chain not configured: unknown"}

  """
  @spec get_chain_id(String.t(), pos_integer() | String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def get_chain_id(profile, chain_name) do
    case ConfigStore.get_chain(profile, chain_name) do
      {:ok, %{chain_id: chain_id}} when is_integer(chain_id) ->
        {:ok, "0x" <> Integer.to_string(chain_id, 16)}

      {:error, :not_found} ->
        {:error, "Chain not configured: #{chain_name}"}
    end
  end
end
