defmodule Lasso.Providers.ChainSleep do
  @moduledoc """
  Keeps the chains a provider line sets up asleep until a client needs them.

  A sleeping chain gets no block checks, chain identity checks or `newHeads`: its
  observation policies resolve as switched off. A client request or subscription wakes it
  at once, and the checks start alongside that request, not before it. Many requests
  arriving together wake it once. It goes back to sleep after 30 quiet minutes: no client
  request running or arriving and no client subscription open, counted from the last one.

  Heights seen before a sleep are forgotten when the chain sleeps and again when it wakes,
  so none counts as fresh afterwards; rests and used-up allowances are kept. Until the
  first round of block checks after a wake has ended, or for 15 s at most, the chain
  counts as settling, which readiness treats as ready. A chain written in a profile never
  sleeps.

  `awake?/2` is the one place that decides. Waking and falling asleep both run in this
  process, so they never interleave. A request never waits on it: a wake is a cast, and
  while its tables can't be read, every chain counts as awake.
  """

  use GenServer

  alias Lasso.BlockSync.Registry, as: Heights
  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Providers.{Catalog, ObservationPolicy}

  @table __MODULE__
  @running Module.concat(__MODULE__, Running)
  @settling Module.concat(__MODULE__, Settling)
  @sleep_after_ms :timer.minutes(30)
  @settle_cap_ms 15_000

  # @table rows are {{profile, chain_id}, last_active_ms, settling_until_ms}; a row means
  # awake. @running rows are {{key, ref}, pid}, one per running client request or open
  # client subscription; one whose process died without saying so is dropped by the sweep. @settling rows are
  # {{chain_id, instance_id}, key}, one per upstream whose first block check after a wake
  # hasn't ended.

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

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

  @doc """
  Whether the chain woke so recently that its first round of block checks hasn't ended,
  within 15 s of the wake.
  """
  @spec settling?(String.t() | nil, pos_integer()) :: boolean()
  def settling?(profile, chain_id) do
    case :ets.lookup(@table, {profile, chain_id}) do
      [{_key, _last, until}] -> until > now()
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
  Returns a token for `done/1`, or nil for a chain that doesn't sleep.
  """
  @spec begin(String.t() | nil, pos_integer()) :: {{String.t(), pos_integer()}, reference()} | nil
  def begin(profile, chain_id) do
    hold(profile, chain_id, make_ref(), self())
  end

  @doc "Records an open client subscription, waking the chain first if it sleeps."
  @spec subscribed(String.t(), pos_integer(), String.t(), pid()) :: :ok
  def subscribed(profile, chain_id, subscription_id, client_pid) do
    hold(profile, chain_id, {:subscription, subscription_id}, client_pid)
    :ok
  end

  @doc "Records that a client subscription closed; the quiet time counts from now."
  @spec unsubscribed(String.t(), pos_integer(), String.t()) :: :ok
  def unsubscribed(profile, chain_id, subscription_id),
    do: done({{profile, chain_id}, {:subscription, subscription_id}})

  defp hold(profile, chain_id, ref, pid) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, %ChainConfig{sleeps: true}} ->
        key = {profile, chain_id}
        # Recorded before the chain is touched, so a sweep that finds nothing running has
        # also seen the touch, or the touch finds the chain asleep and wakes it.
        :ets.insert(@running, {{key, ref}, pid})
        active(key)
        {key, ref}

      _ ->
        nil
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

  @doc false
  # Tests shorten the time to sleep; it is not a setting.
  @spec put_sleep_after(pos_integer()) :: :ok
  def put_sleep_after(ms) when is_integer(ms) and ms > 0 do
    :persistent_term.put({__MODULE__, :sleep_after_ms}, ms)
    GenServer.cast(__MODULE__, :reschedule)
  end

  defp sleep_after, do: :persistent_term.get({__MODULE__, :sleep_after_ms}, @sleep_after_ms)

  defp active(key) do
    unless :ets.update_element(@table, key, {2, now()}),
      do: GenServer.cast(__MODULE__, {:wake, key})
  end

  @doc false
  @spec handle_event([atom()], map(), map(), term()) :: :ok
  def handle_event(_event, _measurements, %{chain_id: chain_id, instance_id: id}, _config) do
    case :ets.take(@settling, {chain_id, id}) do
      [{_, key}] -> send(__MODULE__, {:checked, key}) && :ok
      [] -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  @impl true
  def init(nil) do
    opts = [:named_table, :public, :set, write_concurrency: true, read_concurrency: true]
    :ets.new(@table, opts)
    :ets.new(@running, opts)
    :ets.new(@settling, opts)

    :telemetry.attach(
      __MODULE__,
      [:lasso, :block_sync, :poll, :completed],
      &__MODULE__.handle_event/4,
      nil
    )

    {:ok, schedule(nil)}
  end

  @impl true
  def terminate(_reason, _timer), do: :telemetry.detach(__MODULE__)

  @impl true
  def handle_cast({:wake, {profile, chain_id} = key}, timer) do
    if :ets.insert_new(@table, {key, now(), now() + @settle_cap_ms}) do
      forget(key)

      for id <- instances(profile, chain_id),
          do: :ets.insert(@settling, {{chain_id, id}, key})

      reconfigure(profile, chain_id)
      emit(:woke, key)
    end

    {:noreply, timer}
  end

  def handle_cast(:reschedule, timer), do: {:noreply, schedule(timer)}

  @impl true
  def handle_info({:checked, key}, timer) do
    if :ets.match(@settling, {:_, key}) == [], do: :ets.update_element(@table, key, {3, now()})
    {:noreply, timer}
  end

  def handle_info(:sweep, timer) do
    cutoff = now() - sleep_after()
    for {key, last, _until} <- :ets.tab2list(@table), do: sweep(key, last, cutoff)
    {:noreply, schedule(timer)}
  end

  # A running request or an open subscription keeps the chain awake and restarts its quiet
  # time.
  defp sweep(key, last, cutoff) do
    if running?(key) do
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

  defp fall_asleep({profile, chain_id} = key) do
    :ets.match_delete(@settling, {:_, key})
    reconfigure(profile, chain_id)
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

  # Forgets the heights of the chain's upstreams that no other awake chain observes.
  defp forget({profile, chain_id} = key) do
    ids =
      for instance_id <- instances(profile, chain_id),
          instance_id
          |> ObservationPolicy.references(chain_id)
          |> Enum.all?(fn {ref, chain, _policy} ->
            chain.sleeps and ({ref, chain.chain_id} == key or not awake?(ref, chain))
          end),
          do: instance_id

    Heights.forget_instances(chain_id, ids)
  end

  defp schedule(timer) do
    if timer, do: Process.cancel_timer(timer)
    Process.send_after(self(), :sweep, sleep_after() |> div(4) |> min(60_000) |> max(10))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
