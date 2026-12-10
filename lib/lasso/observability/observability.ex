defmodule Lasso.RPC.Observability do
  @moduledoc "Builds opt-in client metadata and enforces the encoded header size limit."

  alias LassoCore.Outcome

  @doc "Projects an Outcome into the versioned, opt-in client metadata."
  @spec build_client_metadata(Outcome.t() | Lasso.RPC.RequestContext.t()) :: map()
  def build_client_metadata(%Lasso.RPC.RequestContext{outcome: %Outcome{} = outcome}),
    do: build_client_metadata(outcome)

  def build_client_metadata(%Outcome{client: client, op_id: id, chain_id: chain_id}) do
    client
    |> Map.merge(%{
      version: "1.0",
      request_id: id,
      chain_id: chain_id,
      service_profile_id: client.profile_id,
      strategy: to_string(client.strategy),
      transport: to_string(client.transport),
      candidate_providers: format_candidate_providers(client.candidate_providers),
      circuit_breaker_state: to_string(client.circuit_breaker_state || :unknown)
    })
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  @doc """
  Encodes client metadata, or a batch's list of it, as base64url for header transmission.
  Returns {:ok, encoded_string} or {:error, :too_large}.
  """
  def encode_metadata_for_header(metadata) when is_map(metadata) or is_list(metadata) do
    json = Jason.encode!(metadata)
    encoded = Base.url_encode64(json, padding: false)
    max_bytes = get_config(:max_meta_header_bytes, 4096)

    if byte_size(encoded) > max_bytes do
      {:error, :too_large}
    else
      {:ok, encoded}
    end
  end

  defp format_candidate_providers(providers) when is_list(providers), do: providers
  defp format_candidate_providers(_), do: []

  defp get_config(key, default) do
    Application.get_env(:lasso, :observability, []) |> Keyword.get(key, default)
  end
end
