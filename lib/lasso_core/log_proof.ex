defmodule LassoCore.LogProof do
  @moduledoc """
  Whether an `eth_getLogs` answer omits, adds, reorders or alters logs, judged against block
  headers and receipts that reproduce their own hashes.

  A header proves itself when its fields hash to its own `hash`. Its receipts prove themselves
  when they rebuild its `receiptsRoot`. The block they leave behind carries the hash, the
  number and, in receipt order, each log's address, topics and data with its transaction and
  log index derived from position. A receipt's `transactionHash` rides along as an unproven
  label: the receipts root does not commit to it, so a disagreeing label never convicts.

  The core never hashes. `header/1` returns the RLP encoding to hash and `receipts/1` returns
  the receipts trie as a plan of nodes in post-order, each a list of binaries and `:hash`
  holes. Every hole takes the hash of one earlier node, the top of a stack in order, and the
  last node is the root. Every receipt encodes to more than 32 bytes, so every trie node is
  referenced by hash. `Lasso.RPC.LogProof` hashes and calls `bind_header/2` and
  `bind_receipts/3` with the results.

  Unknown header fields, unknown receipt layouts, malformed hex and a wrong root leave a
  block unverified with a named reason. A bound header is not shown to be canonical: it
  binds the logs to the block with that hash.

  `compare/3` judges an answer against bound blocks that cover every block of its request,
  with Geth's filter semantics. A filter whose meaning differs between clients (a null or
  empty list of topic alternatives), a moving bound or a block without a bound proof leaves
  the answer unverified. In a range, a row naming a block hash other than the proof's for its
  height is a different block, which may be an honest fork, and is reported apart from
  contradictions. A request by block hash admits rows from that block only.
  `bloom_values/1` and `bloom/2` say whether a bound header's bloom rules a filter out.
  """

  require Record

  Record.defrecord(:log, [:address, :topics, :data, :transaction_index, :log_index, :label])

  @type log ::
          record(:log,
            address: binary(),
            topics: [binary()],
            data: binary(),
            transaction_index: non_neg_integer(),
            log_index: non_neg_integer(),
            label: <<_::256>> | nil
          )
  @type header :: %{
          hash: <<_::256>>,
          number: non_neg_integer(),
          receipts_root: binary(),
          bloom: binary()
        }
  @type block :: %{hash: <<_::256>>, number: non_neg_integer(), logs: [log()]}
  @type claim :: %{
          hash: <<_::256>> | nil,
          unknown_fields: boolean(),
          number: non_neg_integer(),
          receipts_root: binary(),
          bloom: binary()
        }
  @type plan :: [[binary() | :hash]]
  @type reason ::
          :malformed_header
          | :unknown_header_layout
          | :unknown_header_field
          | :header_hash_missing
          | :header_hash_mismatch
          | :malformed_receipts
          | :unknown_receipt_type
          | :unknown_receipt_layout
          | :receipts_root_mismatch
  @type filter_reason ::
          :unsupported_filter
          | :malformed_filter
          | :ambiguous_filter
          | :moving_bound
          | :invalid_range
          | :too_many_topics
  @type verdict ::
          {:matched,
           %{logs: non_neg_integer(), blocks: pos_integer(), label_mismatches: non_neg_integer()}}
          | {:contradicted, :missing | :altered | :extra | :order,
             %{missing: non_neg_integer(), altered: non_neg_integer(), extra: non_neg_integer()}}
          | {:different_block, %{rows: pos_integer()}}
          | {:unverified,
             filter_reason() | :missing_proof | :conflicting_proofs | :malformed_answer}

  @header [
    {:data, "parentHash"},
    {:data, "sha3Uncles"},
    {:data, "miner"},
    {:data, "stateRoot"},
    {:data, "transactionsRoot"},
    {:data, "receiptsRoot"},
    {:data, "logsBloom"},
    {:quantity, "difficulty"},
    {:quantity, "number"},
    {:quantity, "gasLimit"},
    {:quantity, "gasUsed"},
    {:quantity, "timestamp"},
    {:data, "extraData"},
    {:data, "mixHash"},
    {:data, "nonce"}
  ]
  # Each fork appends fields, so a header carries a prefix of this list.
  @header_forks [
    {:quantity, "baseFeePerGas"},
    {:data, "withdrawalsRoot"},
    {:quantity, "blobGasUsed"},
    {:quantity, "excessBlobGas"},
    {:data, "parentBeaconBlockRoot"},
    {:data, "requestsHash"}
  ]
  # JSON keys that are body, derived or chain metadata rather than header fields.
  @header_uncommitted ~w(hash size transactions uncles withdrawals totalDifficulty
                         l1BlockNumber sendCount sendRoot timestampMs)
  @header_known for({_kind, name} <- @header ++ @header_forks, do: name) ++ @header_uncommitted

  @filter_keys ["address", "topics", "blockHash", "fromBlock", "toBlock"]
  @nibbles [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]

  @doc "The RLP encoding of a decoded header to hash, and what the header claims."
  @spec header(term()) :: {:ok, binary(), claim()} | {:unverified, reason()}
  def header(header) when is_map(header) do
    with {:ok, forks} <- forks(header, @header_forks, []),
         {:ok, fields} <- fields(header, @header ++ forks, []),
         {:ok, claimed} <- optional_hash(Map.get(header, "hash")),
         {:ok, number} <- quantity(Map.get(header, "number")),
         {:ok, root} <- data(Map.get(header, "receiptsRoot")),
         {:ok, bloom} <- data(Map.get(header, "logsBloom")) do
      {:ok, rlp_list(fields),
       %{
         hash: claimed,
         unknown_fields: entries(header) > present_count(header, @header_known),
         number: :binary.decode_unsigned(number),
         receipts_root: root,
         bloom: bloom
       }}
    else
      {:unverified, _reason} = unverified -> unverified
      :error -> {:unverified, :malformed_header}
    end
  end

  def header(_header), do: {:unverified, :malformed_header}

  @doc "The header a claim proves when its encoding hashes to `hash`."
  @spec bind_header(claim(), <<_::256>>) :: {:verified, header()} | {:unverified, reason()}
  def bind_header(%{hash: hash, number: number, receipts_root: root, bloom: bloom}, hash),
    do: {:verified, %{hash: hash, number: number, receipts_root: root, bloom: bloom}}

  def bind_header(%{unknown_fields: true}, _hash), do: {:unverified, :unknown_header_field}
  def bind_header(%{hash: nil}, _hash), do: {:unverified, :header_hash_missing}
  def bind_header(_claim, _hash), do: {:unverified, :header_hash_mismatch}

  @doc "The receipts trie as a hash plan, and the logs the receipts carry in order."
  @spec receipts(term()) :: {:ok, plan(), [log()]} | {:unverified, reason()}
  def receipts(receipts) when is_list(receipts) do
    case encode_receipts(receipts, 0, 0, [], []) do
      {:ok, items, logs} -> {:ok, :lists.reverse(trie(items, []), []), logs}
      {:unverified, _reason} = unverified -> unverified
    end
  end

  def receipts(_receipts), do: {:unverified, :malformed_receipts}

  @doc "The block a bound header and its receipts prove when the receipts rebuild `root`."
  @spec bind_receipts(header(), binary(), [log()]) ::
          {:verified, block()} | {:unverified, reason()}
  def bind_receipts(%{receipts_root: root, hash: hash, number: number}, root, logs),
    do: {:verified, %{hash: hash, number: number, logs: logs}}

  def bind_receipts(_header, _root, _logs), do: {:unverified, :receipts_root_mismatch}

  @doc """
  The verdict on an `eth_getLogs` answer's decoded rows under its filter, given bound blocks
  that cover every block the filter selects.
  """
  @spec compare([block()], term(), term()) :: verdict()
  def compare(blocks, filter, rows) do
    with {:ok, addresses, topics} <- selection(filter),
         {:ok, span} <- span(filter),
         {:ok, covered} <- cover(blocks, span),
         {:ok, answer} <- read_rows(rows, []) do
      judge(covered, span, addresses, topics, answer)
    end
  end

  @doc "The filter's address alternatives and each position's topic alternatives, to hash."
  @spec bloom_values(term()) :: {:ok, [[binary()]]} | {:unverified, filter_reason()}
  def bloom_values(filter) do
    with {:ok, addresses, topics} <- selection(filter) do
      {:ok,
       :lists.map(
         fn group -> Map.values(group) end,
         :lists.filter(fn group -> group != :any end, [addresses | topics])
       )}
    end
  end

  @doc """
  Whether a bound header's bloom rules out every log the filter could match, given the hash
  of each value in each of the filter's groups. A positive bloom proves neither presence nor
  count.
  """
  @spec bloom(header(), [[<<_::256>>]]) :: :ruled_out | :possible
  def bloom(%{bloom: <<0::2048>>}, _groups), do: :ruled_out

  def bloom(%{bloom: <<_::2048>> = bloom}, groups) do
    if :lists.all(
         fn hashes -> :lists.any(fn hash -> in_bloom?(bloom, hash) end, hashes) end,
         groups
       ),
       do: :possible,
       else: :ruled_out
  end

  def bloom(_header, _groups), do: :possible

  defp in_bloom?(bloom, <<_::5, a::11, _::5, b::11, _::5, c::11, _::binary>>),
    do: bit?(bloom, a) and bit?(bloom, b) and bit?(bloom, c)

  defp bit?(bloom, index) do
    <<_::size(2047 - index), bit::1, _::bitstring>> = bloom
    bit == 1
  end

  # Header

  defp forks(header, [{_kind, name} = field | rest], acc) do
    if Map.get(header, name) == nil,
      do: absent_forks(header, rest, acc),
      else: forks(header, rest, [field | acc])
  end

  defp forks(_header, [], acc), do: {:ok, :lists.reverse(acc, [])}

  defp absent_forks(header, fields, acc) do
    if :lists.all(fn {_kind, name} -> Map.get(header, name) == nil end, fields),
      do: {:ok, :lists.reverse(acc, [])},
      else: {:unverified, :unknown_header_layout}
  end

  defp fields(object, [{kind, name} | rest], acc) do
    case field(kind, Map.get(object, name)) do
      {:ok, bytes} -> fields(object, rest, [rlp(bytes) | acc])
      :error -> :error
    end
  end

  defp fields(_object, [], acc), do: {:ok, :lists.reverse(acc, [])}

  defp field(_kind, nil), do: {:ok, ""}
  defp field(:quantity, value), do: quantity(value)
  defp field(:data, value), do: data(value)

  defp optional_hash(nil), do: {:ok, nil}
  defp optional_hash(value), do: sized(value, 32)

  defp entries(map), do: length(Map.values(map))

  defp present_count(map, names),
    do: length(:lists.filter(fn name -> Map.has_key?(map, name) end, names))

  # Receipts

  defp encode_receipts([receipt | rest], position, index, items, logs) when is_map(receipt) do
    with {:ok, type} <- receipt_type(Map.get(receipt, "type", "0x0")),
         {:ok, status} <- status(Map.get(receipt, "status")),
         {:ok, gas} <- quantity(Map.get(receipt, "cumulativeGasUsed")),
         {:ok, bloom} <- data(Map.get(receipt, "logsBloom")),
         {:ok, encoded, logs, index} <-
           encode_logs(
             Map.get(receipt, "logs"),
             label(Map.get(receipt, "transactionHash")),
             position,
             index,
             [],
             logs
           ),
         {:ok, deposit} <- deposit(type, receipt) do
      body = rlp_list([rlp(status), rlp(gas), rlp(bloom), rlp_list(encoded) | deposit])
      item = {nibbles(key(position)), typed(type, body)}
      encode_receipts(rest, position + 1, index, [item | items], logs)
    else
      {:unverified, _reason} = unverified -> unverified
      :error -> {:unverified, :malformed_receipts}
    end
  end

  defp encode_receipts([], _position, _index, items, logs),
    do: {:ok, items, :lists.reverse(logs, [])}

  defp encode_receipts(_receipts, _position, _index, _items, _logs),
    do: {:unverified, :malformed_receipts}

  defp receipt_type(value) do
    case quantity(value) do
      {:ok, <<>>} -> {:ok, <<>>}
      {:ok, <<type>>} when type < 0x80 -> {:ok, <<type>>}
      {:ok, _other} -> {:unverified, :unknown_receipt_type}
      :error -> :error
    end
  end

  # A receipt without `status` predates Byzantium and commits a state root instead.
  defp status(nil), do: {:unverified, :unknown_receipt_layout}
  defp status(value), do: quantity(value)

  # OP Stack deposit receipts since Canyon also commit their nonce and version.
  defp deposit(<<0x7E>>, receipt) do
    fields(receipt, present(receipt, ["depositNonce", "depositReceiptVersion"]), [])
  end

  defp deposit(_type, _receipt), do: {:ok, []}

  defp present(object, names),
    do:
      :lists.map(
        fn name -> {:quantity, name} end,
        :lists.filter(fn name -> Map.get(object, name) != nil end, names)
      )

  defp typed(<<>>, body), do: body
  defp typed(type, body), do: type <> body

  defp label(value) do
    case sized(value, 32) do
      {:ok, hash} -> hash
      :error -> nil
    end
  end

  defp encode_logs([entry | rest], label, position, index, encoded, logs) when is_map(entry) do
    with {:ok, address} <- data(Map.get(entry, "address")),
         {:ok, topics} <- topic_list(Map.get(entry, "topics"), []),
         {:ok, data} <- data(Map.get(entry, "data")) do
      fields = rlp_list([rlp(address), rlp_list(:lists.map(&rlp/1, topics)), rlp(data)])

      found =
        log(
          address: address,
          topics: topics,
          data: data,
          transaction_index: position,
          log_index: index,
          label: label
        )

      encode_logs(rest, label, position, index + 1, [fields | encoded], [found | logs])
    end
  end

  defp encode_logs([], _label, _position, index, encoded, logs),
    do: {:ok, :lists.reverse(encoded, []), logs, index}

  defp encode_logs(_entries, _label, _position, _index, _encoded, _logs), do: :error

  defp topic_list([topic | rest], acc) do
    case data(topic) do
      {:ok, bytes} -> topic_list(rest, [bytes | acc])
      :error -> :error
    end
  end

  defp topic_list([], acc), do: {:ok, :lists.reverse(acc, [])}
  defp topic_list(_topics, _acc), do: :error

  # Ordered Merkle-Patricia trie keyed by rlp(position)

  defp key(0), do: <<0x80>>
  defp key(n) when n < 0x80, do: <<n>>
  defp key(n) when n < 0x100, do: <<0x81, n>>
  defp key(n) when n < 0x10000, do: <<0x82, n::16>>
  defp key(n), do: <<0x83, n::24>>

  defp nibbles(<<high::4, low::4, rest::binary>>), do: [high, low | nibbles(rest)]
  defp nibbles(<<>>), do: []

  defp trie([], plan), do: [[<<0x80>>] | plan]
  defp trie(items, plan), do: trie_node(items, plan)

  defp trie_node([{path, value}], plan),
    do: [plan_node([rlp(compact(path, 2)), rlp(value)]) | plan]

  defp trie_node([{first, _value} | _rest] = items, plan) do
    case shared(items, first) do
      [] ->
        branch(items, plan)

      prefix ->
        size = length(prefix)
        rest = :lists.map(fn {path, value} -> {drop(path, size), value} end, items)
        [plan_node([rlp(compact(prefix, 0)), <<0xA0>>, :hash]) | trie_node(rest, plan)]
    end
  end

  defp branch(items, plan) do
    {groups, value} =
      :lists.foldl(
        fn
          {[nibble | path], value}, {groups, slot} ->
            {Map.put(groups, nibble, [{path, value} | Map.get(groups, nibble, [])]), slot}

          {[], value}, {groups, _slot} ->
            {groups, rlp(value)}
        end,
        {%{}, <<0x80>>},
        items
      )

    {slots, plan} =
      :lists.foldl(
        fn nibble, {slots, plan} ->
          case Map.get(groups, nibble) do
            nil -> {[<<0x80>> | slots], plan}
            below -> {[:hash, <<0xA0>> | slots], trie_node(below, plan)}
          end
        end,
        {[], plan},
        @nibbles
      )

    [plan_node(:lists.reverse([value | slots], [])) | plan]
  end

  defp shared([{path, _value} | rest], prefix), do: shared(rest, common(prefix, path))
  defp shared([], prefix), do: prefix

  defp common([n | a], [n | b]), do: [n | common(a, b)]
  defp common(_a, _b), do: []

  defp drop(path, 0), do: path
  defp drop([_nibble | path], n), do: drop(path, n - 1)

  defp compact(path, flag) do
    if rem2(length(path)) == 1, do: pack([flag + 1 | path]), else: pack([flag, 0 | path])
  end

  defp rem2(n), do: n - div(n, 2) * 2

  defp pack([high, low | rest]), do: <<high::4, low::4, pack(rest)::binary>>
  defp pack([]), do: <<>>

  defp plan_node(parts) do
    size = :lists.foldl(fn part, size -> size + part_size(part) end, 0, parts)
    [prefix(size, 0xC0) | parts]
  end

  defp part_size(:hash), do: 32
  defp part_size(part), do: byte_size(part)

  # RLP

  defp rlp(<<byte>>) when byte < 0x80, do: <<byte>>
  defp rlp(bytes), do: prefix(byte_size(bytes), 0x80) <> bytes

  defp rlp_list(items) do
    body = :lists.foldl(fn item, acc -> <<acc::binary, item::binary>> end, <<>>, items)
    prefix(byte_size(body), 0xC0) <> body
  end

  defp prefix(size, offset) when size < 56, do: <<offset + size>>
  defp prefix(size, offset) when size < 0x100, do: <<offset + 56, size>>
  defp prefix(size, offset) when size < 0x10000, do: <<offset + 57, size::16>>
  defp prefix(size, offset) when size < 0x1000000, do: <<offset + 58, size::24>>
  defp prefix(size, offset), do: <<offset + 59, size::32>>

  # Hex

  defp data(<<"0x", hex::binary>>), do: decode(hex)
  defp data(_value), do: :error

  defp quantity(<<"0x", hex::binary>>) when hex != "", do: digits(strip(hex))
  defp quantity(_value), do: :error

  defp strip(<<"0", rest::binary>>), do: strip(rest)
  defp strip(hex), do: hex

  defp digits(hex) do
    if rem2(byte_size(hex)) == 1,
      do: decode("0" <> hex),
      else: decode(hex)
  end

  # Upstreams write lowercase hex, which decodes faster than mixed case.
  defp decode(hex) do
    case Base.decode16(hex, case: :lower) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> Base.decode16(hex, case: :mixed)
    end
  end

  defp number(value) do
    case quantity(value) do
      {:ok, bytes} -> {:ok, :binary.decode_unsigned(bytes)}
      :error -> :error
    end
  end

  defp sized(<<prefix::binary-size(2), hex::binary>>, size)
       when prefix in ["0x", "0X"] and byte_size(hex) == size * 2,
       do: decode(hex)

  defp sized(_value, _size), do: :error

  # Filter criteria, following Geth

  defp selection(filter) when is_map(filter) do
    if entries(filter) == present_count(filter, @filter_keys) do
      with {:ok, addresses} <- addresses(Map.get(filter, "address")),
           {:ok, topics} <- topics(Map.get(filter, "topics")),
           do: {:ok, addresses, topics}
    else
      {:unverified, :unsupported_filter}
    end
  end

  defp selection(_filter), do: {:unverified, :unsupported_filter}

  defp span(%{"blockHash" => hash} = filter) when hash != nil do
    cond do
      Map.get(filter, "fromBlock") != nil or Map.get(filter, "toBlock") != nil ->
        {:unverified, :ambiguous_filter}

      match?({:ok, _}, sized(hash, 32)) ->
        {:ok, {:hash, elem(sized(hash, 32), 1)}}

      true ->
        {:unverified, :malformed_filter}
    end
  end

  defp span(filter) do
    with {:ok, from} <- bound(Map.get(filter, "fromBlock")),
         {:ok, to} <- bound(Map.get(filter, "toBlock")) do
      if from <= to, do: {:ok, {:range, from, to}}, else: {:unverified, :invalid_range}
    end
  end

  # Geth reads a bound as a tag or a hex quantity without leading zeros.
  defp bound(<<prefix::binary-size(2), digits::binary>>)
       when prefix in ["0x", "0X"] and digits != "" do
    case digits do
      <<"0", _::binary-size(1), _::binary>> -> {:unverified, :malformed_filter}
      _ -> bound_number(digits)
    end
  end

  defp bound(tag) when tag in [nil, "latest", "pending", "safe", "finalized", "earliest"],
    do: {:unverified, :moving_bound}

  defp bound(_value), do: {:unverified, :malformed_filter}

  defp bound_number(digits) do
    case number("0x" <> digits) do
      {:ok, n} -> {:ok, n}
      :error -> {:unverified, :malformed_filter}
    end
  end

  defp addresses(nil), do: {:ok, :any}
  defp addresses([]), do: {:ok, :any}
  defp addresses(address) when is_binary(address), do: addresses([address])

  defp addresses(list) when is_list(list) do
    case alternatives(list, 20, %{}) do
      {:ok, set} -> {:ok, set}
      _error -> {:unverified, :malformed_filter}
    end
  end

  defp addresses(_value), do: {:unverified, :malformed_filter}

  defp topics(nil), do: {:ok, []}
  defp topics(list) when is_list(list) and length(list) > 4, do: {:unverified, :too_many_topics}

  defp topics(list) when is_list(list) do
    :lists.foldl(
      fn
        position, {:ok, acc} ->
          case topic_position(position) do
            {:ok, set} -> {:ok, acc ++ [set]}
            unverified -> unverified
          end

        _position, unverified ->
          unverified
      end,
      {:ok, []},
      list
    )
  end

  defp topics(_value), do: {:unverified, :malformed_filter}

  defp topic_position(nil), do: {:ok, :any}
  defp topic_position(topic) when is_binary(topic), do: topic_position([topic])

  defp topic_position(list) when is_list(list) and list != [] do
    case alternatives(list, 32, %{}) do
      {:ok, set} -> {:ok, set}
      :null -> {:unverified, :ambiguous_filter}
      :error -> {:unverified, :malformed_filter}
    end
  end

  defp topic_position([]), do: {:unverified, :ambiguous_filter}
  defp topic_position(_value), do: {:unverified, :malformed_filter}

  defp alternatives([nil | _rest], _size, _set), do: :null

  defp alternatives([value | rest], size, set) do
    case sized(value, size) do
      {:ok, bytes} -> alternatives(rest, size, Map.put(set, bytes, bytes))
      :error -> :error
    end
  end

  defp alternatives([], _size, set), do: {:ok, set}

  defp matches?(log(address: address, topics: have), addresses, wanted) do
    (addresses == :any or Map.has_key?(addresses, address)) and length(wanted) <= length(have) and
      topics_match?(wanted, have)
  end

  defp topics_match?([:any | wanted], [_topic | have]), do: topics_match?(wanted, have)

  defp topics_match?([set | wanted], [topic | have]),
    do: Map.has_key?(set, topic) and topics_match?(wanted, have)

  defp topics_match?([], _have), do: true

  # Coverage

  defp cover(blocks, {:hash, hash}) do
    case :lists.search(fn block -> match?(%{hash: ^hash}, block) end, blocks) do
      {:value, block} -> {:ok, [block]}
      false -> {:unverified, :missing_proof}
    end
  end

  defp cover(blocks, {:range, from, to}) do
    selected =
      :lists.foldl(
        fn
          %{number: n} = block, acc when is_map(acc) and n >= from and n <= to ->
            case Map.get(acc, n) do
              nil -> Map.put(acc, n, block)
              %{hash: hash} -> if match?(%{hash: ^hash}, block), do: acc, else: :conflict
            end

          _block, acc ->
            acc
        end,
        %{},
        blocks
      )

    cond do
      selected == :conflict ->
        {:unverified, :conflicting_proofs}

      entries(selected) == to - from + 1 ->
        {:ok, :lists.sort(fn %{number: a}, %{number: b} -> a <= b end, Map.values(selected))}

      true ->
        {:unverified, :missing_proof}
    end
  end

  # Answer rows

  defp read_rows([row | rest], acc) do
    case read_row(row) do
      {:ok, read} -> read_rows(rest, [read | acc])
      :error -> {:unverified, :malformed_answer}
    end
  end

  defp read_rows([], acc), do: {:ok, :lists.reverse(acc, [])}
  defp read_rows(_rows, _acc), do: {:unverified, :malformed_answer}

  defp read_row(row) when is_map(row) do
    with {:ok, hash} <- sized(Map.get(row, "blockHash"), 32),
         {:ok, number} <- number(Map.get(row, "blockNumber")),
         {:ok, position} <- number(Map.get(row, "transactionIndex")),
         {:ok, index} <- number(Map.get(row, "logIndex")),
         {:ok, address} <- sized(Map.get(row, "address"), 20),
         {:ok, topics} <- row_topics(Map.get(row, "topics"), []),
         {:ok, data} <- data(Map.get(row, "data")),
         {:ok, removed} <- removed(Map.get(row, "removed", false)) do
      {:ok,
       {{hash, index}, number, {number, position, address, topics, data, removed},
        label(Map.get(row, "transactionHash"))}}
    end
  end

  defp read_row(_row), do: :error

  defp row_topics([topic | rest], acc) do
    case sized(topic, 32) do
      {:ok, bytes} -> row_topics(rest, [bytes | acc])
      :error -> :error
    end
  end

  defp row_topics([], acc), do: {:ok, :lists.reverse(acc, [])}
  defp row_topics(_topics, _acc), do: :error

  defp removed(value) when value in [true, false], do: {:ok, value}
  defp removed(_value), do: :error

  # Judgment

  defp judge(covered, span, addresses, topics, answer) do
    hashes = :lists.foldl(fn %{hash: hash}, acc -> Map.put(acc, hash, true) end, %{}, covered)

    expected =
      :lists.flatmap(
        fn %{hash: hash, number: number, logs: logs} ->
          :lists.flatmap(
            fn found ->
              if matches?(found, addresses, topics),
                do: [expectation(hash, number, found)],
                else: []
            end,
            logs
          )
        end,
        covered
      )

    different =
      length(
        :lists.filter(
          fn {{hash, _index}, number, _content, _label} ->
            not Map.has_key?(hashes, hash) and within?(span, number)
          end,
          answer
        )
      )

    if different > 0,
      do: {:different_block, %{rows: different}},
      else: tally(expected, answer, length(covered))
  end

  defp expectation(hash, number, found) do
    log(
      transaction_index: position,
      log_index: index,
      address: address,
      topics: topics,
      data: data,
      label: label
    ) = found

    {{hash, index}, {number, position, address, topics, data, false}, label}
  end

  # A request that names its block admits no other, so such a row is an extra, not a fork.
  defp within?({:hash, _hash}, _number), do: false
  defp within?({:range, from, to}, number), do: number >= from and number <= to

  defp tally(expected, answer, blocks) do
    wanted =
      :lists.foldl(
        fn {key, content, label}, acc -> Map.put(acc, key, {content, label}) end,
        %{},
        expected
      )

    {seen, counts, labels} =
      :lists.foldl(
        fn {key, _number, content, label}, {seen, counts, labels} ->
          cond do
            Map.has_key?(seen, key) or not Map.has_key?(wanted, key) ->
              {seen, bump(counts, :extra), labels}

            elem(Map.fetch!(wanted, key), 0) != content ->
              {Map.put(seen, key, true), bump(counts, :altered), labels}

            elem(Map.fetch!(wanted, key), 1) != label ->
              {Map.put(seen, key, true), counts, labels + 1}

            true ->
              {Map.put(seen, key, true), counts, labels}
          end
        end,
        {%{}, %{missing: 0, altered: 0, extra: 0}, 0},
        answer
      )

    counts = Map.put(counts, :missing, entries(wanted) - entries(seen))

    cond do
      Map.fetch!(counts, :missing) > 0 -> {:contradicted, :missing, counts}
      Map.fetch!(counts, :altered) > 0 -> {:contradicted, :altered, counts}
      Map.fetch!(counts, :extra) > 0 -> {:contradicted, :extra, counts}
      keys(answer) != keys(expected) -> {:contradicted, :order, counts}
      true -> {:matched, %{logs: length(expected), blocks: blocks, label_mismatches: labels}}
    end
  end

  defp bump(counts, key), do: Map.put(counts, key, Map.fetch!(counts, key) + 1)

  defp keys(entries), do: :lists.map(fn entry -> elem(entry, 0) end, entries)
end
