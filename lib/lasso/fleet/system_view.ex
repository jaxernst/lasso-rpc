defmodule Lasso.Fleet.SystemView do
  @moduledoc false

  alias Lasso.Providers.Catalog

  @spec build(map(), map(), map(), non_neg_integer()) :: map()
  def build(config, catalog, plans, generation) do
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

        heads =
          Map.new(chains, fn {chain_id, _} ->
            {chain_id, Map.fetch!(plans, {id, chain_id}).head_scope}
          end)

        {id,
         %{meta: meta, chains: chains, providers: providers, heads: heads, generation: generation}}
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

  @spec entry(map(), String.t() | nil) :: map()
  def entry(view, id), do: view[id] || %{meta: nil, chains: %{}, providers: %{}, heads: %{}}

  @spec chain(map(), pos_integer() | String.t()) :: Lasso.Config.ChainConfig.t() | nil
  def chain(%{chains: chains}, chain) do
    case Lasso.Config.ConfigStore.resolve_chain_identifier(chains, chain) do
      {:ok, id} -> chains[id]
      :not_found -> nil
    end
  end

  @spec head_snapshot(map(), pos_integer()) :: Lasso.Observations.HeadSnapshot.t() | nil
  def head_snapshot(entry, chain_id) do
    with %{heads: %{^chain_id => scope}, generation: generation} <- entry,
         {:ok, snapshot} <-
           Lasso.BlockSync.Registry.get_head_snapshot(
             scope,
             generation,
             System.system_time(:millisecond)
           ) do
      snapshot
    else
      _ -> nil
    end
  end
end
