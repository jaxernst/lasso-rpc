defmodule Lasso.Fleet.ConfigView do
  @moduledoc false

  alias Lasso.Config.ProfileMeta
  alias Lasso.Fleet

  @spec build(Fleet.t()) :: map()
  def build(fleet) do
    profiles =
      Enum.flat_map(fleet.documents, &profile_rows(&1, Map.fetch!(fleet.profiles, &1.profile_id)))

    chain_profiles =
      for %{profile_id: profile} <- fleet.documents,
          id <- Map.keys(fleet.profiles[profile]),
          do: {id, profile}

    indices = Enum.group_by(chain_profiles, &elem(&1, 0), &elem(&1, 1))

    Map.new([
      {{:profile_list}, Enum.map(fleet.documents, & &1.profile_id)},
      {{:all_chain_ids}, Map.keys(indices)}
      | profiles ++ Enum.map(indices, fn {chain, ids} -> {{:chain_profiles, chain}, ids} end)
    ])
  end

  defp profile_rows(spec, integer_chains) do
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

    [
      {{:profile, spec.profile_id, :meta}, meta},
      {{:profile, spec.profile_id, :chains}, integer_chains},
      {{:resolve, spec.scope, spec.slug}, spec.profile_id}
      | Enum.map(integer_chains, fn {id, chain} -> {{:profile, spec.profile_id, id}, chain} end)
    ]
  end
end
