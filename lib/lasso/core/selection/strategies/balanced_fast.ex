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

    {unreliable, reliable} =
      Enum.split_with(channels, &match?(%{state: :unreliable}, summary(summaries, &1)))

    ordered(reliable, summaries, beta) ++ ordered(unreliable, summaries, beta)
  end

  @impl true
  def hedge_target([first | rest], %{routing_summaries: summaries}) when is_map(summaries) do
    if measured?(summary(summaries, first)) do
      case Enum.filter(rest, &(summary(summaries, &1) |> stale_reliable?())) do
        [] -> nil
        stale -> Enum.random(stale)
      end
    end
  end

  def hedge_target(_ranked, _ctx), do: nil

  defp ordered(channels, summaries, beta) do
    {measured, stale} = Enum.split_with(channels, &measured?(summary(summaries, &1)))
    latencies = Enum.map(measured, &summary(summaries, &1).mean_latency_ms)

    measured
    |> Enum.zip(relative_weights(latencies, beta))
    |> weighted_permutation()
    |> Enum.concat(Enum.shuffle(stale))
  end

  # Stale evidence no longer measures the route. As in qualification, a zero mean is not a usable
  # latency measurement.
  defp measured?(%{state: :stale}), do: false
  defp measured?(%{mean_latency_ms: mean}) when is_number(mean), do: mean > 0
  defp measured?(_summary), do: false

  defp stale_reliable?(%{state: :unreliable}), do: false
  defp stale_reliable?(summary), do: not measured?(summary)

  defp summary(summaries, channel), do: RoutingEvidence.summary_for_channel(summaries, channel)

  @doc "Converts latency samples into bounded relative selection weights."
  @spec relative_weights([number()], number()) :: [float()]
  def relative_weights(latencies, beta \\ @default_beta)

  def relative_weights([], _beta), do: []

  def relative_weights(latencies, beta)
      when is_list(latencies) and is_number(beta) and beta > 0 do
    best = Enum.min(latencies)

    Enum.map(latencies, fn latency ->
      :math.pow(best / latency, beta)
    end)
  end

  @doc "Returns a weighted permutation using the supplied uniform sampler."
  @spec weighted_permutation([{term(), number()}], (-> float())) :: [term()]
  def weighted_permutation(weighted_items, uniform_fn \\ &:rand.uniform/0) do
    weighted_items
    |> Enum.map(fn {item, weight} when is_number(weight) and weight > 0 ->
      uniform = uniform_fn.() |> max(:math.pow(2.0, -53)) |> min(1.0)
      {item, -:math.log(uniform) / weight}
    end)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end
end
