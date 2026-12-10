defmodule LassoCore.Outcome do
  @moduledoc """
  Versioned, body-free terminal facts for a JSON-RPC request or an HTTP envelope.

  The provider on an upstream answer identifies the server that supplied it.
  The route used for diagnostics can also identify an unsuccessful attempt.
  """

  @defaults %{
    v: 1,
    scope: :request,
    origin: :client,
    op_id: nil,
    batch_position: nil,
    item_count: nil,
    method: nil,
    chain_id: nil,
    ingress_transport: nil,
    http_status: nil,
    ending: nil,
    upstream_kind: nil,
    served_provider: nil,
    error_code: nil,
    error_category: nil,
    capability_exhaustion: nil,
    billable?: false,
    attempts: nil,
    retries: nil,
    estimated_cu: nil,
    requested_profile: nil,
    effective_profile: nil,
    fallback_depth: nil,
    fallback_reason: nil,
    dispatch_certainty: nil,
    elapsed_us: nil
  }

  @type t :: %{
          required(:v) => 1,
          required(:scope) => :request | :envelope,
          optional(atom()) => term()
        }

  @doc false
  @spec defaults() :: t()
  def defaults, do: @defaults

  @doc false
  @spec request(map(), atom(), map(), {integer(), atom() | nil, boolean()} | nil, map()) ::
          t()
  def request(
        %{
          request_id: id,
          method: method,
          chain_id: chain,
          public_response_attempt: attempt,
          executed_channel: channel
        },
        ending,
        route,
        error,
        facts
      ) do
    {kind, provider, code, category, exhausted?} = provenance(attempt, channel, error)
    origin = Map.get(route, :request_origin, :client)

    %{
      facts
      | op_id: id,
        method: method,
        chain_id: chain,
        origin: origin,
        ingress_transport: Map.get(route, :ingress_transport),
        batch_position: Map.get(route, :batch_position),
        ending: classify_ending(ending, code, category),
        upstream_kind: kind,
        served_provider: provider,
        error_code: code,
        error_category: category,
        capability_exhaustion: exhausted?,
        billable?: origin == :client and kind == :success and code == nil,
        attempts: Map.get(route, :attempts),
        retries: Map.get(route, :retries),
        estimated_cu: estimated_cu(Map.get(route, :estimated_cu))
    }
  end

  @doc false
  @spec envelope(binary() | nil, integer(), integer() | nil, atom() | nil) :: t()
  def envelope(op_id, status, code, category) do
    %{
      @defaults
      | scope: :envelope,
        op_id: op_id,
        ingress_transport: :http,
        http_status: status,
        ending: classify_ending(:local_error, code, category),
        error_code: code,
        error_category: category
    }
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

  defp provenance(%{kind: :success}, channel, _error),
    do: {:success, provider(channel), nil, nil, false}

  defp provenance(
         %{kind: :application_error, error_code: code, error_category: category},
         channel,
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

    {:application_error, provider(channel), code, category, exhausted?}
  end

  defp provenance(_attempt, _channel, {code, category, exhausted?}),
    do: {nil, nil, code, category, exhausted?}

  defp provenance(_attempt, _channel, nil), do: {nil, nil, nil, nil, false}

  defp provider(%{provider_id: provider}), do: provider
  defp provider(nil), do: nil
end
