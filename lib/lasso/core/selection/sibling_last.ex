defmodule Lasso.RPC.Selection.SiblingLast do
  @moduledoc false
  alias Lasso.Core.Support.ClaimAudit
  alias Lasso.RPC.AttemptTerminal
  alias LassoCore.Rank

  @spec mark(map(), map(), map(), keyword()) :: map()
  def mark(
        ctx,
        %{fact: %AttemptTerminal.Response{kind: :application_error}} = outcome,
        channel,
        evidence
      ) do
    if capability_refusal?(outcome) or
         Keyword.get(evidence, :constraint_kind) in [:archival, :capability_refusal] do
      case ClaimAudit.vendor_group(channel) do
        nil ->
          ctx

        group ->
          Lasso.RPC.RequestContext.update_request(
            ctx,
            &%{&1 | refused_vendor_groups: Enum.uniq([group | &1.refused_vendor_groups])}
          )
      end
    else
      ctx
    end
  end

  def mark(ctx, _outcome, _channel, _evidence), do: ctx

  @doc "Promotes one recognised independent route, retaining unknown positions and sibling order."
  @spec order([term()], [atom()], (term() -> map()), (term() -> term())) :: [term()]
  def order(items, groups, channel, band) do
    items
    |> Enum.map(fn item ->
      case ClaimAudit.vendor_group(channel.(item)) do
        nil -> {item, :unknown}
        group -> {item, group, band.(item)}
      end
    end)
    |> Rank.sibling_last(groups)
  end

  defp capability_refusal?(%{result: {:error, %{category: category}, _}})
       when category in [:method_not_found, :capability_violation],
       do: true

  defp capability_refusal?(_), do: false
end
