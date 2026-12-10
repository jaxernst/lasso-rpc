defmodule LassoCore.Outcome do
  @moduledoc """
  Versioned, body-free terminal facts for a JSON-RPC request or an HTTP envelope.

  The provider on an upstream answer identifies the server that supplied it.
  The route used for diagnostics can also identify an unsuccessful attempt.
  """

  @type t :: %{
          required(:v) => 1,
          required(:scope) => :request | :envelope,
          optional(atom()) => term()
        }

  @doc false
  @spec request(map()) :: t()
  def request(input) do
    {kind, provider, code, category, exhausted?} =
      provenance(
        Map.get(input, :selected_response),
        Map.get(input, :served_provider),
        Map.get(input, :final_error)
      )

    origin = Map.get(input, :origin, :client)

    %{
      v: 1,
      scope: Map.get(input, :scope, :request),
      origin: origin,
      op_id: Map.get(input, :op_id),
      batch_position: Map.get(input, :batch_position),
      item_count: nil,
      method: Map.get(input, :method),
      chain_id: Map.get(input, :chain_id),
      ingress_transport: Map.get(input, :ingress_transport),
      http_status: Map.get(input, :http_status),
      ending: classify_ending(Map.get(input, :ending, :local_error), code, category),
      upstream_kind: kind,
      served_provider: provider,
      error_code: code,
      error_category: category,
      capability_exhaustion: exhausted?,
      billable?: origin == :client and kind == :success and code == nil,
      attempts: Map.get(input, :attempts),
      retries: Map.get(input, :retries),
      estimated_cu: estimated_cu(Map.get(input, :estimated_cu)),
      requested_profile: Map.get(input, :requested_profile),
      effective_profile: Map.get(input, :effective_profile),
      fallback_depth: Map.get(input, :fallback_depth),
      fallback_reason: Map.get(input, :fallback_reason),
      dispatch_certainty: Map.get(input, :dispatch_certainty),
      elapsed_us: Map.get(input, :elapsed_us),
      execution_safety: Map.get(input, :execution_safety),
      classified_by: Map.get(input, :classified_by),
      route: Map.get(input, :route),
      service_profile: Map.get(input, :service_profile),
      head_policy: Map.get(input, :head_policy),
      learning_decision: Map.get(input, :learning_decision),
      strategy: Map.get(input, :strategy),
      transport: Map.get(input, :transport),
      candidate_providers: Map.get(input, :candidate_providers),
      selected_provider: Map.get(input, :selected_provider),
      executed_channel: Map.get(input, :executed_channel),
      attempted_channels: Map.get(input, :attempted_channels),
      budget_refusals: Map.get(input, :budget_refusals),
      selection_latency_ms: Map.get(input, :selection_latency_ms),
      upstream_latency_ms: Map.get(input, :upstream_latency_ms),
      end_to_end_latency_ms: Map.get(input, :end_to_end_latency_ms),
      lasso_overhead_ms: Map.get(input, :lasso_overhead_ms),
      circuit_breaker_state: Map.get(input, :circuit_breaker_state)
    }
  end

  @doc false
  @spec envelope(binary() | nil, integer(), integer() | nil, atom() | nil) :: t()
  def envelope(op_id, status, code, category) do
    request(%{
      scope: :envelope,
      op_id: op_id,
      ingress_transport: :http,
      http_status: status,
      final_error: {code, category, nil}
    })
  end

  defp estimated_cu(value) when is_integer(value) and value >= 0, do: value
  defp estimated_cu(_value), do: nil

  defp classify_ending(:local_error, _code, :local_capacity_rejection), do: :capacity_rejection
  defp classify_ending(:local_error, -32_601, _category), do: :unsupported
  defp classify_ending(:local_error, _code, :timeout), do: :deadline

  defp classify_ending(ending, _code, category)
       when ending in [:local_error, :upstream_error] and category in [:quota, :rate_limit] do
    :rate_limited
  end

  defp classify_ending(ending, _code, _category), do: ending

  defp provenance(%{kind: :success}, provider, _error),
    do: {:success, provider, nil, nil, false}

  defp provenance(
         %{kind: :application_error, error_code: code, error_category: category},
         provider,
         error
       ) do
    {category, exhausted?} =
      case {category, error} do
        {:capability, {^code, :block_not_available, exhausted?}} ->
          {:block_not_available, exhausted?}

        {category, {_, _, exhausted?}} ->
          {category, exhausted?}

        {category, nil} ->
          {category, false}
      end

    {:application_error, provider, code, category, exhausted?}
  end

  defp provenance(_attempt, _channel, {code, category, exhausted?}),
    do: {nil, nil, code, category, exhausted?}

  defp provenance(_attempt, _channel, nil), do: {nil, nil, nil, nil, false}
end
