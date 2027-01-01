defmodule Lasso.Config.ChainConfig do
  @moduledoc """
  Chain configuration data structures and validation.

  Defines the data structures used to represent profile chain configurations
  including providers, websocket settings, failover behavior, and monitoring.
  """

  require Logger

  @type t :: %__MODULE__{
          chain_id: pos_integer() | nil,
          name: String.t() | nil,
          display_name: String.t() | nil,
          url_aliases: [String.t()],
          block_time_ms: non_neg_integer() | nil,
          head_policy: String.t(),
          verify_logs: String.t(),
          retry_null_latest: boolean(),
          verify_logs_sample: pos_integer(),
          strategy: atom() | nil,
          providers: [__MODULE__.Provider.t()],
          routing: __MODULE__.Routing.t() | nil,
          timeouts: %{optional(String.t()) => pos_integer()},
          monitoring: __MODULE__.Monitoring.t(),
          websocket: __MODULE__.Websocket.t(),
          topology: __MODULE__.Topology.t() | nil
        }

  defstruct [
    :chain_id,
    :name,
    :display_name,
    :block_time_ms,
    :providers,
    :routing,
    :monitoring,
    :websocket,
    :topology,
    :strategy,
    head_policy: "off",
    verify_logs: "off",
    retry_null_latest: false,
    timeouts: %{},
    verify_logs_sample: 1,
    url_aliases: [],
    sleeps: false
  ]

  defmodule Provider do
    @moduledoc """
    Configuration for an RPC provider.

    URL fields are treated as sensitive — `Inspect` is derived with
    `:url` and `:ws_url` excluded so they don't leak through
    `Logger.inspect`, crash dumps, or LiveDashboard.
    """
    @sensitive_fields [:url, :ws_url, :api_key, :credentials, :headers, :auth_headers]
    @derive {Inspect, except: @sensitive_fields}
    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            priority: non_neg_integer(),
            url: String.t(),
            ws_url: String.t() | nil,
            capabilities: map() | nil,
            subscribe_new_heads: boolean() | nil,
            archival: boolean(),
            background_observations: boolean() | nil,
            observation_overrides: map() | nil,
            request_budget: map() | nil,
            chain_identity_interval_ms: pos_integer() | nil,
            block_poll_interval_ms: pos_integer() | nil,
            sharing_mode: :auto | :isolated,
            api_key: String.t() | nil,
            credentials: term(),
            headers: map() | [{String.t(), String.t()}] | nil,
            auth_headers: map() | [{String.t(), String.t()}] | nil
          }

    defstruct [
      :id,
      :name,
      :priority,
      :url,
      :ws_url,
      :capabilities,
      :subscribe_new_heads,
      :api_key,
      :credentials,
      :headers,
      :auth_headers,
      :__mock__,
      :request_budget,
      :observation_overrides,
      :chain_identity_interval_ms,
      :block_poll_interval_ms,
      :background_observations,
      archival: true,
      sharing_mode: :auto
    ]

    @doc "The fields Inspect omits: endpoints and credentials."
    def sensitive_fields, do: @sensitive_fields
  end

  defmodule WebsocketFailover do
    @moduledoc """
    Failover configuration for WebSocket subscriptions.

    Controls gap-filling behavior when a subscription fails over to another provider.
    """

    @type t :: %__MODULE__{
            max_backfill_blocks: non_neg_integer(),
            backfill_timeout_ms: non_neg_integer()
          }

    defstruct max_backfill_blocks: 100,
              backfill_timeout_ms: 30_000
  end

  defmodule Websocket do
    @moduledoc """
    WebSocket subscription configuration.

    Controls newHeads tracking for real-time block monitoring and
    failover behavior when subscriptions lose connection.
    """

    alias Lasso.Config.ChainConfig.WebsocketFailover

    @type t :: %__MODULE__{
            subscribe_new_heads: boolean(),
            new_heads_timeout_ms: non_neg_integer(),
            failover: WebsocketFailover.t()
          }

    defstruct subscribe_new_heads: true,
              new_heads_timeout_ms: 42_000,
              failover: %WebsocketFailover{}
  end

  defmodule Monitoring do
    @moduledoc """
    Provider health monitoring and probing configuration.

    Controls the behavior of the integrated ProviderProbe system:
    - Probe frequency (how often to query eth_blockNumber)
    - Lag detection thresholds (when to warn/alert about providers falling behind)

    These settings are chain-specific because chains have different:
    - Block times (Ethereum: 12s, Base: 2s, Polygon: 2s)
    - Reorg depths (Polygon is notorious for deep reorgs)
    - Operational requirements

    Note: WebSocket-specific settings (newHeads subscriptions) are in the Websocket struct.
    """

    @type t :: %__MODULE__{
            background_observations: boolean(),
            http_heads_interval_ms: non_neg_integer() | nil,
            http_backup_interval_ms: non_neg_integer() | nil,
            chain_identity_interval_ms: non_neg_integer() | nil,
            evidence_freshness_ms: pos_integer() | nil,
            subscribe_new_heads: boolean() | nil,
            probe_interval_ms: non_neg_integer(),
            lag_alert_threshold_blocks: non_neg_integer()
          }

    defstruct background_observations: true,
              http_heads_interval_ms: nil,
              http_backup_interval_ms: nil,
              chain_identity_interval_ms: nil,
              evidence_freshness_ms: nil,
              subscribe_new_heads: nil,
              probe_interval_ms: 12_000,
              lag_alert_threshold_blocks: 3
  end

  defmodule Topology do
    @moduledoc """
    Chain topology metadata for dashboard visualization.

    Used by the network topology component to determine display size and color.
    """

    @type size :: :sm | :md | :lg | :xl

    @type t :: %__MODULE__{
            color: String.t(),
            size: size()
          }

    defstruct color: "#6B7280",
              size: :md
  end

  @log_check_levels ["off", "after", "light", "full"]

  @doc "The `eth_getLogs` check levels a chain's `verify_logs` can name; `off` is the default."
  @spec log_check_levels() :: [String.t()]
  def log_check_levels, do: @log_check_levels

  @doc "Whether a chain's `verify_logs` settings are ones a routing plan can carry."
  @spec valid_log_check?(map()) :: boolean()
  def valid_log_check?(chain) do
    sample = Map.get(chain, :verify_logs_sample, 1)

    Map.get(chain, :verify_logs, "off") in @log_check_levels and is_integer(sample) and sample > 0
  end

  @strategies %{
    "fastest" => :fastest,
    "load-balanced" => :load_balanced,
    "round-robin" => :load_balanced,
    "balanced-fast" => :balanced_fast,
    "latency-weighted" => :balanced_fast,
    "priority" => :priority
  }

  @doc "The strategy each URL slug names, which a profile's or chain's `strategy` can name too."
  @spec strategies() :: %{String.t() => atom()}
  def strategies, do: @strategies

  @doc """
  Gets a specific provider by ID.
  """
  @spec get_provider_by_id(t(), String.t()) :: {:ok, Provider.t()} | {:error, :provider_not_found}
  def get_provider_by_id(chain_config, provider_id) do
    case Enum.find(chain_config.providers, &(&1.id == provider_id)) do
      nil -> {:error, :provider_not_found}
      provider -> {:ok, provider}
    end
  end

  @doc """
  Determines if newHeads subscription should be enabled for a provider.

  Provider-level setting overrides chain-level default from Websocket.subscribe_new_heads.
  Returns true if the provider should subscribe to newHeads via WebSocket.
  """
  @spec should_subscribe_new_heads?(t(), Provider.t()) :: boolean()
  def should_subscribe_new_heads?(chain_config, provider) do
    case provider.subscribe_new_heads do
      nil -> chain_config.websocket.subscribe_new_heads
      value when is_boolean(value) -> value
    end
  end

  @doc "Substitutes ${VAR_NAME} patterns with environment variable values."
  @spec substitute_env_vars(nil) :: nil
  def substitute_env_vars(nil), do: nil

  @spec substitute_env_vars(String.t()) :: String.t()
  def substitute_env_vars(string) when is_binary(string) do
    Regex.replace(~r/\$\{([^}]+)\}/, string, fn _, var_name ->
      System.get_env(var_name) || "${#{var_name}}"
    end)
  end

  @spec substitute_env_vars(any()) :: any()
  def substitute_env_vars(value), do: value

  @doc "Returns true if string contains unresolved ${VAR_NAME} placeholders."
  @spec has_unresolved_placeholders?(String.t()) :: boolean()
  def has_unresolved_placeholders?(string) when is_binary(string) do
    string =~ ~r/\$\{[^}]+\}/
  end

  @spec has_unresolved_placeholders?(any()) :: boolean()
  def has_unresolved_placeholders?(value), do: unresolved_env_vars(value) != []

  @doc "Returns unresolved environment variable names without exposing configured values."
  @spec unresolved_env_vars(term()) :: [String.t()]
  def unresolved_env_vars(value) when is_binary(value) do
    ~r/\$\{([^}]+)\}/
    |> Regex.scan(value, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
  end

  def unresolved_env_vars(value) when is_map(value) do
    value
    |> Map.values()
    |> Enum.flat_map(&unresolved_env_vars/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def unresolved_env_vars(value) when is_list(value) do
    value
    |> Enum.flat_map(&unresolved_env_vars/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def unresolved_env_vars({_key, value}), do: unresolved_env_vars(value)
  def unresolved_env_vars(_value), do: []

  @doc "Validates that provider endpoints and credential fields have no unresolved variables."
  @spec validate_no_unresolved_placeholders(t()) ::
          :ok | {:error, {:unresolved_env_vars, [{String.t(), [{atom(), [String.t()]}]}]}}
  def validate_no_unresolved_placeholders(%__MODULE__{} = chain_config) do
    chain_config.providers
    |> Enum.flat_map(&collect_provider_issues/1)
    |> case do
      [] -> :ok
      unresolved -> {:error, {:unresolved_env_vars, unresolved}}
    end
  end

  defp collect_provider_issues(provider) do
    issues =
      [
        {:url, provider.url},
        {:ws_url, provider.ws_url},
        {:api_key, provider.api_key},
        {:headers, provider.headers},
        {:auth_headers, provider.auth_headers},
        {:credentials, provider.credentials}
      ]
      |> Enum.flat_map(fn {field, value} ->
        case unresolved_env_vars(value) do
          [] -> []
          names -> [{field, names}]
        end
      end)

    case issues do
      [] -> []
      issues -> [{provider.id, issues}]
    end
  end
end
