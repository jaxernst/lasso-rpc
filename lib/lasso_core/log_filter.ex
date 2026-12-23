defmodule LassoCore.LogFilter do
  @moduledoc """
  Whether an `eth_getLogs` answer contradicts the filter its request sent. The rules are in
  "Log filter check" in `docs/ARCHITECTURE.md`.

  `filter/3` reads the sent criteria into constraints; one that mainstream clients could read
  differently is `{:unchecked, reason}` and never convicts. A reply folds its rows into the
  bounded `summary/1` as it is decoded: `row/1` starts each element of the result array and
  `field/3` reads one of its members. A field is fully read when every row held one readable
  value under its exact key, so a key repeated in one row cannot stand in for another row
  lacking it. `judge/2` returns the verdict, paired with whether a reply value left a
  checkable constraint unchecked.
  """

  @positions 4
  @unknown_addresses 1_024
  @unknown_topics 128
  @exact [
    "address",
    "topics",
    "data",
    "fromBlock",
    "toBlock",
    "blockHash",
    "blockNumber",
    "transactionIndex",
    "transactionHash",
    "logIndex",
    "removed",
    "blockTimestamp"
  ]
  @folded %{
    "address" => "address",
    "topics" => "topics",
    "data" => "data",
    "fromblock" => "fromBlock",
    "toblock" => "toBlock",
    "blockhash" => "blockHash",
    "blocknumber" => "blockNumber",
    "transactionindex" => "transactionIndex",
    "transactionhash" => "transactionHash",
    "logindex" => "logIndex",
    "removed" => "removed"
  }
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
  @type kept :: {%{optional(term()) => binary()}, integer(), boolean()} | :skip
  @type summary ::
          %{
            rows: non_neg_integer(),
            seen: %{optional(atom()) => {non_neg_integer(), non_neg_integer()}},
            address: kept(),
            topics: [kept()],
            lengths: {non_neg_integer() | nil, boolean()} | :skip,
            numbers: {non_neg_integer() | nil, non_neg_integer() | nil, boolean()} | :skip,
            hashes: kept()
          }
          | :unreadable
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

  # Every name starts with one of these bytes and, casefolded from any spelling, fits in 4 to 17.
  def alias_of(<<first, _::binary>> = key)
      when first in [?a, ?A, ?t, ?T, ?d, ?D, ?f, ?F, ?b, ?B, ?l, ?L, ?r, ?R] and
             byte_size(key) >= 4 and byte_size(key) <= 17,
      do: Map.get(@folded, :string.casefold(key))

  def alias_of(_key), do: nil

  @doc """
  An empty summary keeping what `filter` needs from a reply's rows, or nil when no constraint
  needs them. `:unknown` is the summary for a reply decoded before its request is known.
  """
  @spec summary(filter() | :unknown) :: summary() | nil
  def summary(:unknown) do
    unknown = {%{}, @unknown_topics, true}
    start({%{}, @unknown_addresses, true}, [unknown, unknown, unknown, unknown], true, true, true)
  end

  def summary(%{address: address, topics: topics, block: block}) do
    positions = if is_list(topics), do: topics, else: []
    kept = pad(:lists.map(&kept/1, positions))

    case {kept(address), kept, positions, numeric?(block), match?({:hash, _hash}, block)} do
      {:skip, [:skip, :skip, :skip, :skip], [], false, false} ->
        nil

      {address, kept, positions, numbers, hashes} ->
        start(address, kept, positions != [], numbers, hashes)
    end
  end

  def summary(_filter), do: nil

  defp start(address, topics, lengths, numbers, hashes) do
    %{
      rows: 0,
      seen: %{},
      address: address,
      topics: topics,
      lengths: if(lengths, do: {nil, true}, else: :skip),
      numbers: if(numbers, do: {nil, nil, true}, else: :skip),
      hashes: if(hashes, do: {%{}, 1, true}, else: :skip)
    }
  end

  defp kept({:only, set}), do: {%{}, length(Map.values(set)), true}
  defp kept(_selection), do: :skip

  defp pad(kept),
    do: kept ++ :lists.sublist([:skip, :skip, :skip, :skip], @positions - length(kept))

  defp numeric?({:range, {:unchecked, _from}, {:unchecked, _to}}), do: false
  defp numeric?({:range, _from, _to}), do: true
  defp numeric?(_block), do: false

  @doc "Starts reading one element of the result array."
  @spec row(summary()) :: summary()
  def row(%{rows: rows} = s), do: %{s | rows: rows + 1}

  @doc """
  Reads one member of the current row. An array arrives as `{:json_array, first_values, length}`,
  with at most its first four values.
  """
  @spec field(summary(), term(), term()) :: summary()
  def field(s, "address", value), do: address(seen(s, :address), value, true)
  def field(s, "topics", value), do: topics_of(seen(s, :topics), value, true)
  def field(s, "blockNumber", value), do: number(seen(s, :numbers), value, true)
  def field(s, "blockHash", value), do: hash(seen(s, :hashes), value, true)

  def field(s, key, value) do
    case alias_of(key) do
      "address" -> address(s, value, false)
      "topics" -> topics_of(s, value, false)
      "blockNumber" -> number(s, value, false)
      "blockHash" -> hash(s, value, false)
      _other -> s
    end
  end

  # Counts the rows that hold a field, once per row.
  defp seen(%{rows: row, seen: seen} = s, name) do
    case Map.get(seen, name, {0, 0}) do
      {_count, ^row} -> s
      {count, _row} -> %{s | seen: Map.put(seen, name, {count + 1, row})}
    end
  end

  defp address(%{address: kept} = s, value, exact),
    do: %{s | address: keep(kept, value, 20, exact)}

  defp hash(%{hashes: kept} = s, value, exact), do: %{s | hashes: keep(kept, value, 32, exact)}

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

  defp unread_topics(%{topics: topics, lengths: lengths} = s) do
    %{s | topics: readable(topics, false), lengths: readable(lengths, false)}
  end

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

  # Keeps `room` distinct values and one more, which already shows a value outside any
  # selection of `room`.
  defp keep(:skip, _value, _size, _exact), do: :skip
  defp keep({_set, room, _readable} = kept, _value, _size, _exact) when room < 0, do: kept

  defp keep({set, room, readable}, value, size, exact) do
    case remember(set, value, size) do
      :error -> {set, room, false}
      {:known, set} -> {set, room, readable and exact}
      {:new, set} -> {set, room - 1, readable and exact and room > 0}
    end
  end

  # A set maps each distinct value's bytes, and `{:spelling, text}` for the text it first
  # arrived as, to the bytes, so a value repeated in that spelling is not decoded again.
  defp remember(set, value, size) do
    if Map.has_key?(set, {:spelling, value}) do
      {:known, set}
    else
      case bytes(value, size) do
        :error ->
          :error

        found ->
          if Map.has_key?(set, found),
            do: {:known, set},
            else: {:new, set |> Map.put(found, found) |> Map.put({:spelling, value}, found)}
      end
    end
  end

  @doc "The verdict on a reply's rows, or on `:unreadable` for a result that is no array."
  @spec judge(filter(), summary()) :: verdict()
  def judge(%{address: address, topics: topics, block: block}, rows) do
    verdict([
      status(address, part(rows, :address, :address), :address)
      | topic_statuses(topics, rows) ++ block_statuses(block, rows)
    ])
  end

  def judge(_filter, _rows), do: {:unverified, false}

  # A field's kept values, readable only when every row held it.
  defp part(%{rows: rows, seen: seen} = s, key, name) do
    {count, _row} = Map.get(seen, name, {0, 0})
    readable(Map.fetch!(s, key), count == rows)
  end

  defp part(_rows, _key, _name), do: :unread

  defp readable(kept, complete) when is_list(kept),
    do: :lists.map(fn one -> readable(one, complete) end, kept)

  defp readable({low, high, readable}, complete), do: {low, high, readable and complete}
  defp readable({least, readable}, complete), do: {least, readable and complete}
  defp readable(:skip, _complete), do: :skip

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
    kept =
      case part(rows, :topics, :topics) do
        kept when is_list(kept) -> kept
        _unread -> [:unread, :unread, :unread, :unread]
      end

    [length_status(positions, part(rows, :lengths, :topics)) | position_statuses(positions, kept)]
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

  defp block_statuses({:hash, wanted}, rows),
    do: [status({:only, %{wanted => true}}, part(rows, :hashes, :hashes), :block_hash)]

  defp block_statuses({:range, from, to}, rows) do
    numbers = part(rows, :numbers, :numbers)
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
    case Base.decode16(hex, case: :mixed) do
      {:ok, found} -> found
      :error -> :error
    end
  end

  defp bytes(_value, _size), do: :error

  defp quantity(<<prefix::binary-size(2), hex::binary>>)
       when prefix in ["0x", "0X"] and byte_size(hex) > 0 and byte_size(hex) <= 64 do
    padded = if byte_size(hex) - div(byte_size(hex), 2) * 2 == 1, do: "0" <> hex, else: hex

    case Base.decode16(padded, case: :mixed) do
      {:ok, found} -> {:ok, :binary.decode_unsigned(found)}
      :error -> :error
    end
  end

  defp quantity(_value), do: :error
end
