defmodule Lasso.Fleet.ConfigView do
  @moduledoc false

  alias Lasso.Config.ProfileMeta

  @spec populate(:ets.tid(), Lasso.Fleet.t(), non_neg_integer()) :: :ok
  def populate(table, fleet, generation) do
    Enum.each(fleet.documents, fn spec ->
      store_profile(spec, Map.fetch!(fleet.profiles, spec.profile_id), table)
    end)

    :ets.insert(table, [{{:route_generation}, generation}, {{:fleet}, fleet}])
    build_indices(fleet.documents, table)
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

    # The three rows for one profile are inserted as a single :ets.insert/2
    # call with a list — :ets.insert/2 is atomic on a :set table, so a
    # concurrent reader cannot observe meta+chains without the resolution
    # index entry (the partial-snapshot case the redesign forbids).
    # Resolution index lives in the same table as the profile data so an
    # atomic-swap reload (populate_ets) never exposes one without the other.
    :ets.insert(t, [
      {{:profile, spec.profile_id, :meta}, meta},
      {{:profile, spec.profile_id, :chains}, integer_chains},
      {{:resolve, spec.scope, spec.slug}, spec.profile_id}
    ])
  end

  defp build_indices(profile_specs, t) do
    profile_ids = Enum.map(profile_specs, & &1.profile_id)
    :ets.insert(t, {{:profile_list}, profile_ids})

    # Chains are already integer-keyed after store_profile converts them.
    # Read back the integer-keyed chains from ETS to build the indices.
    chain_profiles_map =
      profile_ids
      |> Enum.flat_map(fn profile_id ->
        case :ets.lookup(t, {:profile, profile_id, :chains}) do
          [{{:profile, ^profile_id, :chains}, chains}] ->
            Enum.map(Map.keys(chains), fn chain_id -> {chain_id, profile_id} end)

          _ ->
            []
        end
      end)
      |> Enum.group_by(fn {chain_id, _} -> chain_id end, fn {_, pid} -> pid end)

    all_chain_ids = Map.keys(chain_profiles_map)
    :ets.insert(t, {{:all_chain_ids}, all_chain_ids})

    Enum.each(chain_profiles_map, fn {chain_id, pids} ->
      :ets.insert(t, {{:chain_profiles, chain_id}, pids})
    end)
  end
end
