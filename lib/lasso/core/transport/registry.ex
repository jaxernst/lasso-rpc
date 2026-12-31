defmodule Lasso.RPC.TransportRegistry do
  @moduledoc """
  Registry for managing transport channels across different providers and protocols.

  This module provides a unified interface for opening, managing, and selecting
  channels (HTTP pools, WebSocket connections) for different providers and transports.
  It acts as the bridge between the transport-agnostic RequestPipeline and the
  concrete transport implementations.

  Each provider can have multiple transport channels:
  - HTTP channel (connection pool)
  - WebSocket channel (persistent connection)

  The registry maintains channel lifecycle, health status, and provides
  channel selection capabilities for the routing logic.

  ## Architecture

  TransportRegistry uses a two-tier storage model for optimal performance:

  1. **GenServer state** (authoritative): Stores channels map and capabilities.
     All writes go through GenServer to ensure serialization.

  2. **ETS cache** (read-optimized): Provides lockless reads for hot-path lookups.
     The cache is kept in sync via `cache_channel/4` and `uncache_channel/3`.

  The ETS table (`:transport_channel_cache`) is created by `Lasso.Application`
  at startup and owned by the Application process (which never dies). This keeps
  the table alive for the lifetime of the application while TransportRegistry
  manages its contents.

  ## WebSocket Lifecycle Invariant

  For WebSocket channels, **cache presence implies the WebSocket is connected**.
  This is enforced by PubSub event handling:

  - On `:ws_connected` → channel is created and cached
  - On `:ws_disconnected` or `:ws_closed` → channel is removed and uncached

  This allows Selection to efficiently check WS availability via ETS lookup
  rather than calling each WSConnection process. If a stale channel reference
  is returned (race condition), the circuit breaker handles the failure gracefully
  on first request attempt.

  ## Responsibilities

  - Lazy channel opening (on-demand)
  - Channel health monitoring
  - Capability caching (supported methods, subscription support)
  - Channel lifecycle management
  - ETS cache coherence

  ## Not Responsible For

  - Provider health/availability (see CandidateListing + :lasso_instance_state ETS)
  - Provider selection strategy (see Selection)
  """

  use GenServer
  require Logger

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.ConfiguredValues
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.{Catalog, InstanceId, InstanceState}
  alias Lasso.RPC.{Channel, RoutingPlan}

  # ETS table for lockless channel lookups in hot path
  @channel_cache_table :transport_channel_cache

  defstruct [
    :profile,
    :chain_id,
    # Map of provider_id => %{http: channel, ws: channel}
    :channels,
    # Map of {provider_id, transport} => capabilities
    :capabilities
  ]

  @default_profile "public"
  @registry_call_us 5_000_000
  @first_connect_poll_ms 5

  @type profile :: String.t()
  @type chain_id :: pos_integer()
  @type chain_identifier :: chain_id | String.t()
  @type provider_id :: String.t()
  @type transport :: :http | :ws
  @type channel_map :: %{transport => Channel.t()}

  @doc """
  Starts the TransportRegistry for a profile/chain pair.
  """
  @spec start_link(
          {profile, chain_id, map()}
          | {profile, String.t(), map()}
          | {String.t(), map()}
        ) :: GenServer.on_start()
  def start_link({profile, chain_id, chain_config})
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.start_link(__MODULE__, {profile, chain_id, chain_config},
      name: canonical_via_name(profile, chain_id)
    )
  end

  def start_link({profile, chain_identifier, chain_config})
      when is_binary(profile) and is_binary(chain_identifier) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier, chain_config) do
      GenServer.start_link(
        __MODULE__,
        {profile, chain_id, chain_config, chain_identifier},
        name: canonical_via_name(profile, chain_id)
      )
    end
  end

  def start_link({chain_identifier, chain_config}) when is_binary(chain_identifier) do
    start_link({@default_profile, chain_identifier, chain_config})
  end

  @doc """
  Gets or opens a channel for a provider and transport.

  This function uses a two-tier lookup strategy for optimal performance:

  1. **Fast path (ETS)**: First checks the ETS cache for lockless reads (~100ns)
  2. **Slow path (GenServer)**: On cache miss, falls back to GenServer.call to
     create the channel and populate the cache

  Once a channel is cached, subsequent lookups are instant ETS reads.

  ## Cache Coherence

  The ETS cache is kept in sync with the GenServer state:
  - Channels are cached when created via `create_channel/4`
  - Channels are uncached when removed via `remove_channel/3`
  - WebSocket channels are automatically uncached on disconnect
    (via PubSub events: `:ws_disconnected`, `:ws_closed`)

  **Important**: For WS channels, cache presence implies the WebSocket is connected.
  Stale channel references are handled gracefully by the circuit breaker on
  first failed request.

  Returns {:ok, channel} or {:error, reason}.
  """
  @spec get_channel(profile, chain_id, provider_id, transport, keyword()) ::
          {:ok, Channel.t()} | {:error, term()}
  def get_channel(profile, chain_id, provider_id, transport, opts \\ [])

  def get_channel(profile, chain_id, provider_id, transport, opts)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and
             is_binary(provider_id) and is_atom(transport) do
    get_canonical_channel(profile, chain_id, provider_id, transport, opts)
  end

  def get_channel(profile, chain_identifier, provider_id, transport, opts)
      when is_binary(profile) and is_binary(chain_identifier) and is_binary(provider_id) and
             is_atom(transport) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      get_channel(profile, chain_id, provider_id, transport, opts)
    end
  end

  @doc false
  @spec get_channel_from_plan(RoutingPlan.t(), map(), transport(), binary(), keyword()) ::
          {:ok, Channel.t()} | {:error, term()}
  def get_channel_from_plan(
        %RoutingPlan{} = plan,
        %{
          id: provider_id,
          instance_id: instance_id,
          config: provider_config,
          route_generation: generation
        },
        transport,
        method,
        opts \\ []
      )
      when is_binary(provider_id) and is_binary(instance_id) and is_map(provider_config) and
             generation == plan.generation and transport in [:http, :ws] and is_binary(method) do
    get_canonical_channel(
      plan.profile,
      plan.chain_id,
      provider_id,
      transport,
      Keyword.take(opts, [:deadline_us, :await_connect]) ++
        [
          method: method,
          provider_config: provider_config,
          instance_id: instance_id,
          route_generation: generation
        ]
    )
  end

  @doc "Looks up a compatible published channel without starting or waiting for an open."
  @spec get_cached_channel_from_plan(RoutingPlan.t(), map(), transport(), binary()) ::
          {:ok, Channel.t()} | {:error, :channel_uncached}
  def get_cached_channel_from_plan(%RoutingPlan{} = plan, candidate, transport, method)
      when candidate.route_generation == plan.generation do
    cached_channel(plan.profile, plan.chain_id, candidate.id, transport,
      method: method,
      provider_config: candidate.config,
      instance_id: candidate.instance_id,
      route_generation: plan.generation
    )
  end

  @doc """
  Describes a route's channel as `get_channel_from_plan/5` would bind it, without opening one, for
  checks that read only its identity and declarations. It cannot send.
  """
  @spec describe_channel_from_plan(RoutingPlan.t(), map(), transport()) :: Channel.t()
  def describe_channel_from_plan(%RoutingPlan{} = plan, candidate, transport) do
    Channel.new(plan.profile, plan.chain_id, candidate.id, transport, nil, nil,
      instance_id: candidate.instance_id,
      route_generation: plan.generation,
      learning_subject:
        learning_subject_for(plan.profile, plan.chain_id, transport, candidate.config),
      template_provider_config: template_provider_config(candidate.config),
      provider_capabilities: Map.get(candidate.config, :capabilities)
    )
  end

  defp cached_channel(profile, chain_id, provider_id, transport, opts) do
    cache_key = {profile, chain_id, provider_id, transport}

    case :ets.lookup(@channel_cache_table, cache_key) do
      [{^cache_key, channel}] ->
        if route_identity_matches?(channel, opts) and
             reusable_after_pending_cleanup?(profile, chain_id, provider_id, channel),
           do: {:ok, bind_route_context(channel, opts)},
           else: {:error, :channel_uncached}

      [] ->
        {:error, :channel_uncached}
    end
  end

  defp get_canonical_channel(profile, chain_id, provider_id, transport, opts) do
    cache_key = {profile, chain_id, provider_id, transport}

    case :ets.lookup(@channel_cache_table, cache_key) do
      [{^cache_key, channel}] ->
        if route_identity_matches?(channel, opts) and
             reusable_after_pending_cleanup?(profile, chain_id, provider_id, channel),
           do: {:ok, bind_route_context(channel, opts)},
           else: do_get_channel(profile, chain_id, provider_id, transport, opts)

      [] ->
        do_get_channel(profile, chain_id, provider_id, transport, opts)
    end
  end

  defp reusable_after_pending_cleanup?(profile, chain_id, provider_id, channel) do
    key = {profile, chain_id, provider_id, channel.instance_id}

    Enum.all?(:ets.lookup(:lasso_runtime_provider_cleanup, key), fn {_, removal_generation, _} ->
      channel.route_generation > removal_generation
    end)
  end

  defp do_get_channel(profile, chain_id, provider_id, transport, opts) do
    deadline_us = opts[:deadline_us] || System.monotonic_time(:microsecond) + @registry_call_us

    if transport == :ws and opts[:await_connect],
      do: await_first_connect(opts[:instance_id], deadline_us)

    case remaining_ms(deadline_us) do
      0 ->
        {:error, :registry_timeout}

      timeout ->
        GenServer.call(
          canonical_via_name(profile, chain_id),
          {:get_channel, provider_id, transport, opts},
          min(timeout, div(@registry_call_us, 1_000))
        )
    end
  catch
    :exit, {:noproc, _} -> {:error, :registry_unavailable}
    :exit, {:timeout, _} -> {:error, :registry_timeout}
  end

  defp remaining_ms(deadline_us),
    do: max(div(deadline_us - System.monotonic_time(:microsecond) + 999, 1_000), 0)

  # A socket still on its first connect is about to become usable, so a caller that can use
  # no other transport (`await_connect: true`) waits for it within its own deadline rather
  # than being refused as having no channel. Other callers are refused at once and use HTTP.
  # A socket that has failed or dropped since is refused at once so routing can move on.
  defp await_first_connect(instance_id, deadline_us) when is_binary(instance_id) do
    with %{status: :connecting} <- InstanceState.read_ws_status(instance_id),
         wait when wait > 0 <- min(remaining_ms(deadline_us), @first_connect_poll_ms) do
      Process.sleep(wait)
      await_first_connect(instance_id, deadline_us)
    end
  end

  defp await_first_connect(_instance_id, _deadline_us), do: :ok

  @doc """
  Pre-warms channels for a provider by creating configured transports that are viable.

  HTTP is created if url/http_url is configured. WS is created only if ws_url is
  configured and the WS connection is currently established.

  Accepts optional profile as first argument (defaults to the canonical default profile).
  """
  @spec initialize_provider_channels(profile, chain_id, provider_id, map()) ::
          :ok | {:error, term()}
  def initialize_provider_channels(profile, chain_id, provider_id, provider_config)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(
      canonical_via_name(profile, chain_id),
      {:initialize_provider_channels, provider_id, provider_config}
    )
  end

  def initialize_provider_channels(profile, chain_identifier, provider_id, provider_config)
      when is_binary(profile) and is_binary(chain_identifier) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      initialize_provider_channels(profile, chain_id, provider_id, provider_config)
    end
  end

  @spec initialize_provider_channels(pos_integer() | String.t(), provider_id, map()) ::
          :ok | {:error, term()}
  def initialize_provider_channels(chain_identifier, provider_id, provider_config) do
    initialize_provider_channels(@default_profile, chain_identifier, provider_id, provider_config)
  end

  @spec list_provider_channels(profile, chain_id, provider_id) :: [{transport, Channel.t()}]
  def list_provider_channels(profile, chain_id, provider_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.call(
      canonical_via_name(profile, chain_id),
      {:list_provider_channels, provider_id}
    )
  end

  def list_provider_channels(profile, chain_identifier, provider_id)
      when is_binary(profile) and is_binary(chain_identifier) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      list_provider_channels(profile, chain_id, provider_id)
    end
  end

  @spec list_provider_channels(pos_integer() | String.t(), provider_id) ::
          [{transport, Channel.t()}] | {:error, term()}
  def list_provider_channels(chain_identifier, provider_id) do
    list_provider_channels(@default_profile, chain_identifier, provider_id)
  end

  @spec get_candidate_channels(profile, chain_id, map()) :: [Channel.t()]
  def get_candidate_channels(profile, chain_id, filters)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and is_map(filters) do
    GenServer.call(
      canonical_via_name(profile, chain_id),
      {:get_candidate_channels, filters}
    )
  end

  def get_candidate_channels(profile, chain_identifier, filters)
      when is_binary(profile) and is_binary(chain_identifier) and is_map(filters) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      get_candidate_channels(profile, chain_id, filters)
    end
  end

  @spec get_candidate_channels(pos_integer() | String.t(), map()) ::
          [Channel.t()] | {:error, term()}
  def get_candidate_channels(chain_identifier, filters \\ %{}) do
    get_candidate_channels(@default_profile, chain_identifier, filters)
  end

  @spec refresh_capabilities(profile, chain_id, provider_id, transport) :: :ok
  def refresh_capabilities(profile, chain_id, provider_id, transport)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.cast(
      canonical_via_name(profile, chain_id),
      {:refresh_capabilities, provider_id, transport}
    )
  end

  def refresh_capabilities(profile, chain_identifier, provider_id, transport)
      when is_binary(profile) and is_binary(chain_identifier) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      refresh_capabilities(profile, chain_id, provider_id, transport)
    end
  end

  @spec refresh_capabilities(pos_integer() | String.t(), provider_id, transport) ::
          :ok | {:error, term()}
  def refresh_capabilities(chain_identifier, provider_id, transport) do
    refresh_capabilities(@default_profile, chain_identifier, provider_id, transport)
  end

  @spec close_channel(profile, chain_id, provider_id, transport) :: :ok
  def close_channel(profile, chain_id, provider_id, transport)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    GenServer.cast(
      canonical_via_name(profile, chain_id),
      {:close_channel, provider_id, transport}
    )
  end

  def close_channel(profile, chain_identifier, provider_id, transport)
      when is_binary(profile) and is_binary(chain_identifier) do
    with {:ok, chain_id} <- resolve_chain_id(profile, chain_identifier) do
      close_channel(profile, chain_id, provider_id, transport)
    end
  end

  @spec close_channel(pos_integer() | String.t(), provider_id, transport) ::
          :ok | {:error, term()}
  def close_channel(chain_identifier, provider_id, transport) do
    close_channel(@default_profile, chain_identifier, provider_id, transport)
  end

  @spec close_channel_sync(profile, chain_id, provider_id, transport) ::
          :ok | {:error, {:channel_close_exit, term()}}
  def close_channel_sync(profile, chain_id, provider_id, transport)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    close_channel_sync(profile, chain_id, provider_id, transport, :infinity)
  end

  @spec close_channel_sync(
          profile,
          chain_id,
          provider_id,
          transport,
          non_neg_integer() | :infinity
        ) ::
          :ok | {:error, {:channel_close_exit, term()}}
  def close_channel_sync(profile, chain_id, provider_id, transport, max_generation)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    close_channel_sync(profile, chain_id, provider_id, transport, max_generation, 2_000)
  end

  @doc false
  @spec close_channel_sync(
          profile,
          chain_id,
          provider_id,
          transport,
          non_neg_integer() | :infinity,
          timeout()
        ) ::
          :ok | {:error, {:channel_close_exit, term()}}
  def close_channel_sync(profile, chain_id, provider_id, transport, max_generation, timeout) do
    GenServer.call(
      canonical_via_name(profile, chain_id),
      {:close_channel, provider_id, transport, max_generation},
      timeout
    )
  catch
    :exit, {:noproc, _} -> :ok
    :exit, reason -> {:error, {:channel_close_exit, reason}}
  end

  # GenServer implementation

  # A crash report names each provider's transports, not its channels' addresses, headers or
  # configured values, and shows its last message and exit reason with those values replaced.
  @impl true
  def format_status(%{state: %__MODULE__{channels: channels} = state} = status)
      when is_map(channels) do
    values =
      for {_id, by_transport} <- channels,
          {_transport, %{instance_id: id}} <- by_transport,
          is_binary(id),
          value <- Catalog.configured_values(id),
          do: value

    Map.new(status, fn
      {:state, _state} ->
        {:state, %{state | channels: Map.new(channels, &{elem(&1, 0), Map.keys(elem(&1, 1))})}}

      {key, value} when key in [:message, :reason, :log] ->
        {key, ConfiguredValues.mask(value, values)}

      entry ->
        entry
    end)
  end

  def format_status(status), do: status

  @impl true
  def init({profile, chain_id, chain_config, legacy_chain_name})
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 and
             is_binary(legacy_chain_name) do
    {:ok, _} =
      Registry.register(
        Lasso.Registry,
        {:transport_registry, profile, legacy_chain_name},
        nil
      )

    init({profile, chain_id, chain_config})
  end

  def init({profile, chain_id, _chain_config})
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    state = %__MODULE__{
      profile: profile,
      chain_id: chain_id,
      channels: %{},
      capabilities: %{}
    }

    Lasso.Core.Streaming.InstanceEventBus.subscribe(Lasso.Topics.ws_connection(profile, chain_id))

    {:ok, state}
  end

  @impl true
  def handle_call({:get_channel, provider_id, transport, opts}, _from, state) do
    case get_existing_channel(state, provider_id, transport) do
      {:ok, channel} ->
        if route_identity_matches?(channel, opts) and Channel.healthy?(channel) and
             reusable_after_pending_cleanup?(
               state.profile,
               state.chain_id,
               provider_id,
               channel
             ) do
          {:reply, {:ok, bind_route_context(channel, opts)}, state}
        else
          new_state = remove_channel(state, provider_id, transport)

          case create_channel(new_state, provider_id, transport, opts) do
            {:ok, channel, updated_state} ->
              {:reply, {:ok, channel}, updated_state}

            {:error, reason} ->
              {:reply, {:error, reason}, new_state}
          end
        end

      {:error, :not_found} ->
        case create_channel(state, provider_id, transport, opts) do
          {:ok, channel, updated_state} ->
            {:reply, {:ok, channel}, updated_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl true
  def handle_call({:initialize_provider_channels, provider_id, provider_config}, _from, state) do
    # HTTP pre-warm if configured
    {result, state} =
      if is_binary(Map.get(provider_config, :url)) or
           is_binary(Map.get(provider_config, :http_url)) do
        case create_channel(state, provider_id, :http, provider_config: provider_config) do
          {:ok, _chan, updated_state} ->
            Logger.info("TransportRegistry: HTTP channel created for #{provider_id}")
            {:ok, updated_state}

          {:error, reason} ->
            case reason do
              :no_http_config ->
                Logger.debug("TransportRegistry: No HTTP URL configured for #{provider_id}")

              _ ->
                Logger.warning(
                  "TransportRegistry: Failed to create HTTP channel for #{provider_id}: #{inspect(reason)}"
                )
            end

            {{:error, reason}, state}
        end
      else
        Logger.debug("TransportRegistry: No HTTP URL configured for #{provider_id}")
        {:ok, state}
      end

    # WS channels are created on ws_connected events to avoid races
    {:reply, result, state}
  end

  @impl true
  def handle_call({:list_provider_channels, provider_id}, _from, state) do
    channels = Map.get(state.channels, provider_id, %{})
    channel_list = Enum.to_list(channels)
    {:reply, channel_list, state}
  end

  @impl true
  def handle_call({:close_channel, provider_id, transport}, _from, state) do
    new_state = remove_channel(state, provider_id, transport)
    {:reply, :ok, new_state}
  end

  def handle_call({:close_channel, provider_id, transport, max_generation}, _from, state) do
    new_state =
      case get_existing_or_cached_channel(state, provider_id, transport) do
        {:ok, %Channel{}} when max_generation == :infinity ->
          remove_channel(state, provider_id, transport)

        {:ok, %Channel{route_generation: generation}}
        when is_integer(generation) and is_integer(max_generation) and
               generation <= max_generation ->
          remove_channel(state, provider_id, transport)

        {:ok, %Channel{route_generation: nil}} ->
          remove_channel(state, provider_id, transport)

        _ ->
          state
      end

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:get_candidate_channels, filters}, _from, state) do
    candidates = build_candidate_list(state, filters)
    {:reply, candidates, state}
  end

  @impl true
  def handle_cast({:refresh_capabilities, provider_id, transport}, state) do
    case get_existing_channel(state, provider_id, transport) do
      {:ok, channel} ->
        capabilities = Channel.get_capabilities(channel)
        key = {provider_id, transport}
        new_capabilities = Map.put(state.capabilities, key, capabilities)
        new_state = %{state | capabilities: new_capabilities}
        {:noreply, new_state}

      {:error, :not_found} ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:close_channel, provider_id, transport}, state) do
    new_state = remove_channel(state, provider_id, transport)
    {:noreply, new_state}
  end

  @impl true
  def handle_info({:ws_connected, provider_id, _connection_id}, state) do
    handle_ws_connected(provider_id, state)
  end

  @impl true
  def handle_info({:ws_closed, provider_id, _code, _jerr}, state) do
    new_state = remove_channel(state, provider_id, :ws)
    {:noreply, new_state}
  end

  @impl true
  def handle_info({:ws_disconnected, provider_id, _jerr}, state) do
    new_state = remove_channel(state, provider_id, :ws)
    {:noreply, new_state}
  end

  @impl true
  def handle_info({:ws_stable, _provider_id}, state), do: {:noreply, state}

  @impl true
  def handle_info({_event, _provider_id, _jerr}, state), do: {:noreply, state}

  # Private helper for ws_connected handling
  defp handle_ws_connected(provider_id, state) do
    # Create WS channel on connect (idempotent)
    new_state =
      case create_channel(state, provider_id, :ws, []) do
        {:ok, _ch, s} -> s
        {:error, _} -> state
      end

    {:noreply, new_state}
  end

  # Private functions

  defp get_existing_channel(state, provider_id, transport) do
    case get_in(state.channels, [provider_id, transport]) do
      nil -> {:error, :not_found}
      channel -> {:ok, channel}
    end
  end

  defp get_existing_or_cached_channel(state, provider_id, transport) do
    case get_existing_channel(state, provider_id, transport) do
      {:ok, channel} ->
        {:ok, channel}

      {:error, :not_found} ->
        key = {state.profile, state.chain_id, provider_id, transport}

        case :ets.lookup(@channel_cache_table, key) do
          [{^key, channel}] -> {:ok, channel}
          [] -> {:error, :not_found}
        end
    end
  end

  defp create_channel(state, provider_id, transport, opts) do
    case resolve_provider_config(state, provider_id, opts) do
      {:ok, provider_config, route_generation} ->
        transport_module = get_transport_module(transport)

        channel_opts =
          opts
          |> Keyword.put(:provider_id, provider_id)
          |> Keyword.put(:profile, state.profile)
          |> Keyword.put(:chain_id, state.chain_id)

        with {:ok, instance_id} <- physical_instance_id(state, provider_config, opts),
             {:ok, raw_channel} <-
               open_transport(
                 transport,
                 transport_module,
                 provider_config,
                 Keyword.put(channel_opts, :instance_id, instance_id)
               ) do
          channel =
            Channel.new(
              state.profile,
              state.chain_id,
              provider_id,
              transport,
              raw_channel,
              transport_module,
              instance_id: instance_id,
              route_generation: route_generation,
              learning_subject:
                learning_subject_for(state.profile, state.chain_id, transport, provider_config),
              template_provider_config: template_provider_config(provider_config),
              provider_capabilities: Map.get(provider_config, :capabilities)
            )

          if route_identity_matches?(channel, opts) do
            updated_channels =
              Map.update(state.channels, provider_id, %{}, fn provider_channels ->
                Map.put(provider_channels, transport, channel)
              end)

            new_state = %{state | channels: updated_channels}

            capabilities = Channel.get_capabilities(channel)
            cap_key = {provider_id, transport}
            new_capabilities = Map.put(state.capabilities, cap_key, capabilities)
            final_state = %{new_state | capabilities: new_capabilities}

            cache_channel(state, provider_id, transport, channel)

            {:ok, channel, final_state}
          else
            Channel.close(channel)
            {:error, :route_identity_mismatch}
          end
        else
          {:error, reason} ->
            # Don't spam logs for missing transport configs (expected for HTTP-only/WS-only providers)
            unless reason in [:no_ws_config, :no_http_config] do
              Logger.warning(
                "Failed to create #{transport} channel for provider #{provider_id}: #{inspect(reason)}"
              )
            end

            {:error, reason}
        end

      {:error, reason} ->
        {:error,
         JError.new(-32_000, "Provider not found: #{inspect(reason)}", provider_id: provider_id)}
    end
  end

  defp resolve_provider_config(state, provider_id, opts) do
    case {
      Keyword.get(opts, :provider_config),
      Keyword.get(opts, :instance_id),
      Keyword.get(opts, :route_generation)
    } do
      {config, instance_id, route_generation}
      when is_map(config) and is_binary(instance_id) and is_integer(route_generation) ->
        {:ok, config, route_generation}

      _legacy_or_unscoped ->
        resolve_unscoped_provider_config(state, provider_id, opts)
    end
  end

  defp resolve_unscoped_provider_config(state, provider_id, opts) do
    case ConfigStore.get_provider_with_route_generation(
           state.profile,
           state.chain_id,
           provider_id
         ) do
      {:ok, provider_config, route_generation} ->
        {:ok, provider_config, route_generation}

      _not_configured ->
        resolve_fallback_provider_config(state, provider_id, opts)
    end
  end

  defp resolve_fallback_provider_config(state, provider_id, opts) do
    case Keyword.get(opts, :provider_config) do
      config when is_map(config) ->
        {:ok, config, ConfigStore.route_generation()}

      _other ->
        case get_provider_config_from_store(state.profile, state.chain_id, provider_id) do
          {:ok, config} -> {:ok, config, ConfigStore.route_generation()}
          error -> error
        end
    end
  end

  defp open_transport(:http, transport_module, provider_config, channel_opts) do
    if is_binary(Map.get(provider_config, :url)) or
         is_binary(Map.get(provider_config, :http_url)) do
      transport_module.open(provider_config, channel_opts)
    else
      {:error, :no_http_config}
    end
  end

  defp open_transport(:ws, transport_module, provider_config, channel_opts) do
    if is_binary(Map.get(provider_config, :ws_url)) do
      transport_module.open(provider_config, channel_opts)
    else
      {:error, :no_ws_config}
    end
  end

  defp physical_instance_id(state, provider_config, opts) do
    identity_config =
      provider_config
      |> Map.get(:identity_config, provider_config)
      |> Map.put(
        :url,
        Map.get(provider_config, :url) || Map.get(provider_config, :http_url) ||
          Map.get(provider_config, "url") || Map.get(provider_config, "http_url")
      )

    derived =
      InstanceId.derive(state.chain_id, identity_config,
        profile_id: state.profile,
        sharing_mode: sharing_mode(provider_config)
      )

    case Keyword.get(opts, :instance_id) do
      expected when is_binary(expected) and expected == derived -> {:ok, expected}
      expected when is_binary(expected) -> {:error, :route_identity_mismatch}
      _unscoped -> {:ok, derived}
    end
  rescue
    _error -> {:error, :route_identity_mismatch}
  end

  defp bind_route_context(%Channel{} = channel, opts) do
    generation =
      case Keyword.get(opts, :route_generation) do
        value when is_integer(value) and value >= 0 -> value
        _other -> channel.route_generation
      end

    provider_capabilities =
      case Keyword.get(opts, :provider_config) do
        config when is_map(config) ->
          Map.get(config, :capabilities, channel.provider_capabilities)

        _other ->
          channel.provider_capabilities
      end

    learning_subject =
      case Keyword.get(opts, :provider_config) do
        config when is_map(config) ->
          learning_subject_for(channel.profile, channel.chain_id, channel.transport, config)

        _other ->
          channel.learning_subject
      end

    template_provider_config =
      case Keyword.get(opts, :provider_config) do
        config when is_map(config) -> template_provider_config(config)
        _other -> channel.template_provider_config
      end

    %{
      channel
      | raw_channel: bind_request_budget(channel, Keyword.get(opts, :provider_config)),
        route_generation: generation,
        learning_subject: learning_subject,
        template_provider_config: template_provider_config,
        provider_capabilities: provider_capabilities
    }
  end

  defp bind_request_budget(
         %Channel{transport: :http, raw_channel: %{request_config: config} = raw},
         provider
       )
       when is_map(provider) do
    bucket = Map.get(provider, :request_budget_handle)

    if Map.get(config, :request_budget_handle) == bucket,
      do: raw,
      else: %{raw | request_config: Map.put(config, :request_budget_handle, bucket)}
  end

  defp bind_request_budget(channel, _provider), do: channel.raw_channel

  @template_provider_keys [
    :name,
    :id,
    :url,
    :http_url,
    :ws_url,
    :api_key,
    :headers,
    :auth_headers,
    :identity_config,
    :request_budget
  ]
  @template_provider_keys @template_provider_keys ++
                            Enum.map(@template_provider_keys, &Atom.to_string/1)

  defp template_provider_config(config), do: Map.take(config, @template_provider_keys)

  @doc "Returns the configured learning identity for a route without opening its channel."
  @spec learning_subject_for(binary(), pos_integer(), :http | :ws, map()) ::
          Lasso.RPC.Learning.Subject.t() | nil
  def learning_subject_for(profile, chain_id, transport, %{
        learning_subjects: {profile, chain_id, subjects}
      }),
      do: Map.get(subjects, transport)

  def learning_subject_for(profile, chain_id, transport, config) do
    scope = if sharing_mode(config) == :isolated, do: {:profile, profile}, else: :curated

    Lasso.RPC.Learning.Subject.new(chain_id, transport, config, scope)
  rescue
    _ -> nil
  end

  defp route_identity_matches?(%Channel{} = channel, opts) do
    case Keyword.get(opts, :instance_id) do
      expected when is_binary(expected) -> channel.instance_id == expected
      _other -> true
    end
  end

  defp get_provider_config_from_store(profile, chain_id, provider_id) do
    case ConfigStore.get_provider(profile, chain_id, provider_id) do
      {:error, :not_found} -> {:error, :provider_not_found}
      result -> result
    end
  end

  defp sharing_mode(provider_config) do
    case Map.get(provider_config, :sharing_mode) || Map.get(provider_config, "sharing_mode") do
      :isolated -> :isolated
      "isolated" -> :isolated
      _ -> :auto
    end
  end

  defp remove_channel(state, provider_id, transport) do
    # Lockless readers must stop acquiring the channel before it is closed.
    uncache_channel(state, provider_id, transport)

    case get_existing_channel(state, provider_id, transport) do
      {:ok, channel} ->
        Channel.close(channel)
        Logger.debug("Closed #{transport} channel for provider #{provider_id}")

      {:error, :not_found} ->
        :ok
    end

    # Remove from GenServer state
    updated_channels =
      case Map.get(state.channels, provider_id) do
        nil ->
          state.channels

        provider_channels ->
          new_provider_channels = Map.delete(provider_channels, transport)

          if map_size(new_provider_channels) == 0 do
            Map.delete(state.channels, provider_id)
          else
            Map.put(state.channels, provider_id, new_provider_channels)
          end
      end

    # Remove capabilities
    cap_key = {provider_id, transport}
    updated_capabilities = Map.delete(state.capabilities, cap_key)

    %{state | channels: updated_channels, capabilities: updated_capabilities}
  end

  defp build_candidate_list(state, filters) do
    protocol_filter = Map.get(filters, :protocol, :both)
    exclude_list = Map.get(filters, :exclude, [])
    method_filter = Map.get(filters, :method)

    # Determine gating by method (Phase 1a)
    {require_unary, require_subscriptions} =
      case method_filter do
        "eth_subscribe" -> {false, true}
        "eth_unsubscribe" -> {false, true}
        _ -> {true, false}
      end

    state.channels
    |> Enum.flat_map(fn {provider_id, provider_channels} ->
      if provider_id in exclude_list do
        []
      else
        provider_channels
        |> Enum.filter(fn {transport, channel} ->
          transport_matches?(transport, protocol_filter) and
            Channel.healthy?(channel) and
            method_supported?(state, provider_id, transport, method_filter) and
            channel_capability_allows?(channel, require_unary, require_subscriptions)
        end)
        |> Enum.map(fn {_t, channel} -> channel end)
      end
    end)
  end

  defp channel_capability_allows?(channel, true, false), do: Channel.supports_unary?(channel)

  defp channel_capability_allows?(channel, false, true),
    do: Channel.supports_subscriptions?(channel)

  defp channel_capability_allows?(_channel, false, false), do: true

  defp transport_matches?(_transport, :both), do: true
  defp transport_matches?(transport, transport), do: true
  defp transport_matches?(_transport, _protocol), do: false

  defp method_supported?(_state, _provider_id, _transport, nil), do: true

  defp method_supported?(state, provider_id, transport, method) do
    key = {provider_id, transport}

    case Map.get(state.capabilities, key) do
      # Assume supported if capabilities unknown
      nil -> true
      %{methods: :all} -> true
      %{methods: method_set} -> MapSet.member?(method_set, method)
    end
  end

  defp get_transport_module(:http), do: Lasso.RPC.Transports.HTTP
  defp get_transport_module(:ws), do: Lasso.RPC.Transports.WebSocket

  @spec via_name(String.t(), pos_integer()) :: {:via, Registry, {atom(), tuple()}}
  def via_name(profile, chain_id)
      when is_binary(profile) and is_integer(chain_id) and chain_id > 0 do
    profile |> canonical_profile() |> canonical_via_name(chain_id)
  end

  @spec via_name(String.t(), String.t()) :: {:via, Registry, {atom(), tuple()}}
  def via_name(profile, chain_identifier)
      when is_binary(profile) and is_binary(chain_identifier) do
    profile = canonical_profile(profile)

    case resolve_chain_id(profile, chain_identifier) do
      {:ok, chain_id} ->
        canonical_via_name(profile, chain_id)

      {:error, :chain_not_found} ->
        {:via, Registry, {Lasso.Registry, {:transport_registry, profile, chain_identifier}}}
    end
  end

  @spec via_name(pos_integer() | String.t()) :: {:via, Registry, {atom(), tuple()}}
  def via_name(chain_identifier), do: via_name(@default_profile, chain_identifier)

  defp canonical_via_name(profile, chain_id) do
    {:via, Registry, {Lasso.Registry, {:transport_registry, profile, chain_id}}}
  end

  defp canonical_profile(profile) do
    slug = Lasso.Config.ProfileValidator.resolve_alias(profile)

    case ConfigStore.resolve(:system, slug) do
      {:ok, id} -> id
      {:error, :not_found} -> slug
    end
  end

  defp resolve_chain_id(profile, chain_identifier, chain_config) do
    case Map.get(chain_config, :chain_id) do
      chain_id when is_integer(chain_id) and chain_id > 0 -> {:ok, chain_id}
      _ -> resolve_chain_id(profile, chain_identifier)
    end
  end

  defp resolve_chain_id(profile, chain_identifier) when is_binary(chain_identifier) do
    case ConfigStore.lookup_chain_id_in_profile(profile, chain_identifier) do
      {:ok, chain_id} -> {:ok, chain_id}
      :not_found -> {:error, :chain_not_found}
    end
  end

  defp cache_channel(state, provider_id, transport, channel) do
    cache_key = {state.profile, state.chain_id, provider_id, transport}
    :ets.insert(@channel_cache_table, {cache_key, channel})
  end

  defp uncache_channel(state, provider_id, transport) do
    cache_key = {state.profile, state.chain_id, provider_id, transport}
    :ets.delete(@channel_cache_table, cache_key)
  end
end
