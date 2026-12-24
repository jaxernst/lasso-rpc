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
      log_check:
        facts[:log_filter_check]
        |> log_check(facts[:log_evidence], facts[:verify_logs])
        |> comparison(facts[:log_quorum])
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
  # `verify_logs` names the level of a request the check started for, so an unverified answer
  # under it reads as not checkable; without it, the answer was not checked. Canonicality is
  # never shown: a verified header binds logs to its hash, not to the chain.
  defp log_check(nil, _evidence, _verify_logs), do: nil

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

      _unverified ->
        base
    end
  end

  # How a wide answer compares with a second operator's: `compared` when the two agreed,
  # `settled` when they differed and proof matched the served side on every differing block
  # without contradicting the other, `corroborated` when a third instance named the served side's
  # block at every differing height, `other_disproven` when evidence contradicted at least one
  # block of the other side, or `not_compared` with the reason. Agreement is not proof, so
  # completeness and contents stay as the check left them.
  defp comparison(nil, _comparison), do: nil
  defp comparison(log_check, nil), do: log_check

  defp comparison(log_check, comparison),
    do:
      Map.put(
        log_check,
        :comparison,
        Map.reject(comparison, fn {_key, value} -> is_nil(value) end)
      )

  defp format_candidate_providers(providers) when is_list(providers), do: providers
  defp format_candidate_providers(_), do: []

  defp get_config(key, default) do
    Application.get_env(:lasso, :observability, []) |> Keyword.get(key, default)
  end
end
