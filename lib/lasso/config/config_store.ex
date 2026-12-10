defmodule Lasso.Config.ConfigStore do
  @moduledoc """
  Reads profile and provider configuration from the committed fleet snapshot.

  Compatibility write functions delegate to the built-in fleet source.
  """

  alias Lasso.Config.{ChainAlias, ChainConfig, ProfileMeta}
  alias Lasso.Config.ChainConfig.Provider
  alias Lasso.Fleet
  alias Lasso.Fleet.Source
  alias Lasso.Fleet.Source.Core

  @persistent_term_key :lasso_catalog_active
  @default_profile Lasso.Config.ProfileValidator.default_profile()
  @resolve_or_load_timeout_ms 5_000

  ## Types

  @type profile_id :: String.t()
  @type scope :: :system
  @type profile_meta :: ProfileMeta.t()

  @doc false
  @spec published_table() :: :ets.tid() | nil
  def published_table do
    case :persistent_term.get(@persistent_term_key, nil) do
      %{config_table: table} -> table
      _ -> nil
    end
  end

  defp table, do: published_table()

  ## Public API - Profile Operations

  @doc "Starts the built-in YAML and runtime administration source."
  @spec start_link(keyword()) :: GenServer.on_start()
  defdelegate start_link(opts), to: Core

  @doc false
  defdelegate init(opts), to: Core

  @doc false
  @spec child_spec(keyword() | String.t()) :: Supervisor.child_spec()
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Loads all profiles from the configured backend.

  This should be called AFTER the supervision tree is started to avoid
  circular dependencies. Returns the list of loaded profile_ids.
  """
  @spec load_all_profiles() :: {:ok, [profile_id()]} | {:error, term()}
  def load_all_profiles do
    GenServer.call(__MODULE__, :load_all_profiles, :infinity)
  end

  @doc """
  Lists all loaded profile_ids.

  For file-backed profiles `profile_id == slug`. Use
  `list_profile_summaries/1` for display data.
  """
  @spec list_profiles() :: [profile_id()]
  def list_profiles do
    case safe_lookup({:profile_list}) do
      [{{:profile_list}, profiles}] -> profiles
      _ -> []
    end
  end

  @doc "Returns the generation of the currently published routing configuration."
  @spec route_generation() :: non_neg_integer()
  def route_generation do
    case :persistent_term.get(@persistent_term_key, nil) do
      %{generation: generation} -> generation
      _ -> 0
    end
  end

  @doc "Returns one provider and the generation atomically published with its route data."
  @spec get_provider_with_route_generation(profile_id(), pos_integer(), String.t()) ::
          {:ok, Provider.t(), non_neg_integer()} | {:error, :not_found}
  def get_provider_with_route_generation(profile_id, chain_id, provider_id) do
    rows =
      :ets.select(table(), [
        {{{:profile, profile_id, :chains}, :"$1"}, [], [{{:chains, :"$1"}}]},
        {{{:route_generation}, :"$1"}, [], [{{:generation, :"$1"}}]}
      ])

    with {:chains, chains} <- List.keyfind(rows, :chains, 0),
         {:generation, generation} <- List.keyfind(rows, :generation, 0),
         %{providers: providers} <- Map.get(chains, chain_id),
         %Provider{} = provider <- Enum.find(providers, &(&1.id == provider_id)) do
      {:ok, provider, generation}
    else
      _ -> {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :not_found}
  end

  @doc """
  Resolves `(scope, slug)` to an opaque `profile_id`.

  This is the single resolution boundary: callers that hold a
  user-facing slug pair it with the request's scope here, then thread
  the returned `profile_id` through the rest of the system.
  """
  @spec resolve(scope(), String.t()) :: {:ok, profile_id()} | {:error, :not_found}
  def resolve(:system, slug) when is_binary(slug) do
    case safe_lookup({:resolve, :system, slug}) do
      [{{:resolve, :system, ^slug}, profile_id}] -> {:ok, profile_id}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Resolves a slug for an OSS request. The optional first argument is retained
  as a compatibility façade and is ignored because YAML profiles have one
  system scope.
  """
  @spec resolve_for_request(term(), String.t()) :: {:ok, profile_id()} | {:error, :not_found}
  def resolve_for_request(_context, slug) when is_binary(slug), do: resolve(:system, slug)

  @doc """
  Resolves `(scope, slug)` and loads it from the configured backend on a miss.

  `ConfigStore` is the runtime cache; the configured backend is authoritative
  for profiles that are not yet present in the local ETS table. This helper is
  intentionally scope-based so callers do not need to know how the file
  backend is configured.
  """
  @spec resolve_or_load(scope(), String.t()) ::
          {:ok, profile_id(), profile_meta()}
          | {:error, :not_found | {:load_failed, term()} | {:inject_failed, term()}}
  def resolve_or_load(:system, slug) when is_binary(slug) do
    case resolve_with_meta(:system, slug) do
      {:ok, _profile_id, _meta} = ok ->
        ok

      {:error, :not_found} ->
        timeout =
          Application.get_env(
            :lasso,
            :config_store_resolve_or_load_timeout_ms,
            @resolve_or_load_timeout_ms
          )

        try do
          GenServer.call(__MODULE__, {:resolve_or_load, :system, slug}, timeout)
        catch
          :exit, {:timeout, _} -> {:error, {:load_failed, :timeout}}
          :exit, reason -> {:error, {:load_failed, reason}}
        end
    end
  end

  @doc """
  Gets profile metadata by `profile_id`.
  """
  @spec get_profile(profile_id()) :: {:ok, profile_meta()} | {:error, :not_found}
  def get_profile(profile_id) do
    case safe_lookup({:profile, profile_id, :meta}) do
      [{{:profile, ^profile_id, :meta}, meta}] -> {:ok, meta}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Gets chain configuration for a specific `profile_id` and chain.

  Accepts either a `pos_integer()` chain_id (primary path) or a binary
  identifier (resolved via `lookup_chain_id_in_profile/2` for the
  rehydrate/migration window only).
  """
  @spec get_chain(profile_id(), pos_integer() | String.t()) ::
          {:ok, ChainConfig.t()} | {:error, :not_found}
  def get_chain(profile_id, chain_id)
      when is_binary(profile_id) and is_integer(chain_id) and chain_id > 0 do
    case safe_lookup({:profile, profile_id, :chains}) do
      [{{:profile, ^profile_id, :chains}, chains}] ->
        case Map.get(chains, chain_id) do
          nil -> {:error, :not_found}
          chain_config -> {:ok, chain_config}
        end

      _ ->
        {:error, :not_found}
    end
  end

  def get_chain(profile_id, chain_identifier)
      when is_binary(profile_id) and is_binary(chain_identifier) do
    case lookup_chain_id_in_profile(profile_id, chain_identifier) do
      {:ok, chain_id} -> get_chain(profile_id, chain_id)
      :not_found -> {:error, :not_found}
    end
  end

  @doc """
  Resolves a chain slug or decimal string to a `chain_id` for a profile.

  Parses exact decimal chain IDs before matching aliases from the loaded profile
  configuration. Returns `{:ok, chain_id}` or `:not_found`.
  """
  @spec lookup_chain_id_in_profile(profile_id(), String.t()) ::
          {:ok, pos_integer()} | :not_found
  def lookup_chain_id_in_profile(profile_id, chain_identifier)
      when is_binary(profile_id) and is_binary(chain_identifier) do
    case safe_lookup({:profile, profile_id, :chains}) do
      [{{:profile, ^profile_id, :chains}, chains}] ->
        resolve_chain_identifier(chains, chain_identifier)

      _ ->
        :not_found
    end
  end

  @doc """
  Returns a configured URL alias for a numeric chain ID.

  The public profile is preferred for compatibility with the legacy global
  chain-ID index. Other loaded profiles are consulted when the chain is not in
  public.
  """
  @spec find_chain_name_by_id(integer()) :: {:ok, String.t()} | {:error, :not_found}
  def find_chain_name_by_id(chain_id) when is_integer(chain_id) and chain_id > 0 do
    profiles = list_profiles()

    profiles =
      if "public" in profiles, do: ["public" | List.delete(profiles, "public")], else: profiles

    Enum.find_value(profiles, {:error, :not_found}, fn profile_id ->
      case get_chain(profile_id, chain_id) do
        {:ok, chain_config} ->
          {:ok, ChainAlias.canonical_slug(chain_id, chain_config.url_aliases)}

        {:error, :not_found} ->
          false
      end
    end)
  end

  def find_chain_name_by_id(_chain_id), do: {:error, :not_found}

  @doc """
  Returns true when the profile contains a chain with the given `chain_id`.
  """
  @spec profile_has_chain?(profile_id(), pos_integer()) :: boolean()
  def profile_has_chain?(profile_id, chain_id)
      when is_binary(profile_id) and is_integer(chain_id) and chain_id > 0 do
    case safe_lookup({:profile, profile_id, :chains}) do
      [{{:profile, ^profile_id, :chains}, chains}] -> Map.has_key?(chains, chain_id)
      _ -> false
    end
  end

  defp resolve_chain_identifier(chains, identifier) do
    case Integer.parse(identifier) do
      {id, ""} when is_map_key(chains, id) ->
        {:ok, id}

      _ ->
        case Enum.find(chains, fn {_chain_id, cc} ->
               identifier in Map.get(cc, :url_aliases, [])
             end) do
          {chain_id, _cc} -> {:ok, chain_id}
          nil -> :not_found
        end
    end
  end

  @doc """
  Lists all profile IDs in the file-backed `:system` scope.
  """
  @spec list_profile_ids_for_scope(scope()) :: [profile_id()]
  def list_profile_ids_for_scope(:system) do
    scope = :system

    case table() do
      nil ->
        []

      t ->
        try do
          :ets.match(t, {{:resolve, scope, :"$1"}, :"$2"})
          |> Enum.map(fn [_slug, profile_id] -> profile_id end)
        rescue
          ArgumentError -> []
        end
    end
  end

  @doc """
  Returns display-ready profile summaries for the given scope.

  Each summary carries `profile_id` (machine identity) plus the
  user-facing `slug`, `name`, `logo`, and `unlisted` fields — sufficient
  for dashboards and selectors without forcing them to translate
  `profile_id` back to a slug.
  """
  @spec list_profile_summaries(scope()) :: [
          %{
            profile_id: profile_id(),
            slug: String.t(),
            name: String.t(),
            logo: String.t() | nil,
            unlisted: boolean()
          }
        ]
  def list_profile_summaries(:system) do
    scope = :system

    scope
    |> list_profile_ids_for_scope()
    |> Enum.flat_map(fn profile_id ->
      case get_profile(profile_id) do
        {:ok, meta} ->
          [
            %{
              profile_id: profile_id,
              slug: meta.slug,
              name: meta.name,
              logo: meta.logo,
              unlisted: meta.unlisted
            }
          ]

        {:error, :not_found} ->
          []
      end
    end)
  end

  @doc """
  Lists all chain_ids for a specific `profile_id`.
  """
  @spec list_chains_for_profile(profile_id()) :: [pos_integer()]
  def list_chains_for_profile(profile_id) do
    case safe_lookup({:profile, profile_id, :chains}) do
      [{{:profile, ^profile_id, :chains}, chains}] -> Map.keys(chains)
      _ -> []
    end
  end

  @doc """
  Lists all chain_ids (union across all profiles).
  """
  @spec list_chain_ids() :: [pos_integer()]
  def list_chain_ids do
    case safe_lookup({:all_chain_ids}) do
      [{{:all_chain_ids}, chain_ids}] -> chain_ids
      _ -> []
    end
  end

  @doc "Compatibility alias for callers that predate integer chain runtime keys."
  @spec list_chains() :: [pos_integer()]
  def list_chains, do: list_chain_ids()

  @doc """
  Lists profile_ids that contain a specific chain.
  """
  @spec list_profiles_for_chain(pos_integer()) :: [profile_id()]
  def list_profiles_for_chain(chain_id) when is_integer(chain_id) and chain_id > 0 do
    case safe_lookup({:chain_profiles, chain_id}) do
      [{{:chain_profiles, ^chain_id}, profiles}] -> profiles
      _ -> []
    end
  end

  @doc """
  Gets all chains for a `profile_id` as a map keyed by `chain_id`.
  """
  @spec get_profile_chains(profile_id()) ::
          {:ok, %{pos_integer() => ChainConfig.t()}} | {:error, :not_found}
  def get_profile_chains(profile_id) do
    case safe_lookup({:profile, profile_id, :chains}) do
      [{{:profile, ^profile_id, :chains}, chains}] -> {:ok, chains}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Gets all chains for the default profile as a map keyed by `chain_id`.

  Used for cross-profile operations like chain ID lookups.
  """
  @spec get_all_chains() :: %{pos_integer() => ChainConfig.t()}
  def get_all_chains do
    case get_profile_chains(@default_profile) do
      {:ok, chains} -> chains
      {:error, :not_found} -> %{}
    end
  end

  @doc """
  Gets provider configuration for a specific `profile_id`, chain, and provider.
  """
  @spec get_provider(profile_id(), pos_integer(), String.t()) ::
          {:ok, Provider.t()} | {:error, :not_found}
  def get_provider(profile_id, chain_id, provider_id)
      when is_binary(profile_id) and is_integer(chain_id) and is_binary(provider_id) do
    with {:ok, chain_config} <- get_chain(profile_id, chain_id) do
      case Enum.find(chain_config.providers, &(&1.id == provider_id)) do
        nil -> {:error, :not_found}
        provider -> {:ok, provider}
      end
    end
  end

  @doc """
  Gets all providers for a specific `profile_id` and chain.
  """
  @spec get_providers(profile_id(), pos_integer()) :: {:ok, [Provider.t()]} | {:error, :not_found}
  def get_providers(profile_id, chain_id)
      when is_binary(profile_id) and is_integer(chain_id) do
    case get_chain(profile_id, chain_id) do
      {:ok, chain_config} -> {:ok, chain_config.providers}
      error -> error
    end
  end

  def get_providers(profile_id, chain_identifier)
      when is_binary(profile_id) and is_binary(chain_identifier) do
    case lookup_chain_id_in_profile(profile_id, chain_identifier) do
      {:ok, chain_id} -> get_providers(profile_id, chain_id)
      :not_found -> {:error, :not_found}
    end
  end

  @doc """
  Gets all provider IDs for a `profile_id` and chain.
  """
  @spec get_provider_ids(profile_id(), pos_integer()) :: [String.t()]
  def get_provider_ids(profile_id, chain_id) when is_integer(chain_id) do
    case get_chain(profile_id, chain_id) do
      {:ok, chain_config} -> Enum.map(chain_config.providers, & &1.id)
      {:error, :not_found} -> []
    end
  end

  @doc """
  Registers a provider configuration in-memory for a `profile_id` (runtime only).
  """
  @spec register_provider_runtime(profile_id(), pos_integer(), map()) :: :ok | {:error, term()}
  def register_provider_runtime(profile_id, chain_id, provider_attrs)
      when is_binary(profile_id) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(
      __MODULE__,
      {:register_provider_runtime, profile_id, chain_id, provider_attrs},
      :infinity
    )
  end

  def register_provider_runtime(profile_id, legacy_alias, provider_attrs)
      when is_binary(profile_id) and is_binary(legacy_alias) do
    case lookup_chain_id_in_profile(profile_id, legacy_alias) do
      {:ok, chain_id} -> register_provider_runtime(profile_id, chain_id, provider_attrs)
      :not_found -> {:error, :chain_not_found}
    end
  end

  @doc "Publishes a validated replacement only if the provider still matches the expected row."
  @spec update_provider_runtime(
          profile_id(),
          pos_integer(),
          String.t(),
          Provider.t(),
          Provider.t()
        ) ::
          :ok | {:error, term()}
  def update_provider_runtime(profile, chain, id, expected, provider) do
    GenServer.call(
      __MODULE__,
      {:update_provider_runtime, profile, chain, id, expected, provider},
      :infinity
    )
  end

  @doc "Unregisters a provider from in-memory configuration (runtime only)."
  @spec unregister_provider_runtime(profile_id(), pos_integer(), String.t()) ::
          :ok | {:error, term()}
  def unregister_provider_runtime(profile_id, chain_id, provider_id)
      when is_binary(profile_id) and is_integer(chain_id) and is_binary(provider_id) do
    GenServer.call(
      __MODULE__,
      {:unregister_provider_runtime, profile_id, chain_id, provider_id},
      :infinity
    )
  end

  def unregister_provider_runtime(profile_id, legacy_alias, provider_id)
      when is_binary(profile_id) and is_binary(legacy_alias) and is_binary(provider_id) do
    case lookup_chain_id_in_profile(profile_id, legacy_alias) do
      {:ok, chain_id} -> unregister_provider_runtime(profile_id, chain_id, provider_id)
      :not_found -> {:error, :chain_not_found}
    end
  end

  @doc """
  Reloads configuration from the configured backend.
  """
  @spec reload() :: :ok | {:error, term()}
  def reload do
    GenServer.call(__MODULE__, :reload, :infinity)
  end

  @doc "Warms profiles in one validated publication and repairs scoped runtime dependencies."
  @spec ensure_profiles([map()]) :: :ok | {:error, term()}
  def ensure_profiles(specs) when is_list(specs),
    do: GenServer.call(__MODULE__, {:ensure_profiles, specs}, :infinity)

  @doc "Checks exact published profile content without changing runtime state."
  @spec profile_content_published?(map()) :: boolean()
  def profile_content_published?(spec) do
    meta = %ProfileMeta{
      profile_id: spec.profile_id,
      scope: spec.scope,
      slug: spec.slug,
      name: spec.name,
      logo: Map.get(spec, :logo),
      rps_limit: spec.rps_limit,
      burst_limit: spec.burst_limit,
      unlisted: Map.get(spec, :unlisted, false)
    }

    integer_chains = Map.new(spec.chains, fn {_alias, chain} -> {chain.chain_id, chain} end)

    safe_lookup({:profile, spec.profile_id, :meta}) == [
      {{:profile, spec.profile_id, :meta}, meta}
    ] and
      safe_lookup({:profile, spec.profile_id, :chains}) == [
        {{:profile, spec.profile_id, :chains}, integer_chains}
      ] and
      safe_lookup({:resolve, spec.scope, spec.slug}) == [
        {{:resolve, spec.scope, spec.slug}, spec.profile_id}
      ]
  rescue
    _ -> false
  end

  @doc """
  Injects a single profile into ConfigStore with full infrastructure setup.

  Writes to ETS, rebuilds Catalog, starts InstanceSupervisors and
  ProbeCoordinators for the new profile. Used for immediate activation
  after a runtime configuration update.
  """
  @spec inject_profile(map()) :: :ok | {:error, term()}
  def inject_profile(profile_spec) do
    GenServer.call(__MODULE__, {:inject_profile, profile_spec}, :infinity)
  end

  @doc """
  Updates an existing profile through a validated config/catalog publication.

  Overwrites profile data, rebuilds indices for changed chains, and
  reconciles shared infrastructure (Catalog, InstanceSupervisors,
  ProbeCoordinators, BlockSync workers).
  """
  @spec update_profile(map()) :: :ok | {:error, term()}
  def update_profile(profile_spec) do
    GenServer.call(__MODULE__, {:update_profile, profile_spec}, :infinity)
  end

  @doc "Withdraws a profile by ID through the built-in fleet source."
  @spec remove_profile(profile_id()) :: :ok | {:error, term()}
  def remove_profile(profile_id) when is_binary(profile_id) do
    GenServer.call(__MODULE__, {:remove_profile, profile_id}, :infinity)
  end

  @doc """
  Gets the current configuration status.
  """
  @spec status() :: map()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  @doc "Validate loaded profile specs before an operator applies them to the active store."
  @spec validate_profile_specs([map()]) :: :ok | {:error, term()}
  def validate_profile_specs(profile_specs) do
    with {:ok, _fleet} <- Source.build(profile_specs), do: :ok
  end

  @doc false
  @spec published_fleet() :: Fleet.t() | nil
  def published_fleet do
    case safe_lookup({:fleet}) do
      [{_, fleet}] -> fleet
      [] -> nil
    end
  end

  defp safe_lookup(key) do
    :ets.lookup(table(), key)
  rescue
    ArgumentError -> []
  end

  defp resolve_with_meta(scope, slug) do
    with {:ok, profile_id} <- resolve(scope, slug),
         {:ok, meta} <- get_profile(profile_id) do
      {:ok, profile_id, meta}
    end
  end
end
