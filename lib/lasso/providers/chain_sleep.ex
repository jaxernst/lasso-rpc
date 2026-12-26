defmodule Lasso.Providers.ChainSleep do
  @moduledoc """
  Keeps the chains a provider line sets up asleep until a client needs them.

  A sleeping chain gets no block checks, chain identity checks or `newHeads`: its
  observation policies resolve as switched off. Its upstream sockets stay closed unless an
  awake chain shares them. A client request or subscription wakes it
  at once, and the checks start alongside that request, not before it. Many requests
  arriving together wake it once. It goes back to sleep after 30 quiet minutes: no client
  request running or arriving and no client subscription open, counted from the last one.

  When a chain falls asleep, the heights of its upstreams that no awake chain observes are
  forgotten, so none counts as fresh after it wakes; rests and used-up allowances are
  kept. For 15 s after a wake the chain counts as settling, which readiness treats as
  ready. A chain written in a profile never sleeps.

  `awake?/2` is the one place that decides. Waking and falling asleep both run in this
  process, so they never interleave. A request never waits on it: a wake is a cast, and
  while its tables can't be read, every chain counts as awake. The subscription registry
  is the only record of open subscriptions; one that doesn't answer keeps its chain awake.
  """

  use GenServer

  alias Lasso.BlockSync.Registry, as: Heights
  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Core.Streaming.ClientSubscriptionRegistry
  alias Lasso.Providers.{Catalog, ObservationPolicy}

  @table __MODULE__
  @running Module.concat(__MODULE__, Running)
  @sleep_after_ms :timer.minutes(30)
  @settle_ms 15_000

  # @table rows are {{profile, chain_id}, last_active_ms, woke_at_ms}; a row means awake.
  # @running rows are {{key, ref}, pid}, one per running client request; one whose process
  # died without saying so is dropped by the sweep.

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
        do: GenServer.cast(__MODULE__, {:wake, key, origin})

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
    :ets.delete(@running, {key, ref})
    :ets.update_element(@table, key, {2, now()})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Wakes the chain for a client subscription, or keeps it awake."
  @spec touch(String.t(), pos_integer()) :: :ok
  def touch(profile, chain_id), do: done(begin(profile, chain_id, :subscription))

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
          do: wake({profile, chain_id}, :subscription)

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
  def handle_cast({:wake, key, origin}, timer) do
    wake(key, origin)
    {:noreply, timer}
  end

  def handle_cast(:reschedule, timer), do: {:noreply, schedule(timer)}

  @impl true
  def handle_info(:sweep, timer) do
    cutoff = now() - sleep_after()
    for {key, last, _woke_at} <- :ets.tab2list(@table), do: sweep(key, last, cutoff)
    {:noreply, schedule(timer)}
  end

  defp wake({profile, chain_id} = key, origin) do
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
  # time.
  defp sweep(key, last, cutoff) do
    if running?(key) or subscriptions?(key) do
      :ets.update_element(@table, key, {2, now()})
    else
      if last <= cutoff and :ets.select_delete(@table, [{{key, last, :_}, [], [true]}]) == 1,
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

    forget(key)
    emit(:slept, key)
  end

  defp emit(event, {profile, chain_id}),
    do:
      :telemetry.execute([:lasso, :chain, event], %{count: 1}, %{
        profile: profile,
        chain_id: chain_id
      })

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

  # Forgets the heights of the chain's upstreams that no awake chain observes.
  defp forget({profile, chain_id}) do
    for instance_id <- instances(profile, chain_id),
        instance_id
        |> ObservationPolicy.references(chain_id)
        |> Enum.all?(fn {ref, chain, _policy} -> not awake?(ref, chain) end),
        do: Heights.remove_instance(chain_id, instance_id)
  end

  defp schedule(timer) do
    if timer, do: Process.cancel_timer(timer)
    Process.send_after(self(), :sweep, sleep_after() |> div(4) |> min(60_000) |> max(10))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
