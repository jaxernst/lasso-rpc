defmodule Lasso.Providers.ChainSleep do
  @moduledoc """
  Keeps the chains a provider line sets up asleep until a client needs them.

  A sleeping chain gets no block checks, chain identity checks or `newHeads`: its
  observation policies resolve as switched off. A client request or subscription wakes it
  at once, and the checks start alongside that request, not before it. Many requests
  arriving together wake it once. It goes back to sleep 30 minutes after the last client
  request ended, when none is running and no client subscription is open.

  Heights seen before a sleep are forgotten when the chain sleeps and again when it wakes,
  so none counts as fresh afterwards; rests and used-up allowances are kept. A chain
  written in a profile never sleeps.

  `awake?/2` is the one place that decides.
  """

  use GenServer

  alias Lasso.BlockSync.Registry, as: Heights
  alias Lasso.Config.{ChainConfig, ConfigStore}
  alias Lasso.Core.Streaming.ClientSubscriptionRegistry
  alias Lasso.Providers.{Catalog, ObservationPolicy}

  @table __MODULE__
  @sleep_after_ms :timer.minutes(30)

  # Rows are {{profile, chain_id}, running_requests, last_active_ms}; a row means awake.

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether `chain` in `profile` is awake. A chain that doesn't sleep is always awake."
  @spec awake?(String.t() | nil, ChainConfig.t() | pos_integer()) :: boolean()
  def awake?(_profile, %ChainConfig{sleeps: false}), do: true

  def awake?(profile, %ChainConfig{chain_id: chain_id}),
    do: :ets.member(@table, {profile, chain_id})

  def awake?(profile, chain_id) when is_integer(chain_id) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, chain} -> awake?(profile, chain)
      _ -> true
    end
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
  @spec begin(String.t() | nil, pos_integer()) :: {String.t(), pos_integer()} | nil
  def begin(profile, chain_id) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, %ChainConfig{sleeps: true}} -> run({profile, chain_id})
      _ -> nil
    end
  end

  @doc "Marks the request `begin/2` returned the token for as ended."
  @spec done({String.t(), pos_integer()} | nil) :: :ok
  def done(nil), do: :ok

  def done(key) do
    :ets.update_counter(@table, key, [{2, -1, 0, 0}])
    :ets.update_element(@table, key, {3, now()})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Wakes the chain for a client subscription, or keeps it awake."
  @spec touch(String.t(), pos_integer()) :: :ok
  def touch(profile, chain_id), do: done(begin(profile, chain_id))

  @doc false
  # Tests shorten the time to sleep; it is not a setting.
  @spec put_sleep_after(pos_integer()) :: :ok
  def put_sleep_after(ms) when is_integer(ms) and ms > 0 do
    :persistent_term.put({__MODULE__, :sleep_after_ms}, ms)
    GenServer.cast(__MODULE__, :reschedule)
  end

  defp sleep_after, do: :persistent_term.get({__MODULE__, :sleep_after_ms}, @sleep_after_ms)

  defp run(key) do
    if :ets.insert_new(@table, {key, 1, now()}) do
      wake(key)
    else
      :ets.update_counter(@table, key, [{2, 1}])
      :ets.update_element(@table, key, {3, now()})
    end

    key
  rescue
    # The chain fell asleep between the two calls; wake it again.
    ArgumentError -> run(key)
  end

  defp wake({profile, chain_id} = key) do
    forget(key)
    reconfigure(profile, chain_id)

    :telemetry.execute([:lasso, :chain, :woke], %{count: 1}, %{
      profile: profile,
      chain_id: chain_id
    })
  end

  defp fall_asleep({profile, chain_id} = key) do
    reconfigure(profile, chain_id)
    forget(key)

    :telemetry.execute([:lasso, :chain, :slept], %{count: 1}, %{
      profile: profile,
      chain_id: chain_id
    })
  end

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

  @impl true
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    {:ok, schedule(nil)}
  end

  @impl true
  def handle_cast(:reschedule, timer), do: {:noreply, schedule(timer)}

  @impl true
  def handle_info(:sweep, timer) do
    now = now()
    cutoff = now - sleep_after()

    for {{profile, chain_id} = key, 0, last} <- :ets.tab2list(@table),
        last <= cutoff,
        subscriptions(profile, chain_id) == 0,
        :ets.select_delete(@table, [{{key, 0, last}, [], [true]}]) == 1 do
      fall_asleep(key)
    end

    {:noreply, schedule(timer)}
  end

  defp subscriptions(profile, chain_id) do
    ClientSubscriptionRegistry.count(profile, chain_id)
  catch
    :exit, _ -> 0
  end

  defp schedule(timer) do
    if timer, do: Process.cancel_timer(timer)
    Process.send_after(self(), :sweep, sleep_after() |> div(4) |> min(60_000) |> max(10))
  end

  defp now, do: System.monotonic_time(:millisecond)
end
