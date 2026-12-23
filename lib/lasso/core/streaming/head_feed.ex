defmodule Lasso.Core.Streaming.HeadFeed do
  @moduledoc """
  Decides whether a `newHeads` feed should move to another provider, and to which.

  Silence alone doesn't show that a provider failed: the chain may have paused. So a feed that
  stops sending, or whose heads fall behind the chain's `Lasso.BlockSync.Round`, is compared
  with the blocks the other providers report at that moment. A provider that answers ahead still
  has to deliver a head that is ahead before the feed moves to it, since a provider can answer
  requests while its feed is silent, or report a height it doesn't have. The feed keeps its own
  provider throughout, so a check that finds nothing better changes nothing.

  Each socket's `InstanceSubscriptionManager` marks it when its feed goes quiet and clears the
  mark when a head arrives. A recently quiet provider is tried after the others.
  """

  alias Lasso.Config.ConfigStore

  alias Lasso.Core.Streaming.{
    Ingress,
    InstanceSubscriptionManager,
    InstanceSubscriptionRegistry
  }

  alias Lasso.Core.Support.GapFiller
  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.{Catalog, ChainIdentity}
  alias Lasso.RPC.Channel

  @table :lasso_instance_state
  @quiet_memory_ms 300_000
  @answer_timeout_ms 2_000
  @subscribe_timeout_ms 4_000

  @type trigger :: :quiet | :behind

  @typedoc """
  `max_lag` is the most blocks a feed may fall behind, or nil when the chain's block time is
  unknown. `replay` is the most blocks a move can replay.
  """
  @type limits :: %{max_lag: pos_integer() | nil, replay: pos_integer()}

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

  @doc """
  Keeps the given order, with recently quiet feeds after the others, the longest quiet first, and
  providers found on another chain last.
  """
  @spec prefer_live([Channel.t()]) :: [Channel.t()]
  def prefer_live(channels) do
    Enum.sort_by(channels, fn %Channel{instance_id: instance_id} ->
      quiet_at = quiet_at(Catalog.ws_socket_id(instance_id))

      cond do
        ChainIdentity.check(instance_id, :ws) != :ok -> {2, 0}
        quiet_at -> {1, quiet_at}
        true -> {0, 0}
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
  @spec latest_blocks([Channel.t()], GapFiller.Plan.requester()) ::
          [{Channel.t(), non_neg_integer() | nil}]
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
      {:ok, {:ok, height}}, channel -> {channel, height}
      _no_answer, channel -> {channel, nil}
    end)
  end

  @doc """
  The providers worth trying, in order, given the newest head the feed sent.

  When providers answer a quiet feed and none is ahead, there are none, because the chain has
  paused. When nobody answers, or the feed never sent a head to compare with, all are.
  """
  @spec candidates(
          trigger(),
          [{term(), non_neg_integer() | nil}],
          non_neg_integer() | nil,
          limits()
        ) :: [term()]
  def candidates(trigger, answers, last_head, limits) do
    {answered, unanswered} = Enum.split_with(answers, fn {_provider, height} -> height end)

    ahead =
      answered
      |> Enum.filter(fn {_, height} -> ahead?(trigger, height, last_head, limits) end)
      |> Enum.sort_by(fn {_, height} -> beyond_replay?(height, last_head, limits) end)

    unanswered =
      if trigger == :quiet and (is_nil(last_head) or answered == []),
        do: unanswered,
        else: []

    Enum.map(ahead ++ unanswered, &elem(&1, 0))
  end

  @doc """
  Whether a provider at `height` should take over a feed whose newest head is `last_head`.

  Any newer block will do for a quiet feed. Its stream is replayed over HTTP meanwhile, so the
  distance says nothing about how much a move would replay. A feed that still sends heads is
  replaced only by one at least `max_lag` ahead and close enough to replay.
  """
  @spec ahead?(trigger(), non_neg_integer(), non_neg_integer() | nil, limits()) :: boolean()
  def ahead?(:quiet, height, last_head, _limits), do: is_nil(last_head) or height > last_head

  def ahead?(:behind, height, last_head, %{max_lag: max_lag} = limits)
      when is_integer(last_head) and is_integer(max_lag),
      do: height - last_head >= max_lag and not beyond_replay?(height, last_head, limits)

  def ahead?(:behind, _height, _last_head, _limits), do: false

  defp beyond_replay?(height, last_head, %{replay: replay}),
    do: is_integer(last_head) and height - last_head > replay

  @doc """
  Subscribes the calling process to a provider's feed and returns the first head it sends. The
  subscription stays open after the release for the manager's grace period, so a stream that
  moves there next takes it over.
  """
  @spec first_head(Channel.t(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def first_head(
        %Channel{instance_id: instance_id, provider_id: provider_id} = channel,
        timeout_ms
      ) do
    key = {:newHeads}
    member = {self(), key, {channel.profile, channel.chain_id, provider_id, instance_id}}
    :ok = InstanceSubscriptionRegistry.register_consumer(instance_id, key)

    try do
      with {:ok, _status} <-
             InstanceSubscriptionManager.acquire(
               instance_id,
               key,
               member,
               ConfigStore.route_generation(),
               @subscribe_timeout_ms
             ),
           do: await_head(instance_id, System.monotonic_time(:millisecond) + timeout_ms)
    after
      InstanceSubscriptionManager.release(
        instance_id,
        key,
        provider_id,
        ConfigStore.route_generation()
      )

      InstanceSubscriptionRegistry.unregister_consumer(instance_id, key)
    end
  end

  defp await_head(instance_id, deadline_ms) do
    receive do
      {:stream_ingress, token, message} ->
        with :ignored <- Ingress.consume(token, fn -> head(message, instance_id) end),
             do: await_head(instance_id, deadline_ms)

      invalidated
      when elem(invalidated, 0) == :instance_subscription_invalidated and
             elem(invalidated, 1) == instance_id ->
        {:error, elem(invalidated, 3)}
    after
      max(deadline_ms - System.monotonic_time(:millisecond), 0) -> {:error, :quiet}
    end
  end

  defp head({:instance_subscription_event, instance_id, {:newHeads}, head, _at}, instance_id) do
    with %{"number" => number} <- head,
         {:ok, height} <- Quantity.decode(number) do
      {:ok, height}
    else
      _invalid -> :ignored
    end
  end

  defp head(_message, _instance_id), do: :ignored
end
