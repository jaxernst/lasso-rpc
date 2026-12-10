defmodule Lasso.Providers.Catalog do
  @moduledoc """
  Provider instance catalog that maps profiles to shared upstream instances.

  Reads all profiles from ConfigStore, computes instance_ids via `InstanceId.derive/3`,
  and populates an ETS table referenced via persistent_term for atomic swap.

  ## ETS Key Structure

      {:instance, instance_id}                                   -> %{chain_id, url, ws_url, canonical_config}
      {:profile_providers, profile, chain_id}                    -> [%{instance_id, provider_id, priority, capabilities, subscribe_new_heads}]

  Capabilities (history, subscribe_new_heads, etc.) are profile-scoped and
  live only on `{:profile_providers, p, chain_id}`. The same upstream URL can be
  classified differently by different profiles, so capabilities must never
  be read from the shared `{:instance, id}` entry.
      {:instance_refs, instance_id}                              -> [profile]
      {:provider_instance_id, profile, chain_id, provider_id}   -> instance_id (reverse index for O(1) lookup)
      {:chain_instances, chain_id}                               -> [instance_id] (all instances for a chain)

  All chain keys use `chain_id :: pos_integer()` (EIP-155 integer). Instance identity
  is derived from the normalized HTTP URL, normalized WS URL, chain_id, and auth scope;
  catalog writes refuse to overwrite an existing instance row with divergent endpoint
  URLs for the same derived ID.

  ## Concurrency

  `build_from_config/0` builds a fresh ETS table and atomically swaps the
  persistent_term snapshot. The snapshot shares immutable routing plans across
  request processes while the table retains live catalog indexes. Concurrent
  readers always see a consistent generation. The old table is deleted after a
  grace period to cover in-flight reads.
  """

  require Logger

  alias Lasso.Config.{ChainConfig, ConfigStore, ObservationConfig}
  alias Lasso.Providers.{HeadEvidence, InstanceId, ProviderHeaders}
  alias Lasso.RPC.{BoundedIdentifier, RoutingPlan, TransportRegistry}

  @persistent_term_key :lasso_catalog_active

  @type snapshot :: %{
          required(:table) => :ets.tid(),
          required(:generation) => non_neg_integer(),
          optional(:routing_plans) => %{{String.t(), pos_integer()} => RoutingPlan.t()},
          optional(:head_scopes_by_instance) => %{
            String.t() => [Lasso.Observations.HeadScope.t()]
          },
          optional(:request_aggregates) => map()
        }

  @doc """
  Atomically rebuilds the catalog from ConfigStore.

  Creates a fresh ETS table, populates it fully, swaps the persistent_term
  reference, and schedules deletion of the old table after a grace period.
  """
  @spec build_from_config() :: :ok
  def build_from_config do
    Lasso.Providers.Catalog.Owner.rebuild()
  end

  @doc """
  Populates a freshly-created ETS table with catalog entries derived
  from current `ConfigStore` state.

  Called by `Lasso.Providers.Catalog.Owner` from inside the owner
  GenServer so the table belongs to a long-lived process. External
  callers should use `build_from_config/0`.
  """
  @spec populate(:ets.tid(), non_neg_integer()) :: :ok
  def populate(new_table, generation) when is_integer(generation) and generation >= 0 do
    populate_profiles(new_table, generation, configured_profiles())
  end

  @doc "Validates candidate profiles without changing the published catalog or control rows."
  @spec validate_profile_batch([map()]) :: :ok | {:error, term()}
  def validate_profile_batch(specs) do
    overrides =
      Map.new(specs, fn spec ->
        {spec.profile_id, Map.new(spec.chains, fn {_alias, chain} -> {chain.chain_id, chain} end)}
      end)

    validate_profiles(Map.merge(configured_profiles(), overrides))
  end

  @doc "Validates a complete candidate catalog without publishing it."
  @spec validate_profiles(map()) :: :ok | {:error, term()}
  def validate_profiles(profiles) do
    candidate = :ets.new(:lasso_catalog_validation, [:private, :set])

    try do
      populate_profiles(
        candidate,
        ConfigStore.route_generation() + 1,
        profiles
      )
    rescue
      error -> {:error, {error.__struct__, Exception.message(error)}}
    catch
      kind, _reason -> {:error, {:catalog_build_failed, kind}}
    after
      :ets.delete(candidate)
    end
  end

  @doc false
  @spec request_budgets(:ets.tid()) :: map()
  def request_budgets(table) do
    table
    |> :ets.match_object({{:request_budget, :_}, :_})
    |> Map.new(fn {{:request_budget, identity}, bucket} -> {identity, bucket} end)
  end

  defp populate_budgets(table, profiles) do
    alias Lasso.Core.Transport.UpstreamAdmission

    budgets =
      for {_profile, chains} <- profiles,
          {chain_id, chain} <- chains,
          provider <- chain.providers,
          config = UpstreamAdmission.normalize_budget(provider.request_budget),
          not is_nil(config),
          reduce: %{} do
        acc ->
          identity = InstanceId.derive(chain_id, provider)

          case Map.fetch(acc, identity) do
            {:ok, declared} when declared == config ->
              acc

            {:ok, _other} ->
              raise ArgumentError, "conflicting request_budget for upstream #{identity}"

            :error ->
              Map.put(acc, identity, config)
          end
      end

    # A bucket survives a rebuild while its budget is numerically unchanged, so republishing a
    # profile, or writing `5` as `5.0`, does not refill a spent quota.
    Enum.each(budgets, fn {identity, config} ->
      bucket =
        case Map.get((snapshot() || %{})[:request_budgets] || %{}, identity) do
          %{config: previous} = existing when previous == config -> %{existing | config: config}
          _ -> UpstreamAdmission.new_budget(config, identity)
        end

      :ets.insert(table, {{:request_budget, identity}, bucket})
    end)
  end

  defp configured_profiles do
    Map.new(ConfigStore.list_profiles(), fn profile ->
      chains =
        case ConfigStore.get_profile_chains(profile) do
          {:ok, chains} -> chains
          _ -> %{}
        end

      {profile, chains}
    end)
  end

  defp populate_profiles(new_table, generation, profiles) do
    populate_budgets(new_table, profiles)

    chain_instances_acc =
      Enum.reduce(profiles, %{}, fn {profile, chains}, acc ->
        Enum.reduce(chains, acc, fn {chain_id, config}, chain_acc ->
          build_chain_entries(new_table, generation, profile, chain_id, config, chain_acc)
        end)
      end)

    Enum.each(chain_instances_acc, fn {chain_id, instance_ids} ->
      :ets.insert(new_table, {{:chain_instances, chain_id}, Enum.uniq(instance_ids)})
    end)

    :ok
  end

  @doc false
  @spec get_routing_plan(snapshot(), String.t(), pos_integer()) ::
          {:ok, RoutingPlan.t()} | {:error, :not_found}
  def get_routing_plan(%{table: table, routing_plans: routing_plans}, profile, chain_id) do
    if table_available?(table),
      do: Map.fetch(routing_plans, {profile, chain_id}),
      else: {:error, :not_found}
  end

  def get_routing_plan(%{table: table}, profile, chain_id) do
    case safe_lookup(table, {:routing_plan, profile, chain_id}) do
      [{_, %RoutingPlan{} = plan}] -> {:ok, plan}
      _other -> {:error, :not_found}
    end
  end

  @doc false
  @spec routing_plans(:ets.tid()) :: %{{String.t(), pos_integer()} => RoutingPlan.t()}
  def routing_plans(table) do
    Map.new(
      :ets.match_object(table, {{:routing_plan, :_, :_}, :_}),
      fn {{:routing_plan, profile, chain_id}, %RoutingPlan{} = plan} ->
        {{profile, chain_id}, plan}
      end
    )
  end

  @doc "Indexes the distinct comparison scopes that observe each physical instance."
  @spec head_scopes_by_instance(%{{String.t(), pos_integer()} => RoutingPlan.t()}) ::
          %{String.t() => [Lasso.Observations.HeadScope.t()]}
  def head_scopes_by_instance(routing_plans) when is_map(routing_plans) do
    routing_plans
    |> Map.values()
    |> Enum.reduce(%{}, fn %RoutingPlan{providers: providers, head_scope: head_scope}, acc ->
      Enum.reduce(providers, acc, fn provider, scopes_by_instance ->
        Map.update(
          scopes_by_instance,
          provider.instance_id,
          %{head_scope.scope_id => head_scope},
          &Map.put(&1, head_scope.scope_id, head_scope)
        )
      end)
    end)
    |> Map.new(fn {instance_id, scopes} ->
      {instance_id, scopes |> Map.values() |> Enum.sort_by(& &1.scope_id)}
    end)
  end

  @doc "Returns the distinct profile head scopes that observe an upstream instance."
  @spec head_scopes_for_instance(snapshot(), String.t()) ::
          [Lasso.Observations.HeadScope.t()]
  def head_scopes_for_instance(%{head_scopes_by_instance: scopes}, instance_id)
      when is_map(scopes) and is_binary(instance_id) do
    Map.get(scopes, instance_id, [])
  end

  def head_scopes_for_instance(%{routing_plans: plans}, instance_id)
      when is_map(plans) and is_binary(instance_id) do
    plans
    |> head_scopes_by_instance()
    |> Map.get(instance_id, [])
  end

  def head_scopes_for_instance(_snapshot, _instance_id), do: []

  @doc false
  # The `:persistent_term` key under which the active catalog ETS table
  # reference is published. Public so `Catalog.Owner` can swap it; not
  # part of the external API.
  @spec persistent_term_key() :: atom()
  def persistent_term_key, do: @persistent_term_key

  @doc """
  Gets instance config by instance_id.
  """
  @spec get_instance(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_instance(instance_id) do
    case safe_lookup({:instance, instance_id}) do
      [{_, config}] -> {:ok, config}
      _ -> {:error, :not_found}
    end
  end

  @doc false
  @spec get_instance(snapshot(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_instance(%{table: table}, instance_id) do
    case safe_lookup(table, {:instance, instance_id}) do
      [{_, config}] -> {:ok, config}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Gets the list of profiles that reference an instance.
  """
  @spec get_instance_refs(String.t()) :: [String.t()]
  def get_instance_refs(instance_id) do
    case safe_lookup({:instance_refs, instance_id}) do
      [{_, refs}] -> refs
      _ -> []
    end
  end

  @doc false
  @spec get_instance_refs(snapshot(), String.t()) :: [String.t()]
  def get_instance_refs(%{table: table}, instance_id) do
    case safe_lookup(table, {:instance_refs, instance_id}) do
      [{_, refs}] -> refs
      _ -> []
    end
  end

  @doc """
  Gets the provider list for a profile+chain with instance_id cross-references.
  """
  @spec get_profile_providers(String.t(), pos_integer()) :: [map()]
  def get_profile_providers(profile, chain_id) do
    case safe_lookup({:profile_providers, profile, chain_id}) do
      [{_, providers}] -> providers
      _ -> []
    end
  end

  @doc false
  @spec get_profile_providers(snapshot(), String.t(), pos_integer()) :: [map()]
  def get_profile_providers(%{table: table}, profile, chain_id) do
    case safe_lookup(table, {:profile_providers, profile, chain_id}) do
      [{_, providers}] -> providers
      _ -> []
    end
  end

  @doc """
  Resolves (profile, chain_id, provider_id) to an instance_id via O(1) ETS lookup.
  """
  @spec lookup_instance_id(String.t(), pos_integer(), String.t()) :: String.t() | nil
  def lookup_instance_id(profile, chain_id, provider_id) do
    case safe_lookup({:provider_instance_id, profile, chain_id, provider_id}) do
      [{_, instance_id}] -> instance_id
      _ -> nil
    end
  end

  @doc """
  Lists all unique instance_ids in the catalog.
  """
  @spec list_all_instance_ids() :: [String.t()]
  def list_all_instance_ids do
    case table() do
      nil -> []
      t -> :ets.match(t, {{:instance, :"$1"}, :_}) |> List.flatten()
    end
  end

  @doc """
  Returns all instance_ids for a given chain.
  """
  @spec list_instances_for_chain(pos_integer()) :: [String.t()]
  def list_instances_for_chain(chain_id) do
    case safe_lookup({:chain_instances, chain_id}) do
      [{_, ids}] -> ids
      _ -> []
    end
  end

  @doc """
  Given (profile, chain_id, instance_id), returns the provider_id for that profile.
  """
  @spec reverse_lookup_provider_id(String.t(), pos_integer(), String.t()) :: String.t() | nil
  def reverse_lookup_provider_id(profile, chain_id, instance_id) do
    profile
    |> get_profile_providers(chain_id)
    |> Enum.find_value(fn
      %{instance_id: ^instance_id, provider_id: pid} -> pid
      _ -> nil
    end)
  end

  @doc """
  Returns the count of unique provider instances.
  """
  @spec instance_count() :: non_neg_integer()
  def instance_count do
    list_all_instance_ids() |> length()
  end

  @doc false
  @spec routing_control_routes() :: [map()]
  def routing_control_routes do
    case table() do
      nil -> []
      table -> routing_control_routes(table)
    end
  end

  @doc false
  @spec routing_control_routes(:ets.tid()) :: [map()]
  def routing_control_routes(table) do
    for {{:profile_providers, profile, chain_id}, providers} <-
          :ets.match_object(table, {{:profile_providers, :_, :_}, :_}),
        provider <- providers,
        {:ok, instance} <- [get_instance_from_table(table, provider.instance_id)],
        transport <- available_transports(instance) do
      %{
        profile: profile,
        chain_id: chain_id,
        instance_id: provider.instance_id,
        transport: transport
      }
    end
  end

  @doc """
  Returns the active ETS table reference.

  Returns nil if no catalog has been built yet (e.g., during early startup).
  """
  @spec table() :: :ets.tid() | nil
  def table do
    case snapshot() do
      %{table: table} -> table
      nil -> nil
    end
  end

  @doc false
  @spec snapshot() :: snapshot() | nil
  def snapshot do
    case :persistent_term.get(@persistent_term_key, nil) do
      %{table: table, generation: generation, routing_plans: routing_plans} = snapshot
      when not is_nil(table) and is_integer(generation) and generation >= 0 and
             is_map(routing_plans) ->
        snapshot

      %{table: table, generation: generation} = snapshot
      when not is_nil(table) and is_integer(generation) and generation >= 0 ->
        snapshot

      {table, generation} when is_integer(generation) and generation >= 0 ->
        %{table: table, generation: generation}

      table when not is_nil(table) ->
        %{table: table, generation: 0}

      nil ->
        nil
    end
  end

  @doc false
  @spec active_generation() :: non_neg_integer() | nil
  def active_generation do
    case snapshot() do
      %{generation: generation} -> generation
      nil -> nil
    end
  end

  @doc "Reports whether the live routing catalog matches the published configuration."
  @spec ready?() :: boolean()
  def ready? do
    case snapshot() do
      %{table: table, generation: generation} = snapshot ->
        generation == ConfigStore.route_generation() and table_available?(table) and
          snapshot() == snapshot and generation == ConfigStore.route_generation()

      nil ->
        false
    end
  end

  # Private

  defp safe_lookup(key) do
    case table() do
      nil -> []
      t -> :ets.lookup(t, key)
    end
  rescue
    ArgumentError -> []
  end

  defp safe_lookup(table, key) do
    :ets.lookup(table, key)
  rescue
    ArgumentError -> []
  end

  defp table_available?(table), do: :ets.info(table, :size) != :undefined

  defp build_chain_entries(
         ets_table,
         generation,
         profile,
         chain_id,
         chain_config,
         chain_instances_acc
       ) do
    provider_entries =
      Enum.map(chain_config.providers, fn provider ->
        subscribe_new_heads =
          ChainConfig.should_subscribe_new_heads?(chain_config, provider)

        instance_id =
          InstanceId.derive(chain_id, provider,
            profile_id: profile,
            sharing_mode: provider.sharing_mode
          )

        insert_instance_config(ets_table, instance_id, profile, chain_id, chain_config, provider)

        update_instance_refs(ets_table, instance_id, profile)

        :ets.insert(
          ets_table,
          {{:provider_instance_id, profile, chain_id, provider.id}, instance_id}
        )

        %{
          instance_id: instance_id,
          provider_id: provider.id,
          name: provider.name,
          priority: provider.priority,
          capabilities: provider.capabilities,
          subscribe_new_heads: subscribe_new_heads,
          observes_heads?:
            ObservationConfig.resolve(chain_config, provider).background_observations
        }
      end)

    :ets.insert(ets_table, {{:profile_providers, profile, chain_id}, provider_entries})

    routing_plan =
      build_routing_plan(
        ets_table,
        generation,
        profile,
        chain_id,
        chain_config,
        provider_entries
      )

    :ets.insert(ets_table, {{:routing_plan, profile, chain_id}, routing_plan})

    instance_ids = Enum.map(provider_entries, & &1.instance_id)
    Map.update(chain_instances_acc, chain_id, instance_ids, &(&1 ++ instance_ids))
  end

  defp build_routing_plan(
         table,
         generation,
         profile,
         chain_id,
         chain_config,
         provider_entries
       ) do
    providers =
      Enum.map(provider_entries, fn provider ->
        {:ok, instance_config} = get_instance_from_table(table, provider.instance_id)

        config =
          Map.merge(instance_config, %{
            id: provider.provider_id,
            priority: provider.priority,
            capabilities: provider.capabilities,
            subscribe_new_heads: provider.subscribe_new_heads,
            name: provider.name || provider.provider_id
          })

        transports = available_transports(config)

        subjects =
          Map.new(transports, fn transport ->
            {transport,
             TransportRegistry.learning_subject_for(profile, chain_id, transport, config)}
          end)

        config = Map.put(config, :learning_subjects, {profile, chain_id, subjects})

        %{
          id: provider.provider_id,
          instance_id: provider.instance_id,
          routing_instance_id: BoundedIdentifier.encode(provider.instance_id),
          config: config,
          priority: provider.priority,
          capabilities: provider.capabilities,
          history_from: Lasso.RPC.HistoryFrom.of_capabilities(provider.capabilities),
          subscribe_new_heads: provider.subscribe_new_heads,
          observes_heads?: provider.observes_heads?,
          head_freshness_ms: route_head_freshness_ms(chain_config),
          transports: transports
        }
      end)

    head_scope =
      Lasso.Observations.HeadScope.new(
        profile,
        chain_id,
        Enum.map(providers, & &1.instance_id),
        for(provider <- providers, provider.observes_heads?, do: provider.instance_id),
        HeadEvidence.policy(chain_config.block_time_ms)
      )

    %RoutingPlan{
      profile: profile,
      chain_id: chain_id,
      generation: generation,
      providers: providers,
      routing: chain_config.routing,
      provider_priorities: Map.new(providers, &{&1.id, &1.priority}),
      head_scope: head_scope
    }
  end

  defp route_head_freshness_ms(chain_config) do
    %{
      http: max(1, chain_config.monitoring.probe_interval_ms * 3),
      ws: max(1, chain_config.websocket.new_heads_timeout_ms)
    }
  end

  defp insert_instance_config(ets_table, instance_id, profile, chain_id, chain_config, provider) do
    identity_config =
      Map.take(provider, [
        :url,
        :ws_url,
        :api_key,
        :credentials,
        :headers,
        :auth_headers,
        :authorization
      ])

    config =
      provider
      |> Map.from_struct()
      |> Map.merge(%{
        chain_id: chain_id,
        block_time_ms: chain_config.block_time_ms,
        headers:
          ProviderHeaders.build(
            Map.take(Map.from_struct(provider), [:headers, :auth_headers, :api_key])
          ),
        mock?: provider.__mock__ == true,
        identity_config: identity_config,
        request_budget_handle:
          case :ets.lookup(ets_table, {:request_budget, InstanceId.derive(chain_id, provider)}) do
            [{_, bucket}] -> bucket
            [] -> nil
          end,
        canonical_config: %{
          id: provider.id,
          name: provider.name,
          url: provider.url,
          ws_url: provider.ws_url
        }
      })

    case :ets.lookup(ets_table, {:instance, instance_id}) do
      [] ->
        :ets.insert(ets_table, {{:instance, instance_id}, config})

      [{_, existing}] ->
        if endpoint_identity_match?(existing, config) do
          :ok
        else
          emit_identity_collision(instance_id, profile, chain_id, provider, existing, config)
        end
    end
  end

  defp endpoint_identity_match?(existing, new) do
    normalize_endpoint_url(existing.url) == normalize_endpoint_url(new.url) and
      normalize_endpoint_url(Map.get(existing, :ws_url)) ==
        normalize_endpoint_url(Map.get(new, :ws_url))
  end

  defp normalize_endpoint_url(url), do: InstanceId.optional_normalize_url(url)

  defp get_instance_from_table(table, instance_id) do
    case safe_lookup(table, {:instance, instance_id}) do
      [{_, config}] -> {:ok, config}
      _other -> {:error, :not_found}
    end
  end

  defp available_transports(instance) do
    []
    |> maybe_add_transport(:http, Map.get(instance, :url))
    |> maybe_add_transport(:ws, Map.get(instance, :ws_url))
  end

  defp maybe_add_transport(transports, transport, url) when is_binary(url),
    do: [transport | transports]

  defp maybe_add_transport(transports, _transport, _url), do: transports

  defp emit_identity_collision(instance_id, profile, chain_id, provider, existing, new) do
    Logger.error("Provider instance identity collision; keeping existing catalog entry",
      instance_id: instance_id,
      profile: profile,
      chain_id: chain_id,
      provider_id: provider.id,
      existing_url: Lasso.URLMask.redact(existing.url),
      existing_ws_url: Lasso.URLMask.redact(Map.get(existing, :ws_url)),
      new_url: Lasso.URLMask.redact(new.url),
      new_ws_url: Lasso.URLMask.redact(Map.get(new, :ws_url))
    )

    :telemetry.execute(
      [:lasso, :provider_catalog, :identity_collision],
      %{count: 1},
      %{
        instance_id: instance_id,
        chain_id: chain_id,
        profile: profile,
        provider_id: provider.id
      }
    )

    :ok
  end

  defp update_instance_refs(ets_table, instance_id, profile) do
    current_refs =
      case :ets.lookup(ets_table, {:instance_refs, instance_id}) do
        [{_, refs}] -> refs
        [] -> []
      end

    unless profile in current_refs do
      :ets.insert(ets_table, {{:instance_refs, instance_id}, [profile | current_refs]})
    end
  end
end
