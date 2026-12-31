import Config

if level = System.get_env("LOG_LEVEL") do
  case String.downcase(level) do
    value when value in ["debug", "info", "warning", "error"] ->
      parsed_level = String.to_existing_atom(value)
      config :logger, level: parsed_level
      config :logger, :console, level: parsed_level

    _ ->
      raise "LOG_LEVEL must be debug, info, warning, or error"
  end
end

case System.get_env("LOG_FORMAT") do
  nil ->
    :ok

  "text" ->
    :ok

  "json" ->
    config :logger, utc_log: true
    config :logger, :console, format: {Lasso.Logger.JSONFormatter, :format}, metadata: :all

  _ ->
    raise "LOG_FORMAT must be text or json"
end

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# Load .env file if present (system env vars take precedence)
if File.exists?(".env") and Code.ensure_loaded?(Dotenvy) do
  vars = Dotenvy.source!([".env", System.get_env()])
  Enum.each(vars, fn {key, value} -> System.put_env(key, value) end)

  require Logger
  Logger.info("Loaded #{map_size(vars)} environment variables from .env")
end

provider_knowledge_effect_modes =
  Map.new(
    [
      method_refusal: "LASSO_PROVIDER_KNOWLEDGE_METHOD_REFUSAL_MODE",
      span_limit: "LASSO_PROVIDER_KNOWLEDGE_SPAN_LIMIT_MODE",
      historical_depth: "LASSO_PROVIDER_KNOWLEDGE_HISTORICAL_DEPTH_MODE",
      failure_rate_deferral: "LASSO_PROVIDER_KNOWLEDGE_FAILURE_RATE_DEFERRAL_MODE"
    ],
    fn {kind, name} ->
      mode =
        case name |> System.get_env("on") |> String.downcase() do
          value when value in ["on", "true", "1"] -> :on
          value when value in ["off", "false", "0"] -> :off
          _ -> raise "#{name} must be on, off, true, false, 1, or 0"
        end

      {kind, mode}
    end
  )

config :lasso,
       :provider_knowledge_effect_modes,
       Map.put(provider_knowledge_effect_modes, :quota_exhaustion, :off)

otel_enabled =
  case System.get_env("LASSO_OTEL_ENABLED", "false") do
    value when value in ["true", "1"] -> true
    value when value in ["false", "0"] -> false
    _ -> raise "LASSO_OTEL_ENABLED must be true, false, 1, or 0"
  end

config :lasso, :otel_enabled, otel_enabled

config :opentelemetry,
  sdk_disabled: not (otel_enabled or config_env() == :test),
  traces_exporter: if(otel_enabled, do: :otlp, else: :none)

# ## Using releases (Elixir v1.9+)
#
# If you are doing OTP releases, you need to instruct Phoenix
# to start each relevant endpoint:
#
#     config :lasso, LassoWeb.Endpoint, server: true
#
# Then you can assemble a release by calling `mix release`.
# See `mix help release` for more information.

# Configure Phoenix endpoint from environment variables
if System.get_env("PHX_SERVER") do
  config :lasso, LassoWeb.Endpoint, server: true
end

data_dir = System.get_env("LASSO_DATA_DIR")
release_root = System.get_env("RELEASE_ROOT")

# A release started without a data directory reads the profiles it ships with and
# writes only under RELEASE_TMP (default: the release tmp directory), so it never
# depends on the working directory.
profiles_dir =
  System.get_env("LASSO_PROFILES_DIR") ||
    cond do
      data_dir -> Path.join(data_dir, "config/profiles")
      release_root -> Path.join(release_root, "config/profiles")
      true -> nil
    end

if profiles_dir do
  config :lasso, :backend_config,
    backend: Lasso.Config.Backend.File,
    config: [profiles_dir: profiles_dir]
end

snapshots_dir =
  System.get_env("LASSO_SNAPSHOTS_DIR") ||
    cond do
      data_dir ->
        Path.join(data_dir, "benchmark_snapshots")

      release_root ->
        Path.join(
          System.get_env("RELEASE_TMP", Path.join(release_root, "tmp")),
          "benchmark_snapshots"
        )

      true ->
        "priv/benchmark_snapshots"
    end

config :lasso, :snapshots_dir, snapshots_dir

