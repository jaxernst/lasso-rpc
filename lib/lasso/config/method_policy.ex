defmodule Lasso.Config.MethodPolicy do
  @moduledoc """
  Central source of truth for per-method timeouts and policies.

  A chain's `timeouts` in its profile set a method's timeout on that chain, or under `"*"`
  every other method's, and a reload applies them. Application config overrides the defaults
  on every chain:

      config :lasso, :method_timeouts, %{
        "eth_getLogs" => 60_000,
        "eth_call" => 20_000
      }
  """

  alias Lasso.Config.ConfigStore

  @type method :: String.t()

  @default_timeouts %{
    # Ultra-fast (p99 < 500ms)
    "eth_blockNumber" => 1_000,
    "eth_chainId" => 1_000,
    "net_version" => 1_000,
    "web3_clientVersion" => 1_000,
    # Fast state reads (p99 < 1.5s)
    "eth_gasPrice" => 2_000,
    "eth_getBalance" => 2_000,
    "eth_getTransactionCount" => 2_000,
    "eth_getCode" => 2_000,
    "eth_getTransactionByHash" => 2_000,
    "eth_getBlockByNumber" => 2_000,
    "eth_getBlockByHash" => 2_000,
    "eth_getTransactionReceipt" => 3_000,
    # Computational (p99 < 4s)
    "eth_call" => 5_000,
    "eth_estimateGas" => 5_000,
    # Log queries (p99 < 6s for reasonable queries)
    "eth_getLogs" => 5_000,
    "eth_getFilterLogs" => 5_000,
    "eth_newFilter" => 2_000,
    # State proof (heavy trie traversal, varies by provider)
    "eth_getProof" => 10_000,
    # Debug/trace (legitimately slow - full EVM replay)
    "debug_traceTransaction" => 30_000,
    "debug_traceBlock" => 45_000
  }

  @default_fallback 10_000
  @default_max_failovers 3

  @doc """
  The timeout for `method` on a profile's chain: the chain's value for the method, else its
  `"*"` value, else `timeout_for/1`.
  """
  @spec timeout_for(method, String.t() | nil, pos_integer()) :: non_neg_integer()
  def timeout_for(method, profile, chain_id) when is_binary(profile) do
    case ConfigStore.get_chain(profile, chain_id) do
      {:ok, %{timeouts: %{^method => timeout_ms}}} -> timeout_ms
      {:ok, %{timeouts: %{"*" => timeout_ms}}} -> timeout_ms
      _other -> timeout_for(method)
    end
  end

  def timeout_for(method, _profile, _chain_id), do: timeout_for(method)

  @spec timeout_for(method) :: non_neg_integer()
  def timeout_for(method) when is_binary(method) do
    overrides = Application.get_env(:lasso, :method_timeouts, %{})
    Map.get(overrides, method, Map.get(@default_timeouts, method, @default_fallback))
  end

  @spec max_failovers(method) :: non_neg_integer()
  def max_failovers(_method) do
    Application.get_env(:lasso, :max_failovers, @default_max_failovers)
  end
end
