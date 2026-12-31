defmodule Lasso.RPC.HedgePolicy do
  @moduledoc """
  Reads the facts behind a hedged read: whether this read may have one and how long it waits, and
  what `LassoCore.Engine.Hedge` needs to know about each route that could take it.
  """

  alias Lasso.BlockSync.Observation
  alias Lasso.Providers.{ChainIdentity, InstanceState}
  alias Lasso.RPC.ProviderKnowledge.Effects
  alias Lasso.RPC.Providers.{AdapterFilter, AdapterHelpers}
  alias Lasso.RPC.{RequestContext, Selection}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.HeadSuitability
  alias LassoCore.{Analysis, Request}
  alias LassoCore.Engine.Hedge

  @empty_when_behind ["eth_getLogs", "eth_getBlockReceipts"]

  @doc "How long this read's first provider gets before a hedge, or `:none` when it takes none."
  def after_us(
        %{
          routing_capture: {:ok, _snapshot, %{hedge_after_ms: wait_ms}},
          opts: %{provider_override: nil, captured_channel: nil, request_origin: origin}
        } = ctx
      )
      when is_integer(wait_ms) do
    safety = RequestContext.execution_safety(ctx)

    hedged? =
      Request.hedge_claim?(origin, safety, Workload.family(ctx.method), false, false, :any)

    if hedged?, do: wait_ms * 1_000, else: :none
  end

  def after_us(_ctx), do: :none

  @doc "The channel that takes the hedge."
  def target(ctx, first, channels) do
    candidates = for channel <- channels, do: {channel, facts(ctx, channel)}
    Hedge.target(candidates, needed_head(ctx, first))
  end

  defp facts(ctx, channel) do
    {circuit, resting} = InstanceState.read_candidate_gate(channel.instance_id, channel.transport)

    %{
      enabled: match?(%{hedge: true}, provider(ctx, channel)),
      circuit: circuit,
      resting: resting,
      serves: serves?(ctx, channel),
      head: head(ctx, channel),
      span: span(ctx.method, channel, ctx.params)
    }
  end

  defp serves?(%{method: method} = ctx, channel) do
    partition = Workload.for_request(ctx.opts.request_origin, method)

    AdapterFilter.method_supported?(channel, method) and
      is_nil(Effects.method_refusal(channel, method, partition)) and
      AdapterFilter.validate_params(channel, method, ctx.params) == :ok and
      ChainIdentity.check(channel.instance_id, channel.transport) == :ok
  end

  # A stale height still counts: the first provider's own goes stale while it hangs.
  defp head(ctx, %{chain_id: chain, instance_id: instance, transport: transport} = channel) do
    with %{head_freshness_ms: %{^transport => freshness}} <- provider(ctx, channel),
         now = System.system_time(:millisecond),
         {_status, %{height: height}} <-
           fresh_or_stale(Observation.read_transport(chain, instance, transport, now, freshness)) do
      height
    else
      _unknown -> nil
    end
  end

  defp fresh_or_stale({:error, {:stale, observation}}), do: {:stale, observation}
  defp fresh_or_stale(result), do: result

  defp provider(ctx, channel) do
    case Selection.provider(ctx.routing_capture, channel.provider_id) do
      {:ok, _snapshot, provider, _config} -> provider
      _missing -> nil
    end
  end

  # A provider that is behind answers these with an empty list, so they need a known height. It
  # answers any other read of a numbered block with an error or a null, which never ends the read.
  # Equal heads say nothing about which block two providers call safe or finalized, nor about a
  # block parameter Lasso can't read, such as null, which a provider may take for the latest.
  defp needed_head(%{method: method, block_facts: facts} = ctx, first) do
    exact? = Analysis.selector_class(method, facts) in [:number, :hash]

    case HeadSuitability.requirement(method, facts, nil) do
      {:request_height, height} when method in @empty_when_behind -> height
      _no_height when method in @empty_when_behind -> :unknown
      {:request_height, _height} -> :any
      :at_head -> head(ctx, first) || :unknown
      nil -> if exact?, do: :any, else: :unknown
    end
  end

  @doc "A logs read's range beside the route's span limit, for `LassoCore.Request`; `:any` otherwise."
  def span("eth_getLogs", target, params) do
    limit =
      case AdapterFilter.logs_span_limit(target) do
        limit when is_integer(limit) -> {:some, limit}
        _unbounded -> :none
      end

    {limit, logs_bound(target, params, "fromBlock"), logs_bound(target, params, "toBlock")}
  end

  def span(_method, _target, _params), do: :any

  # A logs hedge needs a known span and both ends of the range as block numbers within it, so
  # its cost is bounded. `latest` counts only against a qualified head; other tags never do.
  defp logs_bound(target, params, field) do
    head = %{profile: target.profile, chain_id: target.chain_id}

    case List.wrap(params) do
      [%{} = filter] -> block_bound(Map.get(filter, field, "latest"), head)
      _unbounded -> :error
    end
  end

  defp block_bound("latest", head), do: bound(AdapterHelpers.parse_block_number("latest", head))

  defp block_bound("0x" <> _ = bound, head),
    do: bound(AdapterHelpers.parse_block_number(bound, head))

  defp block_bound(_bound, _head), do: :error

  defp bound({:ok, height}), do: {:ok, height}
  defp bound(_unknown), do: :error
end
