defmodule LassoCore.Outcome do
  @moduledoc """
  Versioned, body-free terminal facts for a JSON-RPC request or a transport envelope.

  The provider on an upstream answer identifies the server that supplied it. An `eth_getLogs`
  answer joined from pieces has no one such server: its provider is nil, its `log_split` names
  each piece's provider, and its attempts count every send the read started.
  The route used for diagnostics can also identify an unsuccessful attempt.
  """

  @type t :: %{
          required(:v) => 1,
          required(:scope) => :request | :envelope,
          optional(atom()) => term()
        }

  @defaults [
    origin: :client,
    op_id: nil,
    batch_position: nil,
    method: nil,
    chain_id: nil,
    ingress_transport: nil,
    attempts: nil,
    retries: nil,
    estimated_cu: nil,
    requested_profile: nil,
    effective_profile: nil,
    fallback_depth: nil,
    fallback_reason: nil,
    dispatch_certainty: nil,
    elapsed_us: nil
  ]

  @doc false
  def request(
        {ending, kind, provider, code, category, exhausted?},
        %{origin: origin, estimated_cu: estimate},
        scope \\ :request,
        status \\ nil
      ) do
    %{
      v: 1,
      scope: scope,
      item_count: nil,
      http_status: status,
      estimated_cu: estimated_cu(estimate),
      ending: ending,
      served_provider: provider,
      upstream_kind: kind,
      error_code: code,
      error_category: category,
      capability_exhaustion: exhausted?,
      billable?: origin == :client and kind == :success and code == nil
    }
  end

  @doc false
  def defaults(facts), do: :lists.foldl(&default/2, facts, @defaults)

  defp default({key, value}, facts) do
    if Map.has_key?(facts, key), do: facts, else: Map.put(facts, key, value)
  end

  defp estimated_cu(value) when is_integer(value) and value >= 0, do: value
  defp estimated_cu(_value), do: nil
end