# VM Metrics configuration
# Enable collection with LASSO_VM_METRICS_ENABLED=true
vm_metrics_enabled =
  case System.get_env("LASSO_VM_METRICS_ENABLED") do
    "false" -> false
    "0" -> false
    nil -> Application.get_env(:lasso, :vm_metrics_enabled, true)
    _ -> true
  end

config :lasso, :vm_metrics_enabled, vm_metrics_enabled

http_response_heap_tuning_enabled =
  case System.get_env("LASSO_HTTP_RESPONSE_HEAP_TUNING_ENABLED") do
    nil -> false
    value when value in ["true", "1"] -> true
    value when value in ["false", "0"] -> false
    _value -> raise "LASSO_HTTP_RESPONSE_HEAP_TUNING_ENABLED must be true, false, 1, or 0"
  end

config :lasso, :http_response_heap_tuning_enabled, http_response_heap_tuning_enabled

positive_integer_env = fn name, default ->
  case System.get_env(name) do
    nil ->
      default

    value ->
      case Integer.parse(value) do
        {parsed, ""} when parsed > 0 -> parsed
        _other -> raise "#{name} must be a positive integer"
      end
  end
end

if System.get_env("LASSO_MAX_BATCH_REQUESTS") do
  config :lasso, :max_batch_requests, positive_integer_env.("LASSO_MAX_BATCH_REQUESTS", nil)
end

config :lasso, :http_pool,
  size: positive_integer_env.("LASSO_HTTP_POOL_SIZE", 256),
  count: positive_integer_env.("LASSO_HTTP_POOL_COUNT", 1)

config :lasso,
  upstream_admission_shards: positive_integer_env.("LASSO_UPSTREAM_ADMISSION_SHARDS", 32),
  upstream_inflight_node_limit: positive_integer_env.("LASSO_UPSTREAM_INFLIGHT_NODE_LIMIT", 512),
  upstream_inflight_origin_limit:
    positive_integer_env.("LASSO_UPSTREAM_INFLIGHT_ORIGIN_LIMIT", 192),
  upstream_inflight_response_byte_limit:
    positive_integer_env.("LASSO_UPSTREAM_INFLIGHT_RESPONSE_BYTE_LIMIT", 128 * 1_024 * 1_024),
  upstream_response_byte_limit:
    positive_integer_env.("LASSO_UPSTREAM_RESPONSE_BYTE_LIMIT", 16 * 1_024 * 1_024)

if System.get_env("LW_BETA") do
  require Logger
  Logger.warning("LW_BETA is no longer read; set BALANCED_FAST_BETA instead")
end

if value = System.get_env("BALANCED_FAST_BETA") do
  case Float.parse(value) do
    {beta, ""} when beta > 0 -> config :lasso, :balanced_fast_beta, beta
    _ -> raise "BALANCED_FAST_BETA must be a positive number"
  end
end

# Browser sites allowed to read HTTP answers: `*`, or origins such as
# https://app.example.com and https://*.example.com. Unset or blank allows any site.
cors_origins = String.trim(System.get_env("LASSO_CORS_ORIGINS", ""))

if cors_origins != "" do
  parsed =
    for entry <- String.split(cors_origins, ","), entry = String.trim(entry) do
      with false <- entry == "*",
           {:ok, %URI{path: nil, query: nil, fragment: nil, userinfo: nil} = uri} <-
             URI.new(String.downcase(entry)),
           true <- is_binary(uri.scheme) and is_binary(uri.host),
           true <- uri.host =~ ~r/\A(\*\.)?[^*]+\z/,
           true <- is_nil(uri.port) or uri.port in 1..65_535 do
        {uri.scheme, uri.host, uri.port}
      else
        true ->
          :any

        _invalid ->
          raise "LASSO_CORS_ORIGINS entry #{inspect(entry)} must be * or an origin with a " <>
                  "valid port and no path, such as https://app.example.com or https://*.example.com"
      end
    end

  if :any not in parsed, do: config(:lasso, :cors_origins, parsed)
end

# Port configuration (runtime override for all environments)
# Allows running multiple instances locally: PORT=4001 iex -S mix phx.server
if port = System.get_env("PORT") do
  config :lasso, LassoWeb.Endpoint, http: [port: String.to_integer(port)]
end

# Gzip HTTP RPC answers for clients that ask with Accept-Encoding
case System.get_env("LASSO_HTTP_COMPRESSION", "false") do
  value when value in ["true", "1"] -> config :lasso, LassoWeb.Endpoint, http: [compress: true]
  value when value in ["false", "0"] -> :ok
  _ -> raise "LASSO_HTTP_COMPRESSION must be true, false, 1, or 0"
