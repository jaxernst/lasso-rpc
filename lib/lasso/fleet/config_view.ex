defmodule Lasso.Fleet.ConfigView do
  @moduledoc false

  alias Lasso.Config.ProfileMeta

  @spec populate(:ets.tid(), Lasso.Fleet.t()) :: :ok
  def populate(table, fleet) do
    for spec <- fleet.documents do
      store_profile(spec, Map.fetch!(fleet.profiles, spec.profile_id), table)
    end

    chain_profiles =
      for %{profile_id: profile} <- fleet.documents,
          id <- Map.keys(fleet.profiles[profile]),
          do: {id, profile}

    indices = Enum.group_by(chain_profiles, &elem(&1, 0), &elem(&1, 1))

    :ets.insert(table, [
      {{:profile_list}, Enum.map(fleet.documents, & &1.profile_id)},
      {{:all_chain_ids}, Map.keys(indices)}
      | Enum.map(indices, fn {chain, profiles} -> {{:chain_profiles, chain}, profiles} end)
    ])

    :ok
  end

  defp store_profile(spec, integer_chains, t) do
    meta = %ProfileMeta{
      profile_id: spec.profile_id,
      scope: spec.scope,
      slug: spec.slug,
      name: spec.name,
      logo: Map.get(spec, :logo),
      rps_limit: Map.get(spec, :rps_limit),
      burst_limit: Map.get(spec, :burst_limit),
      unlisted: Map.get(spec, :unlisted, false)
    }

    :ets.insert(t, [
      {{:profile, spec.profile_id, :meta}, meta},
      {{:profile, spec.profile_id, :chains}, integer_chains},
      {{:resolve, spec.scope, spec.slug}, spec.profile_id}
    ])
  end
end
