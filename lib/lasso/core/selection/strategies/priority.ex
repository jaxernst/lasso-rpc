defmodule Lasso.RPC.Strategies.Priority do
  @moduledoc "Priority-based selection using configured provider priorities."

  @behaviour Lasso.RPC.Strategy

  @impl true
  def prepare_context(_profile, chain_id, _method, timeout) do
    Lasso.RPC.StrategyContext.new(chain_id, timeout)
  end

  @doc """
  Strategy-provided channel ranking: sort by configured provider priority, then transport.
  Lower numeric priority wins; HTTP preferred over WS for equal priority.
  """
  @impl true
  def rank_channels(channels, method, ctx, _profile, _chain_id) do
    priority_by_id = ctx.provider_priorities || %{}

    channels
    |> Enum.map(&{&1, Map.get(priority_by_id, &1.provider_id, 1_000_000), &1.transport})
    |> LassoCore.Rank.by_priority()
    |> Lasso.RPC.ReadStepBack.order(method)
  end
end
