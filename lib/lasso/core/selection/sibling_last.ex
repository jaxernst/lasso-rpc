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
  def vendor_group(channel), do: channel |> url() |> url_vendor()

  defp url_vendor(url) when is_binary(url) and byte_size(url) <= 2_048 do
    host = URI.parse(url).host
    if is_binary(host), do: known_vendor(String.downcase(host))
  end

  defp url_vendor(_url), do: nil

  @url_names [:url, :http_url, :ws_url, "url", "http_url", "ws_url"]

  @doc """
  A key for who runs an upstream, inferred from a known vendor or else the endpoint's host: its
  last two labels, erring towards "the same". An IP stays whole and a single-label host counts
  with its port. One company can still appear under unrelated domains. The key covers every URL
  the provider is configured with, whichever transport the channel uses: nil without a URL, and
  nil when one of them yields no key or two of them yield different keys.
  """
  @spec operator(map()) :: term()
  def operator(%{template_provider_config: config}) when is_map(config) do
    keys =
      for {_name, url} when url != nil <- Map.take(config, @url_names),
          uniq: true,
          do: url_operator(url)

    case keys do
      [key] -> key
      _none_or_mixed -> nil
    end
  end

  def operator(_channel), do: nil

  defp url_operator(url) do
    case url_vendor(url) do
      nil -> host_operator(url)
      vendor -> {:vendor, vendor}
    end
  end

  defp url(%{template_provider_config: config, transport: transport})
       when is_map(config) do
    if transport == :ws,
      do: Map.get(config, :ws_url),
      else: Map.get(config, :url) || Map.get(config, :http_url)
  end

  defp url(_channel), do: nil

  defp host_operator(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" ->
        host = String.downcase(host)

        cond do
          match?({:ok, _}, :inet.parse_address(String.to_charlist(host))) -> {:host, host}
          not String.contains?(host, ".") -> {:host, host, port}
          true -> {:host, host |> String.split(".") |> Enum.take(-2) |> Enum.join(".")}
        end

      _no_host ->
        nil
    end
  end

  defp host_operator(_url), do: nil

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
