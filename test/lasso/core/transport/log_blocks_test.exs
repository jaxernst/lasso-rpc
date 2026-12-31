defmodule Lasso.Core.Transport.LogBlocksTest do
  @moduledoc """
  Real `eth_getLogs` rows from four Ethereum, Base and Arbitrum blocks, spelled the ways honest
  providers spell them and faulted the ways an upstream could fault them, digested by
  `UpstreamResponse.parse_unary/3` and compared by `LassoCore.LogCompare.compare/3`.

  Spellings the digest reads as equal: extra keys, no `blockTimestamp`, key order, hex case,
  `removed: false` beside no `removed` or a null one, JSON whitespace and string escapes.
  Spellings that count as a difference, since they can hide one: a case variant of a known key, a
  key given twice, a quantity that is not a hex string or has leading zeros, upper-case hex that
  is not valid hex, null or nested topics, more than four topics and a `removed` that is not a
  boolean. An odd `blockTimestamp` leaves its block unread, and its rows compared all the same. A
  `blockNumber` the digest cannot read, a pending log among them, leaves the whole answer
  unreadable.
  """
  use ExUnit.Case, async: true

  alias Lasso.Core.Transport.UpstreamResponse
  alias Lasso.Core.Transport.UpstreamResponse.Validated
  alias LassoCore.LogCompare

  @dir Path.expand("../../../lasso_core/log_proof", __DIR__)
  @hexes ["address", "data", "blockHash", "transactionHash"]

  setup_all do
    rows =
      @dir
      |> Path.join("*.json.gz")
      |> Path.wildcard()
      |> Enum.flat_map(fn path ->
        path |> File.read!() |> :zlib.gunzip() |> Jason.decode!() |> Map.fetch!("logs")
      end)
      |> Enum.sort_by(&{number(&1), index(&1)})
      |> Enum.map(&Enum.sort(Map.to_list(&1)))

    numbers = rows |> Enum.map(&number/1) |> Enum.uniq()
    %{rows: rows, numbers: numbers, range: {List.first(numbers), List.last(numbers)}}
  end

  describe "honest differences agree" do
    @honest [
      {"extra keys", :extra_keys},
      {"no blockTimestamp", :no_timestamp},
      {"upper-case hex", :upper_hex},
      {"an upper-case 0X prefix", :upper_prefix},
      {"key order", :key_order},
      {"no removed: false", :no_removed},
      {"a null removed", :null_removed},
      {"JSON whitespace", :whitespace},
      {"string escapes", :escapes}
    ]

    for {name, honest} <- @honest do
      @honest_kind honest
      test name, %{rows: rows, range: range} do
        assert compare(rows, honest(rows, @honest_kind), range) == :agree
      end
    end

    test "all of them at once", %{rows: rows, range: range} do
      spelled = Enum.reduce(@honest, rows, fn {_name, kind}, rows -> honest(rows, kind) end)
      assert compare(rows, spelled, range) == :agree
    end
  end

  describe "faults differ" do
    test "a missing block", %{rows: rows, numbers: numbers, range: range} do
      gone = Enum.at(numbers, 1)
      faulty = Enum.reject(rows, &(number(&1) == gone))
      assert compare(rows, faulty, range) == {:differ, [{gone, {:only, :a}}], :none}
    end

    test "one missing log", %{rows: rows, range: range} do
      {faulty, n} = at(rows, 40, fn _row -> :drop end)
      assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
    end

    for key <- ["data", "address", "transactionHash"] do
      @key key
      test "an altered #{key}", %{rows: rows, range: range} do
        {faulty, n} = at(rows, 7, &put(&1, @key, flip(get(&1, @key))))
        assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
      end
    end

    test "an altered topic", %{rows: rows, range: range} do
      flip_topics = fn row -> put(row, "topics", Enum.map(get(row, "topics"), &flip/1)) end
      {faulty, n} = at(rows, 9, flip_topics)
      assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
    end

    for key <- ["logIndex", "transactionIndex"] do
      @key key
      test "an altered #{key}", %{rows: rows, range: range} do
        {faulty, n} = at(rows, 11, &put(&1, @key, "0x" <> Integer.to_string(999, 16)))
        assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
      end
    end

    test "another blockTimestamp for a block", %{rows: rows, numbers: numbers, range: range} do
      later = Enum.at(numbers, 1)

      faulty =
        Enum.map(rows, fn row ->
          if number(row) == later, do: put(row, "blockTimestamp", "0x1"), else: row
        end)

      assert compare(rows, faulty, range) == {:differ, [{later, :content}], :none}
    end

    test "one row of a block with another blockTimestamp", %{rows: rows, range: range} do
      {faulty, n} = at(rows, 21, &put(&1, "blockTimestamp", "0x1"))
      assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
    end

    test "one row of a block with another blockHash", %{rows: rows, range: range} do
      other = "0x" <> String.duplicate("ab", 32)
      {faulty, n} = at(rows, 21, &put(&1, "blockHash", other))
      assert compare(rows, faulty, range) == {:differ, [{n, :unbound}], :none}
    end

    test "removed: true", %{rows: rows, range: range} do
      {faulty, n} = at(rows, 13, &put(&1, "removed", true))
      assert compare(rows, faulty, range) == {:differ, [{n, :content}], :none}
    end

    test "two logs swapped in a block", %{rows: rows, range: range} do
      {first, [x, y | rest]} = Enum.split(rows, 20)
      assert number(x) == number(y)
      faulty = first ++ [y, x | rest]
      assert compare(rows, faulty, range) == {:differ, [{number(x), :content}], :none}
    end

    test "a log given twice", %{rows: rows, range: range} do
      {first, [x | rest]} = Enum.split(rows, 30)
      faulty = first ++ [x, x | rest]
      assert compare(rows, faulty, range) == {:differ, [{number(x), :content}], :none}
    end

    test "a fork", %{rows: rows, numbers: numbers, range: range} do
      forked = List.last(numbers)
      other = "0x" <> String.duplicate("ab", 32)

      faulty =
        Enum.map(rows, fn row ->
          if number(row) == forked, do: put(row, "blockHash", other), else: row
        end)

      assert compare(rows, faulty, range) == {:differ, [{forked, :fork}], :none}
    end

    test "an answer cut off inside a block", %{rows: rows, numbers: numbers, range: range} do
      cut = Enum.take(rows, 300)
      last = number(List.last(cut))
      later = Enum.filter(numbers, &(&1 > last))
      assert later != []

      assert compare(rows, cut, range) ==
               {:differ, [{last, :content} | Enum.map(later, &{&1, {:only, :a}})], :b}
    end

    test "an empty answer beside a full one", %{rows: rows, numbers: numbers, range: range} do
      assert compare(rows, [], range) ==
               {:differ, Enum.map(numbers, &{&1, {:only, :a}}), :b}
    end

    test "a block given twice", %{rows: rows, numbers: numbers, range: range} do
      first = List.first(numbers)
      again = Enum.filter(rows, &(number(&1) == first))
      assert compare(rows, rows ++ again, range) == {:differ, [{first, :order}], :none}
    end

    test "no honest spelling hides a fault", %{rows: rows, range: range} do
      faults = [
        fn rows -> elem(at(rows, 40, fn _row -> :drop end), 0) end,
        fn rows -> elem(at(rows, 7, &put(&1, "data", flip(get(&1, "data")))), 0) end,
        fn rows -> elem(at(rows, 13, &put(&1, "removed", true)), 0) end,
        fn rows -> Enum.take(rows, 300) end
      ]

      for fault <- faults, {_name, honest} <- @honest do
        faulty = fault.(rows)
        assert compare(rows, honest(faulty, honest), range) == compare(rows, faulty, range)
        assert compare(rows, faulty, range) != :agree
      end
    end
  end

  describe "spellings that don't read" do
    @unreadable [
      {"a case variant of a known key", &__MODULE__.recase_data/1, :content},
      {"a key given twice", &__MODULE__.twice/1, :content},
      {"a quantity as a JSON number", &__MODULE__.json_number/1, :content},
      {"leading zeros in a quantity", &__MODULE__.leading_zeros/1, :content},
      {"null topics", &__MODULE__.null_topics/1, :content},
      {"nested topics", &__MODULE__.nested_topics/1, :content},
      {"a recased blockHash", &__MODULE__.recase_hash/1, :unbound},
      {"a block hash that is not 32 bytes", &__MODULE__.short_hash/1, :unbound},
      {"upper-case hex that is not valid hex", &__MODULE__.odd_upper/1, :content},
      {"five topics", &__MODULE__.five_topics/1, :content},
      {"removed as a string", &__MODULE__.removed_string/1, :content},
      {"two blockTimestamps that disagree", &__MODULE__.two_timestamps/1, :content}
    ]

    for {name, spell, kind} <- @unreadable do
      @spell spell
      @kind kind
      test "#{name} counts as a difference, even spelled the same on both sides", %{
        rows: rows,
        range: range
      } do
        {spelled, n} = at(rows, 7, @spell)
        assert compare(rows, spelled, range) == {:differ, [{n, @kind}], :none}
        assert compare(spelled, spelled, range) == {:differ, [{n, @kind}], :none}
      end
    end

    @odd_timestamps [
      {"an unreadable blockTimestamp", &__MODULE__.odd_timestamp/1},
      {"a null blockTimestamp", &__MODULE__.null_timestamp/1},
      {"a recased blockTimestamp", &__MODULE__.recase_timestamp/1},
      {"a recased blockTimestamp beside the exact one", &__MODULE__.second_timestamp/1},
      {"the same blockTimestamp twice", &__MODULE__.twice_timestamp/1},
      {"a blockTimestamp one row leaves out", &__MODULE__.no_timestamp/1}
    ]

    for {name, spell} <- @odd_timestamps do
      @spell spell
      test "#{name} is unread, and hides no altered log", %{rows: rows, range: range} do
        {spelled, n} = at(rows, 7, @spell)
        assert compare(rows, spelled, range) == {:differ, [{n, :unread}], :none}
        assert compare(spelled, spelled, range) == {:differ, [{n, :unread}], :none}

        altered = &put(&1, "data", flip(get(&1, "data")))
        {beside, ^n} = at(rows, 7, &altered.(@spell.(&1)))
        assert compare(rows, beside, range) == {:differ, [{n, :content}], :none}
        assert compare(beside, rows, range) == {:differ, [{n, :content}], :none}
      end
    end

    test "a blockTimestamp one row gives in milliseconds is no difference", %{
      rows: rows,
      range: range
    } do
      {spelled, n} = at(rows, 7, &put(&1, "blockTimestamp", milliseconds(&1)))
      assert compare(rows, spelled, range) == :agree
      assert compare(spelled, spelled, range) == :agree

      {beside, ^n} = at(rows, 7, &(&1 ++ [{"blockTimestamp", milliseconds(&1)}]))
      assert compare(rows, beside, range) == {:differ, [{n, :unread}], :none}
    end

    test "a false BlockTimestamp counts as a difference", %{rows: rows, range: range} do
      spell = &rename(put(&1, "blockTimestamp", "0x1"), "blockTimestamp", "BlockTimestamp")
      {spelled, n} = at(rows, 7, spell)
      assert compare(rows, spelled, range) == {:differ, [{n, :content}], :none}
    end

    test "a blockNumber that is no hex string leaves the answer unreadable", %{
      rows: rows,
      range: range
    } do
      {spelled, _n} = at(rows, 7, &put(&1, "blockNumber", {:raw, "1"}))
      assert compare(rows, spelled, range) == {:unreadable, [:b]}
    end

    test "a pending log leaves the answer unreadable", %{rows: rows, range: range} do
      {spelled, _n} = at(rows, 7, &put(&1, "blockNumber", nil))
      assert compare(rows, spelled, range) == {:unreadable, [:b]}
    end

    test "a recased blockNumber leaves the answer unreadable", %{rows: rows, range: range} do
      {spelled, _n} = at(rows, 7, &rename(&1, "blockNumber", "BlockNumber"))
      assert compare(rows, spelled, range) == {:unreadable, [:b]}
    end

    test "an element that is no object leaves the answer unreadable", %{rows: rows} do
      reply = String.replace(reply(rows), ~s("result":[), ~s("result":["0x1",))

      assert {:ok, %Validated{log_blocks: :unreadable}} =
               UpstreamResponse.parse_unary(reply, nil, true)
    end

    test "a result that is no array is unreadable" do
      reply = ~s({"jsonrpc":"2.0","id":1,"result":null})

      assert {:ok, %Validated{log_blocks: :unreadable}} =
               UpstreamResponse.parse_unary(reply, nil, true)
    end
  end

  describe "the digest beside the filter check" do
    test "is not computed unless asked, and leaves the filter summary as it was", %{rows: rows} do
      reply = reply(rows)

      criteria = %{"fromBlock" => "0x1", "toBlock" => "0xffffffffff"}
      filter = LassoCore.LogFilter.filter("eth_getLogs", [criteria], %{})
      summary = LassoCore.LogFilter.summary(filter)

      assert {:ok, %Validated{log_blocks: nil, log_rows: plain}} =
               UpstreamResponse.parse_unary(reply, summary)

      assert {:ok, %Validated{log_blocks: blocks, log_rows: ^plain}} =
               UpstreamResponse.parse_unary(reply, summary, true)

      assert is_list(blocks)
      assert {:ok, %Validated{log_blocks: nil}} = UpstreamResponse.parse_unary(reply)
    end

    test "keeps one entry per block with its hash and row count", %{
      rows: rows,
      numbers: numbers
    } do
      blocks = digest(rows)
      assert Enum.map(blocks, &elem(&1, 0)) == numbers

      for {n, hash, timestamp, count, digest} <- blocks do
        in_block = Enum.filter(rows, &(number(&1) == n))
        assert count == length(in_block)
        "0x" <> hex = get(hd(in_block), "blockHash")
        assert hash == Base.decode16!(hex, case: :mixed)
        assert timestamp == quantity(get(hd(in_block), "blockTimestamp"))
        assert byte_size(digest) == 32
      end
    end

    test "keeps nothing that refers to the reply's bytes", %{rows: rows} do
      for {_n, hash, _timestamp, _count, digest} <- digest(rows) do
        assert :binary.referenced_byte_size(hash) == 32
        assert :binary.referenced_byte_size(digest) == 32
      end
    end
  end

  test "digests of an answer's slices, joined, agree with the whole", %{
    rows: rows,
    range: range
  } do
    whole = digest(rows)
    by_block = Enum.chunk_by(rows, &number/1)

    for seed <- 1..30 do
      :rand.seed(:exsss, {seed, seed, seed})
      kinds = Enum.map(@honest, &elem(&1, 1)) -- [:no_timestamp]

      joined =
        by_block
        |> slices()
        |> Enum.flat_map(fn slice -> digest(honest(Enum.concat(slice), Enum.random(kinds))) end)

      assert joined == whole
      assert LogCompare.compare(whole, joined, range) == :agree
    end
  end

  # Spellings an upstream could send

  def recase_data(row), do: rename(row, "data", "Data")
  def twice(row), do: row ++ [{"data", get(row, "data")}]
  def odd_upper(row), do: put(row, "data", "0xABC")
  def removed_string(row), do: put(row, "removed", "false")

  def leading_zeros(row),
    do: put(row, "logIndex", "0x0" <> String.trim_leading(get(row, "logIndex"), "0x"))

  def null_topics(row), do: put(row, "topics", nil)
  def nested_topics(row), do: put(row, "topics", [get(row, "topics")])
  def recase_hash(row), do: rename(row, "blockHash", "BlockHash")
  def recase_timestamp(row), do: rename(row, "blockTimestamp", "BlockTimestamp")
  def second_timestamp(row), do: row ++ [{"BlockTimestamp", get(row, "blockTimestamp")}]
  def twice_timestamp(row), do: row ++ [{"blockTimestamp", get(row, "blockTimestamp")}]
  def two_timestamps(row), do: row ++ [{"blockTimestamp", "0x1"}]
  def odd_timestamp(row), do: put(row, "blockTimestamp", "0xzz")
  def null_timestamp(row), do: put(row, "blockTimestamp", nil)
  def no_timestamp(row), do: List.keydelete(row, "blockTimestamp", 0)
  def short_hash(row), do: put(row, "blockHash", "0x" <> String.duplicate("ab", 31))

  defp milliseconds(row),
    do: "0x" <> Integer.to_string(quantity(get(row, "blockTimestamp")) * 1_000, 16)

  def json_number(row),
    do: put(row, "logIndex", {:raw, Integer.to_string(quantity(get(row, "logIndex")))})

  def five_topics(row),
    do: put(row, "topics", List.duplicate("0x" <> String.duplicate("11", 32), 5))

  defp honest(rows, :extra_keys),
    do: Enum.map(rows, &(&1 ++ [{"chainId", "0x1"}, {"extra", %{"nested" => [1, 2.5, nil]}}]))

  defp honest(rows, :no_timestamp), do: Enum.map(rows, &List.keydelete(&1, "blockTimestamp", 0))

  defp honest(rows, :upper_hex) do
    Enum.map(rows, fn row ->
      Enum.map(row, fn
        {key, "0x" <> hex} when key in @hexes -> {key, "0x" <> String.upcase(hex)}
        {"topics", topics} -> {"topics", Enum.map(topics, &upcase/1)}
        pair -> pair
      end)
    end)
  end

  defp honest(rows, :upper_prefix) do
    Enum.map(rows, fn row ->
      Enum.map(row, fn
        {key, "0x" <> hex} when key in @hexes -> {key, "0X" <> hex}
        pair -> pair
      end)
    end)
  end

  defp honest(rows, :key_order), do: Enum.map(rows, &Enum.reverse/1)

  defp honest(rows, :no_removed), do: Enum.map(rows, &List.delete(&1, {"removed", false}))

  defp honest(rows, :null_removed) do
    Enum.map(rows, fn row ->
      if {"removed", true} in row, do: row, else: put(row, "removed", nil)
    end)
  end

  defp honest(rows, :whitespace), do: Enum.map(rows, &[:spaced | &1])

  defp honest(rows, :escapes) do
    Enum.map(rows, fn row ->
      Enum.map(row, fn
        {"address", "0x" <> hex} -> {"address", {:raw, ~s("\\u0030x#{hex}")}}
        pair -> pair
      end)
    end)
  end

  defp upcase("0x" <> hex), do: "0x" <> String.upcase(hex)

  # Replies

  defp compare(a, b, range), do: LogCompare.compare(digest(a), digest(b), range)

  defp digest(rows) do
    reply = reply(rows)
    assert {:ok, %Validated{log_blocks: blocks}} = UpstreamResponse.parse_unary(reply, nil, true)
    blocks
  end

  defp reply(rows),
    do: ~s({"jsonrpc":"2.0","id":1,"result":[) <> Enum.map_join(rows, ",", &object/1) <> "]}"

  defp object([:spaced | pairs]), do: "{\n  " <> members(pairs, " : ", ",\n  ") <> "\n}"
  defp object(pairs), do: "{" <> members(pairs, ":", ",") <> "}"

  defp members(pairs, colon, comma) do
    Enum.map_join(pairs, comma, fn {key, value} ->
      Jason.encode!(key) <> colon <> value(value)
    end)
  end

  defp value({:raw, json}), do: json
  defp value(value), do: Jason.encode!(value)

  # Rows

  defp at(rows, index, change) do
    row = Enum.at(rows, index)

    rows =
      case change.(row) do
        :drop -> List.delete_at(rows, index)
        changed -> List.replace_at(rows, index, changed)
      end

    {rows, number(row)}
  end

  defp get(row, key), do: row |> List.keyfind(key, 0) |> elem(1)
  defp put(row, key, value), do: List.keystore(row, key, 0, {key, value})
  defp rename(row, key, name), do: List.keyreplace(row, key, 0, {name, get(row, key)})

  defp number(row) when is_map(row), do: quantity(row["blockNumber"])
  defp number(row), do: quantity(get(row, "blockNumber"))
  defp index(row), do: quantity(row["logIndex"])

  defp quantity("0x" <> hex), do: String.to_integer(hex, 16)

  defp flip("0x" <> <<first, rest::binary>>),
    do: "0x" <> <<if(first == ?f, do: ?e, else: ?f), rest::binary>>

  defp slices([]), do: []

  defp slices(list) do
    {slice, rest} = Enum.split(list, :rand.uniform(length(list)))
    [slice | slices(rest)]
  end
end
