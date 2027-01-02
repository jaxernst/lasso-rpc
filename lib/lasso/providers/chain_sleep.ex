defmodule Lasso.Providers.ChainSleep do
  @moduledoc """
  Keeps the chains a provider line sets up asleep until a client needs them.

  A sleeping chain gets no block checks, chain identity checks or `newHeads`: its
  observation policies resolve as switched off. Its upstream sockets stay closed unless an
  awake chain shares them. A client request or subscription wakes it
  at once, and the checks start alongside that request, not before it. Many requests
  arriving together wake it once. It goes back to sleep after 30 quiet minutes: no client
  request running or arriving and no client subscription open, counted from the last one.

  When a chain falls asleep, or a reload takes an upstream from the last awake chain that
  used it, the heights of its upstreams that no awake chain observes are forgotten along with
  their held headers and round lags, so none counts as fresh after it wakes; rests and used-up
  allowances are kept. A head still on its way to the height table then is dropped by
  `record_head/4`, even when it arrives after the next wake, though `HeldHeaders` keeps the
  header of one that arrives after the wake. For 15 s after a wake the chain counts as
  settling, which readiness treats as ready. A chain written in a profile never sleeps;
  when a reload hands it to a provider line, it starts out awake.

  `awake?/2` is the one place that decides. Waking and falling asleep both run in this
  process, so they never interleave. A request never waits on it: a wake is a cast, and
  while its tables can't be read, every chain counts as awake. The subscription registry
  is the only record of open subscriptions; one that doesn't answer keeps its chain awake.
  """

  use GenServer

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.BlockSync.Registry, as: Heights
  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Core.Streaming.ClientSubscriptionRegistry
  alias Lasso.Providers.Catalog

  @table __MODULE__
  @running Module.concat(__MODULE__, Running)
  @fences Module.concat(__MODULE__, Fences)
  @sleep_after_ms :timer.minutes(30)
  @settle_ms 15_000

  # @table rows are {{profile, chain_id}, last_active_ms, woke_at_ms}; a row means awake.
  # @running rows are {{key, ref}, pid}, one per running client request; one whose process
  # died without saying so is dropped by the sweep.
  # @fences rows are {{chain_id, instance_id}, from_ms}: a head observed before that wall-clock
  # time was seen before the upstream's last sleep or wake.

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  # Set when a loaded profile has a chain that sleeps, so requests elsewhere skip the lookup.
  @spec enable() :: :ok
  def enable do
    unless enabled?(), do: :persistent_term.put({__MODULE__, :enabled}, true)
    :ok
  end

  @doc false
  @spec enabled?() :: boolean()
  def enabled?, do: :persistent_term.get({__MODULE__, :enabled}, false)

  @doc "Whether `chain` in `profile` is awake. A chain that doesn't sleep is always awake."
  @spec awake?(String.t() | nil, ChainConfig.t() | pos_integer()) :: boolean()
  def awake?(_profile, %ChainConfig{sleeps: false}), do: true

  def awake?(profile, %ChainConfig{chain_id: chain_id}) do
    :ets.member(@table, {profile, chain_id})
  rescue
    ArgumentError -> true
  end

  def awake?(profile, chain_id) when is_integer(chain_id) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, chain} -> awake?(profile, chain)
      _ -> true
    end
  end

  @doc "Whether the chain woke less than 15 s ago."
  @spec settling?(String.t() | nil, pos_integer()) :: boolean()
  def settling?(profile, chain_id) do
    case :ets.lookup(@table, {profile, chain_id}) do
      [{_key, _last, woke_at}] -> now() - woke_at < settle_ms()
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc "An observation policy for `chain` in `profile`, switched off while the chain sleeps."
  @spec gate(map(), String.t(), ChainConfig.t()) :: map()
  def gate(policy, profile, chain) do
    if awake?(profile, chain),
      do: policy,
      else: %{policy | background_observations: false, subscribe_new_heads: false}
  end

  @doc """
  Marks a client request as running on the chain, waking the chain first if it sleeps.
  Returns a token for `done/1`, or nil for a chain that doesn't sleep. A wake for a
  subscription connects the chain's sockets at once; other wakes spread them out.
  """
  @spec begin(String.t() | nil, pos_integer(), :request | :subscription) ::
          {{String.t(), pos_integer()}, reference()} | nil
  def begin(profile, chain_id, origin \\ :request) do
    with true <- enabled?(),
         {:ok, %ChainConfig{sleeps: true}} <- ConfigStore.get_chain(profile, chain_id) do
      key = {profile, chain_id}
      ref = make_ref()
      # Recorded before the chain is touched, so a sweep that finds nothing running has
      # also seen the touch, or the touch finds the chain asleep and wakes it.
      :ets.insert(@running, {{key, ref}, self()})

      unless :ets.update_element(@table, key, {2, now()}),
        do: GenServer.cast(__MODULE__, {:wake, key, origin, wall_now()})

      {key, ref}
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Marks the request `begin/2` returned the token for as ended."
  @spec done({{String.t(), pos_integer()}, reference()} | nil) :: :ok
  def done(nil), do: :ok

  def done({key, ref}) do
    :ets.update_element(@table, key, {2, now()})
    :ets.delete(@running, {key, ref})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Wakes the chain for a client subscription, or keeps it awake."
  @spec touch(String.t(), pos_integer()) :: :ok
  def touch(profile, chain_id), do: done(begin(profile, chain_id, :subscription))

  @doc """
  Marks awake each chain that `profiles` lets sleep and the `previous` publication did not.
  The commit calls this as its last step before `profiles` becomes visible, so the sockets of
  a chain in use never see it asleep and a publication that fails earlier marks nothing. A
  chain nothing uses then falls asleep after the usual quiet time.
  """
  @spec carry_over(Catalog.snapshot() | nil, %{
          String.t() => %{pos_integer() => ChainConfig.t()}
        }) :: :ok
  def carry_over(previous, profiles) do
    for {profile, chains} <- profiles,
        {chain_id, %ChainConfig{sleeps: true}} <- chains,
        match?(
          %{fleet: %{profiles: %{^profile => %{^chain_id => %ChainConfig{sleeps: false}}}}},
          previous
        ) do
      key = {profile, chain_id}

      # It was awake all along, so it isn't settling.
      unless :ets.update_element(@table, key, {2, now()}),
        do: :ets.insert_new(@table, {key, now(), now() - settle_ms()})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Forgets the heights of upstreams a publication withdrew from a profile, given as
  `{chain_id, instance_id}`, when only sleeping chains still use them.
  """
  @spec released([{pos_integer(), String.t()}]) :: :ok
  def released([]), do: :ok
  def released(upstreams), do: GenServer.cast(__MODULE__, {:released, upstreams})

  @doc """
  Runs `store`, which records a head of the upstream observed at `observed_at_ms`, unless
  every chain that uses the upstream sleeps or the head is from before its last sleep.
  """
  @spec record_head(pos_integer(), String.t(), integer(), (-> :ok | :ignored)) :: :ok | :ignored
  def record_head(chain_id, instance_id, observed_at_ms, store) do
    cond do
      not enabled?() ->
        store.()

      late?(chain_id, instance_id, observed_at_ms) ->
        :ignored

      true ->
        result = store.()

        # The upstream can fall asleep between the check and the write.
        if late?(chain_id, instance_id, observed_at_ms) do
          Heights.remove_observed(chain_id, instance_id, observed_at_ms)
          :ignored
        else
          result
        end
    end
  end

  defp late?(chain_id, instance_id, observed_at_ms) do
    not observed?(chain_id, instance_id) or
      observed_at_ms < :ets.lookup_element(@fences, {chain_id, instance_id}, 2, 0)
  rescue
    ArgumentError -> false
  end

  # Whether an awake chain uses the upstream. One no profile has published yet counts.
  defp observed?(chain_id, instance_id) do
    profiles = Catalog.get_instance_refs(instance_id)
    profiles == [] or Enum.any?(profiles, &awake?(&1, chain_id))
  end

  @doc false
  # Tests shorten the time to sleep, and with it the time to settle; it is not a setting.
  @spec put_sleep_after(pos_integer()) :: :ok
  def put_sleep_after(ms) when is_integer(ms) and ms > 0 do
    :persistent_term.put({__MODULE__, :sleep_after_ms}, ms)
    GenServer.cast(__MODULE__, :reschedule)
  end

  defp sleep_after, do: :persistent_term.get({__MODULE__, :sleep_after_ms}, @sleep_after_ms)
  defp settle_ms, do: min(@settle_ms, sleep_after())

  @impl true
  def init(nil) do
    opts = [:named_table, :public, :set, write_concurrency: true, read_concurrency: true]
    :ets.new(@table, opts)
    :ets.new(@running, opts)
    :ets.new(@fences, opts)
    {:ok, schedule(nil), {:continue, :subscribed}}
  end

  # After a restart, a chain whose clients still hold subscriptions wakes again. At boot
  # there are none, so nothing wakes.
  @impl true
  def handle_continue(:subscribed, timer) do
    if enabled?() do
      for profile <- ConfigStore.list_profile_ids_for_scope(:system),
          {:ok, chains} <- [ConfigStore.get_profile_chains(profile)],
          %ChainConfig{sleeps: true, chain_id: chain_id} <- Map.values(chains),
          subscriptions?({profile, chain_id}),
          do: wake({profile, chain_id}, :subscription, wall_now())

      # The new table has every other chain asleep: their sockets close. Sent after the wakes
      # above, so a subscribed chain's socket stays open.
      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.chain_sleep(),
        {:chain_sleep, :all, :slept}
      )
    end

    {:noreply, timer}
  end

  @impl true
  def handle_cast({:wake, key, origin, at_ms}, timer) do
    wake(key, origin, at_ms)
    {:noreply, timer}
  end

  def handle_cast({:released, upstreams}, timer) do
    if enabled?(), do: forget(upstreams, wall_now() + 1)
    {:noreply, timer}
  end

  def handle_cast(:reschedule, timer), do: {:noreply, schedule(timer)}

  @impl true
  def handle_info(:sweep, timer) do
    cutoff = now() - sleep_after()
    for {key, last, _woke_at} <- :ets.tab2list(@table), do: sweep(key, last, cutoff)
    {:noreply, schedule(timer)}
  end

  # Heads observed from `at_ms` on count. Nothing an unobserved upstream still holds is from
  # after the wake, since `record_head/4` drops its heads until the row below is in.
  defp wake({profile, chain_id} = key, origin, at_ms) do
    unless :ets.member(@table, key), do: forget(upstreams(key), at_ms)

    if :ets.insert_new(@table, {key, now(), now()}) do
      reconfigure(profile, chain_id)

      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.chain_sleep(),
        {:chain_sleep, key, origin}
      )

      emit(:woke, key)
    end
  end

  # A running request or an open subscription keeps the chain awake and restarts its quiet
  # time. A chain that a reload has since written in its profile stays awake without its row.
  defp sweep(key, last, cutoff) do
    if running?(key) or subscriptions?(key) do
      :ets.update_element(@table, key, {2, now()})
    else
      if last <= cutoff and :ets.select_delete(@table, [{{key, last, :_}, [], [true]}]) == 1 and
           not awake?(elem(key, 0), elem(key, 1)),
         do: fall_asleep(key)
    end
  end

  defp running?(key) do
    {live, dead} =
      @running
      |> :ets.match({{key, :"$1"}, :"$2"})
      |> Enum.split_with(fn [_ref, pid] -> Process.alive?(pid) end)

    for [ref, _pid] <- dead, do: :ets.delete(@running, {key, ref})
    live != [] or dead != []
  end

  # A registry that doesn't answer within 100 ms counts as holding subscriptions.
  defp subscriptions?({profile, chain_id}) do
    ClientSubscriptionRegistry.count(profile, chain_id, 100) > 0
  catch
    :exit, _ -> true
  end

  defp fall_asleep({profile, chain_id} = key) do
    reconfigure(profile, chain_id)

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      Lasso.Topics.chain_sleep(),
      {:chain_sleep, key, :slept}
    )

    forget(upstreams(key), wall_now() + 1)
    emit(:slept, key)
  end

  defp emit(event, {profile, chain_id}),
    do:
      :telemetry.execute([:lasso, :chain, event], %{count: 1}, %{
        profile: profile,
        chain_id: chain_id
      })

  defp upstreams({profile, chain_id}),
    do: for(instance_id <- instances(profile, chain_id), do: {chain_id, instance_id})

  defp instances(profile, chain_id),
    do:
      profile
      |> Catalog.get_profile_providers(chain_id)
      |> Enum.map(& &1.instance_id)
      |> Enum.uniq()

  defp reconfigure(profile, chain_id) do
    for instance_id <- instances(profile, chain_id) do
      Phoenix.PubSub.broadcast(
        Lasso.PubSub,
        Lasso.Topics.instance_config_updated(instance_id),
        :instance_config_updated
      )
    end
  end

  # Forgets the heights and held headers of the upstreams that no awake chain observes, and the
  # round lags of the sleeping chains that use them. The fence comes first, so a height written
  # after the removal finds it and is taken back.
  defp forget(upstreams, from_ms) do
    for {chain_id, instance_id} <- upstreams, not observed?(chain_id, instance_id) do
      :ets.insert(@fences, {{chain_id, instance_id}, from_ms})
      Heights.remove_instance(chain_id, instance_id)
      HeldHeaders.remove_instance(chain_id, instance_id)
      Heights.reset_head_lags(chain_id, Catalog.get_instance_refs(instance_id))
    end
  end

  defp schedule(timer) do
    if timer, do: Process.cancel_timer(timer)
    Process.send_after(self(), :sweep, sleep_after() |> div(4) |> min(60_000) |> max(10))
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp wall_now, do: System.system_time(:millisecond)
end
