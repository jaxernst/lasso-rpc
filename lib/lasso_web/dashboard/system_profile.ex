defmodule LassoWeb.Dashboard.SystemProfile do
  @moduledoc false

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.Catalog

  @spec metadata(String.t() | nil) :: ConfigStore.profile_meta() | nil
  def metadata(profile) do
    case ConfigStore.get_profile(profile) do
      {:ok, %{scope: :system} = meta} -> meta
      _ -> nil
    end
  end

  @spec active?(String.t() | nil) :: boolean()
  def active?(profile), do: metadata(profile) != nil

  # ID-based readers can span several lookups. Discard the result if the
  # publication changed while reading so a retired ID cannot expose a new scope.
  @spec read(String.t() | nil, result, (-> result)) :: result when result: var
  def read(profile, absent, lookup) do
    publication = Catalog.publication()

    if active?(profile) do
      result = lookup.()
      if Catalog.publication() == publication, do: result, else: absent
    else
      absent
    end
  end

  @spec chain(String.t() | nil, pos_integer() | String.t()) ::
          {:ok, Lasso.Config.ChainConfig.t()} | {:error, :not_found}
  def chain(profile, chain_id) do
    read(profile, {:error, :not_found}, fn -> ConfigStore.get_chain(profile, chain_id) end)
  end

  @spec chains(String.t() | nil) :: %{pos_integer() => Lasso.Config.ChainConfig.t()}
  def chains(profile) do
    read(profile, %{}, fn ->
      case ConfigStore.get_profile_chains(profile) do
        {:ok, chains} -> chains
        {:error, :not_found} -> %{}
      end
    end)
  end
end
