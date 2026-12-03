defmodule Lasso.RPC.Strategies.BalancedFast do
  @moduledoc """
  Orders reliable upstreams by a weighted random permutation, spreading load while favoring the
  quickest providers. Upstreams with recent failure evidence follow, ordered the same way.

  Weights are dimensionless ratios of each upstream's mean latency, from client samples, else the
  same family's system evidence, raised to an exponent. The mean counts successes and timeouts at
  the time they took, so an upstream that answers quickly but sometimes hangs until the attempt
  times out ranks behind a slower one that always answers. Fast errors and rate limits leave it
  alone. This strategy uses 3.0 (`:balanced_fast_beta`); `Fastest` ranks through `rank/6` at a
  sharper exponent. Exponential-race keys produce a correct weighted permutation without a
  weight floor or hidden success-rate multiplier.

  An upstream is stale when it has no current latency evidence: none yet, or only expired
  evidence. Stale upstreams follow the measured ones in their group in random order, and client
  reads do not measure them while a measured upstream answers. `hedge_target/2` offers one
  stale reliable upstream to `Lasso.RPC.StaleHedge`, which measures it with a system read beside
  the client's, so a route whose evidence expired can earn traffic back. An upstream with
  current failure evidence is never offered.
  """

  @behaviour Lasso.RPC.Strategy

  alias Lasso.RPC.{RoutingEvidence, StrategyContext}
  alias LassoCore.Rank

  @default_beta 3.0

  @impl true
  def prepare_context(_profile, chain_id, _method, timeout) do
    StrategyContext.new(chain_id, timeout)
  end

  @impl true
  def rank_channels(channels, _method, ctx, profile, chain_id) do
    beta = Application.get_env(:lasso, :balanced_fast_beta, @default_beta)
    rank(channels, ctx, profile, chain_id, :balanced_fast, beta)
  end

  @doc """
  Ranks channels by the weighted latency permutation at exponent `beta`, reporting an
  availability degradation under `strategy` when no channel is qualified.
  """
  @spec rank([map()], StrategyContext.t(), binary(), pos_integer(), atom(), number()) :: [map()]
  def rank(channels, ctx, profile, chain_id, strategy, beta) do
    summaries =
      ctx.routing_summaries ||
        RoutingEvidence.batch_get_summaries(profile, channels, chain_id, ctx.workload_key)

    if not Enum.any?(channels, &RoutingEvidence.qualified?(summary(summaries, &1))) do
      RoutingEvidence.emit_availability_degradation(
        profile,
        strategy,
        chain_id,
        ctx.workload_key,
        length(channels)
      )
    end

    channels
    |> Enum.map(&evidence(summaries, &1))
    |> Rank.by_latency(beta, uniforms(length(channels)))
  end

  @impl true
  def hedge_target([_first | _rest] = ranked, %{routing_summaries: summaries})
      when is_map(summaries) do
    case ranked |> Enum.map(&evidence(summaries, &1)) |> Rank.hedge_pool() do
      [] -> nil
      stale -> Enum.random(stale)
    end
  end

  def hedge_target(_ranked, _ctx), do: nil

  defp evidence(summaries, channel) do
    summary = RoutingEvidence.summary_for_channel(summaries, channel)
    {channel, reliability(summary), latency(summary)}
  end

  defp reliability(%{state: :unreliable}), do: :unreliable
  defp reliability(_summary), do: :reliable

  # Stale evidence no longer measures the route. As in qualification, a zero mean is not a usable
  # latency measurement.
  defp latency(%{state: :stale}), do: :stale

  defp latency(%{mean_latency_ms: mean}) when is_number(mean) and mean > 0,
    do: {:measured, mean}

  defp latency(_summary), do: :stale

  defp summary(summaries, channel), do: RoutingEvidence.summary_for_channel(summaries, channel)

  defp uniforms(count), do: for(_draw <- 1..count//1, do: :rand.uniform())

  @doc "Converts latency samples into bounded relative selection weights."
  @spec relative_weights([number()], number()) :: [float()]
  def relative_weights(latencies, beta \\ @default_beta)

  def relative_weights([], _beta), do: []

  def relative_weights(latencies, beta)
      when is_list(latencies) and is_number(beta) and beta > 0,
      do: Rank.relative_weights(latencies, beta)

  @doc "Returns a weighted permutation using the supplied uniform sampler."
  @spec weighted_permutation([{term(), number()}], (-> float())) :: [term()]
  def weighted_permutation(weighted_items, uniform_fn \\ &:rand.uniform/0) do
    {items, uniforms} =
      weighted_items
      |> Enum.map(fn {_item, weight} = weighted when is_number(weight) and weight > 0 ->
        {weighted, uniform_fn.()}
      end)
      |> Enum.unzip()

    Rank.weighted_permutation(items, uniforms)
  end
end
