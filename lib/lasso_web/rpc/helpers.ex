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

  @max_batch_requests Application.compile_env(:lasso, :max_batch_requests, 50)

  @spec max_batch_requests() :: pos_integer()
  def max_batch_requests, do: @max_batch_requests

  @spec reject_http_body(Plug.Conn.t(), JError.t(), pos_integer() | nil) :: :ok
  def reject_http_body(conn, error, chain_id \\ nil) do
    if RequestOutcome.configured?() do
      id = http_op_id(conn)
      scope = actor_scope(conn)

      case Map.get(conn.params, "_json", conn.params) do
        batch when is_list(batch) and (batch == [] or length(batch) > @max_batch_requests) ->
          publish_envelope(id, conn.status || 200, error.code, error.category, scope)

        [_ | _] = batch ->
          for {item, index} <- Enum.with_index(batch),
              do: publish_rejected_item(item, id, index, chain_id, scope, error)

        item ->
          publish_rejected_item(item, id, nil, chain_id, scope, error)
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
      publish_envelope(http_op_id(conn), status, code, category, actor_scope(conn))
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

  defp publish_envelope(id, status, code, category, scope) do
    RequestOutcome.envelope(id, status, code, category)
    |> Map.put(:actor_scope, scope)
    |> RequestOutcome.publish()
  end

  defp publish_rejected_item(item, id, index, chain_id, scope, error),
    do:
      RequestOutcome.publish(
        RequestOutcome.local(:local_error, error, http_item(item, id, index, chain_id, scope))
      )

  defp http_item(body, id, index, chain_id, scope) do
    method =
      case body do
        %{"method" => method} when is_binary(method) -> method
        _ -> nil
      end

    %{
      op_id: id,
      method: method,
      chain_id: chain_id,
      batch_position: index,
      actor_scope: scope,
      ingress_transport: :http
    }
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
