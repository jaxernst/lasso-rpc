defmodule Lasso.RPC.Observability do
  @moduledoc "Builds opt-in client metadata and enforces the encoded header size limit."

  alias LassoCore.Outcome

  @doc "Projects an Outcome into the versioned, opt-in client metadata."
  @spec build_client_metadata(Outcome.t() | Lasso.RPC.RequestContext.t()) :: map()
  def build_client_metadata(%Lasso.RPC.RequestContext{outcome: %{v: 1} = outcome}),
    do: build_client_metadata(outcome)

  def build_client_metadata(%{v: 1, op_id: id, chain_id: chain_id} = facts) do
    facts
    |> Map.take([
      :execution_safety,
      :classified_by,
      :route,
      :head_policy,
      :learning_decision,
      :selected_provider,
      :executed_channel,
      :attempted_channels,
      :budget_refusals,
      :selection_latency_ms,
      :upstream_latency_ms,
      :end_to_end_latency_ms,
      :lasso_overhead_ms,
      :retries
    ])
    |> Map.merge(%{
      version: "1.0",
      request_id: id,
      chain_id: chain_id,
      profile_id: facts[:service_profile],
      service_profile_id: facts[:service_profile],
      strategy: to_string(facts[:strategy]),
      transport: to_string(facts[:transport] || facts[:ingress_transport]),
      candidate_providers: format_candidate_providers(facts[:candidate_providers]),
      circuit_breaker_state: to_string(facts[:circuit_breaker_state] || :unknown),
      log_check: log_check(facts[:log_filter_check], facts[:log_evidence], facts[:verify_logs])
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

  # Completeness and log contents are verified only when the answer matched block evidence,
  # with whose headers that evidence came from and the hashes of the blocks it covered.
  # `verify_logs` names the level the request was sent under, so an unverified answer under `full`
  # reads as not checkable. Under `after` it says nothing about the check: the answer left before
  # one, and may not have been drawn for it or may have been dropped from it. Without it, the
  # answer was not checked. Canonicality is never shown: a verified header binds logs to its hash,
  # not to the chain. At `light` nothing is verified, and the bloom fields say what a held header's
  # bloom showed, at which blocks and whose header it was.
  defp log_check(nil, _evidence, _verify_logs), do: nil

  # The newest blocks a `light` finding names. A second answer may add many, and the metadata has to
  # fit in a header.
  @bloom_blocks 4

  defp log_check(filter_match, evidence, verify_logs) do
    base = %{
      filter_match: filter_match,
      completeness: :unverified,
      log_contents: :unverified,
      canonicality: :unverified
    }

    base = if verify_logs, do: Map.put(base, :verify_logs, verify_logs), else: base

    case evidence do
      %{completeness: :verified, log_contents: :verified, basis: basis, blocks: blocks} ->
        Map.merge(base, %{
          completeness: :verified,
          log_contents: :verified,
          evidence_basis: basis,
          checked_blocks: blocks
        })

      %{result: result, reason: reason, blocks: blocks} ->
        Map.merge(base, %{
          bloom_check: result,
          bloom_reason: reason,
          bloom_blocks:
            for(
              %{number: number, hash: hash, from: from} <- Enum.take(blocks, @bloom_blocks),
              do: %{number: number, hash: hash, header_provider: from}
            )
        })

      _unverified ->
        base
    end
  end

  defp format_candidate_providers(providers) when is_list(providers), do: providers
  defp format_candidate_providers(_), do: []

  defp get_config(key, default) do
    Application.get_env(:lasso, :observability, []) |> Keyword.get(key, default)
  end
end
