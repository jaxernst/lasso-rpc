defmodule LassoCore.Classify do
  @moduledoc """
  Pure functions for error categorization, retriability assessment, and penalty determination.

  This module encapsulates all business rules for classifying errors from various sources
  (JSON-RPC responses, transport layers, providers). Used by ErrorNormalizer to populate
  JError struct fields.

  ## Classification Strategy

  1. Structural revert data and definitive codes (recognized plan restrictions may override -32600)
  2. Explicit execution/application message evidence
  3. Provider condition patterns such as rate limits, auth, and capabilities
  4. Code-based fallback for JSON-RPC, HTTP, and EIP-1193 codes

  ## Error Categories

  The following categories are used throughout the system. Each category determines
  both retriability (failover behavior) and circuit breaker penalty semantics.

  **Retriable categories** (trigger failover to another provider):
  - `:block_not_available` - Provider hasn't synced this block yet (try provider at higher height)
  - `:rate_limit` - Provider rate limiting / quota exceeded (temporary backpressure)
  - `:network_error` - Network/connectivity issues (transient failures)
  - `:server_error` - Provider-side server errors (5xx, provider crashes)
  - `:capability_violation` - Provider lacks capability for this request (try different provider)
  - `:method_not_found` - Method not supported by this provider (try different provider)
  - `:method_error` - Method-level error that another provider might handle
  - `:auth_error` - Authentication/authorization failure (credentials may work on different provider)
  - `:internal_error` - Provider internal error (JSON-RPC -32603)
  - `:chain_error` - Chain-level error (e.g., unsupported chain)

  **Non-retriable categories** (user/client errors, no failover):
  - `:invalid_request` - Malformed JSON-RPC request
  - `:invalid_params` - Invalid method parameters
  - `:parse_error` - JSON parsing failure
  - `:user_error` - User rejected transaction (EIP-1193)
  - `:client_error` - Generic client error (4xx)
  - `:execution_revert` - EVM execution revert or transaction validation error (request-caused)

  **Special categories**:
  - `:provider_error` - Infrastructure-level provider unavailability (no channels, pool errors)
  - `:timeout` - Request timeout
  - `:unknown_error` - Unclassified error (fallback category)
  - `:unclassified_server_error` - Opaque application error (bounded failover for replay-safe requests)

  **Circuit breaker penalty**:
  - Only true provider health failures penalize circuit breakers: `:server_error`, `:network_error`,
    `:timeout`, `:internal_error`, `:provider_error`, `:auth_error`, `:chain_error`
  - Request-caused errors (`:execution_revert`, `:client_error`, `:user_error`, `:invalid_params`,
    `:invalid_request`, `:parse_error`, `:method_not_found`) do not penalize
  - Constraint-based errors (`:block_not_available`, `:capability_violation`, `:rate_limit`) do not penalize
  """

  @type constraint_claim :: :unknown | :block_span | :result_volume

  @max_classification_message_bytes 4_096

  # ===========================================================================
  # JSON-RPC 2.0 Standard Error Codes
  # ===========================================================================

  @parse_error -32_700
  @invalid_request -32_600
  @method_not_found -32_601
  @invalid_params -32_602
  @internal_error -32_603

  # Code 3 means an EVM revert in geth (revertError), Erigon (RevertError), Nethermind
  # (ErrorCodes.ExecutionReverted), Besu (REVERT_ERROR) and reth (ExecutionError).
  # Geth and Nethermind return -32000 for other execution failures such as out-of-gas.
  @evm_execution_error 3

  # Server error range: -32_000 to -32_099 (reserved by spec)

  # Standard JSON-RPC codes with unambiguous meaning per spec.
  # These bypass general message classification. Recognized plan restrictions may
  # override -32600; all other messages retain its invalid-request meaning.
  # Excludes -32603 (providers reuse it for capability violations)
  # and -32602 (providers like OnFinality use it for block-not-found).
  @definitive_error_codes [
    @parse_error,
    @invalid_request,
    @method_not_found,
    @evm_execution_error
  ]

  # ===========================================================================
  # Ethereum extension error codes (EIP-1474 compatibility fallbacks)
  # ===========================================================================

  @generic_server_error -32_000
  @rate_limit_error -32_005
  @unsupported_method_code -32_004
  @client_error_code -32_003
  @server_error_code -32_002

  # Geth, Reth and Nethermind: the request exceeds a limit the server sets, such as simulated
  # blocks or calls. Another upstream may set a higher one.
  @server_limit_exceeded -38_026

  # ===========================================================================
  # EIP-1193 Provider Error Codes
  # ===========================================================================

  @user_rejected 4001
  @unauthorized 4100
  @unsupported_method 4200
  @unsupported_chain 4900
  @chain_disconnected 4901

  # ===========================================================================
  # Message Pattern Matching
  # ===========================================================================

  @rate_limit_patterns [
    "rate limit",
    "too many requests",
    "throttled",
    "quota exceeded",
    "reached your quota",
    "monthly quota",
    "daily quota",
    "monthly capacity limit",
    "monthly free request limit",
    "usage limit for your current plan",
    "chain is not available on free plan",
    "capacity exceeded",
    "request count exceeded",
    "maximum requests",
    "credits quota",
    "requests per second",
    "compute units",
    "cannot fulfill request",
    "request units"
  ]

  @provider_billing_pattern ~r/\b(?:credits|quota|billing|plan)\b/i

  # Exact old-block refusals from upstreams that serve only recent blocks. Other block-age
  # wording is deliberately not matched: a false match would hide a bad key or a rate limit.
  @keyless_window Regex.compile!(
                    "^\\s*keyless requests are served for the most recent [0-9,]+ blocks only; " <>
                      "block [0-9,]+ is older than that; use an api key for older blocks\\.?\\s*$",
                    ""
                  )
  @recent_only Regex.compile!(
                 "^\\s*public endpoint only serves recent blocks \\(last [0-9,]+\\)\\. " <>
                   "register at \\S+ for historical / archive access\\.?\\s*$",
                 ""
               )
  @state_window ~r/^\s*request declined: this endpoint will not serve this request\.?\s*$/
  @state_window_data ~r/^\s*historical state read beyond the state window is not served by this endpoint\.?\s*$/

  # go-ethereum core/history/historymode.go, and reth's fixed text.
  @pruned_history ~r/\Apruned history unavailable\z/
  # reth crates/rpc/rpc-eth-types/src/error/mod.rs.
  @pruned_history_window ~r/\Apruned history unavailable: requested (\d+), earliest available (\d+)\z/
  # Erigon rpc/jsonrpc/eth_api.go.
  @pruned_old_data_window Regex.compile!(
                            "\\Aold data not available due to pruning: requested block (\\d+), " <>
                              "(?:blocks are|history is) available from block (\\d+)\\z",
                            ""
                          )
  # Erigon rpc/jsonrpc/eth_receipts.go, v3.1 to v3.3.
  @pruned_old_data ~r/\Aold data not available due to pruning\z/

  # A node behind the requested block that names both heights. The latest block it names must be
  # lower than the requested one.
  @beyond_node_latest ~r/\A\s*block (\d{1,20}) is beyond the latest block (\d{1,20}) of this node, retry later\.?\s*\z/

  @definitive_rate_limit_patterns [
    "chain is not available on free plan"
  ]

  # JSON-RPC code 429 carries HTTP 429 in the error envelope.
  @too_many_requests 429

  # Matched only as the whole message: the same words also end block-range and gas-limit wording.
  @request_limit_reached ~r/^\s*request limit reached\.?\s*$/

  # Patterns indicating transient/retriable server errors
  # These are provider-specific errors that should trigger failover
  @transient_error_patterns [
    "please retry",
    "temporary internal error",
    "try again",
    "service temporarily unavailable",
    "temporarily unavailable",
    "request timeout",
    "backend timeout",
    "resource unavailable",
    "service overloaded"
  ]

  @auth_patterns [
    "unauthorized",
    "authentication",
    "authenticate",
    "api key",
    "key is deactivated",
    "forbidden",
    "access denied",
    "permission denied"
  ]

  @result_size_violation_patterns [
    # Provider-specific result size limits (retriable on premium providers)
    "query returned more than",
    "query exceeds max results",
    "result set too large",
    "result limit exceeded",
    "too many results",
    "too many logs",
    "response too large",
    "response size exceeded"
  ]

  @one_request_patterns @result_size_violation_patterns ++
                          ["per request", "single request", "block range"]

  # Parameter validation errors that providers return (often under -32000 instead of -32602).
  # These are request-caused — the caller sent malformed or invalid parameters.
  @invalid_params_patterns [
    "invalid argument",
    "cannot unmarshal",
    "unable to decode",
    "invalid hex",
    "odd length hex",
    "hex string without 0x prefix",
    "invalid address",
    "wrong number of arguments",
    "missing value for required argument",
    "abi: cannot marshal"
  ]

  # Patterns for execution/transaction errors that providers return under -32000.
  # These are request-caused, not provider health issues.
  @execution_revert_patterns [
    "execution reverted",
    "gas required exceeds allowance",
    "out of gas",
    "intrinsic gas too low",
    "gas limit below intrinsic gas",
    "gas too low",
    "gas limit reached",
    "gas uint64 overflow",
    "insufficient gas",
    "exceeds block gas limit",
    "base fee exceeds gas limit",
    "transaction gas limit is too low",
    "nonce too low",
    "nonce too high",
    "insufficient funds",
    "already known",
    "replacement transaction underpriced",
    "transaction underpriced",
    "max fee per gas less than block base fee",
    "fee cap less than block base fee",
    "max priority fee per gas higher than max fee per gas",
    "max fee per blob gas",
    "blob base fee",
    "too many blobs",
    "invalid sender",
    "invalid opcode",
    "stack underflow",
    "stack overflow",
    "invalid jump destination",
    "revert",
    "vm exception",
    "evm error",
    "contract creation code storage out of gas",
    "max initcode size exceeded",
    "upfront cost exceeds",
    "does not match sender account nonce",
    "transaction type not supported"
  ]

  @block_not_available_patterns [
    "header not found",
    "block not found",
    "unknown block number",
    "block is out of range",
    "unsupported block number",
    "block range extends beyond current head block",
    # A gateway's code 1 when no upstream behind it has reached the block
    :upstream_height_below,
    :beyond_node_latest
  ]

  @capability_violation_patterns [
    {:ranges_over, :block_span},
    "unsupported subscription",
    "free tier",
    # Address/query limits
    "maximum number of addresses",
    "max addresses",
    "too many addresses",
    # PublicNode
    "specify less number of addresses",
    # PublicNode
    "specify an address",
    # Block range constraints
    {"block range exceeded", :block_span},
    {"max block range", :block_span},
    {"block range too large", :block_span},
    "range too large",
    "range not supported",
    # PublicNode
    "this range of parameters is not supported",
    {"exceeds maximum block range", :block_span},
    # "exceed maximum block range: 10000" (geth with --rpc.rangelimit), "maximum block range: 10,000 blocks"
    {:maximum_block_range, :block_span},
    # "eth_getLogs is limited to 5,000 block range" (BlockPI),
    # or "eth_getLogs is limited to a 5,000 range"
    {:getlogs_limited_block_range, :block_span},
    # "block range greater than 1000 max"
    {:block_range_greater_than_max, :block_span},
    # "query spans 65537 blocks, but only 10000 are allowed for this request"
    {:block_span_allowance, :block_span},
    # It also accompanies result-size refusals, so it claims no dimension.
    :requested_blocks_allowance,
    "invalid block range",
    {"max is 1k blocks", :block_span},
    {"eth_getlogs requests with up to", :block_span},
    {"getlogs request exceeded max allowed range", :block_span},
    "range is too large",
    "blocks are not supported",
    "ranges over",
    # 1RPC
    "is limited to",
    # Archival/historical data
    "archive node required",
    "archive requests require a personal token",
    "requires archival",
    "archival data not available",
    "archival not available",
    "historical data not supported",
    "pruned",
    # Geth pruned data
    "missing trie node",
    # A gateway's code 27 for state older than any it holds
    "first available state",
    # A gateway's code 1 when the block is older than an upstream retains
    :upstream_lower_bound_above,
    # Feature availability
    "tracing not enabled",
    "debug not available",
    "trace not supported",
    "method not available",
    "method unavailable",
    "not supported",
    "not available",
    "not enabled",
    "does not support",
    # A gateway's -32611 for a method its request filter blocks
    "rejected due to request filter settings",
    # A disabled method or namespace under -32600, and a node that runs only built-in tracers
    :method_not_allowed,
    :namespace_disabled,
    "custom tracers are not allowed",
    # Parameter range limits (provider-specific)
    "unsupported parameter range",
    "unsupported param range",
    "limit exceeded for this method",
    "exceeds limit",
    "exceeds maximum",
    "limit reached",
    # Tier/plan restrictions
    "dedicated full node",
    "remove restrictions",
    "order a dedicated",
    "upgrade",
    "upgrade your plan",
    "upgrade your tier",
    "premium plan",
    "paid plan",
    "paid tier",
    "feature not enabled",
    "node is syncing",
    "state not available",
    # Nethermind's -32002 for a block whose state it no longer holds
    "no state available"
  ]

  # Only these capability rules identify a block-span dimension. Generic
  # range/plan language carries no dimension; a matched rule is still a claim.
  @block_span_patterns for {pattern, :block_span} <- @capability_violation_patterns,
                           do: pattern

  # Affirmative plan or method restrictions may override Invalid Request. A tier name or
  # upgrade phrase alone is insufficient: either can appear in a quoted input.
  @plan_restriction_patterns [
    :method_not_allowed,
    :namespace_disabled,
    "you can make eth_getlogs requests with up to",
    :getlogs_limited_block_range,
    "free tier max block range is",
    "free tier maximum block range is",
    "free tier only allows",
    "free tier is limited to",
    "requires a premium plan",
    "requires a paid plan",
    "requires a paid tier",
    "not available on the free tier",
    "not supported on the free tier"
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  @doc """
  Categorizes an error into a semantic category.

  Structural revert evidence and protected codes take priority. Explicit plan
  restrictions may override -32600; other definitive-code messages stay protected.
  Otherwise, bounded message classification detects inconsistent provider codes.

  ## Examples

      iex> categorize(-32_000, "block range too large")
      :capability_violation

      iex> categorize(-32_602, nil)
      :invalid_params

      iex> categorize(429, "rate limit exceeded")
      :rate_limit
  """
  @spec categorize(integer() | nil, String.t() | nil) :: atom()
  def categorize(code, message) do
    if history_refusal?(code, message, nil),
      do: :capability_violation,
      else: categorize_evidence(code, message)
  end

  defp categorize_evidence(@invalid_request, message) when is_binary(message) do
    {category, _path, _claim} = do_categorize(@invalid_request, message)
    category
  end

  defp categorize_evidence(code, _message) when code in @definitive_error_codes do
    classify_by_code(code)
  end

  defp categorize_evidence(@too_many_requests, message) do
    {category, _path, _claim} = do_categorize(@too_many_requests, message)
    category
  end

  defp categorize_evidence(code, message) when is_binary(message) do
    message
    |> bounded_message()
    |> String.downcase()
    |> classify_by_message()
    |> case do
      nil -> classify_by_code(code)
      category -> category
    end
  end

  defp categorize_evidence(code, _message), do: classify_by_code(code)

  @spec categorize(integer() | nil, String.t() | nil, binary() | map() | nil) :: atom()
  def categorize(code, message, data) when is_binary(data) do
    cond do
      revert_data?(data) -> :execution_revert
      history_refusal?(code, message, data) -> :capability_violation
      true -> categorize(code, message)
    end
  end

  def categorize(code, message, %{"data" => inner}) when is_binary(inner) do
    if revert_data?(inner), do: :execution_revert, else: categorize(code, message)
  end

  def categorize(code, message, _data), do: categorize(code, message)

  @doc false
  @spec categorize_with_path(integer(), String.t() | nil, binary() | map() | nil) ::
          {atom(), atom()}
  def categorize_with_path(code, message, data) do
    {category, path, _claim} = categorize_with_claim(code, message, data)
    {category, path}
  end

  # Retains the dimension of the static message rule that supplied the category.
  #
  # The claim is body-free matcher attribution, not provider truth or a numerical
  # bound. Mixed recognized span/volume rules and truncated messages have no typed
  # claim.
  @spec categorize_with_claim(integer(), String.t() | nil, term()) ::
          {atom(), atom(), constraint_claim()}
  defp categorize_with_claim(code, message, data) do
    if revert_data?(data),
      do: {:execution_revert, :data_selector, :unknown},
      else: refusal_claim(code, message, data)
  end

  defp refusal_claim(code, message, data) do
    if history_refusal?(code, message, data),
      do: {:capability_violation, :message_pattern, :unknown},
      else: do_categorize(code, message)
  end

  defp do_categorize(@invalid_request, message) when is_binary(message) do
    {message, complete?} = claim_message(message)

    # Argument and execution evidence takes precedence over plan restrictions.
    if not contains_any?(message, ["invalid param"]) and
         contains_any?(message, @plan_restriction_patterns) do
      case classify_message(message) do
        {:capability_violation, claim} ->
          {:capability_violation, :message_pattern, complete_claim(claim, complete?)}

        _other ->
          {:invalid_request, :definitive_code, :unknown}
      end
    else
      {:invalid_request, :definitive_code, :unknown}
    end
  end

  defp do_categorize(code, _message)
       when code in @definitive_error_codes,
       do: {classify_by_code(code), :definitive_code, :unknown}

  # Explicit execution and argument evidence outranks the code, as it outranks provider phrases.
  defp do_categorize(@too_many_requests, message) when is_binary(message) do
    {message, _complete?} = claim_message(message)

    case classify_message(message) do
      {category, _claim} when category in [:execution_revert, :invalid_params] ->
        {category, :message_pattern, :unknown}

      _capacity ->
        if definitive_rate_limit_message?(message),
          do: {:rate_limit, :definitive_capacity_message, :unknown},
          else: {:rate_limit, :code_based, :unknown}
    end
  end

  defp do_categorize(code, message) when is_binary(message) do
    {message, complete?} = claim_message(message)

    # A used-up allowance, even one that refills each second, is a rest even when its wording
    # also names a plan tier. Under -32602 the same wording can describe the request's own cost.
    used_up? = code != @invalid_params and allowance_used_up?(message)

    case classify_message(message) do
      {category, _claim} when used_up? and category in [nil, :capability_violation] ->
        {:rate_limit, :message_pattern, :unknown}

      {nil, _claim} ->
        {classify_by_code(code), :code_based, :unknown}

      {:rate_limit, _claim} ->
        if definitive_rate_limit_message?(message),
          do: {:rate_limit, :definitive_capacity_message, :unknown},
          else: {:rate_limit, :message_pattern, :unknown}

      {category, claim} ->
        {category, :message_pattern, complete_claim(claim, complete?)}
    end
  end

  defp do_categorize(code, _message), do: {classify_by_code(code), :code_based, :unknown}

  defp claim_message(message) do
    bounded = bounded_message(message)
    {String.downcase(bounded), byte_size(bounded) == byte_size(message)}
  end

  defp complete_claim(claim, true), do: claim
  defp complete_claim(_claim, false), do: :unknown

  @doc """
  Identifies the affirmative plan restrictions admitted under code -32600.

  Structural revert data and argument/execution evidence remain protected. A
  recognized restriction belongs to this upstream's plan, so another upstream
  may still serve the request.
  """
  @spec invalid_request_plan_restriction?(integer() | nil, String.t() | nil, term()) :: boolean()
  def invalid_request_plan_restriction?(code, message, data) do
    code == @invalid_request and
      categorize_with_path(code, message, data) == {:capability_violation, :message_pattern}
  end

  @per_second_or_minute Regex.compile!(
                          "\\b(?:per|every|each)[\\s-]+(?:\\d+(?:\\.\\d+)?[\\s-]*)?(?:second|minute|sec|min)s?\\b|" <>
                            "\\/\\s*(?:second|minute|sec|min)\\b|\\b(?:rps|rpm)\\b",
                          ""
                        )

  @quota_scope ~r/daily|monthly|quota|credits|plan allowance|usage limit for your current plan|billing period/

  # An allowance is named by the usage it counts. A day, month or plan alone can also bound one
  # request, such as its batch or gas. When unsure, don't match: a miss costs a short rest that
  # doubles, a false match costs an hour.
  @allowance_scope Regex.compile!(
                     "\\b(?:daily|monthly) (?:free )?(?:compute |api )?" <>
                       "(?:requests?|calls?|units?|cus?|credits?|usage|capacity|" <>
                       "quota|allowance|limit)\\b|" <>
                       "\\bcredits?\\b|\\bplan allowance\\b|" <>
                       "\\b(?:request limit|usage|usage limit|quota|allowance) " <>
                       "(?:for|of|on) (?:your|the) (?:current )?plan\\b|" <>
                       "\\b(?:requests?|calls?|units?|limit|quota|allowance)" <>
                       "(?: per | this | for the | for this |\\s*/\\s*)(?:day|month)\\b",
                     ""
                   )

  @one_request_scope Regex.compile!(
                       "\\b(?:ranges?|intervals?|blocks|older than|batch(?:es)?|block count|" <>
                         "size|payload|gas|depth|lookback|simulat\\w*|" <>
                         "per[\\s-]+(?:request|call|query))\\b",
                       ""
                     )

  @doc """
  Returns true when a response unambiguously reports an exhausted allowance.

  Bare throttling messages do not qualify because they should retain the normal
  retry cadence. Windowed limits, depleted credits, HTTP 402, and exhausted
  plan or quota messages qualify for longer-lived capacity handling.
  """
  @spec quota_exhausted?(map() | integer() | String.t()) :: boolean()
  def quota_exhausted?(402), do: true

  def quota_exhausted?(%{"status" => 402}), do: true

  def quota_exhausted?(%{"message" => message}) when is_binary(message),
    do: quota_exhausted?(message)

  def quota_exhausted?(message) when is_binary(message),
    do: message |> bounded_message() |> String.downcase() |> spent_clause?(@quota_scope)

  def quota_exhausted?(_value), do: false

  @doc """
  Returns true when a response plainly reports a spent plan, which rests for an hour: HTTP
  402, or wording that says a day's, a month's or a plan's allowance, or the credits, are
  used up.

  Anything unclear does not qualify and keeps the ordinary retry cadence: a quota with no
  day, month, plan or credits named, any limit per second or per minute, a plan's limit that
  doesn't say it counts usage, any refusal about one request's size, range, age, gas or
  results, and a contract's revert.
  """
  @spec plan_spent?(integer() | String.t() | nil) :: boolean()
  def plan_spent?(402), do: true

  def plan_spent?(message) when is_binary(message) do
    message = message |> bounded_message() |> String.downcase()
    allowance_used_up?(message) and not Regex.match?(@per_second_or_minute, message)
  end

  def plan_spent?(_value), do: false

  defp allowance_used_up?(message) do
    spent_clause?(message, @allowance_scope) and
      not revert_wording?(message) and
      not contains_any?(message, @one_request_patterns) and
      not Regex.match?(@one_request_scope, message)
  end

  @doc """
  Whether an error shows a contract ran and reverted, by its code, its data or its wording. The
  wording is the contract's own, so it says nothing about the provider's capacity.
  """
  @spec reverted?(integer() | nil, String.t(), term()) :: boolean()
  def reverted?(code, message, data) do
    code == @evm_execution_error or revert_data?(data) or
      message |> bounded_message() |> String.downcase() |> revert_wording?()
  end

  # How nodes word a revert. The bare word also describes an account changing plan.
  defp revert_wording?(message),
    do: contains_any?(message, ["execution reverted", "reverted with", "vm exception"])

  @doc "Identifies provider billing vocabulary rather than sender-balance wording."
  @spec provider_billing?(binary()) :: boolean()
  def provider_billing?(message), do: Regex.match?(@provider_billing_pattern, message)

  defp spent_clause?(message, scope) do
    :lists.any(
      &affirmative_quota_exhaustion?(&1, scope),
      String.split(message, ~r/[.;!]|\bbut\b/)
    )
  end

  defp affirmative_quota_exhaustion?(clause, scope) do
    negated? = Regex.match?(~r/\b(?:not|never|without)\b|\b\w+n(?:'|’)t\b/, clause)

    exhausted? =
      contains_any?(clause, [
        "exceed",
        "exhaust",
        "reached",
        "depleted",
        "insufficient",
        "out of credits",
        "used up"
      ])

    exhausted? and Regex.match?(scope, clause) and not negated?
  end

  @doc """
  Determines if an error should trigger failover to another provider.

  Retriable errors include:
  - Rate limits (temporary backpressure)
  - Network errors (transient connectivity)
  - Method not found (another provider may serve it)
  - Server errors (provider-side issues)
  - Capability violations (try a different provider)

  Non-retriable errors include:
  - Invalid requests (bad client input)
  - Invalid params (client error)
  """
  @spec retriable?(integer(), String.t() | nil) :: boolean()
  def retriable?(code, message), do: code |> categorize(message) |> retriable_for_category?()

  @spec retriable?(integer(), String.t() | nil, binary() | map() | nil) :: boolean()
  def retriable?(code, message, data),
    do: code |> categorize(message, data) |> retriable_for_category?()

  @doc """
  Determines if an error should count against circuit breaker failure threshold.

  Capability violations are retriable but should NOT penalize the provider's
  circuit breaker, as they represent permanent constraints, not transient failures.
  """
  @spec breaker_penalty?(atom()) :: boolean()
  def breaker_penalty?(:block_not_available), do: false
  def breaker_penalty?(:capability_violation), do: false
  def breaker_penalty?(:requires_archival), do: false
  def breaker_penalty?(:rate_limit), do: false
  def breaker_penalty?(:client_error), do: false
  def breaker_penalty?(:execution_revert), do: false
  def breaker_penalty?(:user_error), do: false
  def breaker_penalty?(:invalid_request), do: false
  def breaker_penalty?(:invalid_params), do: false
  def breaker_penalty?(:parse_error), do: false
  def breaker_penalty?(:method_not_found), do: false
  def breaker_penalty?(:unclassified_server_error), do: false
  def breaker_penalty?(:unknown_error), do: false
  def breaker_penalty?(_category), do: true

  @doc """
  Determines if an error reflects actual provider health/performance degradation.

  Used by BenchmarkStore recording to ensure only provider-attributable failures
  count against success rates. Client errors, request-specific limitations, and
  permanent provider constraints should not affect performance metrics.
  """
  @spec provider_health_failure?(atom()) :: boolean()
  def provider_health_failure?(:server_error), do: true
  def provider_health_failure?(:network_error), do: true
  def provider_health_failure?(:timeout), do: true
  def provider_health_failure?(:internal_error), do: true
  def provider_health_failure?(:provider_error), do: true
  def provider_health_failure?(:auth_error), do: true
  def provider_health_failure?(_category), do: false

  @doc """
  Determines if an error category should trigger failover to another provider.

  Retriable errors include:
  - Rate limits (temporary backpressure)
  - Network errors (transient connectivity)
  - Method not found (another provider may serve it)
  - Server errors (provider-side issues)
  - Capability violations (try a provider with different capabilities)
  - Auth errors (this provider's credentials failed, another might work)
  - Internal errors (provider-side crashes)

  Non-retriable errors include:
  - Invalid requests (bad client input)
  - Invalid params (malformed parameters)
  - Parse errors (malformed JSON)
  - User errors (user rejected transaction in wallet)
  - Client errors (generic 4xx errors indicating client fault)

  ## Examples

      iex> retriable_for_category?(:rate_limit)
      true

      iex> retriable_for_category?(:invalid_params)
      false

      iex> retriable_for_category?(:method_not_found)
      true  # Another provider might support this method
  """
  @spec retriable_for_category?(atom()) :: boolean()
  def retriable_for_category?(:block_not_available), do: true
  def retriable_for_category?(:rate_limit), do: true
  def retriable_for_category?(:network_error), do: true
  def retriable_for_category?(:server_error), do: true
  def retriable_for_category?(:auth_error), do: true
  def retriable_for_category?(:capability_violation), do: true
  def retriable_for_category?(:requires_archival), do: true
  def retriable_for_category?(:method_not_found), do: true
  def retriable_for_category?(:method_error), do: true
  def retriable_for_category?(:internal_error), do: true
  def retriable_for_category?(:chain_error), do: true
  def retriable_for_category?(:timeout), do: true
  def retriable_for_category?(:provider_error), do: true
  def retriable_for_category?(_category), do: false

  # ===========================================================================
  # Private: ABI Revert Data Detection
  # ===========================================================================

  @revert_selectors ["0x08c379a0", "0x4e487b71"]

  @doc """
  Truncates a message to the part the classifier reads: its first 4,096 bytes, cut back to a
  whole code point. Only a UTF-8 sequence the cut left unfinished is dropped; any other byte at
  the cut, valid or not, is kept as it is.
  """
  @spec bounded_message(term()) :: term()
  def bounded_message(message)
      when is_binary(message) and byte_size(message) > @max_classification_message_bytes do
    head = binary_part(message, 0, @max_classification_message_bytes)
    binary_part(head, 0, byte_size(head) - unfinished_tail(head))
  end

  def bounded_message(message), do: message

  # How many bytes at the end of `head` begin a code point that needs more than they hold.
  defp unfinished_tail(head), do: unfinished_tail(head, byte_size(head), 1)

  defp unfinished_tail(_head, _size, 4), do: 0

  defp unfinished_tail(head, size, held) do
    case binary_part(head, size - held, 1) do
      <<0b10::2, _::6>> -> unfinished_tail(head, size, held + 1)
      byte -> if sequence_length(byte) > held, do: held, else: 0
    end
  end

  defp sequence_length(<<0b110::3, _::5>>), do: 2
  defp sequence_length(<<0b1110::4, _::4>>), do: 3
  defp sequence_length(<<0b11110::5, _::3>>), do: 4
  defp sequence_length(_byte), do: 1

  @doc """
  The static classification of an error before any provider rule: its category, the path
  that chose it and the constraint it claims. An HTTP 401 or 403 turns a definitive
  invalid-request or parse-error code into a credential refusal. An HTTP 502, 503 or 504 turns
  an otherwise unclassified server error into a server error that a provider rule may still
  override.
  """
  @spec baseline(integer() | nil, term(), term(), term(), term()) ::
          {atom(), atom(), constraint_claim()}
  def baseline(code, original_message, message, data, http_status) do
    {category, path, claim} = categorize_with_claim(code, original_message, data)
    {category, path} = status_baseline(http_status, message, category, path)
    {category, path, claim}
  end

  @doc "Whether the static classification stands without consulting a provider rule."
  @spec definitive_baseline?(atom(), atom()) :: boolean()
  def definitive_baseline?(_category, :http_status), do: true

  def definitive_baseline?(:execution_revert, path)
      when path in [:data_selector, :definitive_code, :message_pattern],
      do: true

  def definitive_baseline?(_category, :definitive_code), do: true
  def definitive_baseline?(:rate_limit, :definitive_capacity_message), do: true
  def definitive_baseline?(_category, _path), do: false

  @doc """
  The resolved control consequences of an error, given its static baseline, the chosen
  category and path, and whether a provider rule's category is shared across profiles.
  """
  @spec resolution(
          integer() | nil,
          {atom(), atom(), constraint_claim()},
          {atom(), atom()},
          boolean()
        ) ::
          map()
  def resolution(
        code,
        {baseline_category, baseline_path, baseline_claim},
        {category, classification_path},
        shared_control?
      ) do
    %{
      code: code,
      category: category,
      control_category: if(shared_control?, do: baseline_category, else: category),
      shared_control?: shared_control?,
      classification_path: classification_path,
      baseline_category: baseline_category,
      baseline_path: baseline_path,
      constraint_claim:
        if(classification_path == :provider_rule, do: :unknown, else: baseline_claim),
      retriable?: retriable_for_category?(category),
      breaker_penalty?: breaker_penalty?(category),
      provider_health_failure?: provider_health_failure?(category)
    }
  end

  @doc "Maps a resolved control category into the canonical application-error vocabulary."
  @spec application_category(atom()) :: atom()
  def application_category(:rate_limit), do: :quota
  def application_category(:local_capacity_rejection), do: :local_safety

  def application_category(category)
      when category in [:unclassified_server_error, :unknown_error],
      do: :ambiguous

  def application_category(category)
      when category in [
             :deterministic,
             :ambiguous,
             :quota,
             :capability,
             :provider_failure,
             :local_safety
           ],
      do: category

  def application_category(category) do
    cond do
      breaker_penalty?(category) -> :provider_failure
      retriable_for_category?(category) -> :capability
      true -> :deterministic
    end
  end

  defp status_baseline(status, message, category, :definitive_code)
       when status in [401, 403] and category in [:invalid_request, :parse_error],
       do: {credential_refusal_category(message), :http_status}

  defp status_baseline(status, _message, :unclassified_server_error, :code_based)
       when status in [502, 503, 504],
       do: {:server_error, :gateway_status}

  defp status_baseline(_status, _message, category, path), do: {category, path}

  defp credential_refusal_category(message) do
    case categorize(-32_000, message) do
      category
      when category in [
             :execution_revert,
             :invalid_params,
             :unknown_error,
             :unclassified_server_error
           ] ->
        :auth_error

      category ->
        category
    end
  end

  defp revert_data?(<<selector::binary-size(10), _rest::binary>>),
    do: String.downcase(selector) in @revert_selectors

  defp revert_data?(%{"data" => inner}) when is_binary(inner), do: revert_data?(inner)
  defp revert_data?(_), do: false

  # ===========================================================================
  # Private: Message-Based Classification
  # ===========================================================================

  defp classify_by_message(message_lower) do
    {category, _claim} = classify_message(message_lower)
    category
  end

  defp classify_message(message_lower) do
    cond do
      # Explicit EVM execution evidence is request-caused and must outrank broad
      # provider phrases such as "access denied" or "please retry".
      contains_any?(message_lower, @execution_revert_patterns) ->
        {:execution_revert, :unknown}

      # A provider that serves only address-scoped log filters words its refusal of a valid
      # filter without one as an argument error; another provider may serve the filter.
      String.contains?(message_lower, "missing required field 'address' for log filter") ->
        {:capability_violation, :unknown}

      # Explicit argument validation outranks provider phrases embedded in an
      # invalid value or accompanying guidance.
      contains_any?(message_lower, @invalid_params_patterns) ->
        {:invalid_params, :unknown}

      # Provider capacity signals
      Regex.match?(@request_limit_reached, message_lower) or
          contains_any?(message_lower, @rate_limit_patterns) ->
        {:rate_limit, :unknown}

      contains_any?(message_lower, ["unsupported subscription", "timeout on the free tier"]) ->
        {:capability_violation, :unknown}

      # Auth errors
      contains_any?(message_lower, @auth_patterns) ->
        {:auth_error, :unknown}

      # Transient/retriable server errors (check before capability violations)
      # Patterns like "please retry" indicate the provider wants a retry
      contains_any?(message_lower, @transient_error_patterns) ->
        {:server_error, :unknown}

      # Block-not-available errors (check before capability violations to avoid
      # "not available"/"not found" patterns in @capability_violation_patterns swallowing these)
      block_not_available_match?(message_lower) ->
        {:block_not_available, :unknown}

      # Result size violations are provider-specific capabilities, not client errors
      # Different providers have different limits (10k free tier, 100k+ premium)
      contains_any?(message_lower, @result_size_violation_patterns) ->
        claim =
          if contains_any?(message_lower, @block_span_patterns),
            do: :unknown,
            else: :result_volume

        {:capability_violation, claim}

      true ->
        capability_claim(message_lower)
    end
  end

  # Generic plan wording ("free tier") often accompanies an explicit dimension, so
  # the claim comes from every matching rule rather than the first one.
  defp capability_claim(message) do
    case :lists.filter(
           &capability_pattern_matches?(message, &1),
           @capability_violation_patterns
         ) do
      [] -> {nil, :unknown}
      matches -> {:capability_violation, dimension_claim(matches)}
    end
  end

  defp dimension_claim(matches) do
    case :lists.uniq(:lists.flatmap(&pattern_claim/1, matches)) do
      [claim] -> claim
      _none_or_conflicting -> :unknown
    end
  end

  defp pattern_claim({_pattern, claim}), do: [claim]
  defp pattern_claim(_pattern), do: []

  defp capability_pattern_matches?(message, {pattern, _claim}),
    do: pattern_matches?(message, pattern)

  defp capability_pattern_matches?(message, pattern), do: pattern_matches?(message, pattern)

  defp pattern_matches?(message, :ranges_over),
    do: Regex.match?(~r/\branges over [0-9]+ blocks are not supported\b/, message)

  defp pattern_matches?(message, :maximum_block_range),
    do: Regex.match?(~r/\bmaximum block range[: =]+\d[\d,]*\b/, message)

  defp pattern_matches?(message, :getlogs_limited_block_range),
    do:
      Regex.match?(
        ~r/\beth_getlogs is limited to\s+(?:an?\s+)?\d[\d,]*\s+(?:block\s+)?range\b/,
        message
      )

  defp pattern_matches?(message, :block_range_greater_than_max),
    do: Regex.match?(~r/\bblock range greater than\s+\d[\d,]*\s+max\b/, message)

  defp pattern_matches?(message, :block_span_allowance) do
    Regex.match?(
      ~r/\bquery spans\s+\d[\d,]*\s+blocks(?:\s+\([^()\r\n]*\))?,\s*but only\s+\d[\d,]*\s+are allowed for this request\b/,
      message
    ) or
      Regex.match?(
        ~r/\bblock range\b[^\r\n]*?\bmaximum allowed is\s+\d[\d,]*\s+blocks\b/,
        message
      )
  end

  defp pattern_matches?(message, :requested_blocks_allowance),
    do: Regex.match?(~r/\bmaximum allowed number of requested blocks is\s+\d[\d,]*\b/, message)

  defp pattern_matches?(message, :method_not_allowed),
    do: Regex.match?(~r/\bmethod [a-z][a-z0-9]*_\w+ not allowed\b/, message)

  defp pattern_matches?(message, :namespace_disabled),
    do: Regex.match?(~r/\bis found (?:but the|in) namespace\b/, message)

  defp pattern_matches?(message, :upstream_height_below),
    do: Regex.match?(~r/\bupstream height \d+ is less than \d+/, message)

  defp pattern_matches?(message, :beyond_node_latest) do
    case Regex.run(@beyond_node_latest, message, capture: :all_but_first) do
      [requested, latest] -> String.to_integer(requested) > String.to_integer(latest)
      _no_match -> false
    end
  end

  defp pattern_matches?(message, :upstream_lower_bound_above),
    do: Regex.match?(~r/\bupstream lower height \d+ of type [a-z]+ is greater than \d+/, message)

  defp pattern_matches?(message, pattern), do: String.contains?(message, pattern)

  defp contains_any?(message, patterns) do
    :lists.any(&pattern_matches?(message, &1), patterns)
  end

  defp definitive_rate_limit_message?(message) do
    contains_any?(message, @definitive_rate_limit_patterns) or quota_exhausted?(message)
  end

  defp block_not_available_match?(msg) do
    contains_any?(msg, @block_not_available_patterns) or
      (String.contains?(msg, "unknown block") and not String.contains?(msg, "unknown blockchain"))
  end

  # ===========================================================================
  # Private: Code-Based Classification
  # ===========================================================================

  # Group related codes for efficient compile-time matching
  @jsonrpc_standard_codes [
    @parse_error,
    @invalid_request,
    @method_not_found,
    @invalid_params,
    @internal_error
  ]

  @ethereum_extension_codes [
    -32_001,
    -32_006,
    @rate_limit_error,
    @unsupported_method_code,
    @client_error_code,
    @server_error_code
  ]
  @eip1193_codes [
    @user_rejected,
    @unauthorized,
    @unsupported_method,
    @unsupported_chain,
    @chain_disconnected
  ]

  defp classify_by_code(code) do
    cond do
      code == @evm_execution_error -> :execution_revert
      code == @server_limit_exceeded -> :capability_violation
      code in @jsonrpc_standard_codes -> classify_jsonrpc_standard(code)
      code in @ethereum_extension_codes -> classify_ethereum_extension(code)
      code in @eip1193_codes -> classify_eip1193_error(code)
      code == @generic_server_error -> :unclassified_server_error
      jsonrpc_server_range?(code) -> :unclassified_server_error
      http_status_code?(code) -> classify_http_status(code)
      true -> :unknown_error
    end
  end

  defp jsonrpc_server_range?(code), do: code >= -32_099 and code <= -32_000
  defp http_status_code?(code), do: code >= 400 and code <= 599

  defp classify_jsonrpc_standard(code) do
    case code do
      @parse_error -> :parse_error
      @invalid_request -> :invalid_request
      @method_not_found -> :method_not_found
      @invalid_params -> :invalid_params
      @internal_error -> :internal_error
    end
  end

  defp classify_ethereum_extension(code) do
    case code do
      # Recognized wording, including rate limits, is checked before this code fallback.
      # Unmatched -32001 reads as block-not-available here based on reth's HeaderNotFound.
      # EIP-1474 defines it as "Resource not found". Besu uses -32000 with "Block not found".
      # Geth and Erigon also signal missing blocks by wording such as "header not found".
      -32_001 -> :block_not_available
      -32_006 -> :capability_violation
      @rate_limit_error -> :rate_limit
      @unsupported_method_code -> :method_not_found
      @client_error_code -> :client_error
      @server_error_code -> :server_error
    end
  end

  defp classify_eip1193_error(code) do
    case code do
      @user_rejected -> :user_error
      @unauthorized -> :auth_error
      @unsupported_method -> :method_error
      @unsupported_chain -> :chain_error
      @chain_disconnected -> :network_error
    end
  end

  defp classify_http_status(code) do
    cond do
      code == 429 -> :rate_limit
      code >= 500 -> :server_error
      true -> :client_error
    end
  end

  @doc "The constraint claimed by a typed application error."
  @spec constraint_kind(map()) ::
          :block_range | :result_volume | :quota_exhaustion | :archival | nil
  def constraint_kind(%{http_status: status, message: message} = error) do
    if quota_exhausted?(status) or quota_exhausted?(message),
      do: :quota_exhaustion,
      else: request_constraint(error) || historical_kind(error)
  end

  defp request_constraint(%{resolution: %{constraint_claim: :block_span}}), do: :block_range
  defp request_constraint(%{resolution: %{constraint_claim: :result_volume}}), do: :result_volume
  defp request_constraint(_error), do: nil

  defp historical_kind(%{category: category, message: message} = error)
       when category in [:capability_violation, :block_not_available] and is_binary(message) do
    msg = message |> String.slice(0, 4_096) |> String.downcase()

    if (not String.contains?(msg, "header not found") and state_unavailable?(msg)) or
         history_refusal?(Map.get(error, :code), message, Map.get(error, :data)),
       do: :archival
  end

  defp historical_kind(_error), do: nil

  @doc "Whether the error wording explicitly signals unavailable historical state."
  @spec state_unavailable?(map() | String.t()) :: boolean()
  def state_unavailable?(%{"message" => message}) when is_binary(message),
    do: state_unavailable?(message)

  def state_unavailable?(message) when is_binary(message) do
    msg = String.downcase(message)

    # Plan-gated archive access: the data exists but this endpoint won't serve
    # it, which is the same outcome for routing.
    String.contains?(msg, "missing trie node") or
      String.contains?(msg, "header not found") or
      String.contains?(msg, "state is not available") or
      String.contains?(msg, "state not available") or
      String.contains?(msg, "state unavailable") or
      String.contains?(msg, "no state available") or
      String.contains?(msg, "pruned") or
      (String.contains?(msg, "archive") and
         (String.contains?(msg, "not") or String.contains?(msg, "upgrade") or
            String.contains?(msg, "plan") or String.contains?(msg, "require"))) or
      (String.contains?(msg, "historical") and
         (String.contains?(msg, "not") or String.contains?(msg, "unavailable"))) or
      upstream_state_trace?(msg)
  end

  def state_unavailable?(_), do: false

  # A gateway's code 1 ends with a trace after "Cause - " of each upstream it passed over, as
  # "<id> - <cause>" joined by "; ". The gateway's open-source selector cuts that trace, not the
  # whole message, at 200 bytes with no marker, so a 200-byte trace may hide an upstream. Only a
  # shorter trace in which every upstream's oldest retained state is above the request says the
  # state is gone; the bound each names is a prediction, so only the refused block is learned.
  defp upstream_state_trace?("no available upstreams to process a request. cause - " <> trace)
       when byte_size(trace) < 200 do
    :lists.all(
      &Regex.match?(
        ~r/\A\S+ - upstream lower height \d+ of type state is greater than \d+\z/,
        &1
      ),
      String.split(trace, "; ")
    )
  end

  defp upstream_state_trace?(_msg), do: false

  @doc """
  Whether an error is exactly one of the known refusals of blocks older than an upstream's
  served window. Code and whole message (and `data` where the refusal carries it) must match.
  """
  @spec history_refusal?(term(), term(), term()) :: boolean()
  def history_refusal?(-32_002, message, _data), do: exact?(@keyless_window, message)
  def history_refusal?(@method_not_found, message, _data), do: exact?(@recent_only, message)

  def history_refusal?(-32_602, message, data),
    do: exact?(@state_window, message) and exact?(@state_window_data, data)

  def history_refusal?(_code, _message, _data), do: false

  @doc """
  Whether an error is exactly an execution client's pruned-history refusal or an old-block
  window refusal. A client text that names both blocks matches only when the requested block
  is below the earliest one it serves.
  """
  @spec exact_history_refusal?(map()) :: boolean()
  def exact_history_refusal?(%{code: code, message: message} = error)
      when is_binary(message) and byte_size(message) <= 512 do
    history_refusal?(code, message, Map.get(error, :data)) or
      pruned_history?(code, message)
  end

  def exact_history_refusal?(_error), do: false

  defp pruned_history?(4444, message),
    do: Regex.match?(@pruned_history, message) or below_earliest?(@pruned_history_window, message)

  defp pruned_history?(-32_000, message),
    do:
      below_earliest?(@pruned_old_data_window, message) or
        Regex.match?(@pruned_old_data, message)

  defp pruned_history?(_code, _message), do: false

  defp below_earliest?(pattern, message) do
    case Regex.run(pattern, message, capture: :all_but_first) do
      [requested, earliest] -> String.to_integer(requested) < String.to_integer(earliest)
      _no_match -> false
    end
  end

  defp exact?(pattern, text) when is_binary(text) and byte_size(text) <= 512,
    do: Regex.match?(pattern, String.downcase(text))

  defp exact?(_pattern, _text), do: false
end
