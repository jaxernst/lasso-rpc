defmodule Lasso.Supervisor do
  @moduledoc """
  Supervises one Lasso engine per node. Set `:lasso, :standalone_web`
  to `false` to leave the endpoint and dashboard to the host application.
  """

  use Supervisor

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

    # TransportRegistry channel cache - enables lockless reads in Selection hot path
    :ets.new(:transport_channel_cache, [:named_table, :public, :set, read_concurrency: true])

    # Pending channel closes survive a ConfigStore restart during runtime removal.
    :ets.new(:lasso_runtime_provider_cleanup, [:named_table, :public, :set])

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

    Supervisor.init(publication_storage_children() ++ engine_children() ++ web_children(),
      strategy: :one_for_one
    )
  end

  defp engine_children do
    [
      # Start PubSub for real-time messaging
      # Uses default :pg adapter for distributed clustering across BEAM nodes
      {Phoenix.PubSub, name: Lasso.PubSub},

      # Start libcluster supervisor for node discovery (if configured)
      {Cluster.Supervisor,
       [
         Application.get_env(:libcluster, :topologies, []),
         [name: Lasso.ClusterSupervisor]
       ]},

      # Task supervisor for async operations (needed by Topology)
      {Task.Supervisor, name: Lasso.TaskSupervisor},

      # Fixed, sharded admission ledger for aggregate in-flight request bytes.
      Lasso.Core.Request.ByteBudget,

      # Bound concurrent upstream work and retained HTTP response bytes.
      Lasso.Core.Transport.UpstreamAdmission,

      # Own queued WebSocket delivery reservations and reclaim them on socket death.
      Lasso.Core.Streaming.ContinuityBudget,

      # Bound payload-bearing internal WebSocket mailboxes before enqueue.
      Lasso.Core.Streaming.Ingress,

      # Cluster topology - single source of truth for cluster membership
      Lasso.Cluster.Topology,

      # Start Telemetry supervisor for metrics and monitoring
      Lasso.Telemetry,
      Lasso.Observability.Prometheus,

      # Error classification sample store (attaches to telemetry)
      Lasso.Core.Support.ErrorClassificationStore,

      # Sustained upstream credential failures from terminal attempts.
      Lasso.Core.Support.CredentialHealth,

      # Dispatch truth is boot-critical for tracked HTTP attempts.
      Lasso.Core.Transport.HTTP.DispatchTracker,

      # Start Finch HTTP client for RPC provider requests
      # The bounded pool leaves headroom for concurrent client traffic and probes.
      # - size: max connections per pool (per unique host)
      # - count: number of independent pools
      # - pool_max_idle_time: keep pools alive longer to reduce TLS handshake overhead
      # - idle_timeout: individual connection idle timeout
      # - transport_opts: TLS session reuse to reduce handshake CPU cost
      {Finch,
       name: Lasso.Finch,
       pools: %{
         :default => http_pool_options()
       }},

      # Start benchmark store for performance metrics
      Lasso.Benchmarking.BenchmarkStore,

      # Start benchmark persistence for historical data
      Lasso.Benchmarking.Persistence,
      {Lasso.Core.ProjectionDispatcher,
       name: Lasso.ExecutionProjectionDispatcher,
       lanes:
         Lasso.RPC.AttemptProjection.lane_configs() ++
           [
             head_observations: Lasso.BlockSync.ClientObservation.lane_options(),
             learned_feedback: Lasso.RPC.ProviderKnowledge.lane_options()
           ]},

      # Start process registry for centralized process management
      {Lasso.Core.Support.ProcessRegistry, name: Lasso.Core.Support.ProcessRegistry},

      # Add a local Registry for dynamic process names (high-cardinality)
      {Registry, keys: :unique, name: Lasso.Registry, partitions: System.schedulers_online()},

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

      # Stable owners retain ETS snapshots across ConfigStore/Catalog restarts.
      Lasso.Providers.Catalog.Owner,
      Lasso.Config.ConfigStore.Owner,

      # Start configuration store for centralized config caching
      {Lasso.Config.ConfigStore, get_config_store_opts()},

      # Supervised bootstrap loads profiles and starts shared infrastructure.
      Lasso.Boot.InfrastructureStarter,
      Lasso.BlockPublication.Supervisor,
      Lasso.RPC.HeadRecovery
    ]
  end

  defp web_children do
    if Application.get_env(:lasso, :standalone_web, true) do
      [
        LassoWeb.Dashboard.TrafficCounters,
        # Start centralized VM metrics collector for dashboard
        Lasso.VMMetricsCollector,

        # Registry for dashboard event stream lookup
        {Registry, keys: :unique, name: Lasso.Dashboard.StreamRegistry},

        # DynamicSupervisor for per-profile event stream processes
        {DynamicSupervisor, name: Lasso.Dashboard.StreamSupervisor, strategy: :one_for_one},

        # Metrics store for cached cluster-wide metrics
        LassoWeb.Dashboard.MetricsStore,

        # Start Phoenix endpoint
        LassoWeb.Endpoint,

        # Drain in-flight HTTP requests on shutdown (SIGTERM during deploys).
        # Must be AFTER the endpoint so it starts after and stops before it.
        {Plug.Cowboy.Drainer, refs: [LassoWeb.Endpoint.HTTP], shutdown: 30_000}
      ]
    else
      []
    end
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
        idle_timeout: 60_000,
        transport_opts: [
          timeout: 5_000,
          reuse_sessions: true
        ]
      ]
    ]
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
