defmodule Lasso.Fleet.SystemView do
  @moduledoc false

  alias Lasso.Providers.Catalog

  @spec build(map(), map()) :: map()
  def build(config, catalog) do
    Map.new(
      for {{:profile, id, :meta}, %{scope: :system} = meta} <- config do
        chains = Map.fetch!(config, {:profile, id, :chains})

        providers =
          Map.new(chains, fn {chain_id, _chain} ->
            entries =
              for row <- Map.get(catalog, {:profile_providers, id, chain_id}, []) do
                Map.put(row, :instance, Map.fetch!(catalog, {:instance, row.instance_id}))
              end

            {chain_id, entries}
          end)

        {id, %{meta: meta, chains: chains, providers: providers}}
      end
    )
  end

  @spec current() :: map()
  def current, do: (Catalog.snapshot() || %{})[:system_view] || %{}

  @spec profile_ids(map()) :: [String.t()]
  def profile_ids(view), do: view |> Map.keys() |> Enum.sort()

  @spec resolve_slug(map(), String.t() | nil) :: String.t() | nil
  def resolve_slug(view, slug) do
    Enum.find_value(view, fn {id, %{meta: meta}} -> if meta.slug == slug, do: id end)
  end

  @spec default_profile_id(map()) :: String.t() | nil
  def default_profile_id(view) do
    resolve_slug(view, Lasso.Config.ProfileValidator.default_profile()) ||
      List.first(profile_ids(view))
  end

  @spec metadata(String.t() | nil) :: Lasso.Config.ProfileMeta.t() | nil
  def metadata(profile), do: get_in(current(), [profile, :meta])

  @spec active?(String.t() | nil) :: boolean()
  def active?(profile), do: Map.has_key?(current(), profile)

  @spec chains(String.t() | nil) :: map()
  def chains(profile), do: get_in(current(), [profile, :chains]) || %{}

  @spec chain(String.t() | nil, pos_integer() | String.t()) ::
          {:ok, Lasso.Config.ChainConfig.t()} | {:error, :not_found}
  def chain(profile, chain) do
    chains = chains(profile)

    with {:ok, id} <- Lasso.Config.ConfigStore.resolve_chain_identifier(chains, chain),
         %{} = config <- chains[id] do
      {:ok, config}
    else
      _ -> {:error, :not_found}
    end
  end

  @spec providers(String.t() | nil) :: map()
  def providers(profile), do: get_in(current(), [profile, :providers]) || %{}

  @spec providers(String.t() | nil, pos_integer()) :: [map()]
  def providers(profile, chain_id), do: get_in(current(), [profile, :providers, chain_id]) || []

  @spec head_snapshot(String.t(), pos_integer()) ::
          {:ok, Lasso.Observations.HeadSnapshot.t()} | {:error, :not_found}
  def head_snapshot(profile, chain_id) do
    with %{system_view: view, generation: generation} = snapshot <- Catalog.snapshot(),
         true <- Map.has_key?(view, profile),
         {:ok, plan} <- Catalog.get_routing_plan(snapshot, profile, chain_id) do
      Lasso.BlockSync.Registry.get_head_snapshot(
        plan.head_scope,
        generation,
        System.system_time(:millisecond)
      )
    else
      _ -> {:error, :not_found}
    end
  end
end
