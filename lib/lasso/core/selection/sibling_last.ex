defmodule Lasso.RPC.Selection.SiblingLast do
  @moduledoc false
  alias Lasso.RPC.AttemptTerminal
  alias LassoCore.Rank
  require Lasso.RPC.Selection.ReplayProbe, as: ReplayProbe

  @spec mark(map(), map(), map(), keyword()) :: map()
  def mark(
        ctx,
        %{fact: %AttemptTerminal.Response{kind: :application_error}} = outcome,
        channel,
        evidence
      ) do
    if capability_refusal?(outcome) or
         Keyword.get(evidence, :constraint_kind) in [:archival, :capability_refusal] do
      case vendor_group(channel) do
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
      group =
        ReplayProbe.read {:vendor, ReplayProbe.route(item)} do
          vendor_group(channel.(item))
        end

      case group do
        nil -> {item, :unknown}
        group -> {item, group, band.(item)}
      end
    end)
    |> Rank.sibling_last(groups)
  end

  @doc "The known vendor whose host serves the channel's URL, or nil."
  @spec vendor_group(map()) :: atom() | nil
  def vendor_group(%{template_provider_config: config, transport: transport})
      when is_map(config) do
    url =
      if transport == :ws,
        do: Map.get(config, :ws_url),
        else: Map.get(config, :url) || Map.get(config, :http_url)

    if is_binary(url) and byte_size(url) <= 2_048 do
      host = URI.parse(url).host
      if is_binary(host), do: known_vendor(String.downcase(host))
    end
  end

  def vendor_group(_channel), do: nil

  @vendor_domains [
    {"alchemy.com", :alchemy},
    {"drpc.org", :drpc},
    {"publicnode.com", :publicnode},
    {"blastapi.io", :blast},
    {"ankr.com", :ankr},
    {"1rpc.io", :one_rpc},
    {"infura.io", :infura},
    {"quiknode.pro", :quicknode},
    {"thirdweb.com", :thirdweb},
    {"chainstack.com", :chainstack},
    {"chainstacklabs.com", :chainstack},
    {"blockpi.network", :blockpi}
  ]

  defp known_vendor(host) do
    Enum.find_value(@vendor_domains, fn {suffix, vendor} ->
      if host == suffix or String.ends_with?(host, "." <> suffix), do: vendor
    end)
  end

  defp capability_refusal?(%{result: {:error, %{category: category}, _}})
       when category in [:method_not_found, :capability_violation],
       do: true

  defp capability_refusal?(_), do: false
end
