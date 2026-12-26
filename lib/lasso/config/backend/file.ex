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

  alias Lasso.Config.{ChainConfig, FileSchema, ProfileId, ProviderLine}
  alias Lasso.Fleet.Document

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

  @doc """
  Validate existing profile files without creating directories or migrating legacy files.
  Logs no provider line warnings: `lasso check-config` prints them, and a reload that
  follows logs them as it loads.
  """
  @spec validate_all(String.t()) :: {:ok, [map()]} | {:error, term()}
  def validate_all(profiles_dir) when is_binary(profiles_dir) do
    if File.dir?(profiles_dir) do
      profiles_dir
      |> list_profile_files()
      |> load_all_profiles_from_files(false)
    else
      {:error, {:profiles_dir_missing, profiles_dir}}
    end
  end

  @doc """
  Each profile's chains as loading sees them, after its provider line is expanded.
  Call it once `validate_all/1` has accepted the directory.
  """
  @spec expanded_chains(String.t()) :: [{String.t(), map()}]
  def expanded_chains(profiles_dir) when is_binary(profiles_dir) do
    for path <- list_profile_files(profiles_dir) do
      slug = Path.basename(path, ".yml")
      {:ok, body} = path |> File.read!() |> profile_body()
      {slug, ProviderLine.expand(body, slug)["chains"]}
    end
  end

  @doc "Warnings about the public profile's provider line, for `lasso check-config`."
  @spec line_warnings(String.t()) :: [String.t()]
  def line_warnings(profiles_dir) when is_binary(profiles_dir) do
    path = Path.join(profiles_dir, "public.yml")

    left_out =
      with true <- File.exists?(path),
           {:ok, body} <- path |> File.read!() |> profile_body(),
           warning when is_binary(warning) <- ProviderLine.left_out_warning(body, "public") do
        [warning]
      else
        _ -> []
      end

    chain_ids =
      for file <- list_profile_files(profiles_dir),
          {slug, body} <- [slug_and_body(File.read!(file))],
          warning <- ProviderLine.chain_id_warnings(body, slug),
          do: warning

    left_out ++ chain_ids
  end

  # The slug and body a profile file loads with, or {nil, nil} when it doesn't parse.
  defp slug_and_body(content) do
    with [frontmatter, body] <- String.split(content, ~r/\r?\n---\r?\n/, parts: 2),
         frontmatter = String.replace_prefix(String.trim(frontmatter), "---", ""),
         {:ok, %{"slug" => slug}} <- YamlElixir.read_from_string(frontmatter),
         {:ok, body} when is_map(body) <- YamlElixir.read_from_string(body) do
      {slug, body}
    else
      _ ->
        case YamlElixir.read_from_string(content) do
          {:ok, body} when is_map(body) -> {legacy_slug(body), body}
          _ -> {nil, nil}
        end
    end
  end

  defp profile_body(content) do
    if String.starts_with?(String.trim(content), "---") do
      [_frontmatter, body] = String.split(content, ~r/\r?\n---\r?\n/, parts: 2)
      YamlElixir.read_from_string(body)
    else
      YamlElixir.read_from_string(content)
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

  defp load_all_profiles_from_files(files, warn? \\ true) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, acc} ->
      case load_profile_file(file, warn?) do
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

  defp load_profile_file(path, warn? \\ true) do
    with {:ok, content} <- File.read(path),
         {:ok, spec} <- parse_profile_yaml(content, warn?),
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

  defp parse_profile_yaml(content, warn?) do
    # Check if content uses frontmatter format (starts with ---)
    if String.starts_with?(String.trim(content), "---") do
      parse_frontmatter_format(content, warn?)
    else
      # Legacy format - just chains
      parse_legacy_format(content, warn?)
    end
  end

  defp parse_frontmatter_format(content, warn?) do
    # Split on --- markers
    # Format: ---\nmeta\n---\nchains
    case String.split(content, ~r/\r?\n---\r?\n/, parts: 2) do
      [frontmatter_with_marker, chains_yaml] ->
        # Remove leading --- from frontmatter
        frontmatter = String.replace_prefix(String.trim(frontmatter_with_marker), "---", "")

        with {:ok, meta} <- YamlElixir.read_from_string(frontmatter),
             {:ok, body} <- YamlElixir.read_from_string(chains_yaml),
             :ok <- FileSchema.validate_metadata!(meta),
             :ok <- warn_left_out(body, meta["slug"], warn?),
             chains_data = ProviderLine.expand(body, meta["slug"]),
             :ok <- FileSchema.validate_body!(chains_data),
             {:ok, chains} <- parse_chains_data(chains_data, meta["slug"]) do
          chains = mark_sleeping(chains, ProviderLine.sleeping_chains(body, meta["slug"]))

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

  defp parse_legacy_format(content, warn?) do
    # Legacy format: just chains (from chains.yml migration)
    with {:ok, yaml_data} <- YamlElixir.read_from_string(content),
         slug = legacy_slug(yaml_data),
         :ok <- warn_left_out(yaml_data, slug, warn?),
         sleeping = ProviderLine.sleeping_chains(yaml_data, slug),
         yaml_data = ProviderLine.expand(yaml_data, slug),
         :ok <- FileSchema.validate_legacy!(yaml_data),
         {:ok, chains} <- parse_chains_data(yaml_data, slug) do
      chains = mark_sleeping(chains, sleeping)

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

  defp mark_sleeping(chains, []), do: chains

  defp mark_sleeping(chains, names) do
    Lasso.Providers.ChainSleep.enable()
    Map.new(chains, fn {name, chain} -> {name, %{chain | sleeps: name in names}} end)
  end

  defp warn_left_out(_body, _slug, false), do: :ok

  defp warn_left_out(body, slug, true) do
    if warning = ProviderLine.left_out_warning(body, slug), do: Logger.warning(warning)
    body |> ProviderLine.chain_id_warnings(slug) |> Enum.each(&Logger.warning/1)
    :ok
  end

  defp legacy_slug(%{"slug" => slug}) when is_binary(slug), do: slug
  defp legacy_slug(_yaml_data), do: "public"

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
    providers =
      Enum.map(chain_data["providers"] || [], &parse_provider(&1, chain_data["selection"]))

    %ChainConfig{
      chain_id: chain_data["chain_id"],
      name: chain_data["name"] || chain_name,
      display_name: chain_data["name"] || chain_name,
      url_aliases: parse_url_aliases(chain_name, chain_data),
      block_time_ms: chain_data["block_time_ms"],
      head_policy: Map.get(chain_data, "head_policy", "off"),
      verify_logs: Map.get(chain_data, "verify_logs", "off"),
      providers: providers,
      routing: parse_routing!(chain_name, chain_data, providers),
      monitoring:
        Document.monitoring(chain_data["monitoring"] || %{}, chain_data["block_time_ms"]),
      websocket: Document.websocket(chain_data["websocket"], chain_data),
      topology: parse_topology(chain_data["ui-topology"])
    }
  end

  defp parse_routing!(chain_name, chain_data, providers) do
    case ChainConfig.Routing.from_chain(chain_data, providers) do
      {:ok, routing} ->
        routing

      {:error, path, reason} ->
        throw({:invalid_profile_config, "chains.#{chain_name}.#{path}", reason})
    end
  end

  @doc false
  @spec parse_provider(map(), map() | nil) :: ChainConfig.Provider.t()
  def parse_provider(provider_data, selection \\ nil) do
    provider_data = Lasso.Config.HistoryCompatibility.provider(provider_data, selection)

    provider_data
    |> Map.update("url", nil, &ChainConfig.substitute_env_vars/1)
    |> Map.update("ws_url", nil, &ChainConfig.substitute_env_vars/1)
    |> Map.update("api_key", nil, &ChainConfig.substitute_env_vars/1)
    |> Map.update("headers", nil, &substitute_headers/1)
    |> Map.update("auth_headers", nil, &substitute_headers/1)
    |> Document.provider()
  end

  defp substitute_headers(nil), do: nil

  defp substitute_headers(headers) do
    Map.new(headers, fn {key, value} -> {key, ChainConfig.substitute_env_vars(value)} end)
  end

  defp parse_url_aliases(chain_name, chain_data) do
    configured = chain_data["url_aliases"] || chain_data["aliases"] || []
    Enum.uniq([chain_name | List.wrap(configured)])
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
