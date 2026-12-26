defmodule Lasso.Supervisor do
  @moduledoc "Supervises one Lasso routing engine per node."

  use Supervisor
  require Logger

  @observer_event [:lasso, :observability, :observer_unavailable]

  alias Lasso.Core.Support.CircuitBreaker.Storage, as: CircuitBreakerStorage

  @doc "Starts the engine and attaches its default telemetry handlers."
  @spec start_link([]) :: Supervisor.on_start()
  def start_link([]) do
    with {:ok, supervisor} <- Supervisor.start_link(__MODULE__, [], name: __MODULE__) do
      Lasso.Telemetry.attach_default_handlers()
      {:ok, supervisor}
    end
  end

  @impl true
  def init([]) do
    # OTP calls init/1 again during code changes. The existing table's owner
    # identifies a booted supervisor, including one started by older code.
    unless :ets.info(:lasso_fleet_views, :owner) == self(), do: initialize_engine()

    Supervisor.init(publication_storage_children() ++ engine_children(),
      strategy: :one_for_one
    )
  end

  defp initialize_engine do
    check_trust_store!()
    Lasso.Observability.Tracing.configure(Application.get_env(:lasso, :otel_enabled, false))

    # Store application start time for uptime calculation
    Application.put_env(:lasso, :start_time, System.monotonic_time(:millisecond))

    # Set node_id persistent_term before supervision tree starts.
    # This guarantees Topology.self_node_id/0 is available to any process from boot.
    node_id = Application.fetch_env!(:lasso, :node_id)
    :persistent_term.put({Lasso.Cluster.Topology, :self_node_id}, node_id)

    Lasso.RPC.Transports.HTTP.configure_response_heap_tuning(
      Application.get_env(:lasso, :http_response_heap_tuning_enabled, false)
    )

    # Create ETS tables owned by the engine supervisor.
    # These tables survive GenServer restarts and provide stable storage.

    Lasso.Fleet.Tables.create_views()

    # TransportRegistry channel cache - enables lockless reads in Selection hot path
    :ets.new(:transport_channel_cache, [:named_table, :public, :set, read_concurrency: true])

    # Pending channel closes survive a ConfigStore restart during runtime removal.
    :ets.new(:lasso_runtime_provider_cleanup, [:named_table, :public, :bag])

    # Shared provider instance state (health, circuit, rate limits)
    # Written by ProbeCoordinator, CircuitBreaker, Observability; read by CandidateListing
    :ets.new(:lasso_instance_state, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    Lasso.RPC.StaleHedge.create_table!()
    Lasso.RPC.LogEvidence.create_table!()
    Lasso.RPC.LogQuorum.create_table!()
    CircuitBreakerStorage.create_tables!()
    Lasso.RPC.HeadPolicy.create_table!()
    Lasso.RPC.HeadRecovery.create_table!()
    Lasso.RPC.ProviderKnowledge.ReadModel.create_tables!(Lasso.RPC.ProviderKnowledge.learners())
    Lasso.RPC.ProviderKnowledge.State.create_table!()
    Lasso.RPC.ProviderKnowledge.AppliedEffects.create_table!()
    Lasso.RPC.ProviderKnowledge.ShadowAgreement.create_table!()
    Lasso.BlockPublication.Gate.create_table!()

    :ets.new(:block_sync_registry, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    Lasso.Core.Streaming.Ingress.create_tables!()
  end

  # Mint verifies upstream TLS against this store. OTP keeps a store that loads; after a failed
  # load, every new connection tries the operating system paths again.
  defp check_trust_store! do
    failure =
      try do
        _roots = :public_key.cacerts_get()
        nil
      rescue
        error -> trust_store_failure(error)
      end

    case {failure, Application.get_env(:public_key, :cacerts_path)} do
      {nil, _path} ->
        :ok

      {failure, nil} ->
        Logger.warning(
          "Upstream TLS cannot read the operating system's root certificates (#{failure}), " <>
            "so it verifies against Mint's fallback, the castore root bundle. Install the " <>
            "system's root certificates, for example the ca-certificates package."
        )

      {failure, path} ->
        raise ArgumentError,
              "public_key cacerts_path #{path} gives no usable root certificates: #{failure}"
    end
  end

  # OTP 28 raises a function clause error while describing `no_cacerts_found`.
  defp trust_store_failure(%FunctionClauseError{module: :pubkey_os_cacerts}),
    do: "no root certificates found"

  defp trust_store_failure(%ErlangError{original: {:failed_load_cacerts, reason}})
       when is_atom(reason),
       do: "loading them failed with #{reason}"

  defp trust_store_failure(error), do: Exception.message(error)

  defp engine_children do
    [
      # Start PubSub for real-time messaging
      # Uses default :pg adapter for distributed clustering across BEAM nodes
      {Phoenix.PubSub, name: Lasso.PubSub},

      # Task supervisor for async operations (needed by Topology)
      {Task.Supervisor, name: Lasso.TaskSupervisor},

      # Fixed, sharded admission ledger for aggregate in-flight request bytes.
      Lasso.Core.Request.ByteBudget,

      # Bound concurrent upstream work and retained HTTP response bytes.
      Lasso.Core.Transport.UpstreamAdmission,

      # The places split eth_getLogs reads share on each provider of a chain. Its own supervisor
      # absorbs a burst of window crashes, so they count once against this one at most; pieces
      # go on without a place while the window is down.
      %{
        id: Lasso.RPC.SplitWindow.Supervisor,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [[Lasso.RPC.SplitWindow], [strategy: :one_for_one, max_restarts: 100, max_seconds: 5]]}
      },

      # Own queued WebSocket delivery reservations and reclaim them on socket death.
      Lasso.Core.Streaming.ContinuityBudget,

      # Bound payload-bearing internal WebSocket mailboxes before enqueue.
      Lasso.Core.Streaming.Ingress,

      # Work routing never reads. Each observer spends its own restart budget, and an
      # exhausted observer restarts after a delay, so its crashes never restart the engine,
      # the listener or another observer.
      {Lasso.Fleet.ControlSupervisor,
       {Lasso.Observability.Supervisor, Enum.map(observer_children(), &isolated_observer/1),
        @observer_event}},

      # Dispatch truth is boot-critical for tracked HTTP attempts.
      Lasso.Core.Transport.HTTP.DispatchTracker,

      # Start Finch HTTP client for RPC provider requests
      # The bounded pool leaves headroom for concurrent client traffic and probes.
      # - size: max connections per pool (per unique host)
      # - count: number of independent pools
      # - pool_max_idle_time: keep pools alive longer to reduce TLS handshake overhead
      # - transport_opts: TLS session reuse to reduce handshake CPU cost
      {Finch,
       name: Lasso.Finch,
       pools: %{
         :default => http_pool_options()
       }},

      # Start benchmark store for performance metrics
      Lasso.Benchmarking.BenchmarkStore,
      {Lasso.Core.ProjectionDispatcher,
       name: Lasso.ExecutionProjectionDispatcher,
       lanes:
         Lasso.RPC.AttemptProjection.lane_configs() ++
           [
             head_observations: Lasso.BlockSync.ClientObservation.lane_options(),
             learned_feedback: Lasso.RPC.ProviderKnowledge.lane_options()
           ]},

      # Add a local Registry for dynamic process names (high-cardinality)
      {Registry, keys: :unique, name: Lasso.Registry, partitions: System.schedulers_online()},
      {Registry,
       keys: :duplicate, name: Lasso.Fleet.SendDrain, partitions: System.schedulers_online()},

      # Start block cache for real-time block data from WebSocket subscriptions
      Lasso.Core.BlockCache,

      # Start instance subscription registry for tracking subscription consumers
      Lasso.Core.Streaming.InstanceSubscriptionRegistry,

      # DynamicSupervisor for per-instance BlockSync workers
      {DynamicSupervisor, name: Lasso.BlockSync.DynamicSupervisor, strategy: :one_for_one},

      # DynamicSupervisor for per-chain BlockSync head rounds
      {DynamicSupervisor, name: Lasso.BlockSync.RoundSupervisor, strategy: :one_for_one},

      # DynamicSupervisor for per-instance supervisors (shared CBs)
      {DynamicSupervisor,
       name: Lasso.Providers.InstanceDynamicSupervisor, strategy: :one_for_one},

      # DynamicSupervisor for per-chain probe coordinators
      {DynamicSupervisor, name: Lasso.Providers.ProbeSupervisor, strategy: :one_for_one},

      # Profile-scoped chain supervisor for (profile, chain) pairs
      Lasso.ProfileChainSupervisor,

      # Serialize commits and successor reads outside the Publisher subtree.
      Lasso.Fleet.Tables,
      {Lasso.Fleet.ControlSupervisor,
       {Lasso.Fleet.Publisher.Supervisor, [Lasso.Providers.Catalog.Owner]}},
      {Lasso.Fleet.ControlSupervisor,
       {Lasso.Fleet.Source.Supervisor,
        [
          {Task.Supervisor, name: Lasso.Fleet.Source.Tasks},
          {Lasso.Config.ConfigStore, get_config_store_opts()}
        ]}},

      # Supervised bootstrap loads profiles and starts shared infrastructure.
      Lasso.Boot.InfrastructureStarter,
      Lasso.BlockPublication.Supervisor,
      {Lasso.RPC.HeadRecovery,
       Keyword.validate!(Application.get_env(:lasso, Lasso.RPC.HeadRecovery, []), [:scan])}
    ]
  end

  defp observer_children do
    [
      # Start libcluster supervisor for node discovery (if configured)
      {Cluster.Supervisor,
       [
         Application.get_env(:libcluster, :topologies, []),
         [name: Lasso.ClusterSupervisor]
       ]},

      # Cluster topology - single source of truth for cluster membership
      Lasso.Cluster.Topology,

      # Start Telemetry supervisor for metrics and monitoring
      Lasso.Telemetry,
      Lasso.Observability.Prometheus,

      # Error classification sample store (attaches to telemetry)
      Lasso.Core.Support.ErrorClassificationStore,

      # Sustained upstream credential failures from terminal attempts.
      Lasso.Core.Support.CredentialHealth,

      # Start benchmark persistence for historical data
      Lasso.Benchmarking.Persistence,

      # Start process registry for centralized process management
      {Lasso.Core.Support.ProcessRegistry, name: Lasso.Core.Support.ProcessRegistry}
    ]
  end

  defp isolated_observer(child) do
    %{id: id} = Supervisor.child_spec(child, [])
    # A fixed list of observers, so this creates one atom per observer at boot.
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    {Lasso.Fleet.ControlSupervisor, {Module.concat(id, Observer), [child], @observer_event}}
  end

  defp publication_storage_children do
    if Application.get_env(:lasso, :block_publication, [])[:journal],
      do: [Lasso.BlockPublication.Repo],
      else: []
  end

  @doc false
  @spec http_pool_options() :: keyword()
  def http_pool_options do
    config = Application.fetch_env!(:lasso, :http_pool)
    size = positive_pool_value!(config, :size)
    count = positive_pool_value!(config, :count)

    [
      protocols: [:http1],
      size: size,
      count: count,
      pool_max_idle_time: :timer.seconds(60),
      conn_opts: [
        transport_opts: [timeout: 5_000, reuse_sessions: true] ++ dial_options()
      ]
    ]
  end

  # With a resolver, every new upstream connection dials an address it returns. Only OTP's
  # `inet` backend accepts a `tcp_module`.
  defp dial_options do
    cond do
      is_nil(Application.get_env(:lasso, :custom_origin_resolver)) ->
        []

      :inet.inet_backend() == :inet ->
        [tcp_module: Lasso.Core.Transport.HTTP.Dial]

      true ->
        raise ArgumentError,
              ":lasso, :custom_origin_resolver requires the kernel's inet_backend to be inet, " <>
                "but it is #{:inet.inet_backend()}. Remove the inet_backend setting from the " <>
                "VM arguments, or unset the resolver."
    end
  end

  defp positive_pool_value!(config, key) do
    case Keyword.fetch(config, key) do
      {:ok, value} when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "http pool #{key} must be a positive integer"
    end
  end

  defp get_config_store_opts do
    # Check for explicit backend_config first (test environment)
    case Application.get_env(:lasso, :backend_config) do
      nil ->
        # Fall back to legacy chains_config_path
        Application.get_env(:lasso, :chains_config_path, "config/chains.yml")

      backend_config ->
        # Use explicit backend config (allows test env to specify profiles_dir)
        backend_config
    end
  end
end
