defmodule Lasso.Config.Backend.File do
  @moduledoc """
  File-based configuration backend that loads profiles from YAML files.

  Profiles are stored as individual YAML files in the configured profiles directory.
  Each file contains profile metadata (frontmatter) followed by chain configurations.

  ## Profile YAML Format

      ---
      name: Production
      slug: production
      rps_limit: 500
      burst_limit: 1000
      ---
      chains:
        ethereum:
          chain_id: 1
          providers:
            - id: "alchemy"
              url: "https://eth-mainnet.g.alchemy.com/v2/..."
              priority: 1

  ## Auto-Migration

  If the profiles directory is empty but `config/chains.yml` exists, the backend
  will automatically generate `config/profiles/public.yml` from it during startup.
  This provides seamless migration for existing deployments.

  ## File Discovery Rules

  - Load all `*.yml` files in `profiles_dir`
  - Skip files starting with `.` or `_` (backups, templates)
  - Report `*.yaml` files, which are never loaded, by name in the load log and
    `lasso check-config`
  - Profile slug must match filename (e.g., `archive.yml` must have `slug: archive`)
  - **Fail-fast**: First invalid file fails entire load
  """

  @behaviour Lasso.Config.Backend

  require Logger

  alias Lasso.Config.{ChainConfig, FileSchema, ObservationConfig, ProfileId}
  alias Lasso.RPC.MethodRegistry
  alias Lasso.RPC.Providers.Capabilities

  @type state :: %{
          profiles_dir: String.t(),
          legacy_config_path: String.t()
        }

  @impl true
  def init(config) do
    profiles_dir = Keyword.get(config, :profiles_dir, "config/profiles")
    legacy_config_path = Keyword.get(config, :legacy_config_path, "config/chains.yml")

    state = %{
      profiles_dir: profiles_dir,
      legacy_config_path: legacy_config_path
    }

    # Ensure profiles directory exists
    File.mkdir_p!(profiles_dir)

    # Check for auto-migration opportunity
    with :ok <- maybe_auto_migrate(state) do
      {:ok, state}
    end
  end

  @impl true
  def load_all(%{profiles_dir: profiles_dir} = state) do
    profiles_dir |> unloaded_profile_warnings() |> Enum.each(&Logger.warning/1)

    case list_profile_files(profiles_dir) do
      [] ->
        # No profiles found - check if we need to migrate
        case maybe_auto_migrate(state) do
          :ok ->
            # Retry after migration
            load_all_profiles(profiles_dir)

          {:error, _} = error ->
            error
        end

      files ->
        load_all_profiles_from_files(files)
    end
  end

  @doc "Validate existing profile files without creating directories or migrating legacy files."
  @spec validate_all(String.t()) :: {:ok, [map()]} | {:error, term()}
  def validate_all(profiles_dir) when is_binary(profiles_dir) do
    if File.dir?(profiles_dir) do
      profiles_dir
      |> list_profile_files()
      |> load_all_profiles_from_files()
    else
      {:error, {:profiles_dir_missing, profiles_dir}}
    end
  end

  @doc """
  Describes each `*.yaml` file in the profiles directory, which is never loaded
  because profile files must end in `.yml`.
  """
  @spec unloaded_profile_warnings(String.t()) :: [String.t()]
  def unloaded_profile_warnings(profiles_dir) when is_binary(profiles_dir) do
    profiles_dir
    |> Path.join("*.yaml")
    |> Path.wildcard()
    |> Enum.map(&Path.basename/1)
    |> Enum.reject(&ignored_name?/1)
    |> Enum.sort()
    |> Enum.map(&"#{&1} is not loaded: profile files must end in .yml")
  end

  @impl true
  def load(%{profiles_dir: profiles_dir}, slug) when is_binary(slug) do
    path = Path.join(profiles_dir, "#{slug}.yml")

    if File.exists?(path) do
      load_profile_file(path)
    else
      {:error, :not_found}
    end
  end

  def load(_state, _slug), do: {:error, :not_found}

  @impl true
  def save(%{profiles_dir: profiles_dir}, slug, yaml) do
    path = Path.join(profiles_dir, "#{slug}.yml")

    case File.write(path, yaml) do
      :ok ->
        Logger.info("Saved profile #{slug} to #{path}")
        :ok

      {:error, reason} ->
        Logger.error("Failed to save profile #{slug}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl true
  def delete(%{profiles_dir: profiles_dir}, slug) do
    path = Path.join(profiles_dir, "#{slug}.yml")

    case File.rm(path) do
      :ok ->
        Logger.info("Deleted profile #{slug} from #{path}")
        :ok

      {:error, :enoent} ->
        {:error, :not_found}

      {:error, reason} ->
        Logger.error("Failed to delete profile #{slug}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Private functions

  defp list_profile_files(profiles_dir) do
    profiles_dir
    |> Path.join("*.yml")
    |> Path.wildcard()
    |> Enum.reject(&(&1 |> Path.basename() |> ignored_name?()))
    |> Enum.sort()
  end

  defp ignored_name?(filename),
    do: String.starts_with?(filename, ".") or String.starts_with?(filename, "_")

  defp load_all_profiles(profiles_dir) do
    profiles_dir
    |> list_profile_files()
    |> load_all_profiles_from_files()
  end

  defp load_all_profiles_from_files(files) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, acc} ->
      case load_profile_file(file) do
        {:ok, spec} ->
          {:cont, {:ok, [spec | acc]}}

        {:error, reason} ->
          Logger.error("Failed to load profile #{file}: #{inspect(reason)}")
          {:halt, {:error, {file, reason}}}
      end
    end)
    |> case do
      {:ok, profiles} ->
        if Enum.any?(profiles, &(&1.slug == "public")),
          do: {:ok, Enum.reverse(profiles)},
          else: {:error, :public_profile_missing}

      error ->
        error
    end
  end

  defp load_profile_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, spec} <- parse_profile_yaml(content),
         :ok <- validate_slug_matches_filename(spec, path) do
      {:ok, spec}
    end
  catch
    {:invalid_profile_config, field, reason} ->
      field =
        if String.starts_with?(field, "chains."),
          do: "profile.#{Path.basename(path, ".yml")}.#{field}",
          else: field

      {:error, {:invalid_profile_config, field, reason}}
  end

  defp parse_profile_yaml(content) do
    # Check if content uses frontmatter format (starts with ---)
    if String.starts_with?(String.trim(content), "---") do
      parse_frontmatter_format(content)
    else
      # Legacy format - just chains
      parse_legacy_format(content)
    end
  end

  defp parse_frontmatter_format(content) do
    # Split on --- markers
    # Format: ---\nmeta\n---\nchains
    case String.split(content, ~r/\r?\n---\r?\n/, parts: 2) do
      [frontmatter_with_marker, chains_yaml] ->
        # Remove leading --- from frontmatter
        frontmatter = String.replace_prefix(String.trim(frontmatter_with_marker), "---", "")

        with {:ok, meta} <- YamlElixir.read_from_string(frontmatter),
             {:ok, chains_data} <- YamlElixir.read_from_string(chains_yaml),
             :ok <- FileSchema.validate_metadata!(meta),
             :ok <- FileSchema.validate_body!(chains_data),
             {:ok, chains} <- parse_chains_data(chains_data, meta["slug"]) do
          {:ok,
           %{
             scope: :system,
             profile_id: ProfileId.for_system(meta["slug"]),
             slug: meta["slug"],
             name: meta["name"],
             logo: meta["logo"],
             rps_limit: meta["rps_limit"] || meta["default_rps_limit"] || 100,
             burst_limit: meta["burst_limit"] || meta["default_burst_limit"] || 500,
             unlisted: meta["unlisted"] == true,
             chains: chains
           }}
        end

      _ ->
        {:error, :invalid_frontmatter_format}
    end
  end

  defp parse_legacy_format(content) do
    # Legacy format: just chains (from chains.yml migration)
    with {:ok, yaml_data} <- YamlElixir.read_from_string(content),
         :ok <- FileSchema.validate_legacy!(yaml_data),
         slug = yaml_data["slug"] || "public",
         {:ok, chains} <- parse_chains_data(yaml_data, slug) do
      {:ok,
       %{
         scope: :system,
         profile_id: ProfileId.for_system(slug),
         slug: slug,
         name: yaml_data["name"] || "Default Profile",
         logo: nil,
         rps_limit: yaml_data["rps_limit"] || yaml_data["default_rps_limit"] || 100,
         burst_limit: yaml_data["burst_limit"] || yaml_data["default_burst_limit"] || 500,
         unlisted: yaml_data["unlisted"] == true,
         chains: chains
       }}
    end
  end

  defp parse_chains_data(%{"chains" => chains_data}, slug) when is_map(chains_data) do
    FileSchema.validate_chains!(chains_data)
    warn_retired_lag_limit(chains_data, slug)

    chains =
      Map.new(chains_data, fn {chain_name, chain_data} ->
        {chain_name, parse_chain_config(chain_name, chain_data)}
      end)

    {:ok, chains}
  end

  defp parse_chains_data(_, _slug), do: {:error, :invalid_chains_format}

  defp warn_retired_lag_limit(chains_data, slug) do
    case for({name, %{"selection" => %{"max_lag_blocks" => _}}} <- chains_data, do: name) do
      [] ->
        :ok

      names ->
        Logger.warning(
          "Profile #{slug} sets selection.max_lag_blocks on #{names |> Enum.sort() |> Enum.join(", ")}; " <>
            "the field has no effect and can be removed. Requests that need the latest block " <>
            "prefer providers with a current head."
        )
    end
  end

  defp parse_chain_config(chain_name, chain_data) do
    providers = parse_providers(chain_data["providers"] || [])

    %ChainConfig{
      chain_id: chain_data["chain_id"],
      name: chain_data["name"] || chain_name,
      display_name: chain_data["name"] || chain_name,
      url_aliases: parse_url_aliases(chain_name, chain_data),
      block_time_ms: chain_data["block_time_ms"],
      head_policy: Map.get(chain_data, "head_policy", "off"),
      providers: providers,
      routing: parse_routing!(chain_name, chain_data, providers),
      selection: parse_selection(chain_data["selection"]),
      monitoring: parse_monitoring(chain_data["monitoring"] || %{}, chain_data["block_time_ms"]),
      websocket: parse_websocket(chain_data["websocket"], chain_data),
      topology: parse_topology(chain_data["ui-topology"])
    }
  end

  defp parse_providers(providers_data), do: Enum.map(providers_data, &parse_provider/1)

  defp parse_routing!(chain_name, chain_data, providers) do
    case ChainConfig.Routing.from_chain(chain_data, providers) do
      {:ok, routing} ->
        routing

      {:error, path, reason} ->
        throw({:invalid_profile_config, "chains.#{chain_name}.#{path}", reason})
    end
  end

  @doc false
  @spec parse_provider(map()) :: ChainConfig.Provider.t()
  def parse_provider(provider_data) do
    provider = %ChainConfig.Provider{
      id: provider_data["id"],
      name: provider_data["name"] || provider_data["id"],
      priority: provider_data["priority"] || 100,
      url: ChainConfig.substitute_env_vars(provider_data["url"]),
      ws_url: ChainConfig.substitute_env_vars(provider_data["ws_url"]),
      capabilities: parse_capabilities(provider_data["capabilities"]),
      subscribe_new_heads: parse_subscribe_new_heads(provider_data["subscribe_new_heads"]),
      request_budget:
        Lasso.Core.Transport.UpstreamAdmission.normalize_budget(provider_data["request_budget"]),
      background_observations:
        parse_background_observations(provider_data["background_observations"]),
      observation_overrides: provider_data["observation_overrides"],
      chain_identity_interval_ms: provider_data["chain_identity_interval_ms"],
      block_poll_interval_ms: provider_data["block_poll_interval_ms"],
      archival: parse_archival(provider_data["archival"]),
      sharing_mode: parse_sharing_mode(provider_data["sharing_mode"]),
      api_key: ChainConfig.substitute_env_vars(provider_data["api_key"]),
      credentials: provider_data["credentials"],
      headers: substitute_headers(provider_data["headers"]),
      auth_headers: substitute_headers(provider_data["auth_headers"])
    }

    Capabilities.validate!(provider.id, provider.capabilities)
    provider
  end

  defp substitute_headers(nil), do: nil

  defp substitute_headers(headers) do
    Map.new(headers, fn {key, value} -> {key, ChainConfig.substitute_env_vars(value)} end)
  end

  defp parse_url_aliases(chain_name, chain_data) do
    configured = chain_data["url_aliases"] || chain_data["aliases"] || []
    Enum.uniq([chain_name | List.wrap(configured)])
  end

  defp parse_subscribe_new_heads(nil), do: nil
  defp parse_subscribe_new_heads(value) when is_boolean(value), do: value
  defp parse_subscribe_new_heads("true"), do: true
  defp parse_subscribe_new_heads("false"), do: false
  defp parse_subscribe_new_heads(_), do: nil

  defp parse_background_observations(value) when is_boolean(value) or is_nil(value), do: value

  defp parse_archival(nil), do: true
  defp parse_archival(value) when is_boolean(value), do: value
  defp parse_archival("true"), do: true
  defp parse_archival("false"), do: false
  defp parse_archival(_), do: true

  defp parse_sharing_mode("isolated"), do: :isolated
  defp parse_sharing_mode(_), do: :auto

  defp parse_capabilities(nil), do: nil

  defp parse_capabilities(caps) when is_map(caps) do
    caps
    |> atomize_keys()
    |> maybe_atomize_list(:unsupported_categories)
    |> maybe_stringify_list(:unsupported_methods)
    |> maybe_parse_limits()
    |> maybe_parse_error_rules()
  end

  defp parse_capabilities(_), do: nil

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {safe_to_atom(k), v} end)
  end

  defp safe_to_atom(k) when is_atom(k), do: k
  # Keys are bounded: FileSchema rejects unknown capability fields before parsing.
  # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
  defp safe_to_atom(k) when is_binary(k), do: String.to_atom(k)

  defp maybe_atomize_list(map, key) do
    case Map.get(map, key) do
      nil ->
        map

      list when is_list(list) ->
        Map.put(
          map,
          key,
          Enum.map(list, &parse_category!(&1, Map.keys(MethodRegistry.categories())))
        )

      _ ->
        map
    end
  end

  defp parse_category!(name, categories) do
    Enum.find(categories, &(Atom.to_string(&1) == name)) ||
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
    parsed =
      limits
      |> atomize_keys()
      |> maybe_stringify_list(:block_age_methods)

    Map.put(map, :limits, parsed)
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
  defp parse_websocket(nil, chain_data) do
    # Check for legacy config locations
    monitoring = chain_data["monitoring"] || %{}
    failover = chain_data["failover"] || %{}

    %ChainConfig.Websocket{
      subscribe_new_heads: Map.get(monitoring, "subscribe_new_heads", true),
      new_heads_timeout_ms: Map.get(monitoring, "new_heads_staleness_threshold_ms", 42_000),
      failover: parse_websocket_failover(failover)
    }
  end

  defp parse_websocket(websocket_data, _chain_data) when is_map(websocket_data) do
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

  defp parse_selection(nil), do: nil

  defp parse_selection(selection_data) when is_map(selection_data) do
    default_threshold = ChainConfig.Selection.default_archival_threshold()

    %ChainConfig.Selection{
      archival_threshold: Map.get(selection_data, "archival_threshold", default_threshold)
    }
  end

  # Head polls follow block time and identity rechecks are rare; liveness comes from head
  # polls and from the probe a timed-out request schedules.
  defp parse_monitoring(monitoring_data, block_time_ms) when is_map(monitoring_data) do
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

  defp parse_topology(nil), do: %ChainConfig.Topology{}

  defp parse_topology(topology_data) when is_map(topology_data) do
    %ChainConfig.Topology{
      color: Map.get(topology_data, "color", "#6B7280"),
      size: parse_topology_size(Map.get(topology_data, "size"))
    }
  end

  defp parse_topology_size("sm"), do: :sm
  defp parse_topology_size("md"), do: :md
  defp parse_topology_size("lg"), do: :lg
  defp parse_topology_size("xl"), do: :xl
  defp parse_topology_size(_), do: :md

  defp validate_slug_matches_filename(%{slug: slug}, path) do
    expected_slug = path |> Path.basename(".yml")

    if slug == expected_slug do
      :ok
    else
      {:error, {:slug_mismatch, slug, expected_slug}}
    end
  end

  # Auto-migration from legacy chains.yml to profiles/public.yml
  defp maybe_auto_migrate(%{profiles_dir: profiles_dir, legacy_config_path: legacy_path}) do
    profile_files = list_profile_files(profiles_dir)
    legacy_exists = File.exists?(legacy_path)

    cond do
      # Already have profiles - nothing to migrate
      profile_files != [] ->
        :ok

      # No profiles and no legacy file - error
      not legacy_exists ->
        Logger.warning(
          "No profiles found in #{profiles_dir} and no legacy config at #{legacy_path}"
        )

        :ok

      # Need to migrate
      true ->
        migrate_legacy_config(legacy_path, profiles_dir)
    end
  end

  defp migrate_legacy_config(legacy_path, profiles_dir) do
    Logger.info("Auto-migrating #{legacy_path} to #{profiles_dir}/public.yml")

    with {:ok, content} <- File.read(legacy_path),
         {:ok, _yaml_data} <- YamlElixir.read_from_string(content) do
      profile_yaml = generate_profile_yaml(%{"__raw__" => content})
      target_path = Path.join(profiles_dir, "public.yml")

      case File.write(target_path, profile_yaml) do
        :ok ->
          Logger.info("Successfully migrated legacy config to #{target_path}")
          :ok

        {:error, reason} ->
          Logger.error("Failed to write migrated profile: #{inspect(reason)}")
          {:error, {:migration_failed, reason}}
      end
    else
      {:error, reason} ->
        Logger.error("Failed to read legacy config: #{inspect(reason)}")
        {:error, {:migration_read_failed, reason}}
    end
  end

  defp legacy_profile_frontmatter do
    """
    ---
    name: Public Providers
    slug: public
    rps_limit: 100
    burst_limit: 500
    ---
    """
  end

  defp generate_profile_yaml(%{"__raw__" => content}) when is_binary(content) do
    legacy_profile_frontmatter() <> content
  end
end
