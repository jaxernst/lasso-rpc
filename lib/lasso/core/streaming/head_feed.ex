defmodule Lasso.Core.Streaming.HeadFeed do
  @moduledoc """
  Decides whether a `newHeads` feed should move to another provider, and to which.

  Silence alone doesn't show that a provider failed: the chain may have paused. So a feed that
  stops sending, or whose heads fall behind the chain's `Lasso.BlockSync.Round`, is compared
  with the blocks the other providers report at that moment.

  Each socket's `InstanceSubscriptionManager` marks it when its feed goes quiet and clears the
  mark when a head arrives. A recently quiet provider is chosen after the others, because it
  can answer requests correctly while its feed is still silent.
  """

  alias Lasso.Core.Support.GapFiller
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Channel

  @table :lasso_instance_state
  @quiet_memory_ms 300_000
  @answer_timeout_ms 2_000

  @type answer :: {String.t(), non_neg_integer() | nil}

  @doc "Records that a socket's feed went quiet."
  @spec mark_quiet(String.t()) :: :ok
  def mark_quiet(socket_id) do
    :ets.insert(@table, {{:quiet_feed, socket_id}, System.monotonic_time(:millisecond)})
    :ok
  end

  @doc "Forgets that a socket's feed went quiet."
  @spec clear_quiet(String.t()) :: :ok
  def clear_quiet(socket_id) do
    :ets.delete(@table, {:quiet_feed, socket_id})
    :ok
  end

  @spec recently_quiet?(String.t()) :: boolean()
  def recently_quiet?(socket_id), do: quiet_at(socket_id) != nil

  @doc "Keeps the given order, with recently quiet feeds last and the longest quiet of them first."
  @spec prefer_live([Channel.t()]) :: [Channel.t()]
  def prefer_live(channels) do
    Enum.sort_by(channels, fn channel ->
      case quiet_at(Catalog.ws_socket_id(channel.instance_id)) do
        nil -> {0, 0}
        at -> {1, at}
      end
    end)
  end

  defp quiet_at(socket_id) do
    case :ets.lookup(@table, {:quiet_feed, socket_id}) do
      [{_key, at}] -> if System.monotonic_time(:millisecond) - at < @quiet_memory_ms, do: at
      [] -> nil
    end
  end

  @doc "Asks each channel's provider for its latest block, in parallel, keeping their order."
  @spec latest_blocks([Channel.t()], GapFiller.Plan.requester()) :: [answer()]
  def latest_blocks(channels, requester) do
    channels
    |> Task.async_stream(
      fn channel ->
        channel.profile
        |> GapFiller.Plan.new(channel.chain_id, channel, self(), @answer_timeout_ms,
          requester: requester
        )
        |> GapFiller.fetch_head()
      end,
      max_concurrency: max(length(channels), 1),
      timeout: @answer_timeout_ms + 100,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(channels, fn
      {:ok, {:ok, height}}, channel -> {channel.provider_id, height}
      _no_answer, channel -> {channel.provider_id, nil}
    end)
  end

  @doc """
  Chooses the provider that should take over the feed, or `:stay`. `delivered` is the last block
  the feed delivered, and `max_lag` the most blocks a feed may fall behind, or nil when the
  chain's block time is unknown.

  A quiet feed moves to the first provider ahead of it. It stays when providers answer but none
  is ahead, because the chain has paused. When no provider answers, or nothing has been
  delivered to compare with, silence is the only evidence and the feed moves to the next one. A
  feed that still sends heads moves only when an answer confirms how far behind it is.
  """
  @spec choose(:quiet | :behind, [answer()], non_neg_integer() | nil, pos_integer() | nil) ::
          {:move, String.t()} | :stay
  def choose(_trigger, [], _delivered, _max_lag), do: :stay

  def choose(:quiet, answers, delivered, max_lag) do
    case current(answers, max_lag) do
      [] -> move_to_first(answers)
      current when is_nil(delivered) -> move_to_first(current)
      current -> current |> ahead(delivered + 1) |> move_to_first()
    end
  end

  def choose(:behind, _answers, delivered, max_lag) when is_nil(delivered) or is_nil(max_lag),
    do: :stay

  def choose(:behind, answers, delivered, max_lag),
    do: answers |> current(max_lag) |> ahead(delivered + max_lag) |> move_to_first()

  # A provider that is itself too far behind the highest answer can't take over.
  defp current(answers, max_lag) do
    answered = Enum.reject(answers, fn {_provider, height} -> is_nil(height) end)
    highest = answered |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 0 end)
    Enum.filter(answered, fn {_, height} -> is_nil(max_lag) or highest - height < max_lag end)
  end

  defp ahead(answers, height), do: Enum.filter(answers, &(elem(&1, 1) >= height))

  defp move_to_first([{provider, _height} | _rest]), do: {:move, provider}
  defp move_to_first([]), do: :stay
end
