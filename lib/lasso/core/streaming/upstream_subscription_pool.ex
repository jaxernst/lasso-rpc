defmodule Lasso.Core.Streaming.UpstreamSubscriptionPool do
  @moduledoc """
  Per-chain pool that multiplexes client subscriptions onto minimal upstream
  subscriptions. Supports single-provider policy with priority selection,
  failover on disconnect/close, bounded backfill, and simple dedupe.

  ## Architecture

  Uses InstanceSubscriptionManager for upstream subscription lifecycle:
  - Resolves provider_id → instance_id via Catalog
  - Calls InstanceSubscriptionManager.acquire for shared upstream subs
  - Registers in InstanceSubscriptionRegistry to receive events
  - Translates instance_id events back to profile-specific provider_id
  """

  use GenServer
  require Logger

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.GapFiller
  alias Lasso.Events.{Provider, Subscription}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.{ChainIdentity, HeadEvidence}

  alias Lasso.RPC.{
    Channel,
    RequestPipeline,
    Selection
  }

  alias Lasso.Core.Streaming.{
    ClientSubscriptionRegistry,
    HeadFeed,
    InstanceEventBus,
    InstanceSubscriptionManager,
    InstanceSubscriptionRegistry,
    ReplayWindow,
    StreamCoordinator,
    StreamSupervisor
  }

  @readiness_retry_base_ms 100
  @readiness_retry_cap_ms 5_000
  @establishment_timeout_ms 4_000
  @lag_check_interval_ms 30_000
  @replay_check_ms 2_000
  @replay_check_retry_ms 200
  @replay_budget_ms 15_000
  @replay_settle_ms 10_000

  @type profile :: String.t()
  @type chain_id :: pos_integer()
  @type provider_id :: String.t()
  @type key :: {:newHeads} | {:logs, map()}

  @spec start_link({String.t(), pos_integer()} | {String.t(), pos_integer(), map()}) ::
          GenServer.on_start()
  def start_link({profile, chain_id})
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.start_link(__MODULE__, {profile, chain_id}, name: via(profile, chain_id))
  end

  def start_link({profile, chain_id, _config} = args) do
    GenServer.start_link(__MODULE__, args, name: via(profile, chain_id))
  end

  @spec via(String.t(), pos_integer()) :: {:via, Registry, {atom(), tuple()}}
  def via(profile, chain_id) when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    {:via, Registry, {Lasso.Registry, {:pool, profile, chain_id}}}
  end

  @spec subscribe_client(profile, chain_id, pid(), key, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def subscribe_client(profile, chain_id, client_pid, key, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(via(profile, chain_id), subscribe_message(profile, client_pid, key, opts))
  end

  @spec subscribe_client_request(profile, chain_id, pid(), key, keyword()) :: term()
  def subscribe_client_request(profile, chain_id, client_pid, key, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    :gen.send_request(
      via(profile, chain_id),
      :"$gen_call",
      subscribe_message(profile, client_pid, key, opts)
    )
  end

  @spec unsubscribe_client(profile, chain_id, String.t()) :: :ok | {:error, term()}
  def unsubscribe_client(profile, chain_id, subscription_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(via(profile, chain_id), {:unsubscribe, subscription_id})
  end

  @spec unsubscribe_client_checked(profile, chain_id, String.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def unsubscribe_client_checked(profile, chain_id, subscription_id, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(via(profile, chain_id), unsubscribe_checked_message(subscription_id, opts))
  end

  @spec unsubscribe_client_checked_request(profile, chain_id, String.t(), keyword()) :: term()
  def unsubscribe_client_checked_request(profile, chain_id, subscription_id, opts \\ [])
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    :gen.send_request(
      via(profile, chain_id),
      :"$gen_call",
      unsubscribe_checked_message(subscription_id, opts)
    )
  end

  @spec check_response(term(), term()) :: term()
  def check_response(message, request_id), do: :gen.check_response(message, request_id)

  # GenServer callbacks

  @impl true
  def init({profile, chain_id}) do
    config =
      case ConfigStore.get_chain(profile, chain_id) do
        {:ok, config} -> config
        _ -> nil
      end

    init({profile, chain_id, config})
  end

  def init({profile, chain_id, config}) do
    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.provider_event(profile, chain_id))
    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.config_profile_updated(profile))
    InstanceEventBus.subscribe(Lasso.Topics.ws_connection(profile, chain_id))
    InstanceEventBus.subscribe(Lasso.Topics.instance_sub_manager_restarted(chain_id))

    {dedupe_cfg, max_backfill_blocks, backfill_timeout} = replay_options(config)

    state = %{
      profile: profile,
      profile_admission: :unknown,
      chain_id: chain_id,
      keys: %{},
      coordinator_monitors: %{},
      dedupe_max_items: Map.get(dedupe_cfg, :max_items, 256),
      dedupe_max_age_ms: Map.get(dedupe_cfg, :max_age_ms, 30_000),
      max_backfill_blocks: max_backfill_blocks,
      backfill_timeout: backfill_timeout
    }

    {:ok, state}
  end

  defp replay_options(nil), do: {%{}, 32, 30_000}

  defp replay_options(cfg) do
    failover = get_in(cfg, [Access.key(:websocket), Access.key(:failover)]) || %{}
    timeout = Map.get(failover, :backfill_timeout_ms, 30_000)

    effective_blocks =
      ReplayWindow.effective_blocks(
        Map.get(failover, :max_backfill_blocks),
        Map.get(cfg, :block_time_ms),
        timeout
      )

    {Map.get(cfg, :dedupe, %{}), effective_blocks, timeout}
  end

  @impl true
  def handle_call(
        {:subscribe, client_pid, pool_key, subscription_key, provider_constraint,
         request_owner_pid, deadline_us, bounded_delivery?, admission},
        from,
        state
      ) do
    with :ok <- authorize_operation(request_owner_pid, client_pid, deadline_us),
         {:ok, state} <- authorize_profile(state, admission),
         :ok <- validate_provider_constraint(state, subscription_key, provider_constraint) do
      subscription_id = generate_id()

      case register_owned_client(
             state,
             subscription_id,
             client_pid,
             pool_key,
             request_owner_pid,
             deadline_us,
             bounded_delivery?
           ) do
        :ok ->
          published_state =
            publish_client_subscription(
              state,
              pool_key,
              subscription_key,
              provider_constraint
            )

          case published_state.keys[pool_key] do
            %{status: :active} ->
              {:reply, {:ok, subscription_id}, published_state}

            %{status: :establishing} ->
              new_state =
                add_pending_subscriber(
                  published_state,
                  pool_key,
                  subscription_id,
                  from,
                  deadline_us
                )

              {:noreply, new_state}
          end

        {:error, error} ->
          {:reply, {:error, error}, state}
      end
    else
      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  @impl true
  def handle_call({:retire_attachment, provider, instance}, _from, state) do
    {:reply, :ok, remove_attachment(state, provider, instance)}
  end

  @impl true
  def handle_call({:unsubscribe, subscription_id}, _from, state) do
    {_removed?, state} = remove_client_subscription(state, subscription_id)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(
        {:unsubscribe_checked, subscription_id, request_owner_pid, client_pid, deadline_us},
        _from,
        state
      ) do
    case remove_owned_client_subscription(
           state,
           subscription_id,
           request_owner_pid,
           client_pid,
           deadline_us
         ) do
      {:ok, removed?, state} ->
        {:reply, {:ok, removed?}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp authorize_operation(nil, _client_pid, nil), do: :ok

  defp authorize_operation(request_owner_pid, client_pid, deadline_us) do
    cond do
      not is_pid(request_owner_pid) or not Process.alive?(request_owner_pid) ->
        {:error, :owner_down}

      is_pid(client_pid) and not Process.alive?(client_pid) ->
        {:error, :client_down}

      not is_integer(deadline_us) or System.monotonic_time(:microsecond) >= deadline_us ->
        {:error, :deadline_expired}

      true ->
        :ok
    end
  end

  defp register_owned_client(
         state,
         subscription_id,
         client_pid,
         pool_key,
         nil,
         nil,
         _bounded_delivery?
       ) do
    ClientSubscriptionRegistry.add_client(
      state.profile,
      state.chain_id,
      subscription_id,
      client_pid,
      pool_key
    )
  end

  defp register_owned_client(
         state,
         subscription_id,
         client_pid,
         pool_key,
         request_owner_pid,
         deadline_us,
         bounded_delivery?
       ) do
    result =
      ClientSubscriptionRegistry.add_client_owned(
        state.profile,
        state.chain_id,
        subscription_id,
        client_pid,
        pool_key,
        request_owner_pid,
        deadline_us,
        bounded_delivery?
      )

    case {result, authorize_operation(request_owner_pid, client_pid, deadline_us)} do
      {:ok, :ok} ->
        :ok

      {_, {:error, reason}} ->
        ClientSubscriptionRegistry.remove_client(state.profile, state.chain_id, subscription_id)
        {:error, reason}

      {{:error, reason}, _authorization} ->
        {:error, reason}
    end
  end

  defp publish_client_subscription(state, pool_key, subscription_key, provider_constraint) do
    send(self(), {:ensure_coordinator, pool_key})

    case Map.get(state.keys, pool_key) do
      nil ->
        generation = make_ref()
        GenServer.cast(self(), {:establish_upstream, pool_key, generation, []})

        entry = %{
          refcount: 1,
          status: :establishing,
          primary_provider_id: nil,
          instance_id: nil,
          subscription_key: subscription_key,
          provider_constraint: provider_constraint,
          establishment_generation: generation,
          readiness_retries: 0,
          retry_token: nil,
          transient_excluded_providers: MapSet.new(),
          markers: %{},
          dedupe: nil,
          noproc_retries: 0,
          pending_subscribers: [],
          establishment_attempt_token: nil,
          establishment_attempt_pid: nil,
          establishment_attempt_ref: nil,
          establishment_attempt_provider_id: nil,
          establishment_attempt_instance_id: nil,
          establishment_attempt_exclusions: [],
          resubscribe_token: nil,
          resubscribe_pid: nil,
          resubscribe_ref: nil,
          resubscribe_coordinator_pid: nil,
          resubscribe_provider_id: nil,
          resubscribe_instance_id: nil,
          last_head: nil,
          lag_checked_at: nil,
          feed_check: nil
        }

        %{state | keys: Map.put(state.keys, pool_key, entry)}

      entry when entry.status in [:establishing, :active] ->
        updated = %{entry | refcount: entry.refcount + 1}
        %{state | keys: Map.put(state.keys, pool_key, updated)}

      entry when entry.status == :failed ->
        generation = make_ref()
        GenServer.cast(self(), {:establish_upstream, pool_key, generation, []})

        updated = %{
          entry
          | refcount: entry.refcount + 1,
            status: :establishing,
            establishment_generation: generation,
            readiness_retries: 0,
            retry_token: nil,
            transient_excluded_providers: MapSet.new(),
            noproc_retries: 0,
            establishment_attempt_token: nil,
            establishment_attempt_pid: nil,
            establishment_attempt_ref: nil,
            establishment_attempt_provider_id: nil,
            establishment_attempt_instance_id: nil,
            establishment_attempt_exclusions: [],
            resubscribe_token: nil,
            resubscribe_pid: nil,
            resubscribe_ref: nil,
            resubscribe_coordinator_pid: nil,
            resubscribe_provider_id: nil,
            resubscribe_instance_id: nil
        }

        %{state | keys: Map.put(state.keys, pool_key, updated)}
    end
  end

  defp subscribe_message(profile, client_pid, key, opts) do
    provider_constraint = Keyword.get(opts, :provider_id)

    {:subscribe, client_pid, pool_key(key, provider_constraint), key, provider_constraint,
     Keyword.get(opts, :request_owner_pid), Keyword.get(opts, :deadline_us),
     Keyword.get(opts, :bounded_delivery?, false),
     Keyword.get_lazy(opts, :profile_admission, fn -> ConfigStore.profile_admission(profile) end)}
  end

  defp authorize_profile(state, admission) do
    with {profile, scope} <- admission,
         true <- profile == state.profile and state.profile_admission in [:unknown, admission],
         {:ok, _} <- ConfigStore.get_profile(Lasso.Providers.Catalog.snapshot(), profile, scope) do
      {:ok, %{state | profile_admission: admission}}
    else
      _ -> {:error, Lasso.Config.ProfileValidator.unknown_profile(state.profile)}
    end
  end

  defp unsubscribe_checked_message(subscription_id, opts) do
    {:unsubscribe_checked, subscription_id, Keyword.get(opts, :request_owner_pid),
     Keyword.get(opts, :client_pid), Keyword.get(opts, :deadline_us)}
  end

  defp validate_provider_constraint(_state, _subscription_key, nil), do: :ok

  defp validate_provider_constraint(state, subscription_key, provider_id) do
    case Selection.provider(
           subscription_capture(state),
           provider_id
         ) do
      {:ok, _, _, provider} ->
        validate_constrained_provider(state, subscription_key, provider)

      {:error, _reason} ->
        {:error,
         invalid_provider_error(state, provider_id, "Provider '#{provider_id}' not found")}
    end
  end

  defp validate_constrained_provider(state, subscription_key, provider) do
    cond do
      not is_binary(provider.ws_url) ->
        {:error,
         invalid_provider_error(
           state,
           provider.id,
           "Provider '#{provider.id}' does not support WebSocket subscriptions"
         )}

      subscription_key == {:newHeads} and not new_heads_capable?(state, provider.id) ->
        {:error,
         invalid_provider_error(
           state,
           provider.id,
           "Provider '#{provider.id}' does not support newHeads subscriptions"
         )}

      true ->
        :ok
    end
  end

  defp new_heads_capable?(state, provider_id) do
    Selection.providers(subscription_capture(state))
    |> Enum.any?(&(&1.id == provider_id and &1.subscribe_new_heads == true))
  end

  defp invalid_provider_error(state, provider_id, message) do
    JError.new(-32_602, message,
      category: :invalid_params,
      retriable?: false,
      data: %{provider_id: provider_id, chain_id: state.chain_id, profile: state.profile}
    )
  end

  @impl true
  def handle_cast({:resubscribe, pool_key, new_provider_id, coordinator_pid, admission}, state)
      when admission == state.profile_admission do
    Logger.info("Resubscribing key #{inspect(pool_key)} to provider #{new_provider_id}")

    case Map.get(state.keys, pool_key) do
      nil ->
        Logger.debug("Resubscription skipped: key #{inspect(pool_key)} no longer active")
        send(coordinator_pid, {:subscription_failed, :key_inactive})
        {:noreply, state}

      %{resubscribe_pid: pid} when is_pid(pid) ->
        send(coordinator_pid, {:subscription_failed, :replacement_in_progress})
        {:noreply, state}

      entry ->
        new_instance_id = read_instance_id(state, new_provider_id)

        if is_nil(new_instance_id) do
          Logger.error("Cannot resolve instance_id for provider #{new_provider_id}")
          send(coordinator_pid, {:subscription_failed, :no_instance})
          {:noreply, state}
        else
          InstanceSubscriptionRegistry.register_consumer(
            new_instance_id,
            entry.subscription_key
          )

          token = make_ref()
          pool_pid = self()
          subscription_key = entry.subscription_key
          generation = ConfigStore.route_generation()
          member = member(state, pool_key, new_provider_id, new_instance_id)

          {owner_pid, owner_ref} =
            spawn_monitor(fn ->
              result =
                acquire(
                  new_instance_id,
                  subscription_key,
                  member,
                  generation,
                  15_000,
                  state.profile_admission
                )

              send(
                pool_pid,
                {:resubscribe_result, pool_key, token, self(), coordinator_pid, new_provider_id,
                 new_instance_id, result}
              )
            end)

          updated_entry = %{
            entry
            | resubscribe_token: token,
              resubscribe_pid: owner_pid,
              resubscribe_ref: owner_ref,
              resubscribe_coordinator_pid: coordinator_pid,
              resubscribe_provider_id: new_provider_id,
              resubscribe_instance_id: new_instance_id
          }

          {:noreply, %{state | keys: Map.put(state.keys, pool_key, updated_entry)}}
        end
    end
  end

  def handle_cast({:resubscribe, _pool_key, _provider_id, coordinator_pid, _admission}, state) do
    send(coordinator_pid, {:subscription_failed, :profile_not_found})
    {:noreply, state}
  end

  @impl true
  def handle_cast({:clients_removed, removed_by_key}, state) when is_map(removed_by_key) do
    new_state =
      Enum.reduce(removed_by_key, state, fn {key, count}, acc ->
        maybe_drop_upstream_refs(acc, key, count)
      end)

    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:establish_upstream, pool_key, generation, excluded_providers}, state) do
    with {:ok, entry} <- validate_entry_for_establishment(state.keys[pool_key], generation),
         {:ok, provider_id} <-
           select_available_provider(
             state,
             entry.subscription_key,
             excluded_providers,
             entry.provider_constraint
           ),
         {:ok, instance_id} <- resolve_instance_id(state, provider_id) do
      start_establishment_attempt(
        state,
        pool_key,
        generation,
        excluded_providers,
        entry,
        provider_id,
        instance_id
      )
    else
      {:error, :entry_invalid} ->
        {:noreply, state}

      {:error, :no_providers} ->
        {new_state, retry_exclusions} =
          recycle_transient_exclusions(state, pool_key, excluded_providers)

        retry_readiness(new_state, pool_key, generation, retry_exclusions)

      {:error, :no_instance} ->
        retry_readiness(state, pool_key, generation, excluded_providers)
    end
  end

  defp start_establishment_attempt(
         state,
         pool_key,
         generation,
         excluded_providers,
         entry,
         provider_id,
         instance_id
       ) do
    InstanceSubscriptionRegistry.register_consumer(instance_id, entry.subscription_key)
    token = make_ref()
    pool_pid = self()
    timeout_ms = establishment_attempt_timeout(entry)
    subscription_key = entry.subscription_key
    revision = ConfigStore.route_generation()
    member = member(state, pool_key, provider_id, instance_id)

    {owner_pid, owner_ref} =
      spawn_monitor(fn ->
        result =
          attempt_upstream_subscribe(
            member,
            instance_id,
            subscription_key,
            revision,
            timeout_ms,
            state.profile_admission
          )

        send(
          pool_pid,
          {:establishment_result, pool_key, generation, token, self(), provider_id, instance_id,
           excluded_providers, result}
        )
      end)

    updated_entry = %{
      entry
      | establishment_attempt_token: token,
        establishment_attempt_pid: owner_pid,
        establishment_attempt_ref: owner_ref,
        establishment_attempt_provider_id: provider_id,
        establishment_attempt_instance_id: instance_id,
        establishment_attempt_exclusions: excluded_providers
    }

    {:noreply, %{state | keys: Map.put(state.keys, pool_key, updated_entry)}}
  end

  defp handle_establishment_result(
         state,
         pool_key,
         generation,
         excluded_providers,
         entry,
         provider_id,
         instance_id,
         {:ok, _status}
       ) do
    if valid_establishment_target?(state, provider_id, instance_id) do
      InstanceSubscriptionRegistry.register_consumer(instance_id, entry.subscription_key)
      new_state = activate_subscription(state, pool_key, entry, provider_id, instance_id)

      Logger.info(
        "Upstream subscription established for key #{inspect(pool_key)} on provider #{provider_id}"
      )

      broadcast_subscription_event(state, %Subscription.Established{
        ts: System.system_time(:millisecond),
        chain_id: state.chain_id,
        provider_id: provider_id,
        subscription_type: Subscription.subscription_type(entry.subscription_key)
      })

      {:noreply, new_state}
    else
      release_unused(state, pool_key, provider_id, instance_id)
      retry_readiness(state, pool_key, generation, excluded_providers)
    end
  end

  defp handle_establishment_result(
         state,
         pool_key,
         generation,
         excluded_providers,
         _entry,
         _provider_id,
         _resolved_instance_id,
         {:error, {:noproc, _failed_instance_id}}
       ) do
    retry_readiness(state, pool_key, generation, excluded_providers)
  end

  defp handle_establishment_result(
         state,
         pool_key,
         generation,
         excluded_providers,
         _entry,
         provider_id,
         _instance_id,
         {:error, {:subscribe_failed, provider_id, reason}}
       )
       when reason in [:connection_unknown, :not_connected, :timeout] do
    retry_transient_failure(state, pool_key, generation, excluded_providers, provider_id)
  end

  defp handle_establishment_result(
         state,
         pool_key,
         generation,
         excluded_providers,
         _entry,
         provider_id,
         _instance_id,
         {:error, {:subscribe_failed, provider_id, %JError{retriable?: true}}}
       ) do
    retry_transient_failure(state, pool_key, generation, excluded_providers, provider_id)
  end

  defp handle_establishment_result(
         state,
         pool_key,
         generation,
         excluded_providers,
         entry,
         provider_id,
         _instance_id,
         {:error, {:subscribe_failed, provider_id, _reason}}
       ) do
    if entry.provider_constraint do
      new_state = mark_subscription_failed(state, pool_key, "Constrained provider rejected")
      {:noreply, new_state}
    else
      new_excluded = [provider_id | excluded_providers]
      do_handle_subscription_failure(state, pool_key, generation, new_excluded)
    end
  end

  defp valid_establishment_target?(state, provider_id, instance_id) do
    read_instance_id(state, provider_id) ==
      instance_id and
      is_pid(GenServer.whereis(InstanceSubscriptionManager.via(instance_id)))
  end

  defp validate_entry_for_establishment(nil, _generation), do: {:error, :entry_invalid}

  defp validate_entry_for_establishment(entry, generation)
       when entry.status != :establishing or entry.establishment_generation != generation,
       do: {:error, :entry_invalid}

  defp validate_entry_for_establishment(entry, _generation) when entry.refcount < 1,
    do: {:error, :entry_invalid}

  defp validate_entry_for_establishment(%{establishment_attempt_pid: pid}, _generation)
       when is_pid(pid),
       do: {:error, :entry_invalid}

  defp validate_entry_for_establishment(entry, _generation), do: {:ok, entry}

  defp select_available_provider(state, subscription_key, excluded_providers, provider_constraint) do
    channels =
      Selection.select_channels(state.profile, state.chain_id, "eth_subscribe",
        profile_admission: state.profile_admission,
        strategy: :priority,
        transport: :ws,
        exclude: excluded_providers,
        requires_subscribe_new_heads: subscription_key == {:newHeads}
      )
      |> prefer_live_feeds(subscription_key)

    channel =
      Enum.find(channels, fn %Channel{} = channel ->
        provider_constraint in [nil, channel.provider_id] and
          ChainIdentity.check(channel.instance_id, :ws) == :ok
      end)

    case channel do
      %Channel{provider_id: provider_id} -> {:ok, provider_id}
      nil -> {:error, :no_providers}
    end
  end

  defp prefer_live_feeds(channels, {:newHeads}), do: HeadFeed.prefer_live(channels)
  defp prefer_live_feeds(channels, _logs), do: channels

  defp resolve_instance_id(state, provider_id) do
    case read_instance_id(state, provider_id) do
      nil ->
        Logger.error("Cannot resolve instance_id for provider #{provider_id}")
        {:error, :no_instance}

      instance_id ->
        {:ok, instance_id}
    end
  end

  defp member(state, slot, provider, instance),
    do: {self(), slot, {state.profile, state.chain_id, provider, instance}}

  defp acquire(
         instance,
         key,
         {_, _, {profile, chain, provider, _}} = member,
         generation,
         timeout,
         admission
       ) do
    route = %{profile: profile, chain_id: chain, profile_admission: admission}

    if read_instance_id(route, provider) == instance,
      do: InstanceSubscriptionManager.acquire(instance, key, member, generation, timeout),
      else: {:error, :provider_removed}
  end

  defp attempt_upstream_subscribe(
         {_, _, {_, _, provider_id, _}} = member,
         instance_id,
         key,
         generation,
         timeout_ms,
         admission
       ) do
    Logger.debug(
      "Attempting upstream subscribe via instance #{instance_id} for key #{inspect(key)}"
    )

    case acquire(instance_id, key, member, generation, timeout_ms, admission) do
      {:ok, status} ->
        {:ok, status}

      {:error, :noproc} ->
        {:error, {:noproc, instance_id}}

      {:error, reason} ->
        Logger.warning("Upstream subscribe failed on instance #{instance_id}: #{inspect(reason)}")
        {:error, {:subscribe_failed, provider_id, reason}}
    end
  end

  defp activate_subscription(state, pool_key, entry, provider_id, instance_id) do
    updated_entry = %{
      entry
      | status: :active,
        primary_provider_id: provider_id,
        instance_id: instance_id,
        readiness_retries: 0,
        retry_token: nil,
        transient_excluded_providers: MapSet.new(),
        noproc_retries: 0,
        establishment_attempt_token: nil,
        establishment_attempt_pid: nil,
        establishment_attempt_ref: nil,
        establishment_attempt_provider_id: nil,
        establishment_attempt_instance_id: nil,
        establishment_attempt_exclusions: [],
        last_head: nil,
        lag_checked_at: nil,
        feed_check: nil
    }

    state = ensure_coordinator_monitored(state, pool_key)

    StreamCoordinator.upstream_established(
      state.profile,
      state.chain_id,
      pool_key,
      provider_id
    )

    send(
      self(),
      {:settle_subscription_established, pool_key, entry.establishment_generation}
    )

    %{state | keys: Map.put(state.keys, pool_key, updated_entry)}
  end

  defp retry_transient_failure(
         state,
         pool_key,
         generation,
         excluded_providers,
         provider_id
       ) do
    case Map.get(state.keys, pool_key) do
      %{provider_constraint: constraint} when is_binary(constraint) ->
        retry_readiness(state, pool_key, generation, excluded_providers)

      %{status: :establishing, establishment_generation: ^generation} = entry ->
        new_excluded = Enum.uniq([provider_id | excluded_providers])

        transient_excluded_providers =
          entry
          |> Map.get(:transient_excluded_providers, MapSet.new())
          |> MapSet.put(provider_id)

        updated_entry = %{
          entry
          | transient_excluded_providers: transient_excluded_providers
        }

        GenServer.cast(self(), {:establish_upstream, pool_key, generation, new_excluded})
        {:noreply, %{state | keys: Map.put(state.keys, pool_key, updated_entry)}}

      _ ->
        {:noreply, state}
    end
  end

  defp recycle_transient_exclusions(state, pool_key, excluded_providers) do
    case Map.get(state.keys, pool_key) do
      %{provider_constraint: nil} = entry ->
        transient_excluded_providers =
          Map.get(entry, :transient_excluded_providers, MapSet.new())

        retry_exclusions =
          Enum.reject(
            excluded_providers,
            &MapSet.member?(transient_excluded_providers, &1)
          )

        updated_entry = %{entry | transient_excluded_providers: MapSet.new()}
        {%{state | keys: Map.put(state.keys, pool_key, updated_entry)}, retry_exclusions}

      _ ->
        {state, excluded_providers}
    end
  end

  defp retry_readiness(state, pool_key, generation, excluded_providers) do
    case Map.get(state.keys, pool_key) do
      %{status: :establishing, establishment_generation: ^generation, retry_token: nil} = entry ->
        attempt = entry.readiness_retries

        delay =
          min(@readiness_retry_base_ms * Integer.pow(2, min(attempt, 6)), @readiness_retry_cap_ms)

        token = make_ref()

        Process.send_after(
          self(),
          {:retry_establish, pool_key, generation, token, excluded_providers},
          delay
        )

        updated = %{entry | readiness_retries: attempt + 1, retry_token: token}
        {:noreply, %{state | keys: Map.put(state.keys, pool_key, updated)}}

      _ ->
        {:noreply, state}
    end
  end

  defp do_handle_subscription_failure(state, pool_key, generation, excluded_providers) do
    max_attempts = 3

    if length(excluded_providers) < max_attempts do
      Logger.info(
        "Retrying upstream establishment for #{inspect(pool_key)} (attempt #{length(excluded_providers) + 1}/#{max_attempts})"
      )

      GenServer.cast(self(), {:establish_upstream, pool_key, generation, excluded_providers})
      {:noreply, state}
    else
      new_state = mark_subscription_failed(state, pool_key, "Max retries exceeded")
      {:noreply, new_state}
    end
  end

  defp mark_subscription_failed(state, key, reason) do
    case state.keys[key] do
      nil ->
        state

      entry ->
        pending_subscribers = Map.get(entry, :pending_subscribers, [])

        removed_pending =
          Enum.count(pending_subscribers, fn waiter ->
            case ClientSubscriptionRegistry.remove_client(
                   state.profile,
                   state.chain_id,
                   waiter.subscription_id
                 ) do
              {:ok, nil} -> false
              {:ok, _key} -> true
            end
          end)

        updated_entry =
          entry
          |> Map.put(:status, :failed)
          |> Map.put(:establishment_generation, make_ref())
          |> settle_pending_subscribers({:error, :upstream_establishment_failed})
          |> Map.update!(:refcount, &max(&1 - removed_pending, 0))

        broadcast_subscription_event(state, %Subscription.Failed{
          ts: System.system_time(:millisecond),
          chain_id: state.chain_id,
          provider_id: entry.provider_constraint || entry.primary_provider_id,
          subscription_type: Subscription.subscription_type(entry.subscription_key),
          reason: reason
        })

        Logger.error("Subscription failed for #{inspect(key)}: #{reason}")

        if updated_entry.refcount == 0 do
          release_entry_upstreams(state, key, entry)
          send(self(), {:stop_coordinator_if_unused, key})

          state
          |> release_coordinator_monitor(key)
          |> Map.update!(:keys, &Map.delete(&1, key))
        else
          %{state | keys: Map.put(state.keys, key, updated_entry)}
        end
    end
  end

  @impl true
  # Events from InstanceSubscriptionManager via InstanceSubscriptionRegistry
  def handle_info({:stream_ingress, token, message}, state) do
    Lasso.Core.Streaming.Ingress.consume(token, fn -> handle_info(message, state) end)
  end

  def handle_info(
        {:instance_subscription_event, instance_id, subscription_key, payload, received_at},
        state
      )
      when is_map(payload) do
    keys =
      Enum.reduce(state.keys, state.keys, fn {pool_key, entry}, keys ->
        provider_id =
          cond do
            entry.subscription_key != subscription_key or entry.status != :active ->
              nil

            entry.instance_id == instance_id ->
              entry.primary_provider_id

            # The manager can publish before the replacement worker replies.
            entry.resubscribe_instance_id == instance_id ->
              entry.resubscribe_provider_id

            Map.get(entry, :transitioning_from_instance_id) == instance_id ->
              entry.transitioning_from

            true ->
              nil
          end

        if provider_id do
          case StreamCoordinator.upstream_event(
                 state.profile,
                 state.chain_id,
                 pool_key,
                 provider_id,
                 nil,
                 payload,
                 received_at
               ) do
            :ok ->
              Map.put(keys, pool_key, note_head(entry, instance_id, payload))

            {:error, _} ->
              ClientSubscriptionRegistry.terminate(
                state.profile,
                state.chain_id,
                pool_key,
                :continuity_exhausted,
                state.profile_admission
              )

              Map.put(keys, pool_key, %{entry | status: :failed})
          end
        else
          keys
        end
      end)

    {:noreply, check_feed_lag(%{state | keys: keys}, instance_id, subscription_key)}
  end

  def handle_info({{:feed_checked, pool_key}, ref, :process, _pid, reason}, state) do
    case state.keys[pool_key] do
      %{feed_check: %{ref: ^ref} = check} = entry ->
        state = put_in(state.keys[pool_key].feed_check, nil)

        if entry.status == :active,
          do: {:noreply, settle_feed_check(state, pool_key, entry, check, reason)},
          else: {:noreply, state}

      _superseded ->
        {:noreply, state}
    end
  end

  # Deferred release of old instance subscription after transition
  def handle_info({:deferred_release, pool_key, old_provider_id, old_instance_id}, state) do
    case Map.get(state.keys, pool_key) do
      %{transitioning_from: ^old_provider_id, transitioning_from_instance_id: ^old_instance_id} =
          entry ->
        release_upstream(
          state,
          pool_key,
          old_provider_id,
          old_instance_id,
          entry.instance_id == old_instance_id
        )

        updated_entry =
          entry
          |> Map.delete(:transitioning_from)
          |> Map.delete(:transitioning_from_instance_id)

        new_state = %{state | keys: Map.put(state.keys, pool_key, updated_entry)}

        Logger.debug(
          "Deferred release of old provider #{old_provider_id} for key #{inspect(pool_key)}"
        )

        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_establish, pool_key, generation, token, excluded_providers}, state) do
    case Map.get(state.keys, pool_key) do
      %{status: :establishing, establishment_generation: ^generation, retry_token: ^token} = entry ->
        updated = %{entry | retry_token: nil}
        new_state = %{state | keys: Map.put(state.keys, pool_key, updated)}
        GenServer.cast(self(), {:establish_upstream, pool_key, generation, excluded_providers})
        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:establishment_result, pool_key, generation, token, owner_pid, provider_id, instance_id,
         excluded_providers, result},
        state
      ) do
    case Map.get(state.keys, pool_key) do
      %{
        status: :establishing,
        establishment_generation: ^generation,
        establishment_attempt_token: ^token,
        establishment_attempt_pid: ^owner_pid
      } = entry ->
        Process.demonitor(entry.establishment_attempt_ref, [:flush])

        cleared_entry = clear_establishment_attempt(entry)
        new_state = %{state | keys: Map.put(state.keys, pool_key, cleared_entry)}

        if not match?({:ok, _}, result),
          do: release_unused(new_state, pool_key, provider_id, instance_id)

        handle_establishment_result(
          new_state,
          pool_key,
          generation,
          excluded_providers,
          cleared_entry,
          provider_id,
          instance_id,
          result
        )

      _stale ->
        release_unused(state, pool_key, provider_id, instance_id)

        {:noreply, state}
    end
  end

  def handle_info(
        {:resubscribe_result, pool_key, token, owner_pid, coordinator_pid, new_provider_id,
         new_instance_id, result},
        state
      ) do
    case Map.get(state.keys, pool_key) do
      %{
        resubscribe_token: ^token,
        resubscribe_pid: ^owner_pid,
        resubscribe_coordinator_pid: ^coordinator_pid
      } = entry ->
        Process.demonitor(entry.resubscribe_ref, [:flush])
        cleared_entry = clear_resubscribe_attempt(entry)
        new_state = %{state | keys: Map.put(state.keys, pool_key, cleared_entry)}

        if not match?({:ok, _}, result),
          do: release_unused(new_state, pool_key, new_provider_id, new_instance_id)

        if match?({:ok, _}, result) and
             not valid_establishment_target?(state, new_provider_id, new_instance_id) do
          release_unused(new_state, pool_key, new_provider_id, new_instance_id)

          send(coordinator_pid, {:subscription_failed, :provider_removed})
          {:noreply, new_state}
        else
          settle_resubscribe(
            new_state,
            pool_key,
            cleared_entry,
            coordinator_pid,
            new_provider_id,
            new_instance_id,
            result
          )
        end

      _stale ->
        release_unused(state, pool_key, new_provider_id, new_instance_id)

        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, owner_pid, _reason}, state) do
    case Enum.find(state.keys, fn {_pool_key, entry} ->
           Map.get(entry, :establishment_attempt_ref) == ref and
             Map.get(entry, :establishment_attempt_pid) == owner_pid
         end) do
      {pool_key, entry} ->
        generation = entry.establishment_generation
        exclusions = Map.get(entry, :establishment_attempt_exclusions, [])
        cleared_entry = clear_establishment_attempt(entry)
        new_state = %{state | keys: Map.put(state.keys, pool_key, cleared_entry)}

        release_unused(
          new_state,
          pool_key,
          entry.establishment_attempt_provider_id,
          entry.establishment_attempt_instance_id
        )

        retry_readiness(new_state, pool_key, generation, exclusions)

      nil ->
        case Enum.find(state.keys, fn {_pool_key, entry} ->
               Map.get(entry, :resubscribe_ref) == ref and
                 Map.get(entry, :resubscribe_pid) == owner_pid
             end) do
          {pool_key, entry} ->
            coordinator_pid = entry.resubscribe_coordinator_pid
            cleared_entry = clear_resubscribe_attempt(entry)
            send(coordinator_pid, {:subscription_failed, :replacement_owner_down})
            new_state = %{state | keys: Map.put(state.keys, pool_key, cleared_entry)}

            release_unused(
              new_state,
              pool_key,
              entry.resubscribe_provider_id,
              entry.resubscribe_instance_id
            )

            {:noreply, new_state}

          nil ->
            case Enum.find(state.coordinator_monitors, fn {_pool_key, monitor} ->
                   monitor.ref == ref and monitor.pid == owner_pid
                 end) do
              {pool_key, _monitor} ->
                ClientSubscriptionRegistry.terminate(
                  state.profile,
                  state.chain_id,
                  pool_key,
                  :continuity_exhausted,
                  state.profile_admission
                )

                {:noreply,
                 %{
                   state
                   | coordinator_monitors: Map.delete(state.coordinator_monitors, pool_key)
                 }}

              nil ->
                {:noreply, state}
            end
        end
    end
  end

  def handle_info(
        {:subscription_establishment_timeout, pool_key, generation, subscription_id, token},
        state
      ) do
    case Map.get(state.keys, pool_key) do
      %{status: :establishing, establishment_generation: ^generation} = entry ->
        case Enum.split_with(Map.get(entry, :pending_subscribers, []), fn waiter ->
               waiter.subscription_id == subscription_id and waiter.token == token
             end) do
          {[waiter], remaining} ->
            GenServer.reply(waiter.from, {:error, :timeout})

            {_removed?, reduced_state} =
              remove_client_subscription(
                %{
                  state
                  | keys: Map.put(state.keys, pool_key, %{entry | pending_subscribers: remaining})
                },
                subscription_id
              )

            {:noreply, reduced_state}

          _ ->
            {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:settle_subscription_established, pool_key, generation}, state) do
    case Map.get(state.keys, pool_key) do
      %{status: :active, establishment_generation: ^generation} = entry ->
        settled_entry = settle_pending_subscribers(entry, :established)
        {:noreply, %{state | keys: Map.put(state.keys, pool_key, settled_entry)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:stop_coordinator_if_unused, pool_key}, state) do
    if Map.has_key?(state.keys, pool_key) do
      {:noreply, state}
    else
      _ = StreamSupervisor.stop_coordinator(state.profile, state.chain_id, pool_key)
      {:noreply, state}
    end
  end

  def handle_info({:ws_connected, provider_id, _connection_id}, state) do
    state = reconcile_read_membership(state)

    new_state =
      Enum.reduce(state.keys, state, fn {pool_key, entry}, acc ->
        should_wake? =
          entry.status == :establishing and entry.retry_token != :wake_pending and
            (is_nil(entry.provider_constraint) or entry.provider_constraint == provider_id)

        if should_wake? do
          Process.send_after(
            self(),
            {:wake_establish, pool_key, entry.establishment_generation},
            @readiness_retry_base_ms
          )

          updated = %{entry | retry_token: :wake_pending}
          %{acc | keys: Map.put(acc.keys, pool_key, updated)}
        else
          acc
        end
      end)

    {:noreply, new_state}
  end

  def handle_info({:wake_establish, pool_key, generation}, state) do
    case Map.get(state.keys, pool_key) do
      %{
        status: :establishing,
        establishment_generation: ^generation,
        retry_token: :wake_pending
      } = entry ->
        updated = %{entry | retry_token: nil}
        GenServer.cast(self(), {:establish_upstream, pool_key, generation, []})
        {:noreply, %{state | keys: Map.put(state.keys, pool_key, updated)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(evt, state)
      when is_struct(evt, Provider.Unhealthy) or
             is_struct(evt, Provider.HealthCheckFailed) or
             is_struct(evt, Provider.WSClosed) or
             is_struct(evt, Provider.WSDisconnected) do
    provider_id = Map.get(evt, :provider_id)

    new_state =
      state.keys
      |> Enum.filter(fn {_key, entry} -> entry.primary_provider_id == provider_id end)
      |> Enum.reduce(state, fn {key, _entry}, acc ->
        dispatch_failover(acc, key, provider_id, pick_next_provider(acc, key, provider_id))
      end)

    {:noreply, new_state}
  end

  # Invalidation from InstanceSubscriptionManager
  def handle_info(
        {:instance_subscription_invalidated, instance_id, subscription_key, reason, signal},
        state
      ) do
    if InstanceSubscriptionRegistry.current_consumer?(instance_id, subscription_key, signal) do
      for {slot, %{subscription_key: ^subscription_key}} <- state.keys do
        release_upstream(state, slot, :all, instance_id)
      end

      InstanceSubscriptionRegistry.unregister_consumer(instance_id, subscription_key)

      handle_info(
        {:instance_subscription_invalidated, instance_id, subscription_key, reason},
        state
      )
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:instance_subscription_invalidated, instance_id, subscription_key, reason},
        state
      ) do
    new_state =
      Enum.reduce(state.keys, state, fn {pool_key, _entry}, acc ->
        entry = Map.fetch!(acc.keys, pool_key)

        if entry.subscription_key == subscription_key do
          cond do
            entry.instance_id == instance_id ->
              handle_subscription_invalidation(
                acc,
                entry.primary_provider_id,
                instance_id,
                pool_key,
                reason
              )

            entry.establishment_attempt_instance_id == instance_id ->
              invalidate_establishing_attempts(acc, instance_id, subscription_key)

            entry.resubscribe_instance_id == instance_id ->
              invalidate_resubscribe_attempts(
                acc,
                entry.resubscribe_provider_id,
                instance_id,
                subscription_key,
                reason
              )

            true ->
              acc
          end
        else
          acc
        end
      end)

    {:noreply, new_state}
  end

  # InstanceSubscriptionManager restarted - schedule async re-establishment for each affected key
  def handle_info({:instance_sub_manager_restarted, instance_id}, state) do
    state = invalidate_establishing_attempts(state, instance_id)

    affected_keys =
      state.keys
      |> Enum.filter(fn {_key, entry} ->
        entry.status == :active and entry.instance_id == instance_id
      end)

    if affected_keys != [] do
      Logger.info(
        "InstanceSubscriptionManager restarted, scheduling re-establishment for #{length(affected_keys)} subscriptions",
        chain_id: state.chain_id,
        instance_id: instance_id
      )

      Enum.each(affected_keys, fn {key, _entry} ->
        Process.send_after(self(), {:reestablish_after_restart, key, instance_id}, 100)
      end)
    end

    {:noreply, state}
  end

  # The coordinator owns replacement and replay; never block this pool waiting
  # for a restarted manager's upstream subscribe call.
  def handle_info({:reestablish_after_restart, key, instance_id}, state) do
    new_state =
      case Map.get(state.keys, key) do
        %{instance_id: ^instance_id, status: :active} = entry ->
          InstanceSubscriptionRegistry.register_consumer(
            instance_id,
            entry.subscription_key
          )

          dispatch_failover(state, key, entry.primary_provider_id, entry.primary_provider_id)

        _ ->
          state
      end

    {:noreply, new_state}
  end

  def handle_info({:ensure_coordinator, key}, state) do
    {:noreply, ensure_coordinator_monitored(state, key)}
  end

  def handle_info({:profile_config_updated, profile}, %{profile: profile} = state),
    do: {:noreply, reconcile_read_membership(state)}

  def handle_info(:reconcile_read_membership, state),
    do: {:noreply, reconcile_read_membership(Map.put(state, :membership_timer, nil))}

  def handle_info(_, state), do: {:noreply, state}

  defp remove_attachment(state, provider, instance) do
    state = invalidate_establishing_attempts(state, instance)
    state = invalidate_resubscribe_attempts(state, provider, instance)

    Enum.reduce(state.keys, state, fn {key, entry}, acc ->
      if entry.status == :active and entry.primary_provider_id == provider and
           entry.instance_id == instance do
        dispatch_failover(acc, key, provider, pick_next_provider(acc, key, provider))
      else
        acc
      end
    end)
  end

  defp invalidate_establishing_attempts(state, instance_id, only_key \\ :all) do
    Enum.reduce(state.keys, state, fn
      {key,
       %{
         status: :establishing,
         establishment_attempt_instance_id: ^instance_id,
         establishment_attempt_pid: owner_pid,
         establishment_attempt_ref: owner_ref,
         subscription_key: subscription_key
       } = entry},
      acc
      when only_key == :all or subscription_key == only_key ->
        Process.demonitor(owner_ref, [:flush])
        Process.exit(owner_pid, :kill)
        updated = clear_establishment_attempt(entry)
        GenServer.cast(self(), {:establish_upstream, key, entry.establishment_generation, []})
        next = %{acc | keys: Map.put(acc.keys, key, updated)}

        release_unused(next, key, entry.establishment_attempt_provider_id, instance_id)

        next

      _, acc ->
        acc
    end)
  end

  defp invalidate_resubscribe_attempts(
         state,
         provider_id,
         instance_id,
         only_key \\ :all,
         reason \\ :provider_removed
       ) do
    Enum.reduce(state.keys, state, fn {key, entry}, acc ->
      if (only_key == :all or entry.subscription_key == only_key) and
           entry.resubscribe_provider_id == provider_id and
           entry.resubscribe_instance_id == instance_id and
           is_pid(entry.resubscribe_pid) do
        Process.demonitor(entry.resubscribe_ref, [:flush])
        Process.exit(entry.resubscribe_pid, :kill)
        send(entry.resubscribe_coordinator_pid, {:subscription_failed, reason})
        updated = clear_resubscribe_attempt(entry)
        next = %{acc | keys: Map.put(acc.keys, key, updated)}
        release_unused(next, key, provider_id, instance_id)
        next
      else
        acc
      end
    end)
  end

  defp handle_subscription_invalidation(
         state,
         provider_id,
         _instance_id,
         pool_key,
         :subscription_stale
       ) do
    state
    |> dispatch_failover(pool_key, provider_id, provider_id)
    |> check_feed(pool_key, :quiet)
  end

  defp handle_subscription_invalidation(state, provider_id, _instance_id, pool_key, reason) do
    Logger.info("Subscription invalidated, failing over",
      chain_id: state.chain_id,
      provider_id: provider_id,
      key: inspect(pool_key),
      reason: reason
    )

    dispatch_failover(
      state,
      pool_key,
      provider_id,
      pick_next_provider(state, pool_key, provider_id)
    )
  end

  # Internal helpers

  defp note_head(
         %{instance_id: instance_id, subscription_key: {:newHeads}} = entry,
         instance_id,
         %{"number" => number}
       ) do
    case Quantity.decode(number) do
      {:ok, height} -> %{entry | last_head: height}
      _invalid -> entry
    end
  end

  defp note_head(entry, _instance_id, _payload), do: entry

  # An observed provider answers a head round with the newest head this feed delivered, so the
  # round's lag is the feed's.
  defp check_feed_lag(state, instance_id, {:newHeads}) do
    now = System.monotonic_time(:millisecond)

    with {:ok, _snapshot, plan} <-
           Selection.capture(state.profile, state.chain_id, state.profile_admission),
         %{^instance_id => %{lag: lag}} when lag > 0 <-
           BlockSyncRegistry.get_head_lags(plan.head_scope),
         max_lag when is_integer(max_lag) and lag >= max_lag <- max_lag(state) do
      for {pool_key, %{status: :active, instance_id: ^instance_id} = entry} <- state.keys,
          entry.subscription_key == {:newHeads} and is_nil(entry.resubscribe_pid),
          is_nil(entry.lag_checked_at) or now - entry.lag_checked_at >= @lag_check_interval_ms,
          reduce: state do
        acc ->
          acc = put_in(acc.keys[pool_key].lag_checked_at, now)
          check_feed(acc, pool_key, :behind)
      end
    else
      _keeping_up -> state
    end
  end

  defp check_feed_lag(state, _instance_id, _logs), do: state

  # Looks for a better provider in a separate process, whose exit reason is the answer. A quiet
  # feed replaces a check for lag, and otherwise the check already running continues.
  defp check_feed(state, pool_key, trigger) do
    entry = state.keys[pool_key]

    if is_nil(entry.feed_check) or (trigger == :quiet and entry.feed_check.trigger == :behind) do
      start_feed_check(state, pool_key, entry, trigger)
    else
      state
    end
  end

  defp start_feed_check(state, pool_key, entry, trigger) do
    candidates =
      state
      |> replacement_channels(pool_key, entry.primary_provider_id, exclude_rate_limited: true)
      |> Enum.filter(&(ChainIdentity.check(&1.instance_id, :ws) == :ok))

    case candidates do
      [] ->
        state

      channels ->
        {_pid, ref} =
          :erlang.spawn_opt(
            fn ->
              exit({:shutdown, find_better(state, pool_key, channels, trigger, entry.last_head)})
            end,
            monitor: [tag: {:feed_checked, pool_key}]
          )

        check = %{
          ref: ref,
          trigger: trigger,
          instance_id: entry.instance_id,
          last_head: entry.last_head
        }

        put_in(state.keys[pool_key].feed_check, check)
    end
  end

  # A feed can go quiet before the pool learns that its subscription was confirmed, so a check
  # of the confirmed provider stands.
  defp feed_check_on(%{feed_check: %{instance_id: instance_id} = check}, instance_id), do: check
  defp feed_check_on(_entry, _instance_id), do: nil

  defp find_better(state, pool_key, channels, trigger, last_head) do
    limits = feed_limits(state)

    channels
    |> HeadFeed.latest_blocks(&request_block(state, &1, &2, &3, &4, &5))
    |> then(&HeadFeed.candidates(trigger, &1, last_head, limits))
    |> Enum.find_value(:none, fn channel ->
      with {:ok, height} <- HeadFeed.first_head(channel, new_heads_timeout_ms(state)),
           true <- HeadFeed.ahead?(trigger, height, last_head, limits),
           {:ok, delivered} <- settled_delivery(state, pool_key, @replay_settle_ms),
           true <- keeps_up?(height, delivered, limits),
           {:ok, source} <- replay_source(state, delivered, height, limits.replay) do
        {:better, channel.provider_id, height, source}
      else
        _no_better -> nil
      end
    end)
  end

  defp request_block(state, scope, chain_id, method, params, opts) do
    opts = %{opts | profile_admission: state.profile_admission}
    RequestPipeline.execute_owned(scope, chain_id, method, params, opts)
  end

  # A quiet stream is being replayed on its own provider while the check runs. Waiting for that
  # leaves only the blocks a move would add.
  defp settled_delivery(state, pool_key, wait_ms) do
    case StreamCoordinator.last_delivered(state.profile, state.chain_id, pool_key) do
      {:error, :recovering} when wait_ms > 0 ->
        Process.sleep(@replay_check_retry_ms)
        settled_delivery(state, pool_key, wait_ms - @replay_check_retry_ms)

      delivered ->
        delivered
    end
  end

  # Replay can take a quiet stream past the target's feed. The target's head was read before
  # that replay settled, so it may trail a little, but not by more than a feed may fall behind.
  defp keeps_up?(_height, nil, _limits), do: true
  defp keeps_up?(height, delivered, limits), do: delivered - height < (limits.max_lag || 1)

  # A move replays the blocks up to the new head one at a time over HTTP, and ends the stream
  # when that fails or takes too long. So the provider that replays them has to serve both ends
  # of the gap first, fast enough to replay it well within the recovery deadline.
  defp replay_source(state, delivered, height, limit) do
    first = min((delivered || height - 1) + 1, height)

    if height - first < limit do
      state.profile
      |> Selection.select_channels(state.chain_id, "eth_getBlockByNumber",
        profile_admission: state.profile_admission,
        strategy: :priority,
        transport: :http,
        exclude_rate_limited: true
      )
      |> Enum.find_value(:error, fn channel ->
        deadline_ms = System.monotonic_time(:millisecond) + @replay_check_ms

        with {:ok, _first_ms} <- read_block(state, channel, first, deadline_ms),
             {:ok, read_ms} <- read_block(state, channel, height, deadline_ms),
             true <- (height - first + 1) * read_ms <= @replay_budget_ms do
          {:ok, channel}
        else
          _unserved_or_slow -> nil
        end
      end)
    else
      :error
    end
  end

  # The provider's HTTP side can serve a new head slightly later than another's feed sends it.
  defp read_block(state, channel, block, deadline_ms) do
    started_ms = System.monotonic_time(:millisecond)

    if started_ms < deadline_ms do
      plan =
        GapFiller.Plan.new(
          state.profile,
          state.chain_id,
          channel,
          self(),
          deadline_ms - started_ms,
          requester: &request_block(state, &1, &2, &3, &4, &5)
        )

      case GapFiller.ensure_blocks(plan, block, block) do
        {:ok, [_block]} ->
          {:ok, System.monotonic_time(:millisecond) - started_ms}

        _unserved ->
          Process.sleep(@replay_check_retry_ms)
          read_block(state, channel, block, deadline_ms)
      end
    else
      :error
    end
  end

  # A quiet feed that has sent a head since the check began has recovered.
  defp settle_feed_check(
         state,
         pool_key,
         entry,
         check,
         {:shutdown, {:better, provider, height, source}}
       ) do
    move? =
      case check.trigger do
        :quiet -> entry.last_head == check.last_head
        :behind -> HeadFeed.ahead?(:behind, height, entry.last_head, feed_limits(state))
      end

    if move? do
      Logger.info("Moving newHeads from #{entry.primary_provider_id} to #{provider}",
        chain_id: state.chain_id,
        reason: check.trigger
      )

      from = entry.primary_provider_id
      StreamCoordinator.move(state.profile, state.chain_id, pool_key, from, provider, source)
      put_in(state.keys[pool_key].last_head, height)
    else
      state
    end
  end

  defp settle_feed_check(state, _pool_key, _entry, _check, _none), do: state

  # The chain keeps growing during a move, so a gap has to leave part of the allowance free.
  defp feed_limits(state),
    do: %{max_lag: max_lag(state), replay: div(state.max_backfill_blocks * 9, 10)}

  # The blocks the chain produces in the time a feed may stay quiet, or nil when nobody states
  # the chain's block time.
  defp max_lag(state) do
    with {:ok, %{block_time_ms: configured}} <-
           ConfigStore.get_chain(state.profile, state.chain_id),
         {source, block_time_ms} when source != :default <-
           HeadEvidence.block_time_ms(state.chain_id, configured) do
      max(div(new_heads_timeout_ms(state), block_time_ms), 1)
    else
      _unknown -> nil
    end
  end

  defp new_heads_timeout_ms(state) do
    case ConfigStore.get_chain(state.profile, state.chain_id) do
      {:ok, %{websocket: %{new_heads_timeout_ms: timeout_ms}}} -> timeout_ms
      _withdrawn -> @establishment_timeout_ms
    end
  end

  defp release_overwritten_transition(state, slot, entry, new_provider, new_instance) do
    with %{transitioning_from: provider, transitioning_from_instance_id: instance} <- entry,
         false <- {provider, instance} == {new_provider, new_instance} do
      release_upstream(state, slot, provider, instance, instance == new_instance)
    end
  end

  defp start_coordinator_for_key(state, pool_key) do
    opts = [
      primary_provider_id: Map.get(state.keys[pool_key] || %{}, :primary_provider_id),
      profile_admission: state.profile_admission,
      dedupe_max_items: state.dedupe_max_items,
      dedupe_max_age_ms: state.dedupe_max_age_ms,
      max_backfill_blocks: state.max_backfill_blocks,
      backfill_timeout: state.backfill_timeout,
      continuity_policy: :strict_abort
    ]

    StreamSupervisor.ensure_coordinator(state.profile, state.chain_id, pool_key, opts)
  end

  defp ensure_coordinator_monitored(state, pool_key) do
    case start_coordinator_for_key(state, pool_key) do
      {:ok, pid} ->
        case Map.get(state.coordinator_monitors, pool_key) do
          %{pid: ^pid} ->
            state

          existing ->
            if existing, do: Process.demonitor(existing.ref, [:flush])
            monitor = %{pid: pid, ref: Process.monitor(pid)}

            %{
              state
              | coordinator_monitors: Map.put(state.coordinator_monitors, pool_key, monitor)
            }
        end

      {:error, _reason} ->
        state
    end
  end

  defp release_coordinator_monitor(state, pool_key) do
    case Map.pop(state.coordinator_monitors, pool_key) do
      {nil, monitors} ->
        %{state | coordinator_monitors: monitors}

      {%{ref: ref}, monitors} ->
        Process.demonitor(ref, [:flush])
        %{state | coordinator_monitors: monitors}
    end
  end

  # Upstream subscriptions route as eth_subscribe requests.
  defp subscription_capture(state),
    do:
      state.profile
      |> Selection.capture(state.chain_id, state.profile_admission)
      |> Selection.route("eth_subscribe")

  defp read_instance_id(state, provider_id) do
    case Selection.provider(subscription_capture(state), provider_id) do
      {:ok, _, provider, _} -> provider.instance_id
      _ -> nil
    end
  end

  # An active source the eth_subscribe route no longer reaches loses its authority to serve:
  # it fails over to a source the route allows, or ends when none is configured for the
  # entry. It keeps serving only while it is still configured and a replacement is not yet
  # available.
  defp reconcile_read_membership(state) do
    case Selection.capture(state.profile, state.chain_id, state.profile_admission) do
      {:ok, _, _} = capture -> reconcile_read_membership(state, capture)
      _unavailable -> state
    end
  end

  defp reconcile_read_membership(state, capture) do
    profile_ids = MapSet.new(Selection.providers(capture), & &1.id)
    members = Selection.providers(Selection.route(capture, "eth_subscribe"))

    Enum.reduce(state.keys, state, fn {key, entry}, acc ->
      if entry.status == :active and
           not Enum.any?(
             members,
             &(&1.id == entry.primary_provider_id and &1.instance_id == entry.instance_id)
           ) do
        configured =
          for provider <- members,
              :ws in provider.transports,
              entry.provider_constraint in [nil, provider.id],
              entry.subscription_key != {:newHeads} or provider.subscribe_new_heads,
              do: provider.id

        primary_configured? =
          configured != [] and MapSet.member?(profile_ids, entry.primary_provider_id)

        replacement =
          pick_next_provider(acc, key, entry.primary_provider_id) ||
            if(not primary_configured?, do: List.first(configured))

        if replacement || not primary_configured?,
          do: dispatch_failover(acc, key, entry.primary_provider_id, replacement),
          else: schedule_membership_reconciliation(acc)
      else
        acc
      end
    end)
  end

  defp schedule_membership_reconciliation(state) do
    if Map.get(state, :membership_timer) do
      state
    else
      Map.put(
        state,
        :membership_timer,
        Process.send_after(self(), :reconcile_read_membership, 1_000)
      )
    end
  end

  defp pick_next_provider(state, pool_key, failed_provider_id) do
    case replacement_channels(state, pool_key, failed_provider_id) do
      [%Channel{provider_id: provider_id} | _rest] -> provider_id
      [] -> nil
    end
  end

  defp replacement_channels(state, pool_key, failed_provider_id, opts \\ []) do
    entry = state.keys[pool_key]
    failed_instance_id = entry.instance_id

    if entry.provider_constraint do
      []
    else
      state.profile
      |> Selection.select_channels(state.chain_id, "eth_subscribe",
        profile_admission: state.profile_admission,
        strategy: :priority,
        transport: :ws,
        exclude: [failed_provider_id],
        requires_subscribe_new_heads: entry.subscription_key == {:newHeads},
        exclude_rate_limited: Keyword.get(opts, :exclude_rate_limited, false)
      )
      |> Enum.filter(fn %Channel{provider_id: provider_id} ->
        candidate_instance_id =
          read_instance_id(state, provider_id)

        not is_nil(candidate_instance_id) and candidate_instance_id != failed_instance_id
      end)
      |> prefer_live_feeds(entry.subscription_key)
    end
  end

  defp dispatch_failover(state, pool_key, failed_provider_id, nil) do
    StreamCoordinator.provider_unhealthy(
      state.profile,
      state.chain_id,
      pool_key,
      failed_provider_id,
      nil
    )

    case Map.get(state.keys, pool_key) do
      nil ->
        state

      entry ->
        release_entry_upstreams(state, pool_key, entry)

        updated =
          %{entry | status: :failed, primary_provider_id: nil, instance_id: nil}
          |> Map.drop([:transitioning_from, :transitioning_from_instance_id])

        %{state | keys: Map.put(state.keys, pool_key, updated)}
    end
  end

  defp dispatch_failover(state, key, failed_provider_id, new_provider_id)
       when is_binary(new_provider_id) do
    StreamCoordinator.provider_unhealthy(
      state.profile,
      state.chain_id,
      key,
      failed_provider_id,
      new_provider_id
    )

    state
  end

  defp maybe_drop_upstream_refs(state, _key, count) when not is_integer(count) or count <= 0,
    do: state

  defp maybe_drop_upstream_refs(state, key, count) do
    case Map.get(state.keys, key) do
      nil ->
        state

      %{refcount: refcount} = entry when count >= refcount ->
        one_ref_entry = %{entry | refcount: 1}

        maybe_drop_upstream_when_unref(
          %{state | keys: Map.put(state.keys, key, one_ref_entry)},
          key
        )

      entry ->
        updated = %{entry | refcount: entry.refcount - count}
        %{state | keys: Map.put(state.keys, key, updated)}
    end
  end

  defp maybe_drop_upstream_when_unref(state, pool_key) do
    case Map.get(state.keys, pool_key) do
      nil ->
        state

      %{refcount: 1} = entry ->
        release_entry_upstreams(state, pool_key, entry)
        _entry = settle_pending_subscribers(entry, {:error, :subscription_inactive})
        send(self(), {:stop_coordinator_if_unused, pool_key})

        state
        |> release_coordinator_monitor(pool_key)
        |> Map.update!(:keys, &Map.delete(&1, pool_key))

      entry ->
        updated = %{entry | refcount: entry.refcount - 1}
        %{state | keys: Map.put(state.keys, pool_key, updated)}
    end
  end

  defp release_entry_upstreams(state, slot, entry) do
    for pid <- [entry.establishment_attempt_pid, entry.resubscribe_pid],
        is_pid(pid),
        do: Process.exit(pid, :kill)

    for {instance, key} <- Registry.keys(InstanceSubscriptionRegistry, self()),
        key == entry.subscription_key do
      release_upstream(state, slot, :all, instance)
    end
  end

  defp release_upstream(state, slot, provider, instance, keep_registration? \\ false) do
    InstanceSubscriptionManager.release(
      instance,
      slot,
      provider,
      ConfigStore.route_generation()
    )

    key = subscription_key(slot)

    unless keep_registration? or event_consumer_elsewhere?(state, slot, instance, key) do
      InstanceSubscriptionRegistry.unregister_consumer(instance, key)
    end
  end

  defp release_unused(state, slot, provider, instance) do
    entry = state.keys[slot]
    attachment = {provider, instance}

    unless entry &&
             attachment in [
               {entry.primary_provider_id, entry.instance_id},
               {entry[:transitioning_from], entry[:transitioning_from_instance_id]},
               {entry.establishment_attempt_provider_id, entry.establishment_attempt_instance_id},
               {entry.resubscribe_provider_id, entry.resubscribe_instance_id}
             ] do
      release_upstream(state, slot, provider, instance, consumes_instance?(entry, instance))
    end
  end

  defp event_consumer_elsewhere?(state, slot, instance, key) do
    Enum.any?(state.keys, fn {other, entry} ->
      other != slot and entry.subscription_key == key and consumes_instance?(entry, instance)
    end)
  end

  defp consumes_instance?(nil, _instance), do: false

  defp consumes_instance?(entry, instance),
    do:
      instance in [
        entry.instance_id,
        Map.get(entry, :transitioning_from_instance_id),
        entry.establishment_attempt_instance_id,
        entry.resubscribe_instance_id
      ]

  defp remove_client_subscription(state, subscription_id) do
    case ClientSubscriptionRegistry.remove_client(state.profile, state.chain_id, subscription_id) do
      {:ok, nil} -> {false, state}
      {:ok, key} -> {true, maybe_drop_upstream_when_unref(state, key)}
    end
  end

  defp add_pending_subscriber(state, pool_key, subscription_id, from, deadline_us) do
    entry = state.keys[pool_key]
    token = make_ref()
    timeout_ms = establishment_timeout_ms(deadline_us)

    timer_ref =
      Process.send_after(
        self(),
        {:subscription_establishment_timeout, pool_key, entry.establishment_generation,
         subscription_id, token},
        timeout_ms
      )

    waiter = %{
      subscription_id: subscription_id,
      from: from,
      token: token,
      timer_ref: timer_ref,
      deadline_us: deadline_us
    }

    pending = [waiter | Map.get(entry, :pending_subscribers, [])]
    %{state | keys: Map.put(state.keys, pool_key, Map.put(entry, :pending_subscribers, pending))}
  end

  defp settle_pending_subscribers(entry, outcome) do
    Enum.each(Map.get(entry, :pending_subscribers, []), fn waiter ->
      Process.cancel_timer(waiter.timer_ref)

      reply =
        case outcome do
          :established -> {:ok, waiter.subscription_id}
          {:error, reason} -> {:error, reason}
        end

      GenServer.reply(waiter.from, reply)
    end)

    Map.put(entry, :pending_subscribers, [])
  end

  defp establishment_timeout_ms(deadline_us) when is_integer(deadline_us) do
    remaining = div(deadline_us - System.monotonic_time(:microsecond) + 999, 1_000)
    max(min(remaining, @establishment_timeout_ms), 0)
  end

  defp establishment_timeout_ms(_deadline_us), do: @establishment_timeout_ms

  defp establishment_attempt_timeout(entry) do
    now_us = System.monotonic_time(:microsecond)

    entry
    |> Map.get(:pending_subscribers, [])
    |> Enum.map(fn
      %{deadline_us: deadline_us} when is_integer(deadline_us) ->
        max(div(deadline_us - now_us + 999, 1_000), 1)

      _waiter ->
        @establishment_timeout_ms
    end)
    |> Enum.min(fn -> @establishment_timeout_ms end)
    |> min(@establishment_timeout_ms)
  end

  defp clear_establishment_attempt(entry) do
    %{
      entry
      | establishment_attempt_token: nil,
        establishment_attempt_pid: nil,
        establishment_attempt_ref: nil,
        establishment_attempt_provider_id: nil,
        establishment_attempt_instance_id: nil,
        establishment_attempt_exclusions: []
    }
  end

  defp settle_resubscribe(
         state,
         pool_key,
         entry,
         coordinator_pid,
         new_provider_id,
         new_instance_id,
         {:ok, _status}
       ) do
    old_provider_id = entry.primary_provider_id
    old_instance_id = entry.instance_id
    subscription_key = entry.subscription_key
    InstanceSubscriptionRegistry.register_consumer(new_instance_id, subscription_key)

    release_overwritten_transition(
      state,
      pool_key,
      entry,
      new_provider_id,
      new_instance_id
    )

    if old_instance_id == new_instance_id and old_provider_id != new_provider_id do
      release_upstream(state, pool_key, old_provider_id, old_instance_id, true)
    end

    transition_fields =
      if old_instance_id && old_instance_id != new_instance_id do
        %{
          transitioning_from: old_provider_id,
          transitioning_from_instance_id: old_instance_id
        }
      else
        %{}
      end

    updated_entry =
      entry
      |> Map.drop([:transitioning_from, :transitioning_from_instance_id])
      |> Map.merge(%{
        primary_provider_id: new_provider_id,
        instance_id: new_instance_id,
        status: :active,
        feed_check: feed_check_on(entry, new_instance_id)
      })
      |> Map.merge(transition_fields)

    new_state = %{state | keys: Map.put(state.keys, pool_key, updated_entry)}
    send(coordinator_pid, {:subscription_confirmed, new_provider_id, nil})

    if old_instance_id && old_instance_id != new_instance_id do
      Process.send_after(
        self(),
        {:deferred_release, pool_key, old_provider_id, old_instance_id},
        5_000
      )
    end

    {:noreply, new_state}
  end

  defp settle_resubscribe(
         state,
         pool_key,
         _entry,
         coordinator_pid,
         new_provider_id,
         _new_instance_id,
         {:error, reason}
       ) do
    Logger.error(
      "Resubscription failed for #{inspect(pool_key)} to #{new_provider_id}: #{inspect(reason)}"
    )

    send(coordinator_pid, {:subscription_failed, reason})
    {:noreply, state}
  end

  defp clear_resubscribe_attempt(entry) do
    %{
      entry
      | resubscribe_token: nil,
        resubscribe_pid: nil,
        resubscribe_ref: nil,
        resubscribe_coordinator_pid: nil,
        resubscribe_provider_id: nil,
        resubscribe_instance_id: nil
    }
  end

  defp subscription_key({:route, _provider_id, key}), do: key
  defp subscription_key(key), do: key

  defp remove_owned_client_subscription(state, subscription_id, nil, _client_pid, nil) do
    {removed?, state} = remove_client_subscription(state, subscription_id)
    {:ok, removed?, state}
  end

  defp remove_owned_client_subscription(
         state,
         subscription_id,
         request_owner_pid,
         client_pid,
         deadline_us
       ) do
    case ClientSubscriptionRegistry.remove_client_owned(
           state.profile,
           state.chain_id,
           subscription_id,
           request_owner_pid,
           client_pid,
           deadline_us
         ) do
      {:ok, nil} ->
        {:ok, false, state}

      {:ok, key} ->
        {:ok, true, maybe_drop_upstream_when_unref(state, key)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp broadcast_subscription_event(state, event) do
    topic = Lasso.Topics.subscription_event(state.profile, state.chain_id)
    Phoenix.PubSub.broadcast(Lasso.PubSub, topic, event)
  end

  defp pool_key(subscription_key, nil), do: subscription_key
  defp pool_key(subscription_key, provider_id), do: {:route, provider_id, subscription_key}

  defp generate_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
end
