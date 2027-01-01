defmodule Lasso.Providers.Catalog do
  @moduledoc "Immutable provider indexes published with the committed fleet."

  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.Fleet
  alias Lasso.Fleet.Tables
  alias Lasso.RPC.{RoutingPlan, TransportRegistry}

  @persistent_term_key :lasso_catalog_active

  @type snapshot :: %{
          required(:publication) => pos_integer(),
          required(:generation) => non_neg_integer(),
          optional(:routing_plans) => %{{String.t(), pos_integer()} => RoutingPlan.t()},
          optional(:head_scopes_by_instance) => %{
            String.t() => [Lasso.Observations.HeadScope.t()]
          },
          optional(:request_aggregates) => map(),
          optional(:request_budgets) => map(),
          optional(:fleet) => Fleet.t(),
          optional(:projection) => Lasso.Fleet.Projection.t(),
          optional(:source_revisions) => map(),
          optional(:system_view) => map()
        }

  @doc """
  Atomically rebuilds the catalog from ConfigStore.

  Builds a fresh read view and swaps the committed snapshot.
  """
  @spec build_from_config() :: :ok | {:error, term()}
  def build_from_config do
    Lasso.Providers.Catalog.Owner.rebuild()
  end

  @doc false
  @spec build_view(non_neg_integer(), Fleet.t()) :: {map(), map(), map()}
  def build_view(generation, fleet) do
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

    scopes = Map.new(fleet.documents, &{&1.profile_id, &1.scope})

    {plans, rows} =
      Enum.reduce(fleet.rows, {%{}, %{}}, fn
        {{:routing_plan, profile, chain}, plan}, {plans, rows} ->
          providers = Enum.map(plan.providers, &publish_provider(&1, plan, buckets))

          {Map.put(plans, {profile, chain}, %{
             plan
             | providers: providers,
               generation: generation,
               scope: Map.fetch!(scopes, profile)
           }), rows}

        {{:instance, id} = key, config}, {plans, rows} ->
          {plans,
           rows
           |> Map.put(key, attach_budget(config, buckets))
           |> Map.put({:configured_values, id}, ConfiguredValues.of(config))
           |> Map.put({:configured_credentials, id}, ConfiguredValues.credentials(config))}

        {key, value}, {plans, rows} ->
          {plans, Map.put(rows, key, value)}
      end)

    {rows, plans, buckets}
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
      | config: %{config | learning_subjects: {plan.profile, plan.chain_id, subjects}}
    }
  end

  defp attach_budget(config, buckets),
    do: %{
      config
      | request_budget_identity: nil,
        request_budget_handle: Map.get(buckets, config.request_budget_identity)
    }

  @doc false
  @spec get_routing_plan(snapshot(), String.t(), pos_integer()) ::
          {:ok, RoutingPlan.t()} | {:error, :not_found}
  def get_routing_plan(%{routing_plans: plans}, profile, chain_id) do
    case Map.fetch(plans, {profile, chain_id}) do
      :error -> {:error, :not_found}
      result -> result
    end
  end

  @doc false
  @spec publication() :: pos_integer() | nil
  def publication, do: (snapshot() || %{})[:publication]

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
  # The commit serializer publishes the config and catalog through this key.
  @spec persistent_term_key() :: atom()
  def persistent_term_key, do: @persistent_term_key

  @doc """
  Gets instance config by instance_id.
  """
  @spec get_instance(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_instance(instance_id) do
    case snapshot() do
      nil -> {:error, :not_found}
      snapshot -> get_instance(snapshot, instance_id)
    end
  end

  @doc false
  @spec get_instance(snapshot(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_instance(%{publication: publication}, instance_id) do
    case Tables.lookup(publication, :catalog, {:instance, instance_id}, nil) do
      nil -> {:error, :not_found}
      instance -> {:ok, instance}
    end
  end

  @doc "The configured values an error reply from the instance carries as `<redacted>`."
  @spec configured_values(String.t()) :: [String.t()]
  def configured_values(instance_id), do: lookup({:configured_values, instance_id}, [])

  @doc "The configured values that the instance's provider entry names as credentials."
  @spec configured_credentials(String.t()) :: [String.t()]
  def configured_credentials(instance_id),
    do: lookup({:configured_credentials, instance_id}, [])

  @doc """
  Gets the list of profiles that reference an instance.
  """
  @spec get_instance_refs(String.t()) :: [String.t()]
  def get_instance_refs(instance_id) do
    lookup({:instance_refs, instance_id}, [])
  end

  @doc false
  @spec get_instance_refs(snapshot(), String.t()) :: [String.t()]
  def get_instance_refs(%{publication: publication}, instance_id) do
    Tables.lookup(publication, :catalog, {:instance_refs, instance_id}, [])
  end

  @doc """
  Returns the committed publication's physical WebSockets and the logical instances
  attached to each, keyed by socket ID. A host reads this to see which routing
  instances share one upstream connection.
  """
  @spec physical_sockets(snapshot() | nil) :: %{String.t() => [String.t()]}
  def physical_sockets(snapshot \\ snapshot())
  def physical_sockets(%{fleet: %Fleet{} = fleet}), do: Fleet.physical_sockets(fleet)
  def physical_sockets(_snapshot), do: %{}

  @doc "Returns the physical socket ID a published instance attaches to, or nil."
  @spec ws_socket_id(String.t()) :: String.t() | nil
  def ws_socket_id(instance_id) do
    case get_instance(instance_id) do
      {:ok, %{ws_socket_id: socket_id}} -> socket_id
      _ -> nil
    end
  end

  @doc false
  @spec get_ws_socket(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_ws_socket(socket_id) do
    case lookup({:ws_socket, socket_id}, nil) do
      nil -> {:error, :not_found}
      socket -> {:ok, socket}
    end
  end

  @doc """
  Gets the provider list for a profile+chain with instance_id cross-references.
  """
  @spec get_profile_providers(String.t(), pos_integer()) :: [map()]
  def get_profile_providers(profile, chain_id) do
    lookup({:profile_providers, profile, chain_id}, [])
  end

  @doc """
  Resolves (profile, chain_id, provider_id) to an instance_id from the committed index.
  """
  @spec lookup_instance_id(String.t(), pos_integer(), String.t()) :: String.t() | nil
  def lookup_instance_id(profile, chain_id, provider_id) do
    lookup({:provider_instance_id, profile, chain_id, provider_id}, nil)
  end

  @doc """
  Lists all unique instance_ids in the catalog.
  """
  @spec list_all_instance_ids() :: [String.t()]
  def list_all_instance_ids do
    Tables.instance_ids(publication())
  end

  @doc """
  Returns all instance_ids for a given chain.
  """
  @spec list_instances_for_chain(pos_integer()) :: [String.t()]
  def list_instances_for_chain(chain_id) do
    lookup({:chain_instances, chain_id}, [])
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
    routing_control_routes(snapshot())
  end

  @doc false
  @spec routing_control_routes(map() | nil) :: [map()]
  def routing_control_routes(nil), do: []

  def routing_control_routes(%{publication: publication}) do
    Tables.lookup(publication, :catalog, :control_routes, [])
  end

  def routing_control_routes(rows) do
    for {{:profile_providers, profile, chain_id}, providers} <- rows,
        provider <- providers,
        transport <-
          Fleet.available_transports(Map.fetch!(rows, {:instance, provider.instance_id})) do
      %{
        profile: profile,
        chain_id: chain_id,
        instance_id: provider.instance_id,
        transport: transport
      }
    end
  end

  @doc false
  @spec snapshot() :: snapshot() | nil
  def snapshot, do: :persistent_term.get(@persistent_term_key, nil)

  @doc false
  @spec active_generation() :: non_neg_integer() | nil
  def active_generation do
    case snapshot() do
      %{generation: generation} -> generation
      nil -> nil
    end
  end

  @doc "Reports whether a routing snapshot has been committed."
  @spec ready?() :: boolean()
  def ready?, do: Tables.published?(publication())

  defp lookup(key, default), do: Tables.lookup(publication(), :catalog, key, default)
end
