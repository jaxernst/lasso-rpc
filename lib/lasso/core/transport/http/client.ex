defmodule Lasso.RPC.Transport.HTTP.Client do
  @moduledoc """
  Behaviour for HTTP JSON-RPC clients used to contact upstream RPC providers.

  Implementations must perform a single JSON-RPC HTTP request with a
  per-call timeout and return either a decoded JSON map or a typed error.

  This module also provides a small facade for dispatching to the configured
  adapter. Configure with:

      config :lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch
  """

  alias Lasso.Core.Transport.AttemptProtocol

  @type provider_config :: %{required(:url) => String.t(), optional(:api_key) => String.t()}
  @type json_map :: map()
  @type method :: String.t()
  @type params :: list()
  @type prepared_request :: Lasso.RPC.PreparedRequest.t()

  @type opts :: keyword()
  @type error_payload :: String.t() | map()
  @type error_reason ::
          {:rate_limit, error_payload}
          | {:server_error, error_payload}
          | {:client_error, error_payload}
          | {:network_error, error_payload}
          | {:encode_error, String.t()}
          | {:response_decode_error, String.t()}

  # Raw bytes response
  @type raw_response :: {:raw, binary()}
  @type retained_raw_response ::
          {:raw, binary(), Lasso.Core.Transport.UpstreamAdmission.Lease.t()}
          | {:raw, binary(), Lasso.Core.Transport.UpstreamAdmission.Lease.t(), integer() | nil,
             non_neg_integer() | nil}

  @callback request(provider_config, method, params, opts) ::
              {:ok, raw_response() | retained_raw_response()} | {:error, error_reason}

  @callback request_prepared(provider_config, prepared_request, opts) ::
              {:ok, raw_response() | retained_raw_response()} | {:error, error_reason}

  @doc """
  Returns true when the adapter marks the attempt's send started, through
  `Lasso.Core.Transport.AttemptProtocol`, just before it writes. The facade
  marks the send started before calling any other adapter.
  """
  @callback deferred_dispatch?() :: boolean()

  @optional_callbacks deferred_dispatch?: 0, request_prepared: 3

  @doc false
  @spec prepare_provider(provider_config) :: provider_config
  def prepare_provider(provider_config) do
    adapter = adapter()

    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :prepare_provider, 1),
      do: adapter.prepare_provider(provider_config),
      else: provider_config
  end

  # Facade to configured adapter
  @spec request(provider_config, method, params, opts) ::
          {:ok, raw_response() | retained_raw_response()} | {:error, error_reason}
  def request(provider_config, method, params, opts \\ []) do
    adapter = adapter()

    with :ok <- start_send(adapter, opts) do
      adapter.request(provider_config, method, params, opts)
    end
  end

  @doc false
  @spec request_prepared(provider_config, prepared_request, opts) ::
          {:ok, raw_response() | retained_raw_response()} | {:error, error_reason}
  def request_prepared(provider_config, %Lasso.RPC.PreparedRequest{} = prepared, opts \\ []) do
    adapter = adapter()

    with :ok <- start_send(adapter, opts) do
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :request_prepared, 3) do
        adapter.request_prepared(provider_config, prepared, opts)
      else
        request_legacy(adapter, provider_config, prepared, opts)
      end
    end
  end

  defp request_legacy(adapter, provider_config, prepared, opts) do
    case Lasso.RPC.PreparedRequest.to_legacy_map(prepared) do
      {:ok, rpc_request} ->
        adapter.request(
          provider_config,
          Map.get(rpc_request, "method"),
          Map.get(rpc_request, "params", []),
          Keyword.put(opts, :request_id, prepared.transport_id)
        )

      {:error, reason} ->
        {:error, {:encode_error, inspect(reason)}}
    end
  end

  # An adapter with deferred dispatch marks the send itself just before it
  # writes. Any other adapter gives no signal, so the send counts as started
  # before the adapter receives the request, and a cutoff can never prove it
  # unsent.
  defp start_send(adapter, opts) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :deferred_dispatch?, 0) and
         adapter.deferred_dispatch?(),
       do: :ok,
       else: mark_started(Keyword.get(opts, :attempt_dispatch))
  end

  defp mark_started(context) do
    case AttemptProtocol.send_started(context) do
      :ok ->
        :ok

      {:error, :deadline_expired} ->
        AttemptProtocol.predispatch_failure(context, :deadline)
        {:error, {:local_capacity_rejection, :deadline}}

      {:error, :owner_down} ->
        AttemptProtocol.predispatch_failure(context, :local)
        {:error, {:local_capacity_rejection, :dispatch_cancelled}}
    end
  end

  @doc """
  Makes an HTTP request and decodes the JSON response.

  This is for cold-path callers (discovery, probes, etc.) that need
  decoded JSON maps rather than raw passthrough bytes.
  """
  @spec request_decoded(provider_config, method, params, opts) ::
          {:ok, json_map()} | {:error, error_reason}
  def request_decoded(provider_config, method, params, opts \\ []) do
    case request(provider_config, method, params, opts) do
      {:ok, {:raw, bytes}} ->
        case Jason.decode(bytes) do
          {:ok, json} -> {:ok, json}
          {:error, reason} -> {:error, {:response_decode_error, inspect(reason)}}
        end

      {:ok, {:raw, bytes, lease}} ->
        try do
          case Jason.decode(bytes) do
            {:ok, json} -> {:ok, json}
            {:error, reason} -> {:error, {:response_decode_error, inspect(reason)}}
          end
        after
          Lasso.Core.Transport.UpstreamAdmission.release(lease, :decoded)
        end

      {:ok, {:raw, bytes, lease, _status, _stated_ms}} ->
        try do
          case Jason.decode(bytes) do
            {:ok, json} -> {:ok, json}
            {:error, reason} -> {:error, {:response_decode_error, inspect(reason)}}
          end
        after
          Lasso.Core.Transport.UpstreamAdmission.release(lease, :decoded)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp adapter do
    Application.get_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
  end
end
