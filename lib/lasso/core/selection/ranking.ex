defmodule Lasso.RPC.Selection.Ranking do
  @moduledoc false

  alias Lasso.RPC.RoutingPlan
  alias LassoCore.Rank

  # The strategy ranks the original routes. Resolve physical aliases before applying the
  # configured route's provider order. Knowledge then orders within that preferred list.
  def prepare(plan, rank, aliases, knowledge) do
    {ranked, hedge} = rank.()
    hedge = hedge && resolve(aliases, hedge)
    descriptors = if aliases, do: Enum.map(ranked, &resolve(aliases, &1)), else: ranked
    preferred = RoutingPlan.route_first(plan, descriptors, &provider_id/1)
    {preferred, knowledge.(preferred, &Rank.precedence/1), hedge}
  end

  defp resolve(nil, item), do: item
  defp resolve(aliases, item), do: Map.fetch!(aliases, physical_route(item))

  defp physical_route({_, transport, instance}), do: {instance, transport}
  defp physical_route(%{instance_id: instance, transport: transport}), do: {instance, transport}

  defp provider_id({:ranked, provider, _}), do: provider.id
  defp provider_id({provider, _}), do: provider.id
  defp provider_id({provider_id, _, _}), do: provider_id
end
