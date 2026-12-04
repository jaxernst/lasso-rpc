defmodule LassoCore.Analysis do
  @moduledoc """
  What a request's parameters say about the block it reads: the block facts captured at entry
  and their selector class, whether the read needs an archival provider, its explicit
  historical height, its log range and its address count.

  Selectors in block facts follow ingress validation exactly: a canonical quantity of at most
  sixteen hexadecimal digits that fits a signed 64-bit block number, or 32-byte hexadecimal
  data. The archival, height and range readings take any hexadecimal integer the quantity
  states, signed or not, with no bound.
  """

  @first ~w(debug_traceBlockByNumber eth_getBlockByNumber eth_getBlockReceipts eth_getBlockTransactionCountByNumber eth_getTransactionByBlockNumberAndIndex eth_getUncleByBlockNumberAndIndex eth_getUncleCountByBlockNumber trace_block trace_replayBlockTransactions)
  @second ~w(eth_call eth_createAccessList eth_estimateGas eth_getBalance eth_getCode eth_getTransactionCount eth_simulateV1 eth_feeHistory eth_getStorageValues)
  @third ~w(eth_getProof eth_getStorageAt)

  # Block-hash-only methods. Only block facts read this table: `extract/2` and the archival
  # requirement built on it keep their number-or-tag positions.
  @hash_first ~w(debug_traceBlockByHash debug_getModifiedAccountsByHash eth_getBlockByHash eth_getBlockTransactionCountByHash eth_getTransactionByBlockHashAndIndex eth_getUncleByBlockHashAndIndex eth_getUncleCountByBlockHash)

  # EIP-1898 objects follow ingress validation's method table. The execution-apis
  # BlockNumberOrTagOrHash parameters of those methods and of eth_getBlockReceipts also accept a
  # bare block hash; every other block parameter takes only a number or tag.
  @eip1898_methods ~w(eth_getBalance eth_getStorageAt eth_getTransactionCount eth_getCode eth_call eth_getProof)
  @bare_hash_methods ["eth_getBlockReceipts" | @eip1898_methods]

  @blocks ~w(eth_feeHistory eth_getBlockByNumber eth_getBlockTransactionCountByNumber eth_getTransactionByBlockNumberAndIndex eth_getUncleByBlockNumberAndIndex eth_getUncleCountByBlockNumber eth_getBlockByHash eth_getBlockTransactionCountByHash eth_getTransactionByBlockHashAndIndex eth_getUncleByBlockHashAndIndex eth_getUncleCountByBlockHash)

  @resources [:blocks, :state, :logs, :receipts, :proofs, :traces]
  @max_height 9_223_372_036_854_775_807

  @typedoc """
  The resource class a historical read needs. Clients retain each separately:
  state (geth-family 128 layers, Nethermind 64, reth full 10,064, Erigon
  262,144), proofs, traces, and blocks, receipts and logs, which full nodes
  usually keep. Learned and declared depth attach to the class, not the method.
  """
  @type resource :: :blocks | :state | :logs | :receipts | :proofs | :traces | nil

  @typedoc """
  A block selector as the request states it. `earliest` keeps its tag with
  height zero, and a block hash keeps an unknown height. `:omitted` is an
  absent parameter. `:unusable` is malformed or ambiguous input, which supplies
  no historical fact; request validation and responses are unaffected.
  """
  @type selector ::
          {:number, non_neg_integer()}
          | {:tag, :earliest, 0}
          | {:tag, :latest | :pending | :safe | :finalized, nil}
          | {:hash, :unknown}
          | :omitted
          | :unusable
  @typedoc """
  Block facts independent of archival permission. `block` is the method's
  positional selector, the block hash of a block-hash-only method, or an
  `eth_getLogs` block hash; `range` holds both `eth_getLogs` endpoints. `nil`
  means no recognized block selector: transaction-hash reads and block-hash
  methods outside `hash_position/1` carry none.
  """
  @type block_facts ::
          %{resource: resource(), block: selector() | nil, range: {selector(), selector()} | nil}
          | nil
  @typedoc """
  The shape of the block a request names, for workload census: `moving`
  (`latest`, `pending`, `safe`, `finalized`, an omitted selector, and
  `eth_blockNumber`), `number` (a numeric block or `earliest`), `hash`, `range`
  (an `eth_getLogs` block range), `unusable` (malformed or ambiguous), or
  `none` (no block selector).
  """
  @type selector_class :: :moving | :number | :hash | :range | :unusable | :none

  @doc "Every historical resource class."
  @spec resources() :: [atom()]
  def resources, do: @resources

  @doc "The zero-based parameter position of the method's block selector."
  @spec position(term()) :: 0..2 | nil
  def position(method) when method in @first, do: 0
  def position(method) when method in @second, do: 1
  def position(method) when method in @third, do: 2
  def position(_method), do: nil

  @doc "The zero-based position of the block hash in a block-hash-only method."
  @spec hash_position(term()) :: 0 | nil
  def hash_position(method) when method in @hash_first, do: 0
  def hash_position(_method), do: nil

  @doc "The method's block selector parameter, or nil when it has none or the request omits it."
  @spec extract(term(), term()) :: term()
  def extract(method, params) when is_list(params) do
    case position(method) do
      nil ->
        nil

      position ->
        case fetch(params, position, :absent) do
          {:value, value} -> value
          :absent -> nil
        end
    end
  end

  def extract(_method, _params), do: nil

  @doc """
  What a request needs from a provider: an archival provider when a block it names is older than
  `threshold` blocks behind the known head (`:none` establishes no age), the resource and
  explicit height of such a read, the log range and the address count.
  """
  @spec analyze(term(), term(), {:some, integer()} | :none, term()) :: map()
  def analyze(method, params, head, threshold) do
    requires_archival = requires_archival?(method, params, head, threshold)

    %{
      requires_archival: requires_archival,
      historical_resource: if(requires_archival, do: resource(method), else: nil),
      historical_height: if(requires_archival, do: historical_height(method, params), else: nil),
      block_range: block_range(method, params),
      address_count: address_count(method, params)
    }
  end

  @doc "Classifies the block a request names, from its block facts."
  @spec selector_class(term(), block_facts()) :: selector_class()
  def selector_class("eth_blockNumber", _facts), do: :moving

  def selector_class(_method, facts) do
    case facts do
      %{range: {:unusable, _to}} -> :unusable
      %{range: {_from, :unusable}} -> :unusable
      %{range: {_from, _to}} -> :range
      %{block: block} -> block_class(block)
      nil -> :none
    end
  end

  defp block_class({:number, _height}), do: :number
  defp block_class({:tag, :earliest, 0}), do: :number
  defp block_class({:tag, _moving, nil}), do: :moving
  defp block_class({:hash, :unknown}), do: :hash
  defp block_class(:omitted), do: :moving
  defp block_class(:unusable), do: :unusable
  defp block_class(nil), do: :none

  @doc """
  Method-aware block facts, captured whether or not archival permission applies. An explicit
  JSON null is unusable, while an absent parameter is omitted.
  """
  @spec block_facts(term(), term()) :: block_facts()
  def block_facts(method, [filter])
      when method in ["eth_getLogs", "trace_filter"] and is_map(filter),
      do: filter_facts(resource(method), filter)

  def block_facts(method, _params) when method in ["eth_getLogs", "trace_filter"],
    do: %{resource: resource(method), block: :unusable, range: nil}

  # Geth reads JSON uint64 values here, with an optional end, unlike quantity selectors.
  def block_facts("debug_getModifiedAccountsByNumber", [block]),
    do: %{resource: :traces, block: trace_number(block), range: nil}

  def block_facts("debug_getModifiedAccountsByNumber", [from, to]),
    do: %{resource: :traces, block: nil, range: {trace_number(from), trace_number(to)}}

  def block_facts("debug_getModifiedAccountsByNumber", _params),
    do: %{resource: :traces, block: :unusable, range: nil}

  def block_facts(method, params) do
    case {facts_position(method), hash_position(method)} do
      {nil, nil} ->
        nil

      {nil, position} ->
        %{resource: resource(method), block: selector_at(params, position, :hash), range: nil}

      {position, _hash_position} ->
        %{
          resource: resource(method),
          block: selector_at(params, position, {:block, method}),
          range: nil
        }
    end
  end

  @doc "An explicit numeric historical selector, without a head estimate."
  @spec historical_height(term(), term()) :: integer() | nil
  def historical_height("eth_getLogs", [filter]) when is_map(filter),
    do: height(Map.get(filter, "fromBlock"))

  def historical_height(method, params) do
    case extract(method, params) do
      %{"blockNumber" => number} -> height(number)
      number -> height(number)
    end
  end

  # Trace positions for block facts only; `extract/2` and the archival requirement keep theirs.
  defp facts_position(method) when method in ["debug_traceCall", "trace_callMany"], do: 1
  defp facts_position("trace_call"), do: 2
  defp facts_position("debug_storageRangeAt"), do: 0
  defp facts_position(method), do: position(method)

  defp trace_number(height) when is_integer(height) and height >= 0 and @max_height >= height,
    do: {:number, height}

  defp trace_number(_height), do: :unusable

  defp selector_at(params, position, kind) when is_list(params) do
    case fetch(params, position, :omitted) do
      :omitted -> :omitted
      {:value, value} -> classify(kind, value)
    end
  end

  defp selector_at(_params, _position, _kind), do: :unusable

  defp classify(:hash, value), do: hash_selector(value)
  defp classify({:block, method}, value), do: selector(method, value)

  defp filter_facts(resource, %{"blockHash" => hash} = filter) do
    if Map.has_key?(filter, "fromBlock") or Map.has_key?(filter, "toBlock"),
      do: %{resource: resource, block: :unusable, range: nil},
      else: %{resource: resource, block: hash_selector(hash), range: nil}
  end

  defp filter_facts(resource, filter),
    do: %{
      resource: resource,
      block: nil,
      range: {filter_bound(filter, "fromBlock"), filter_bound(filter, "toBlock")}
    }

  defp filter_bound(filter, key) do
    if Map.has_key?(filter, key), do: quantity_selector(Map.get(filter, key)), else: :omitted
  end

  defp selector(method, object) when is_map(object) do
    if method in @eip1898_methods, do: eip1898_selector(object), else: :unusable
  end

  defp selector(method, "0x" <> hex = value) when byte_size(hex) == 64 do
    if method in @bare_hash_methods, do: hash_selector(value), else: :unusable
  end

  defp selector(_method, value), do: quantity_selector(value)

  # An EIP-1898 object names a canonical quantity without `requireCanonical`, or 32-byte data
  # with an optional boolean `requireCanonical`; both keys at once, or anything else, is unusable.
  defp eip1898_selector(%{"blockNumber" => _number, "blockHash" => _hash}), do: :unusable

  defp eip1898_selector(object),
    do: eip1898_selector(object, Map.get(object, "requireCanonical", :absent))

  defp eip1898_selector(%{"blockNumber" => number}, :absent) when is_binary(number),
    do: number_selector(number)

  defp eip1898_selector(%{"blockHash" => hash}, :absent) when is_binary(hash),
    do: hash_selector(hash)

  defp eip1898_selector(%{"blockHash" => hash}, true) when is_binary(hash),
    do: hash_selector(hash)

  defp eip1898_selector(%{"blockHash" => hash}, false) when is_binary(hash),
    do: hash_selector(hash)

  defp eip1898_selector(_object, _canonical), do: :unusable

  defp hash_selector("0x" <> hex) when byte_size(hex) == 64 do
    if hex?(hex), do: {:hash, :unknown}, else: :unusable
  end

  defp hash_selector(_value), do: :unusable

  defp quantity_selector("earliest"), do: {:tag, :earliest, 0}
  defp quantity_selector("latest"), do: {:tag, :latest, nil}
  defp quantity_selector("pending"), do: {:tag, :pending, nil}
  defp quantity_selector("safe"), do: {:tag, :safe, nil}
  defp quantity_selector("finalized"), do: {:tag, :finalized, nil}
  defp quantity_selector(value), do: number_selector(value)

  defp number_selector("0x" <> hex) when byte_size(hex) <= 16 do
    with true <- canonical?(hex),
         {:ok, height} <- parse_hex(hex),
         true <- @max_height >= height do
      {:number, height}
    else
      _not_a_block_number -> :unusable
    end
  end

  defp number_selector(_value), do: :unusable

  # A canonical quantity has no leading zero beyond a single "0".
  defp canonical?("0"), do: true
  defp canonical?("0" <> _rest), do: false
  defp canonical?(hex), do: hex?(hex)

  defp resource("eth_getLogs"), do: :logs
  defp resource("eth_getBlockReceipts"), do: :receipts
  defp resource("eth_getProof"), do: :proofs
  defp resource("debug_" <> _), do: :traces
  defp resource("trace_" <> _), do: :traces
  defp resource(method) when method in @blocks, do: :blocks
  defp resource(_method), do: :state

  defp requires_archival?("eth_getLogs", [filter], head, threshold) when is_map(filter) do
    case Map.get(filter, "blockHash") do
      hash when is_binary(hash) ->
        true

      _other ->
        archival_block?(bound_or_latest(filter, "fromBlock"), head, threshold) or
          archival_block?(bound_or_latest(filter, "toBlock"), head, threshold)
    end
  end

  defp requires_archival?("eth_getLogs", _params, _head, _threshold), do: false

  defp requires_archival?(method, params, head, threshold),
    do: archival_block?(extract(method, params), head, threshold)

  # An absent, null or false filter bound reads as the latest block.
  defp bound_or_latest(filter, key) do
    case Map.get(filter, key) do
      nil -> "latest"
      false -> "latest"
      bound -> bound
    end
  end

  defp archival_block?("earliest", _head, _threshold), do: true
  defp archival_block?("latest", _head, _threshold), do: false
  defp archival_block?("pending", _head, _threshold), do: false
  defp archival_block?("safe", _head, _threshold), do: false
  defp archival_block?("finalized", _head, _threshold), do: false
  defp archival_block?(nil, _head, _threshold), do: false

  defp archival_block?(%{"blockNumber" => number}, head, threshold),
    do: archival_block?(number, head, threshold)

  defp archival_block?(%{"blockHash" => hash}, _head, _threshold) when is_binary(hash), do: true
  defp archival_block?("0x" <> hex, _head, _threshold) when byte_size(hex) == 64, do: false

  defp archival_block?("0x" <> hex, head, threshold) do
    case {parse_hex(hex), head} do
      {{:ok, number}, {:some, head_height}} -> head_height - number > threshold
      _no_age -> false
    end
  end

  defp archival_block?(_other, _head, _threshold), do: false

  defp block_range("eth_getLogs", [filter]) when is_map(filter) do
    with {:ok, from} when is_integer(from) <- block_number(Map.get(filter, "fromBlock")),
         {:ok, to} when is_integer(to) <- block_number(Map.get(filter, "toBlock")) do
      if to > from, do: to - from, else: from - to
    else
      _not_numeric -> nil
    end
  end

  defp block_range(_method, _params), do: nil

  defp address_count("eth_getLogs", [%{"address" => addresses}]) when is_list(addresses),
    do: count(addresses, 0)

  defp address_count("eth_getLogs", [%{"address" => address}]) when is_binary(address), do: 1
  defp address_count(_method, _params), do: nil

  defp height(value) do
    case block_number(value) do
      {:ok, height} when is_integer(height) -> height
      _not_numeric -> nil
    end
  end

  defp block_number("earliest"), do: {:ok, 0}
  defp block_number("latest"), do: {:ok, :latest}
  defp block_number("pending"), do: {:ok, :pending}
  defp block_number("safe"), do: {:ok, :safe}
  defp block_number("finalized"), do: {:ok, :finalized}
  defp block_number("0x" <> hex), do: parse_hex(hex)
  defp block_number(_value), do: :error

  # A whole hexadecimal integer with an optional sign, either case, at least one digit.
  defp parse_hex("-" <> digits) do
    case parse_hex_digits(digits, 0, :none) do
      {:ok, value} -> {:ok, 0 - value}
      :error -> :error
    end
  end

  defp parse_hex("+" <> digits), do: parse_hex_digits(digits, 0, :none)
  defp parse_hex(digits), do: parse_hex_digits(digits, 0, :none)

  defp parse_hex_digits(<<>>, value, :seen), do: {:ok, value}
  defp parse_hex_digits(<<>>, _value, :none), do: :error

  defp parse_hex_digits(<<char, rest::binary>>, value, _seen) do
    case digit(char) do
      {:ok, digit} -> parse_hex_digits(rest, value * 16 + digit, :seen)
      :error -> :error
    end
  end

  defp hex?(<<>>), do: true

  defp hex?(<<char, rest::binary>>) do
    case digit(char) do
      {:ok, _digit} -> hex?(rest)
      :error -> false
    end
  end

  defp digit(char) when char >= ?0 and ?9 >= char, do: {:ok, char - ?0}
  defp digit(char) when char >= ?a and ?f >= char, do: {:ok, char - ?a + 10}
  defp digit(char) when char >= ?A and ?F >= char, do: {:ok, char - ?A + 10}
  defp digit(_char), do: :error

  defp fetch([value | _rest], 0, _absent), do: {:value, value}
  defp fetch([_value | rest], position, absent), do: fetch(rest, position - 1, absent)
  defp fetch([], _position, absent), do: absent

  defp count([], total), do: total
  defp count([_item | rest], total), do: count(rest, total + 1)
end
