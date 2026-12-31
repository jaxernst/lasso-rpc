defmodule Lasso.Config.FileSchema do
  @moduledoc "Validates YAML fields before conversion to runtime configuration."

  alias Lasso.Config.ChainConfig
  alias Lasso.Core.Transport.UpstreamAdmission

  @metadata %{
    "name" => :string,
    "slug" => :slug,
    "logo" => :string,
    "rps_limit" => :positive,
    "default_rps_limit" => :positive,
    "burst_limit" => :positive,
    "default_burst_limit" => :positive,
    "hedge_after_ms" => :positive,
    "unlisted" => :boolean
  }
  @failover %{
    "max_backfill_blocks" => :nonnegative,
    "backfill_timeout_ms" => :positive,
    "backfill_timeout" => :positive
  }
  @monitoring %{
    "probe_interval_ms" => :positive,
    "lag_alert_threshold_blocks" => :nonnegative,
    "lag_threshold_blocks" => :nonnegative,
    "background_observations" => :boolean,
    "http_heads_interval_ms" => :observation_interval,
    "http_backup_interval_ms" => :observation_interval,
    "chain_identity_interval_ms" => :observation_interval,
    "evidence_freshness_ms" => :observation_positive,
    "subscribe_new_heads" => :boolean,
    "new_heads_staleness_threshold_ms" => :positive
  }
  @capabilities %{
    "unsupported_categories" => {:list, :string},
    "unsupported_methods" => {:list, :string},
    "supported_methods" => {:list, :string},
    "limits" => %{
      "max_block_range" => :nonnegative,
      "history_from" => :history_from,
      "max_block_age" => :nonnegative,
      "block_age_methods" => {:list, :block_age_method}
    },
    "error_rules" =>
      {:list,
       %{
         "code" => :integer,
         "message_contains" => :strings,
         "category" => :string
       }}
  }
  # The longest method timeout a chain can set.
  @max_timeout_ms 300_000
  @routes {:routes, %{"only" => {:list, :string}, "prefer" => {:list, :string}}}
  @provider %{
    "id" => :slug,
    "name" => :string,
    "priority" => :nonnegative,
    "url" => :http_url,
    "ws_url" => :ws_url,
    "subscribe_new_heads" => :boolean,
    "background_observations" => :boolean,
    "block_poll_interval_ms" => :observation_positive,
    "chain_identity_interval_ms" => :observation_positive,
    "observation_overrides" => %{
      "background_observations" => :boolean,
      "subscribe_new_heads" => :boolean,
      "http_heads_interval_ms" => :observation_interval,
      "http_backup_interval_ms" => :observation_interval,
      "chain_identity_interval_ms" => :observation_interval
    },
    "request_budget" => %{"requests_per_second" => :budget_rate, "burst" => :budget_burst},
    "archival" => :boolean,
    "hedge" => :boolean,
    "sharing_mode" => {:enum, ["auto", "isolated"]},
    "role" => {:enum, ["reserved"]},
    "api_key" => :secret,
    "headers" => :headers,
    "auth_headers" => :headers,
    "capabilities" => @capabilities
  }
  @chain %{
    "chain_id" => :positive,
    "name" => :string,
    "url_aliases" => {:list, :string},
    "aliases" => {:list, :string},
    "block_time_ms" => :positive,
    "head_policy" => {:enum, ["off", "local", "global"]},
    "verify_logs" => :log_check_level,
    "hedge_after_ms" => :positive_or_false,
    "retry_null_latest" => :boolean,
    "routes" => @routes,
    "timeouts" => {:map, :method, :timeout},
    "providers" => {:list, @provider},
    "monitoring" => @monitoring,
    "selection" => %{"max_lag_blocks" => :retired, "archival_threshold" => :nonnegative},
    "websocket" => %{
      "subscribe_new_heads" => :boolean,
      "new_heads_timeout_ms" => :positive,
      "failover" => @failover
    },
    "failover" => @failover,
    "ui-topology" => %{
      "color" => :color,
      "size" => {:enum, ["sm", "md", "lg", "xl"]}
    }
  }

  @spec validate_metadata!(term(), :frontmatter | :legacy) :: :ok
  def validate_metadata!(meta, format \\ :frontmatter) do
    validate!(meta, @metadata, "profile")
    if format == :frontmatter, do: require_keys!(meta, ["name", "slug"], "profile")
    reject_pair!(meta, "rps_limit", "default_rps_limit", "profile")
    reject_pair!(meta, "burst_limit", "default_burst_limit", "profile")
    :ok
  end

  @spec validate_legacy!(term()) :: :ok
  def validate_legacy!(body) when is_map(body) do
    validate_metadata!(Map.drop(body, ["chains"]), :legacy)
  end

  def validate_legacy!(_body), do: invalid!("profile", "expected a mapping")

  @doc "Whether a chain's `timeouts` pass the file's rules, for a profile published without a file."
  @spec timeouts?(term()) :: boolean()
  def timeouts?(timeouts) when is_map(timeouts),
    do: Enum.all?(timeouts, fn {key, value} -> timeout_key?(key) and timeout?(value) end)

  def timeouts?(_timeouts), do: false

  @spec validate_body!(term()) :: :ok
  def validate_body!(body) do
    unless is_map(body) and Map.keys(body) == ["chains"],
      do: invalid!("profile body", "expected only the chains mapping")

    :ok
  end

  @spec validate_chains!(map()) :: :ok
  def validate_chains!(chains) do
    Enum.each(chains, fn {name, chain} ->
      path = "chains.#{name}"
      validate!(name, :slug, "chain key")

      if Map.has_key?(chain, "transactions"),
        do:
          invalid!(
            path <> ".transactions",
            "is replaced by provider role: reserved and chain routes; " <>
              "write routes: {sends: {only: [relay]}} and role: reserved on each relay"
          )

      validate!(chain, @chain, path)
      require_keys!(chain, ["chain_id", "providers"], path)
      reject_pair!(chain, "url_aliases", "aliases", path)
      monitoring = chain["monitoring"] || %{}
      reject_pair!(monitoring, "lag_alert_threshold_blocks", "lag_threshold_blocks", path)

      if chain["websocket"] &&
           (chain["failover"] || Map.has_key?(monitoring, "subscribe_new_heads") ||
              Map.has_key?(monitoring, "new_heads_staleness_threshold_ms")),
         do: invalid!(path, "use websocket settings without legacy monitoring/failover settings")

      for failover <- [chain["failover"], get_in(chain, ["websocket", "failover"])],
          is_map(failover),
          do: reject_pair!(failover, "backfill_timeout_ms", "backfill_timeout", path)

      providers = chain["providers"]
      ids = Enum.map(providers, & &1["id"])
      if length(ids) != length(Enum.uniq(ids)), do: invalid!(path, "duplicate provider IDs")

      Enum.each(Enum.with_index(providers, 1), fn {provider, index} ->
        provider_path = provider_path(path <> ".providers", provider, index)
        validate_provider_entry!(provider, provider_path)
      end)
    end)

    :ok
  end

  @doc false
  @spec delete_nil_provider_fields(map()) :: map()
  def delete_nil_provider_fields(attrs) do
    Map.reject(attrs, fn {key, value} -> is_nil(value) and Map.has_key?(@provider, key) end)
  end

  @doc false
  @spec validate_provider_entry!(map(), String.t()) :: :ok
  def validate_provider_entry!(provider, path) do
    validate!(provider, @provider, path)
    require_keys!(provider, ["id"], path)

    unless provider["url"] || provider["ws_url"],
      do:
        invalid!(
          path <> ".url",
          "expected url or ws_url endpoint string; found missing"
        )

    if provider["request_budget"],
      do:
        require_keys!(
          provider["request_budget"],
          ["requests_per_second"],
          path <> ".request_budget"
        )

    validate_headers!(provider, path)
    :ok
  end

  defp validate!(value, schema, path)
       when is_map(schema) and is_map(value) and not is_struct(value) do
    Enum.each(value, fn {key, field} ->
      case Map.fetch(schema, key) do
        {:ok, type} ->
          validate!(field, type, key_path(path, key))

        :error ->
          invalid!(
            key_path(path, key),
            "unsupported field; expected one of #{Enum.join(Enum.sort(Map.keys(schema)), ", ")}"
          )
      end
    end)
  end

  defp validate!(value, {:list, type}, path) when is_list(value),
    do:
      Enum.each(Enum.with_index(value, 1), fn {item, index} ->
        validate!(item, type, provider_path(path, item, index))
      end)

  defp validate!("full", :log_check_level, path),
    do: invalid!(path, "`full` isn't available in this release; use `off`")

  defp validate!(value, :log_check_level, path),
    do: validate!(value, {:enum, ChainConfig.log_check_levels()}, path)

  defp validate!(value, {:enum, values}, path) do
    unless value in values,
      do: invalid!(path, "expected one of #{inspect(values)}; found #{found(value)}")
  end

  # Route keys are method names, so the mapping's keys are checked against the method
  # registry; `ChainConfig.Routing` checks each route against the chain's providers.
  defp validate!(value, {:routes, entry}, path) when is_map(value) and not is_struct(value) do
    Enum.each(value, fn {key, route} ->
      if reason = ChainConfig.Routing.key_error(key), do: invalid!(key_path(path, key), reason)
      validate!(route, entry, key_path(path, key))
    end)
  end

  defp validate!(value, {:map, key_type, type}, path)
       when is_map(value) and not is_struct(value) do
    Enum.each(value, fn {key, field} ->
      validate!(key, key_type, key_path(path, key))
      validate!(field, type, key_path(path, key))
    end)
  end

  defp validate!(value, :method, path) do
    unless timeout_key?(value),
      do: invalid!(path, ~s(expected a JSON-RPC method name, or "*" for every other method))
  end

  defp validate!(value, :timeout, path) do
    unless timeout?(value),
      do:
        invalid!(
          path,
          "expected milliseconds from 1 to #{@max_timeout_ms}; found #{found_number(value)}"
        )
  end

  # A retired field still loads so an upgrade never takes a profile offline; the
  # loader warns that it has no effect.
  defp validate!(_value, :retired, _), do: :ok
  defp validate!(value, :positive, _) when is_integer(value) and value > 0, do: :ok
  defp validate!(false, :positive_or_false, _), do: :ok
  defp validate!(value, :positive_or_false, _) when is_integer(value) and value > 0, do: :ok
  defp validate!(value, :nonnegative, _) when is_integer(value) and value >= 0, do: :ok

  defp validate!(value, :observation_positive, path) do
    if is_integer(value) and value >= 1_000 and
         value <= Lasso.Config.ObservationConfig.max_interval_ms(),
       do: :ok,
       else: invalid!(path, "expected 1000ms through 31536000000ms")
  end

  defp validate!(value, :observation_interval, path) do
    if value == 0,
      do: :ok,
      else: validate!(value, :observation_positive, path)
  end

  defp validate!(value, :budget_rate, path) do
    unless UpstreamAdmission.budget_rate?(value),
      do:
        invalid!(path, "expected a number from 1/86400 to 1000000; found #{found_number(value)}")
  end

  defp validate!(value, :budget_burst, path) do
    unless UpstreamAdmission.budget_burst?(value),
      do: invalid!(path, "expected an integer from 1 to 1000000; found #{found_number(value)}")
  end

  defp validate!(value, :integer, _) when is_integer(value), do: :ok
  defp validate!(value, :boolean, _) when is_boolean(value), do: :ok
  defp validate!(value, :string, _) when is_binary(value) and byte_size(value) > 0, do: :ok

  defp validate!(value, :history_from, path) do
    case Lasso.RPC.HistoryFrom.parse(value) do
      {:ok, _} -> :ok
      {:error, reason} -> invalid!(path, reason)
    end
  end

  defp validate!(value, :block_age_method, path) do
    validate!(value, :string, path)

    unless Lasso.Config.HistoryCompatibility.legacy_method?(value),
      do:
        invalid!(
          path,
          "#{value} has no readable block number parameter for max_block_age; " <>
            "remove it from block_age_methods; use max_block_range for log queries"
        )
  end

  defp validate!(value, :strings, path) when is_list(value),
    do: validate!(value, {:list, :string}, path)

  defp validate!(value, :strings, path), do: validate!(value, :string, path)

  defp validate!(value, :slug, path) when is_binary(value) do
    unless Regex.match?(~r/^[a-zA-Z0-9][a-zA-Z0-9_-]*$/, value),
      do: invalid!(path, "expected a URL-safe identifier")
  end

  defp validate!(value, :color, path) when is_binary(value) do
    unless Regex.match?(~r/^#[0-9a-fA-F]{6}$/, value), do: invalid!(path, "expected #RRGGBB")
  end

  defp validate!(value, :secret, path) when is_binary(value) do
    resolved = ChainConfig.substitute_env_vars(value)

    if resolved == "" or ChainConfig.has_unresolved_placeholders?(resolved),
      do: invalid!(path, "empty value or unresolved environment variable")
  end

  defp validate!(value, type, path) when type in [:http_url, :ws_url] and is_binary(value) do
    validate!(value, :secret, path)
    uri = value |> ChainConfig.substitute_env_vars() |> URI.parse()
    schemes = if type == :http_url, do: ["http", "https"], else: ["ws", "wss"]

    unless uri.scheme in schemes and is_binary(uri.host) and uri.host != "",
      do: invalid!(path, "invalid endpoint URL scheme or host")
  end

  defp validate!(value, :headers, path) when is_map(value) and not is_struct(value) do
    Enum.each(value, fn {key, field} ->
      validate!(key, :string, path)
      validate!(field, :secret, path)
    end)
  end

  defp validate!(value, type, path),
    do: invalid!(path, "expected #{expected(type)}; found #{found(value)}")

  @doc false
  @spec validate_provider(map(), String.t(), term(), pos_integer()) :: :ok | {:error, term()}
  def validate_provider(provider, profile, chain, index) do
    data = Map.new(Map.to_list(provider), fn {key, value} -> {to_string(key), value} end)
    data = data |> Map.take(Map.keys(@provider)) |> Map.reject(fn {_, v} -> is_nil(v) end)
    path = provider_path("profile.#{profile}.chains.#{chain}.providers", data, index)
    validate!(Map.take(data, ["url", "ws_url", "priority"]), @provider, path)
    require_keys!(data, ["id"], path)

    unless data["url"] || data["ws_url"],
      do: invalid!(path <> ".url", "expected url or ws_url endpoint string; found missing")

    validate_headers!(data, path)
    :ok
  catch
    {:invalid_profile_config, _, _} = error -> {:error, error}
  end

  @doc """
  Checks that a runtime provider entry can be built at all: a mapping keyed by atoms or
  strings, with a string `id` and a well-formed `request_budget`. Malformed input then
  returns a configuration error instead of raising while the provider is built.
  """
  @spec validate_provider_shape(term(), String.t(), term(), pos_integer()) ::
          :ok | {:error, term()}
  def validate_provider_shape(%_{} = provider, profile, chain, index),
    do: provider |> Map.from_struct() |> validate_provider_shape(profile, chain, index)

  def validate_provider_shape(provider, profile, chain, index) when is_map(provider) do
    base = "profile.#{profile}.chains.#{chain}.providers"

    case Enum.find(Map.keys(provider), &(not (is_atom(&1) or is_binary(&1)))) do
      nil -> :ok
      key -> invalid!(key_path(provider_path(base, %{}, index), key), "unsupported field")
    end

    id = Map.get(provider, :id, Map.get(provider, "id"))
    path = provider_path(base, %{"id" => id}, index)
    validate!(id, :string, path <> ".id")

    budget = Map.get(provider, :request_budget, Map.get(provider, "request_budget"))

    with {:error, reason} <- UpstreamAdmission.read_budget(budget),
         do: invalid!(path <> ".request_budget", reason)

    :ok
  catch
    {:invalid_profile_config, _, _} = error -> {:error, error}
  end

  def validate_provider_shape(_provider, profile, chain, index) do
    path = provider_path("profile.#{profile}.chains.#{chain}.providers", %{}, index)
    {:error, {:invalid_profile_config, path, "expected mapping"}}
  end

  defp validate_headers!(provider, path) do
    case Lasso.Providers.ProviderHeaders.validation_detail(provider) do
      :ok ->
        :ok

      {_reason, field, expected, actual} ->
        invalid!(path <> ".#{field}", "expected #{expected}; found #{actual}")
    end
  end

  # Runtime input can key a map with any term, so a key that is not a string is shown
  # as one rather than interpolated.
  defp timeout_key?(key), do: is_binary(key) and key =~ ~r/^(\*|[A-Za-z][A-Za-z0-9_]*)$/

  defp timeout?(value), do: is_integer(value) and value > 0 and value <= @max_timeout_ms

  defp key_path(path, key) when is_binary(key), do: path <> "." <> key
  defp key_path(path, key), do: path <> "." <> inspect(key)

  defp provider_path(path, %{"id" => id}, _index) when is_binary(id),
    do: path <> ".#{Lasso.URLMask.mask_in_string(id)}"

  defp provider_path(path, _item, index), do: path <> "[#{index}]"

  defp expected(:positive), do: "positive integer (> 0)"
  defp expected(:positive_or_false), do: "positive integer (> 0) or false"
  defp expected(:nonnegative), do: "nonnegative integer (>= 0)"
  defp expected(:http_url), do: "HTTP URL string (http or https with host)"
  defp expected(:ws_url), do: "WebSocket URL string (ws or wss with host)"
  defp expected(:headers), do: "mapping of header names to nonempty strings"
  defp expected(:secret), do: "nonempty string"
  defp expected(:slug), do: "URL-safe identifier string"
  defp expected({:list, _}), do: "list"
  defp expected({:routes, _}), do: "mapping keyed by method name or sends"
  defp expected({:map, :method, _}), do: "mapping keyed by method name"
  defp expected(type) when is_map(type), do: "mapping"
  defp expected(type), do: to_string(type)

  defp found(nil), do: "null"
  defp found(value) when is_binary(value), do: "string (value withheld)"
  defp found(value) when is_boolean(value), do: "boolean"
  defp found(value) when is_integer(value), do: "integer"
  defp found(value) when is_float(value), do: "float"
  defp found(value) when is_map(value), do: "mapping"
  defp found(value) when is_list(value), do: "list"
  defp found(_value), do: "other type"

  defp found_number(value) when is_number(value), do: inspect(value)
  defp found_number(value), do: found(value)

  defp require_keys!(value, keys, path) do
    Enum.each(keys, fn key ->
      unless Map.has_key?(value, key), do: invalid!(path <> ".#{key}", "required field")
    end)
  end

  defp reject_pair!(value, key, legacy, path) do
    if Map.has_key?(value, key) and Map.has_key?(value, legacy),
      do: invalid!(path, "specify only one of #{key} and #{legacy}")
  end

  defp invalid!(path, reason), do: throw({:invalid_profile_config, path, reason})
end
