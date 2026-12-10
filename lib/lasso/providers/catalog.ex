defmodule Lasso.Providers.Catalog do
  @moduledoc """
  Provider instance catalog that maps profiles to shared upstream instances.

  Publishes the immutable fleet from ConfigStore in an ETS table referenced
  via persistent_term for atomic swap.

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

  alias Lasso.Config.ConfigStore
  alias Lasso.Fleet
  alias Lasso.RPC.{RoutingPlan, TransportRegistry}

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
  @spec build_from_config() :: :ok | {:error, term()}
  def build_from_config do
    Lasso.Providers.Catalog.Owner.rebuild()
  end

  @doc false
  @spec populate(:ets.tid(), non_neg_integer(), Fleet.t()) :: :ok
  def populate(table, generation, fleet) do
    alias Lasso.Core.Transport.UpstreamAdmission

    previous = (snapshot() || %{})[:request_budgets] || %{}

    buckets =
      Map.new(fleet.budgets, fn {identity, config} ->
        bucket =
          case Map.get(previous, identity) do
            %{config: declared} = existing when declared == config -> %{existing | config: config}
            _ -> UpstreamAdmission.new_budget(config, identity)
          end

        {identity, bucket}
      end)

    :ets.insert(table, Enum.map(buckets, fn {id, bucket} -> {{:request_budget, id}, bucket} end))

    :ets.insert(
      table,
      Enum.map(fleet.rows, fn
        {{:instance, _} = key, config} ->
          {key, attach_budget(config, buckets)}

        {{:routing_plan, _, _} = key, plan} ->
          providers = Enum.map(plan.providers, &publish_provider(&1, plan, buckets))

          {key, %{plan | providers: providers, generation: generation}}

        row ->
          row
      end)
    )

    :ok
  end

  defp publish_provider(provider, plan, buckets) do
    config = attach_budget(provider.config, buckets)

    subjects =
      Map.new(provider.transports, fn transport ->
        {transport,
         TransportRegistry.learning_subject_for(plan.profile, plan.chain_id, transport, config)}
      end)

    %{
      provider
      | config: Map.put(config, :learning_subjects, {plan.profile, plan.chain_id, subjects})
    }
  end

  defp attach_budget(config, buckets),
    do:
      config
      |> Map.delete(:request_budget_identity)
      |> Map.put(:request_budget_handle, Map.get(buckets, config.request_budget_identity))

  @doc false
  @spec request_budgets(:ets.tid()) :: map()
  def request_budgets(table) do
    table
    |> :ets.match_object({{:request_budget, :_}, :_})
    |> Map.new(fn {{:request_budget, identity}, bucket} -> {identity, bucket} end)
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
  defdelegate head_scopes_by_instance(plans), to: Lasso.Fleet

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
        transport <- Fleet.available_transports(instance) do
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

  defp get_instance_from_table(table, instance_id) do
    case safe_lookup(table, {:instance, instance_id}) do
      [{_, config}] -> {:ok, config}
      _other -> {:error, :not_found}
    end
  end
end
