defmodule LassoCore.LogFilter do
  @moduledoc """
  Whether an `eth_getLogs` answer contradicts the filter its request sent.

  `filter/3` reads the sent criteria into constraints: the address alternatives, each topic
  position's alternatives, and either the block hash or each block bound. Criteria keys may be
  strings or atoms, which encode alike. A constraint that mainstream clients may read
  differently is `{:unchecked, reason}` and never convicts:

    * `:ambiguous`: another key a case-insensitive reader could take for this one, string and
      atom keys with different values, a null or empty list of topic alternatives, or a block
      hash beside a block bound;
    * `:malformed`: a value that is not hex of the right size, or criteria that are not an
      object;
    * `:tag`: a missing bound or a tag such as `latest`, never turned into a height;
    * `:too_many_topics`: more than four topic positions.

  No address, a null address or an empty address list admits every contract, and a null topic
  position admits every topic. Bounds compare as numbers whatever their hex spelling. Every
  other method has no filter, `:none`.

  A reply folds its rows into a bounded summary as it is decoded: `summary/1` starts it from
  the `reading/1` a filter needs, and `row/1`, `field/3` and `row_end/1` read one element of the
  result array. It keeps distinct addresses and distinct topics at each position up to a limit
  and one more, the fewest topics any row has, the lowest and highest block number and up to
  two distinct block hashes. An answer with more distinct values than a filter of the limit
  admits must hold one outside it. Every key a case-insensitive reader could take for a row
  field counts, so a wrong value under any of them convicts, while the field is no longer
  fully checked. A row marked `removed` is judged like any other: the flag says nothing about
  which filter the row matches.

  `judge/2` returns `{:mismatch, constraint}` when any row breaks a constraint: an address or
  topic outside the alternatives, a row with fewer topics than a position that names values,
  a block number outside a numeric bound or another block hash. A row short only of trailing
  positions without values is unchecked, since clients differ there. Otherwise the answer is
  `:matched` when every constraint was checked on every row, `:partial` when some were and
  `:unverified` when none were, paired with whether a reply value left a checkable constraint
  unchecked. An empty answer breaks nothing and shows nothing about completeness.
  """

  @positions 4
  @unknown_addresses 1_024
  @unknown_topics 128
  @exact ["address", "topics", "fromBlock", "toBlock", "blockHash", "blockNumber"]
  @tags [nil, "latest", "pending", "safe", "finalized", "earliest"]

  @type set :: %{optional(binary()) => true}
  @type unchecked :: {:unchecked, :ambiguous | :malformed | :tag | :too_many_topics}
  @type selection :: :any | unchecked() | {:only, set()}
  @type bound :: non_neg_integer() | unchecked()
  @type block :: {:hash, <<_::256>>} | {:range, bound(), bound()} | unchecked()
  @type filter ::
          :none
          | unchecked()
          | %{address: selection(), topics: [selection()] | unchecked(), block: block()}
  @type reading :: %{
          address: non_neg_integer() | nil,
          topics: [non_neg_integer() | nil],
          lengths: boolean(),
          numbers: boolean(),
          hashes: boolean()
        }
  @type kept :: {%{optional(binary()) => binary()}, integer(), boolean()} | :skip
  @type summary ::
          %{
            address: kept(),
            topics: [kept()],
            lengths: {non_neg_integer() | nil, boolean()} | :skip,
            numbers: {non_neg_integer() | nil, non_neg_integer() | nil, boolean()} | :skip,
            hashes: {%{optional(binary()) => binary()}, non_neg_integer(), boolean()} | :skip
          }
          | :unreadable
  @type row :: {summary(), boolean(), boolean(), boolean(), boolean()}
  @type constraint :: :address | :topics | :from_block | :to_block | :block_hash
  @type verdict :: {:mismatch, constraint()} | {:matched | :partial | :unverified, boolean()}

  @doc """
  The filter that `params` send for `method`. `aliased` holds each field name some other
  criteria key spells case-insensitively, as `alias_of/1` reads the keys.
  """
  @spec filter(term(), term(), %{optional(binary()) => true}) :: filter()
  def filter("eth_getLogs", [criteria | _rest], aliased) when is_map(criteria) do
    %{
      address: selection(field(criteria, "address", :address, aliased)),
      topics: topics(field(criteria, "topics", :topics, aliased)),
      block:
        block(
          field(criteria, "blockHash", :blockHash, aliased),
          field(criteria, "fromBlock", :fromBlock, aliased),
          field(criteria, "toBlock", :toBlock, aliased)
        )
    }
  end

  def filter("eth_getLogs", _params, _aliased), do: {:unchecked, :malformed}
  def filter(_method, _params, _aliased), do: :none

  @doc "The filter or log field a case-insensitive reader could take `key` for, other than its exact spelling."
  @spec alias_of(term()) :: binary() | nil
  def alias_of(key) when key in @exact, do: nil

  def alias_of(<<first, _::binary>> = key)
      when first in [?a, ?A, ?t, ?T, ?b, ?B, ?f, ?F] and byte_size(key) >= 6 and
             byte_size(key) <= 13 do
    cond do
      Regex.match?(~r/\Aaddress\z/iu, key) -> "address"
      Regex.match?(~r/\Atopics\z/iu, key) -> "topics"
      Regex.match?(~r/\Ablockhash\z/iu, key) -> "blockHash"
      Regex.match?(~r/\Ablocknumber\z/iu, key) -> "blockNumber"
      Regex.match?(~r/\Afromblock\z/iu, key) -> "fromBlock"
      Regex.match?(~r/\Atoblock\z/iu, key) -> "toBlock"
      true -> nil
    end
  end

  def alias_of(_key), do: nil

  @doc """
  What a reply must keep for `judge/2`, or nil when no constraint needs its rows. `:unknown`
  is the reading for a reply decoded before its request is known.
  """
  @spec reading(filter() | :unknown) :: reading() | nil
  def reading(:unknown) do
    %{
      address: @unknown_addresses,
      topics: [@unknown_topics, @unknown_topics, @unknown_topics, @unknown_topics],
      lengths: true,
      numbers: true,
      hashes: true
    }
  end

  def reading(%{address: address, topics: topics, block: block}) do
    positions = if is_list(topics), do: topics, else: []

    case %{
      address: limit(address),
      topics: pad(:lists.map(&limit/1, positions)),
      lengths: positions != [],
      numbers: numeric?(block),
      hashes: match?({:hash, _hash}, block)
    } do
      %{address: nil, topics: [nil, nil, nil, nil], lengths: false, numbers: false, hashes: false} ->
        nil

      reading ->
        reading
    end
  end

  def reading(_filter), do: nil

  defp limit({:only, set}), do: length(Map.values(set))
  defp limit(_selection), do: nil

  defp pad(limits),
    do: limits ++ :lists.sublist([nil, nil, nil, nil], @positions - length(limits))

  defp numeric?({:range, {:unchecked, _from}, {:unchecked, _to}}), do: false
  defp numeric?({:range, _from, _to}), do: true
  defp numeric?(_block), do: false

  @doc "An empty summary that keeps what `reading` asks for."
  @spec summary(reading()) :: summary()
  def summary(%{address: address, topics: topics, lengths: lengths, numbers: numbers} = reading) do
    %{
      address: kept(address),
      topics: :lists.map(&kept/1, topics),
      lengths: if(lengths, do: {nil, true}, else: :skip),
      numbers: if(numbers, do: {nil, nil, true}, else: :skip),
      hashes: if(Map.fetch!(reading, :hashes), do: {%{}, 0, true}, else: :skip)
    }
  end

  defp kept(nil), do: :skip
  defp kept(limit), do: {%{}, limit, true}

  @doc "Starts reading one element of the result array."
  @spec row(summary()) :: row()
  def row(summary), do: {summary, false, false, false, false}

  @doc """
  Reads one member of a row. An array arrives as `{:json_array, first_values, length}`, with at
  most its first four values.
  """
  @spec field(row(), term(), term()) :: row()
  def field({s, _a, t, n, h}, "address", value), do: {address(s, value, true), true, t, n, h}
  def field({s, a, _t, n, h}, "topics", value), do: {topics_of(s, value, true), a, true, n, h}
  def field({s, a, t, _n, h}, "blockNumber", value), do: {number(s, value, true), a, t, true, h}
  def field({s, a, t, n, _h}, "blockHash", value), do: {hash(s, value, true), a, t, n, true}

  def field({s, a, t, n, h} = row, key, value) do
    case alias_of(key) do
      "address" -> {address(s, value, false), a, t, n, h}
      "topics" -> {topics_of(s, value, false), a, t, n, h}
      "blockNumber" -> {number(s, value, false), a, t, n, h}
      "blockHash" -> {hash(s, value, false), a, t, n, h}
      _other -> row
    end
  end

  @doc "Finishes a row. A field it lacked leaves that constraint unchecked."
  @spec row_end(row()) :: summary()
  def row_end({s, a, t, n, h}) do
    s = if a, do: s, else: unread_address(s)
    s = if t, do: s, else: unread_topics(s)
    s = if n, do: s, else: unread_numbers(s)
    if h, do: s, else: unread_hashes(s)
  end

  defp address(%{address: :skip} = s, _value, _exact), do: s

  defp address(%{address: kept} = s, value, exact),
    do: %{s | address: keep(kept, value, 20, exact)}

  defp topics_of(%{topics: topics, lengths: lengths} = s, {:json_array, values, count}, exact)
       when is_list(values) do
    s = %{s | topics: keep_all(topics, values), lengths: shortest(lengths, count)}
    if exact, do: s, else: unread_topics(s)
  end

  defp topics_of(s, _value, _exact), do: unread_topics(s)

  defp keep_all([kept | rest], [value | values]),
    do: [keep(kept, value, 32, true) | keep_all(rest, values)]

  defp keep_all(kept, _values), do: kept

  defp shortest(:skip, _count), do: :skip
  defp shortest({nil, readable}, count), do: {count, readable}
  defp shortest({least, readable}, count), do: {min(least, count), readable}

  defp number(%{numbers: :skip} = s, _value, _exact), do: s

  defp number(%{numbers: {low, high, readable}} = s, value, exact) do
    case quantity(value) do
      {:ok, n} -> %{s | numbers: {lower(low, n), higher(high, n), readable and exact}}
      :error -> %{s | numbers: {low, high, false}}
    end
  end

  defp lower(nil, n), do: n
  defp lower(low, n), do: min(low, n)
  defp higher(nil, n), do: n
  defp higher(high, n), do: max(high, n)

  # Two distinct hashes already show a row from a block other than any one named.
  defp hash(%{hashes: :skip} = s, _value, _exact), do: s

  defp hash(%{hashes: {_set, count, _readable}} = s, _value, _exact) when count >= 2, do: s

  defp hash(%{hashes: {set, count, readable}} = s, value, exact) do
    case remember(set, value, 32) do
      :error -> %{s | hashes: {set, count, false}}
      {:known, set} -> %{s | hashes: {set, count, readable and exact}}
      {:new, set} -> %{s | hashes: {set, count + 1, readable and exact}}
    end
  end

  defp keep(:skip, _value, _size, _exact), do: :skip
  defp keep({_set, room, _readable} = kept, _value, _size, _exact) when room < 0, do: kept

  defp keep({set, room, readable}, value, size, exact) do
    case remember(set, value, size) do
      :error -> {set, room, false}
      {:known, set} -> {set, room, readable and exact}
      {:new, set} -> {set, room - 1, readable and exact and room > 0}
    end
  end

  # A set maps each distinct value's bytes, and the spelling it first arrived in, to its
  # bytes, so a value repeated in that spelling is not decoded again. The keys cannot collide:
  # a spelling is two bytes longer than twice the bytes.
  defp remember(set, value, size) do
    if Map.has_key?(set, value) do
      {:known, set}
    else
      case bytes(value, size) do
        :error ->
          :error

        found ->
          if Map.has_key?(set, found),
            do: {:known, set},
            else: {:new, Map.put(Map.put(set, found, found), value, found)}
      end
    end
  end

  defp unread_address(%{address: {set, room, _readable}} = s),
    do: %{s | address: {set, room, false}}

  defp unread_address(s), do: s

  defp unread_topics(%{topics: topics, lengths: lengths} = s) do
    %{
      s
      | topics: :lists.map(&unread_kept/1, topics),
        lengths: if(lengths == :skip, do: :skip, else: {elem(lengths, 0), false})
    }
  end

  defp unread_kept({set, room, _readable}), do: {set, room, false}
  defp unread_kept(:skip), do: :skip

  defp unread_numbers(%{numbers: {low, high, _readable}} = s),
    do: %{s | numbers: {low, high, false}}

  defp unread_numbers(s), do: s

  defp unread_hashes(%{hashes: {set, count, _readable}} = s),
    do: %{s | hashes: {set, count, false}}

  defp unread_hashes(s), do: s

  @doc "The verdict on a reply's rows, or `:unreadable` for a result that is no array."
  @spec judge(filter(), summary()) :: verdict()
  def judge(%{address: address, topics: topics, block: block}, rows) do
    verdict([
      status(address, part(rows, :address), :address)
      | topic_statuses(topics, rows) ++ block_statuses(block, rows)
    ])
  end

  def judge(_filter, _rows), do: {:unverified, false}

  defp part(%{} = rows, key), do: Map.fetch!(rows, key)
  defp part(_rows, _key), do: :unread

  defp status(:any, _kept, _name), do: :skip
  defp status({:unchecked, _reason}, _kept, _name), do: :filter

  defp status({:only, allowed}, {set, _room, readable}, name) do
    cond do
      :lists.any(fn value -> not Map.has_key?(allowed, value) end, Map.values(set)) ->
        {:mismatch, name}

      readable ->
        :checked

      true ->
        :reply
    end
  end

  defp status({:only, _allowed}, _unread, _name), do: :reply

  defp topic_statuses({:unchecked, _reason}, _rows), do: [:filter]
  defp topic_statuses([], _rows), do: []

  defp topic_statuses(positions, rows) do
    kept = part(rows, :topics)
    kept = if is_list(kept), do: kept, else: [:unread, :unread, :unread, :unread]
    [length_status(positions, part(rows, :lengths)) | position_statuses(positions, kept)]
  end

  defp position_statuses([position | positions], [kept | rest]),
    do: [status(position, kept, :topics) | position_statuses(positions, rest)]

  defp position_statuses([], _kept), do: []

  defp length_status(positions, {least, readable}) do
    last = last_concrete(positions, 0, -1)

    cond do
      least != nil and least <= last -> {:mismatch, :topics}
      least != nil and least < length(positions) -> :filter
      not readable -> :reply
      true -> :skip
    end
  end

  defp length_status(_positions, _unread), do: :reply

  defp last_concrete([{:only, _set} | rest], index, _last),
    do: last_concrete(rest, index + 1, index)

  defp last_concrete([_position | rest], index, last), do: last_concrete(rest, index + 1, last)
  defp last_concrete([], _index, last), do: last

  defp block_statuses({:unchecked, _reason}, _rows), do: [:filter]

  defp block_statuses({:hash, wanted}, rows) do
    case part(rows, :hashes) do
      {set, _count, readable} ->
        cond do
          :lists.any(fn found -> found != wanted end, Map.values(set)) ->
            [{:mismatch, :block_hash}]

          readable ->
            [:checked]

          true ->
            [:reply]
        end

      _unread ->
        [:reply]
    end
  end

  defp block_statuses({:range, from, to}, rows) do
    numbers = part(rows, :numbers)
    [bound_status(from, numbers, :from_block), bound_status(to, numbers, :to_block)]
  end

  defp bound_status({:unchecked, _reason}, _numbers, _name), do: :filter

  defp bound_status(bound, {low, high, readable}, name) do
    cond do
      name == :from_block and low != nil and low < bound -> {:mismatch, name}
      name == :to_block and high != nil and high > bound -> {:mismatch, name}
      readable -> :checked
      true -> :reply
    end
  end

  defp bound_status(_bound, _unread, _name), do: :reply

  defp verdict(statuses) do
    case :lists.search(fn status -> match?({:mismatch, _name}, status) end, statuses) do
      {:value, mismatch} ->
        mismatch

      false ->
        unread = :lists.member(:reply, statuses)

        cond do
          :lists.all(fn status -> status in [:skip, :checked] end, statuses) -> {:matched, false}
          :lists.member(:checked, statuses) -> {:partial, unread}
          true -> {:unverified, unread}
        end
    end
  end

  # Criteria

  defp field(criteria, name, atom, aliased) do
    if Map.has_key?(aliased, name) do
      :ambiguous
    else
      case {Map.get(criteria, name, :absent), Map.get(criteria, atom, :absent)} do
        {:absent, :absent} -> :absent
        {value, :absent} -> {:ok, value}
        {:absent, value} -> {:ok, value}
        {value, value} -> {:ok, value}
        _different -> :ambiguous
      end
    end
  end

  defp selection(:ambiguous), do: {:unchecked, :ambiguous}
  defp selection(:absent), do: :any
  defp selection({:ok, nil}), do: :any
  defp selection({:ok, []}), do: :any
  defp selection({:ok, address}) when is_binary(address), do: alternatives([address], 20, %{})
  defp selection({:ok, list}) when is_list(list), do: alternatives(list, 20, %{})
  defp selection(_value), do: {:unchecked, :malformed}

  defp topics(:ambiguous), do: {:unchecked, :ambiguous}
  defp topics(:absent), do: []
  defp topics({:ok, nil}), do: []

  defp topics({:ok, list}) when is_list(list) do
    if length(list) > @positions,
      do: {:unchecked, :too_many_topics},
      else: :lists.map(&position/1, list)
  end

  defp topics(_value), do: {:unchecked, :malformed}

  defp position(nil), do: :any
  defp position([]), do: {:unchecked, :ambiguous}
  defp position(topic) when is_binary(topic), do: alternatives([topic], 32, %{})

  defp position(list) when is_list(list) do
    if :lists.member(nil, list),
      do: {:unchecked, :ambiguous},
      else: alternatives(list, 32, %{})
  end

  defp position(_value), do: {:unchecked, :malformed}

  defp alternatives([value | rest], size, set) do
    case bytes(value, size) do
      :error -> {:unchecked, :malformed}
      found -> alternatives(rest, size, Map.put(set, found, true))
    end
  end

  defp alternatives([], _size, set), do: {:only, set}

  defp block(:ambiguous, _from, _to), do: {:unchecked, :ambiguous}

  defp block({:ok, hash}, from, to) when hash != nil do
    cond do
      present?(from) or present?(to) -> {:unchecked, :ambiguous}
      bytes(hash, 32) == :error -> {:unchecked, :malformed}
      true -> {:hash, bytes(hash, 32)}
    end
  end

  defp block(_hash, from, to), do: {:range, bound(from), bound(to)}

  defp present?(:absent), do: false
  defp present?({:ok, nil}), do: false
  defp present?(_field), do: true

  defp bound(:ambiguous), do: {:unchecked, :ambiguous}
  defp bound(:absent), do: {:unchecked, :tag}

  defp bound({:ok, value}) do
    case quantity(value) do
      {:ok, n} -> n
      :error -> if value in @tags, do: {:unchecked, :tag}, else: {:unchecked, :malformed}
    end
  end

  # Hex

  defp bytes(<<prefix::binary-size(2), hex::binary>>, size)
       when prefix in ["0x", "0X"] and byte_size(hex) == size * 2 do
    case decode(hex) do
      {:ok, found} -> found
      :error -> :error
    end
  end

  defp bytes(_value, _size), do: :error

  defp quantity(<<prefix::binary-size(2), hex::binary>>)
       when prefix in ["0x", "0X"] and byte_size(hex) > 0 and byte_size(hex) <= 64 do
    padded = if byte_size(hex) - div(byte_size(hex), 2) * 2 == 1, do: "0" <> hex, else: hex

    case decode(padded) do
      {:ok, found} -> {:ok, :binary.decode_unsigned(found)}
      :error -> :error
    end
  end

  defp quantity(_value), do: :error

  # Upstreams write lowercase hex, which decodes faster than mixed case.
  defp decode(hex) do
    case Base.decode16(hex, case: :lower) do
      {:ok, found} -> {:ok, found}
      :error -> Base.decode16(hex, case: :mixed)
    end
  end
end
