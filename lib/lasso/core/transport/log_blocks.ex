defmodule Lasso.Core.Transport.LogBlocks do
  @moduledoc """
  Folds the rows of an `eth_getLogs` reply into one digest per block while the reply is
  decoded, the input of `LassoCore.LogCompare.compare/3`. Rows are read as they arrive and
  never kept.

  A block's digest is a SHA-256 over its rows in arrival order. Each row contributes `logIndex`
  and `transactionIndex` as integers; `address`, `topics`, `data` and `transactionHash` as hex,
  lower-cased when it holds an upper-case letter and is valid hex; and `removed` only when true.
  Every other key is left out, and so is the order of keys. The block keeps its hash as its 32
  bytes. A row whose spelling the digest does not read (a case variant of a known key, a key
  given twice, a value of the wrong type, odd hex in upper case, a quantity that is not hex or
  has leading zeros, a block hash that is not 32 bytes of hex, more than four topics, a
  `removed` that is neither a boolean nor null) makes its block's digest `:unreadable`, which
  the comparison counts as a difference.

  The block's `blockTimestamp` is kept apart from the digest, so one that doesn't read hides no
  other difference. It is in whole seconds, `:missing` when no row carries one, `:unreadable` when
  none reads, and `{:partial, n}` when `n` is the one value that reads but a row leaves it out,
  gives it twice, under a case variant of the key or in a way that doesn't read. Two values that
  read and differ make the digest `:unreadable`. A row without a readable `blockNumber`, or an
  element of the result that is no object, makes the whole fold `:unreadable`. Nothing kept
  refers to the reply's bytes.
  """

  # The row array accumulator in `UpstreamResponse` keeps this many values.
  @topics 4
  @upper ["A", "B", "C", "D", "E", "F", "X"]
  @upper_key {__MODULE__, :upper}
  @kept ~w(result address topics data blockNumber blockHash blockTimestamp transactionHash
           transactionIndex logIndex removed)

  @type t :: {[LassoCore.LogCompare.block()], open()} | :unreadable
  @typep open ::
           nil
           | {non_neg_integer(), LassoCore.LogCompare.block_hash(),
              LassoCore.LogCompare.timestamp(), non_neg_integer(), term()}
  @type row :: map()

  @spec start() :: t()
  def start, do: {[], nil}

  @doc "An empty row."
  @spec row() :: row()
  def row do
    %{
      number: :missing,
      hash: :missing,
      timestamp: :missing,
      log_index: :missing,
      transaction_index: :missing,
      address: :missing,
      topics: :missing,
      data: :missing,
      transaction_hash: :missing,
      removed: :missing,
      readable: true
    }
  end

  @doc "Reads one member of a row. An array arrives as `{:json_array, first_values, length}`."
  @spec field(row(), term(), term()) :: row()
  def field(row, "blockNumber", value), do: put(row, :number, quantity(value))
  def field(row, "blockHash", value), do: put(row, :hash, block_hash(value))
  def field(row, "blockTimestamp", value), do: dated(row, time(value))
  def field(row, "logIndex", value), do: put(row, :log_index, quantity(value))
  def field(row, "transactionIndex", value), do: put(row, :transaction_index, quantity(value))
  def field(row, "address", value), do: put(row, :address, hex(value))
  def field(row, "topics", value), do: put(row, :topics, topics(value))
  def field(row, "data", value), do: put(row, :data, hex(value))
  def field(row, "transactionHash", value), do: put(row, :transaction_hash, hex(value))
  def field(row, "removed", value), do: put(row, :removed, removed(value))

  def field(row, key, value) do
    cond do
      timestamp_alias?(key) -> dated(row, odd(time(value)))
      LassoCore.LogFilter.alias_of(key) != nil -> %{row | readable: false}
      true -> row
    end
  end

  # The filter check and the one-block proof don't read a row's timestamp, so `alias_of/1` doesn't
  # name it.
  defp timestamp_alias?("blockTimestamp"), do: false

  defp timestamp_alias?(<<first, _::binary>> = key) when first in [?b, ?B],
    do: byte_size(key) in 14..17 and :string.casefold(key) == "blocktimestamp"

  defp timestamp_alias?(_key), do: false

  defp put(row, key, value) do
    case {Map.fetch!(row, key), value} do
      {:missing, :error} -> %{row | key => :missing, readable: false}
      {:missing, value} -> %{row | key => value}
      _repeated -> %{row | readable: false}
    end
  end

  defp time(value) do
    case quantity(value) do
      :error -> :unreadable
      n -> LassoCore.LogCompare.seconds(n)
    end
  end

  defp odd(n) when is_integer(n), do: {:partial, n}
  defp odd(time), do: time

  # Clients differ on which of two `blockTimestamp` keys they read.
  defp dated(%{timestamp: :missing} = row, time), do: %{row | timestamp: time}

  defp dated(%{timestamp: given} = row, time) do
    case merge(given, odd(time)) do
      :conflict -> %{row | timestamp: :unreadable, readable: false}
      merged -> %{row | timestamp: merged}
    end
  end

  defp merge(time, time), do: time

  defp merge(a, b) do
    case {read(a), read(b)} do
      {n, n} when is_integer(n) -> {:partial, n}
      {n, m} when is_integer(n) and is_integer(m) -> :conflict
      {n, _none} when is_integer(n) -> {:partial, n}
      {_none, n} when is_integer(n) -> {:partial, n}
      _neither -> :unreadable
    end
  end

  defp read({:partial, n}), do: n
  defp read(time), do: time

  @doc "Adds a finished row to its block."
  @spec add(t(), row()) :: t()
  def add(:unreadable, _row), do: :unreadable
  def add(_blocks, %{number: number}) when not is_integer(number), do: :unreadable

  def add({closed, {number, hash, timestamp, count, context}}, %{number: number} = row) do
    hash = if hash == row.hash, do: hash, else: :unreadable

    case merge(timestamp, row.timestamp) do
      :conflict -> {closed, {number, hash, :unreadable, count + 1, :unreadable}}
      timestamp -> {closed, {number, hash, timestamp, count + 1, update(context, row)}}
    end
  end

  def add({closed, open}, %{number: number, hash: hash, timestamp: timestamp} = row) do
    context = :crypto.hash_init(:sha256)
    {close(closed, open), {number, hash, timestamp, 1, update(context, row)}}
  end

  @doc "The block digests in arrival order."
  @spec finish(t()) :: LassoCore.LogCompare.blocks()
  def finish(:unreadable), do: :unreadable
  def finish({closed, open}), do: :lists.reverse(close(closed, open))

  @doc """
  The rows of a raw `eth_getLogs` reply that fall in the named blocks, by block number, in
  arrival order. One pass reads the reply and drops every other row as soon as it is read, so
  only rows in those blocks are ever kept. A row whose `blockNumber` cannot be read makes the
  whole reply `:unreadable`. A log field a row repeats or spells in another case, `blockNumber`
  among them, has the value `:unreadable`, since clients differ on what it holds. A
  `blockTimestamp` given twice or spelled in another case has the value `{:spelled, values}`,
  every value the row gives under any spelling, so that a false one is seen beside a true one.
  """
  @spec rows(iodata(), [non_neg_integer()]) ::
          %{optional(non_neg_integer()) => [map()]} | :unreadable
  def rows(raw, numbers) do
    named = :maps.from_list(:lists.map(&{&1, true}, numbers))
    decoders = %{null: nil, array_push: &named_row(&1, &2, named), object_finish: &object/2}

    case :json.decode(IO.iodata_to_binary(raw), :ok, decoders) do
      {%{"result" => result}, :ok, _rest} when is_list(result) -> by_block(result)
      _other -> :unreadable
    end
  rescue
    _undecodable -> :unreadable
  end

  # Only the reply's `result` and a log's own keys are kept, so an unknown field holds no memory
  # once its object is read.
  defp object(pairs, outer) do
    object = :maps.from_list(pairs)
    spelled? = :lists.all(&(LassoCore.LogFilter.alias_of(&1) == nil), :maps.keys(object))
    kept = :maps.with(@kept, object)

    kept =
      if spelled? and map_size(object) == length(pairs), do: kept, else: ambiguous(kept, pairs)

    {timestamp(kept, pairs), outer}
  end

  defp timestamp(kept, pairs) do
    given =
      for {key, value} <- pairs,
          key == "blockTimestamp" or timestamp_alias?(key),
          do: {key, value}

    case given do
      [] -> kept
      [{"blockTimestamp", _value}] -> kept
      _spelled -> Map.put(kept, "blockTimestamp", {:spelled, :lists.map(&elem(&1, 1), given)})
    end
  end

  defp ambiguous(kept, pairs) do
    keys = :lists.map(&elem(&1, 0), pairs)
    respelled = for key <- keys, name = LassoCore.LogFilter.alias_of(key), do: name

    for name <- respelled ++ (keys -- Enum.uniq(keys)),
        name in @kept,
        into: kept,
        do: {name, :unreadable}
  end

  # An object pushed here may sit inside a log's own field, so one that is dropped leaves a mark:
  # the field then doesn't read, instead of reading as if the object weren't there.
  defp named_row(%{} = row, acc, named) do
    case quantity(Map.get(row, "blockNumber")) do
      :error -> [:unreadable | acc]
      number when is_map_key(named, number) -> [{number, row} | acc]
      _other -> [:elsewhere | acc]
    end
  end

  defp named_row(value, acc, _named), do: [value | acc]

  defp by_block(result) do
    named = :lists.filter(&(&1 != :elsewhere), result)

    if :lists.all(&match?({_number, _row}, &1), named),
      do: Enum.group_by(named, &elem(&1, 0), &elem(&1, 1)),
      else: :unreadable
  end

  defp close(closed, nil), do: closed

  defp close(closed, {number, hash, timestamp, count, context}) do
    digest = if context == :unreadable, do: :unreadable, else: :crypto.hash_final(context)
    [{number, hash, timestamp, count, digest} | closed]
  end

  defp update(:unreadable, _row), do: :unreadable
  defp update(_context, %{readable: false}), do: :unreadable

  defp update(context, row) do
    removed = if row.removed == true, do: true, else: false

    canonical =
      :erlang.term_to_binary(
        {row.log_index, row.transaction_index, row.address, row.topics, row.data,
         row.transaction_hash, removed}
      )

    :crypto.hash_update(context, canonical)
  end

  # A leading zero is no quantity: strict clients refuse it.
  defp quantity(<<prefix::binary-size(2), "0", _::binary-size(1), _::binary>>)
       when prefix in ["0x", "0X"],
       do: :error

  defp quantity(<<prefix::binary-size(2), hex::binary>>)
       when prefix in ["0x", "0X"] and byte_size(hex) > 0 and byte_size(hex) <= 64 and
              binary_part(hex, 0, 1) not in ["+", "-"] do
    case Integer.parse(hex, 16) do
      {n, ""} -> n
      _other -> :error
    end
  end

  defp quantity(_value), do: :error

  # The kept hash is its own 32 bytes: a sub-binary would keep the reply alive.
  defp block_hash(<<prefix::binary-size(2), hex::binary-size(64)>>) when prefix in ["0x", "0X"] do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} -> :binary.copy(bytes)
      :error -> :error
    end
  end

  defp block_hash(_value), do: :error

  defp hex(value) when is_binary(value) do
    case :binary.match(value, upper()) do
      :nomatch -> value
      _upper -> lower(value)
    end
  end

  defp hex(_value), do: :error

  # A compiled pattern is several times faster than the list, which `:binary.match/2` would
  # compile again for every value.
  defp upper do
    case :persistent_term.get(@upper_key, nil) do
      nil ->
        pattern = :binary.compile_pattern(@upper)
        :persistent_term.put(@upper_key, pattern)
        pattern

      pattern ->
        pattern
    end
  end

  defp lower(<<prefix::binary-size(2), hex::binary>>) when prefix in ["0x", "0X"] do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} -> "0x" <> Base.encode16(bytes, case: :lower)
      :error -> :error
    end
  end

  defp lower(_value), do: :error

  defp topics({:json_array, values, count}) when count <= @topics and length(values) == count do
    topics = :lists.map(&hex/1, values)
    if :lists.member(:error, topics), do: :error, else: topics
  end

  defp topics(_value), do: :error

  # A null is read as no `removed`, as the proof reads it.
  defp removed(nil), do: false
  defp removed(value) when is_boolean(value), do: value
  defp removed(_value), do: :error
end
