defmodule Lasso.Fleet.Document do
  @moduledoc false

  alias Lasso.Config.{ChainConfig, ObservationConfig}
  alias Lasso.RPC.Providers.Capabilities
  alias LassoCore.MethodKind

  @spec provider(map()) :: ChainConfig.Provider.t()
  def provider(provider_data) do
    provider = %ChainConfig.Provider{
      id: provider_data["id"],
      name: provider_data["name"] || provider_data["id"],
      priority: provider_data["priority"] || 100,
      url: provider_data["url"],
      ws_url: provider_data["ws_url"],
      capabilities: parse_capabilities(provider_data["capabilities"]),
      subscribe_new_heads: parse_subscribe_new_heads(provider_data["subscribe_new_heads"]),
      request_budget:
        Lasso.Core.Transport.UpstreamAdmission.normalize_budget(provider_data["request_budget"]),
      hedge: provider_data["hedge"] != false,
      background_observations:
        parse_background_observations(provider_data["background_observations"]),
      observation_overrides: provider_data["observation_overrides"],
      chain_identity_interval_ms: provider_data["chain_identity_interval_ms"],
      block_poll_interval_ms: provider_data["block_poll_interval_ms"],
      sharing_mode: parse_sharing_mode(provider_data["sharing_mode"]),
      api_key: provider_data["api_key"],
      credentials: provider_data["credentials"],
      headers: provider_data["headers"],
      auth_headers: provider_data["auth_headers"],
      __mock__: provider_data["__mock__"]
    }

    Capabilities.validate!(provider.id, provider.capabilities)
    provider
  end

  @spec stringify(term()) :: term()
  def stringify(%module{} = config)
      when module in [
             ChainConfig,
             ChainConfig.Provider,
             ChainConfig.Websocket,
             ChainConfig.WebsocketFailover,
             ChainConfig.Monitoring,
             ChainConfig.Topology
           ],
      do: config |> Map.from_struct() |> stringify()

  def stringify(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {stringify_key(key), stringify(value)} end)

  def stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  def stringify(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  def stringify(value), do: value

  defp stringify_key(key) when is_atom(key) or is_binary(key), do: to_string(key)
  defp stringify_key(key), do: key

  defp parse_subscribe_new_heads(nil), do: nil
  defp parse_subscribe_new_heads(value) when is_boolean(value), do: value
  defp parse_subscribe_new_heads("true"), do: true
  defp parse_subscribe_new_heads("false"), do: false
  defp parse_subscribe_new_heads(_), do: nil

  defp parse_background_observations(value) when is_boolean(value) or is_nil(value), do: value

  defp parse_sharing_mode("isolated"), do: :isolated
  defp parse_sharing_mode(_), do: :auto

  defp parse_capabilities(nil), do: nil

  defp parse_capabilities(caps) when is_map(caps) do
    caps
    |> atomize_keys()
    |> maybe_atomize_list(:unsupported_categories)
    |> maybe_stringify_list(:unsupported_methods)
    |> maybe_stringify_list(:supported_methods)
    |> maybe_parse_limits()
    |> maybe_parse_error_rules()
  end

  defp parse_capabilities(_), do: nil

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {safe_to_atom(k), v} end)
  end

  @capability_keys Map.new(
                     ~w(unsupported_categories unsupported_methods supported_methods limits error_rules max_block_range history_from code message_contains category)a,
                     &{Atom.to_string(&1), &1}
                   )

  defp safe_to_atom(key), do: Map.get(@capability_keys, key, key)

  defp maybe_atomize_list(map, key) do
    case Map.get(map, key) do
      nil ->
        map

      list when is_list(list) ->
        Map.put(
          map,
          key,
          Enum.map(list, &parse_category!(&1, Map.keys(MethodKind.categories())))
        )

      _ ->
        map
    end
  end

  defp parse_category!(name, categories) do
    Enum.find(categories, &(&1 == name or Atom.to_string(&1) == name)) ||
      throw(
        {:invalid_profile_config, "provider.capabilities.category", "unknown capability category"}
      )
  end

  defp maybe_stringify_list(map, key) do
    case Map.get(map, key) do
      nil -> map
      list when is_list(list) -> Map.put(map, key, Enum.map(list, &to_string/1))
      _ -> map
    end
  end

  defp maybe_parse_limits(%{limits: limits} = map) when is_map(limits) do
    Map.put(map, :limits, atomize_keys(limits))
  end

  defp maybe_parse_limits(map), do: map

  defp maybe_parse_error_rules(%{error_rules: rules} = map) when is_list(rules) do
    parsed =
      Enum.map(rules, fn rule ->
        rule
        |> atomize_keys()
        |> then(fn r ->
          case Map.get(r, :category) do
            cat when is_binary(cat) ->
              Map.put(r, :category, parse_category!(cat, Capabilities.error_categories()))

            _ ->
              r
          end
        end)
      end)

    Map.put(map, :error_rules, parsed)
  end

  defp maybe_parse_error_rules(map), do: map

  # Parse websocket config, with backwards compatibility for old structure
  # Old structure had monitoring.subscribe_new_heads, monitoring.new_heads_staleness_threshold_ms
  # and a separate failover section
  @spec websocket(map() | nil, map()) :: ChainConfig.Websocket.t()
  def websocket(nil, chain_data) do
    # Check for legacy config locations
    monitoring = chain_data["monitoring"] || %{}
    failover = chain_data["failover"] || %{}

    %ChainConfig.Websocket{
      subscribe_new_heads: Map.get(monitoring, "subscribe_new_heads", true),
      new_heads_timeout_ms: Map.get(monitoring, "new_heads_staleness_threshold_ms", 42_000),
      failover: parse_websocket_failover(failover)
    }
  end

  def websocket(websocket_data, _chain_data) when is_map(websocket_data) do
    %ChainConfig.Websocket{
      subscribe_new_heads: Map.get(websocket_data, "subscribe_new_heads", true),
      new_heads_timeout_ms: Map.get(websocket_data, "new_heads_timeout_ms", 42_000),
      failover: parse_websocket_failover(websocket_data["failover"])
    }
  end

  defp parse_websocket_failover(nil), do: %ChainConfig.WebsocketFailover{}

  defp parse_websocket_failover(failover_data) when is_map(failover_data) do
    %ChainConfig.WebsocketFailover{
      max_backfill_blocks: Map.get(failover_data, "max_backfill_blocks", 100),
      backfill_timeout_ms:
        Map.get(failover_data, "backfill_timeout_ms") ||
          Map.get(failover_data, "backfill_timeout", 30_000)
    }
  end

  @spec monitoring(map(), non_neg_integer() | nil) :: ChainConfig.Monitoring.t()
  def monitoring(monitoring_data, block_time_ms) when is_map(monitoring_data) do
    defaults = ObservationConfig.new_defaults(block_time_ms)

    ObservationConfig.monitoring(monitoring_data, %ChainConfig.Monitoring{
      probe_interval_ms:
        Map.get(monitoring_data, "probe_interval_ms", defaults.http_heads_interval_ms),
      chain_identity_interval_ms: defaults.chain_identity_interval_ms,
      # Support both new and legacy field names
      lag_alert_threshold_blocks:
        Map.get(monitoring_data, "lag_alert_threshold_blocks") ||
          Map.get(monitoring_data, "lag_threshold_blocks", 3)
    })
  end
end
