defmodule Lasso.RPC.RequestAnalysis do
  @moduledoc """
  Analyzes RPC requests to extract capability requirements.

  Block facts are captured at request entry and reused by selection and terminal
  metrics. Capability analysis runs at selection time for config-based provider
  filtering. Both keep parameter parsing out of per-provider adapters. The rules
  are `LassoCore.Analysis`; this module supplies the configured archival threshold.
  """

  alias Lasso.Config.ChainConfig
  alias LassoCore.Analysis

  @typedoc """
  The resource class a historical read needs. Clients retain each separately:
  state (geth-family 128 layers, Nethermind 64, reth full 10,064, Erigon
  262,144), proofs, traces, and blocks, receipts and logs, which full nodes
  usually keep. Learned and declared depth attach to the class, not the method.
  """
  @type resource :: Analysis.resource()

  @type requirements :: %{
          requires_archival: boolean(),
          historical_resource: resource(),
          historical_height: non_neg_integer() | nil,
          block_range: non_neg_integer() | nil,
          address_count: non_neg_integer() | nil
        }

  @typedoc """
  A block selector as the request states it. `earliest` keeps its tag with
  height zero, and a block hash keeps an unknown height. `:omitted` is an
  absent parameter. `:unusable` is malformed or ambiguous input, which supplies
  no historical fact; request validation and responses are unaffected.
  """
  @type selector :: Analysis.selector()

  @typedoc """
  Block facts independent of archival permission. `block` is the method's
  positional selector, the block hash of a block-hash-only method, or an
  `eth_getLogs` block hash; `range` holds both `eth_getLogs` endpoints. `nil`
  means no recognized block selector: transaction-hash reads and block-hash
  methods outside `LassoCore.Analysis.hash_position/1` carry none.
  """
  @type block_facts :: Analysis.block_facts()

  @typedoc """
  The shape of the block a request names, for workload census: `moving`
  (`latest`, `pending`, `safe`, `finalized`, an omitted selector, and
  `eth_blockNumber`), `number` (a numeric block or `earliest`), `hash`, `range`
  (an `eth_getLogs` block range), `unusable` (malformed or ambiguous), or
  `none` (no block selector).
  """
  @type selector_class :: Analysis.selector_class()

  @doc "Every historical resource class."
  @spec resources() :: [atom()]
  def resources, do: Analysis.resources()

  @doc """
  Analyze request and return capability requirements.

  ## Options

    * `:consensus_height` - Fresh reference height for age calculation. Unknown age
      does not establish an archival requirement for numeric selectors. EIP-1898
      state selectors by hash require an archival provider because their age cannot
      be established before dispatch.
    * `:archival_threshold` - Blocks older than this require archival (default: #{ChainConfig.Selection.default_archival_threshold()})
  """
  @spec analyze(String.t(), list() | map(), keyword()) :: requirements()
  def analyze(method, params, opts \\ []) do
    head =
      case Keyword.get(opts, :consensus_height) do
        nil -> :none
        height -> {:some, height}
      end

    threshold =
      Keyword.get(opts, :archival_threshold, ChainConfig.Selection.default_archival_threshold())

    Analysis.analyze(method, params, head, threshold)
  end

  @doc "Classifies the block a request names, from its block facts."
  @spec selector_class(String.t(), block_facts()) :: selector_class()
  def selector_class(method, facts), do: Analysis.selector_class(method, facts)

  @doc """
  Method-aware block facts, captured whether or not archival permission applies.
  Selector shapes follow ingress validation; an explicit JSON null is unusable,
  while an absent parameter is omitted.
  """
  @spec block_facts(String.t(), list() | map()) :: block_facts()
  def block_facts(method, params), do: Analysis.block_facts(method, params)

  @doc "Returns an explicit numeric historical selector without requiring a head estimate."
  @spec historical_height(String.t(), list() | map()) :: integer() | nil
  def historical_height(method, params), do: Analysis.historical_height(method, params)
end