end

# Node identity label
# Unique identifier for this node instance, used for state partitioning (circuit breakers,
# metrics) via {provider_id, node_id} keys. Each node in a cluster MUST have a distinct value.
# Convention: use geographic region names (e.g., "us-east-1", "iad") when deploying one node
# per region, but any unique string works.
#
# A node started without distribution cannot join a cluster, so it runs with a
# local node ID and a per-boot SECRET_KEY_BASE when none is set. A distributed
# node must be given both, because cluster members need distinct IDs and a
# shared signing secret.
distributed? = Node.alive?()
node_id = System.get_env("LASSO_NODE_ID")

if config_env() == :prod and distributed? and is_nil(node_id) do
  raise """
  LASSO_NODE_ID is required when distribution is enabled.

  Set it to a stable, unique identifier for this node instance.
  """
end

config :lasso, :node_id, node_id || "local"

# Optional expected fleet size for cluster diagnostics. A missing peer is
# reported in /api/health without failing this node's liveness response.
config :lasso, :expected_cluster_nodes, positive_integer_env.("LASSO_EXPECTED_CLUSTER_NODES", nil)

# Clustering configuration (optional)
# Requires both CLUSTER_DNS_QUERY and CLUSTER_NODE_BASENAME to be set
# Example: CLUSTER_DNS_QUERY=myapp.internal CLUSTER_NODE_BASENAME=myapp
with dns_query when is_binary(dns_query) <- System.get_env("CLUSTER_DNS_QUERY"),
     node_basename when is_binary(node_basename) <- System.get_env("CLUSTER_NODE_BASENAME") do
  config :libcluster,
    topologies: [
      dns: [
        strategy: Lasso.Cluster.DNSDiscovery,
        config: [
          polling_interval: 5_000,
          query: dns_query,
          node_basename: node_basename
        ]
      ]
    ]
end

if config_env() == :prod do
  # Get port from environment variable (internal port the app listens on)
  port = String.to_integer(System.get_env("PORT") || "4000")

  # The address the listener binds; every IPv4 address unless one is set
  bind_address =
    case System.get_env("LASSO_BIND_ADDRESS", "") do
      "" ->
        {0, 0, 0, 0}

      value ->
        case :inet.parse_strict_address(String.to_charlist(value)) do
          {:ok, address} -> address
          _ -> raise "LASSO_BIND_ADDRESS must be an IPv4 or IPv6 address, got: #{inspect(value)}"
        end
    end

  # Get host from environment variable, defaulting to localhost for development
  host = System.get_env("PHX_HOST") || "localhost"

  # External URL scheme (HTTPS in production behind a reverse proxy)
  scheme = System.get_env("PHX_SCHEME") || "https"

  secret_key_base =
    cond do
      secret = System.get_env("SECRET_KEY_BASE") ->
        secret

      distributed? ->
        raise """
        environment variable SECRET_KEY_BASE is missing.
        You can generate one by calling: mix phx.gen.secret
        """

      true ->
        64 |> :crypto.strong_rand_bytes() |> Base.encode64()
    end

  config :lasso, LassoWeb.Endpoint,
    http: [ip: bind_address, port: port],
    # URL config is for external access - use HTTPS and standard port (443 is omitted from URLs)
    url: [host: host, scheme: scheme],
    secret_key_base: secret_key_base
end

if config_env() != :test do
  publication_members =
    System.get_env("LASSO_BLOCK_PUBLICATION_MEMBERS", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)

  publication_url = System.get_env("LASSO_BLOCK_PUBLICATION_DATABASE_URL")

  if length(publication_members) != length(Enum.uniq(publication_members)) or
       Enum.any?(publication_members, &(&1 == "")),
     do: raise("LASSO_BLOCK_PUBLICATION_MEMBERS must contain unique nonblank instance IDs")

  if publication_members != [] and publication_url in [nil, ""],
    do: raise("Global block publication requires LASSO_BLOCK_PUBLICATION_DATABASE_URL")

  if publication_url not in [nil, ""] do
    config :lasso, Lasso.BlockPublication.Repo,
      url: publication_url,
      pool_size: 4,
      timeout: 5_000

    config :lasso, :block_publication,
      journal: Lasso.BlockPublication.Postgres,
      members: publication_members,
      interval_ms: 1_000
  end
end
