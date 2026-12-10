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

  @defaults [
    origin: :client,
    op_id: nil,
    batch_position: nil,
    method: nil,
    chain_id: nil,
    ingress_transport: nil,
    ending: :local_error,
    served_provider: nil,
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
  @spec request(map()) :: t()
  def request(%{
        facts:
          %{origin: origin, ending: ending, served_provider: selected, estimated_cu: estimate} =
            facts,
        selected_response: response,
        final_error: error
      }) do
    {kind, provider, code, category, exhausted?} = provenance(response, selected, error)

    %{
      facts
      | ending: classify_ending(ending, code, category),
        served_provider: provider,
        estimated_cu: estimated_cu(estimate)
    }
    |> Map.put(:v, 1)
    |> Map.put(:scope, :request)
    |> Map.put(:item_count, nil)
    |> Map.put(:http_status, nil)
    |> Map.put(:upstream_kind, kind)
    |> Map.put(:error_code, code)
    |> Map.put(:error_category, category)
    |> Map.put(:capability_exhaustion, exhausted?)
    |> Map.put(:billable?, origin == :client and kind == :success and code == nil)
  end

  def request(%{facts: facts} = input) do
    request(%{
      facts: :lists.foldl(&default/2, facts, @defaults),
      selected_response: nil,
      final_error: Map.get(input, :final_error)
    })
  end

  defp default({key, value}, facts) do
    if Map.has_key?(facts, key), do: facts, else: Map.put(facts, key, value)
  end

  @doc false
  @spec envelope(binary() | nil, integer(), integer() | nil, atom() | nil) :: t()
  def envelope(op_id, status, code, category) do
    %{facts: %{op_id: op_id, ingress_transport: :http}, final_error: {code, category, nil}}
    |> request()
    |> Map.put(:scope, :envelope)
    |> Map.put(:http_status, status)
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
