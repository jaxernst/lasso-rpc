defmodule LassoCore.LogCompare do
  @moduledoc """
  Where two `eth_getLogs` answers to the same numeric range differ, block by block, without
  either answer's rows.

  Each side is the list of block digests the shell's reply parse builds, in arrival order:
  `{number, block_hash, timestamp, row_count, digest}`, where the hash is the block's 32 bytes,
  `:missing` or `:unreadable`, the timestamp is the rows' `blockTimestamp`, `:missing` or
  `:unreadable`, and the digest covers the block's rows in order over the fields two honest
  providers agree on, or is `:unreadable`. A side whose rows could not be grouped by block is
  `:unreadable` as a whole.

  An answer reaches the comparison only after the filter check every served answer gets, so
  rows outside the range or the filter are that check's to catch, and blocks outside the range
  are not read here. An answer that fails the check is a failed attempt, never a difference.

  `compare/3` reads only the blocks in the requested range and says where they
  differ, never which side is right:

    * `:content`: the same block hash with a known difference: another count of rows, another
      digest or another timestamp, whatever else about the block is unreadable;
    * `:unbound`: a known difference where the sides name no one block;
    * `:fork`: another block hash at the same height;
    * `{:only, side}`: the block holds logs on one side only;
    * `:unread`: the same block hash, no known difference and a spelling the digest does not
      read, so only a proof can say whether the rows differ;
    * `:unnamed`: no known difference, but only one side names a readable block hash or a hash
      does not read;
    * `:order`: the block came out of ascending order or twice on a side, and both sides have
      rows in it;
    * `{:order, side}`: it did on the only side that has rows in it.

  A side is cut short when it is a per-block prefix of the other: every difference is a block
  the other side holds after this side's last block, except that this side's last block may
  hold fewer rows. An empty side beside a full one is cut short at the start of the range.
  """

  @type side :: :a | :b
  @type block_hash :: binary() | :missing | :unreadable
  @type timestamp :: non_neg_integer() | :missing | :unreadable
  @type block ::
          {non_neg_integer(), block_hash(), timestamp(), non_neg_integer(),
           binary() | :unreadable}
  @type blocks :: [block()] | :unreadable
  @type kind ::
          :content
          | :unbound
          | :fork
          | {:only, side()}
          | :unread
          | :unnamed
          | :order
          | {:order, side()}
  @type result ::
          :agree
          | {:differ, [{non_neg_integer(), kind()}], side() | :none}
          | {:unreadable, [side()]}

  @doc "Where `a` and `b` differ over the blocks `from` to `to`, the range the request named."
  @spec compare(blocks(), blocks(), {non_neg_integer(), non_neg_integer()}) :: result()
  def compare(:unreadable, :unreadable, _range), do: {:unreadable, [:a, :b]}
  def compare(:unreadable, _b, _range), do: {:unreadable, [:a]}
  def compare(_a, :unreadable, _range), do: {:unreadable, [:b]}

  def compare(a, b, {from, to}) do
    indexed_a = index(a, from, to)
    indexed_b = index(b, from, to)

    differences =
      :lists.flatmap(
        fn number ->
          case kind(Map.get(indexed_a, number, :absent), Map.get(indexed_b, number, :absent)) do
            :same -> []
            kind -> [{number, kind}]
          end
        end,
        numbers(indexed_a, indexed_b)
      )

    case differences do
      [] -> :agree
      _ -> {:differ, differences, cut_short(differences, indexed_a, indexed_b)}
    end
  end

  # Maps each block number in range to its entry, or to `:order` when it repeats or follows a
  # higher number.
  defp index(blocks, from, to) do
    {indexed, _last} =
      :lists.foldl(
        fn {number, hash, timestamp, count, digest}, {indexed, last} ->
          cond do
            number < from or number > to ->
              {indexed, last}

            Map.has_key?(indexed, number) or (last != nil and number < last) ->
              {Map.put(indexed, number, :order), max_number(number, last)}

            true ->
              {Map.put(indexed, number, {hash, timestamp, count, digest}), number}
          end
        end,
        {%{}, nil},
        blocks
      )

    indexed
  end

  defp numbers(indexed_a, indexed_b) do
    both =
      :lists.foldl(
        fn number, seen -> Map.put(seen, number, true) end,
        indexed_a,
        Map.keys(indexed_b)
      )

    :lists.sort(fn x, y -> x <= y end, Map.keys(both))
  end

  defp kind(:order, :absent), do: {:order, :a}
  defp kind(:absent, :order), do: {:order, :b}
  defp kind(:order, _b), do: :order
  defp kind(_a, :order), do: :order
  defp kind(:absent, _b), do: {:only, :b}
  defp kind(_a, :absent), do: {:only, :a}

  # A timestamp on one side only is equal: providers differ on sending it.
  defp kind({hash_a, time_a, count_a, digest_a}, {hash_b, time_b, count_b, digest_b}) do
    bound? = is_binary(hash_a) and hash_a == hash_b

    known? =
      count_a != count_b or differ?(digest_a, digest_b) or
        differ?(seconds(time_a), seconds(time_b))

    unread? = :lists.member(:unreadable, [hash_a, hash_b, digest_a, digest_b, time_a, time_b])

    cond do
      is_binary(hash_a) and is_binary(hash_b) and hash_a != hash_b -> :fork
      known? and bound? -> :content
      known? -> :unbound
      hash_a == hash_b and not unread? -> :same
      bound? -> :unread
      true -> :unnamed
    end
  end

  # Only two values that both read can differ.
  defp differ?(a, b),
    do: a not in [:missing, :unreadable] and b not in [:missing, :unreadable] and a != b

  @doc """
  A `blockTimestamp` in seconds. A value above 99,999,999,999 is in milliseconds and keeps its
  whole seconds; any other value is in seconds. `:missing` and `:unreadable` stay as they are.
  """
  @spec seconds(timestamp()) :: timestamp()
  def seconds(value) when is_integer(value) and value > 99_999_999_999, do: div(value, 1_000)
  def seconds(value), do: value

  defp cut_short(differences, indexed_a, indexed_b) do
    cond do
      prefix?(differences, :a, indexed_a, indexed_b) -> :a
      prefix?(differences, :b, indexed_b, indexed_a) -> :b
      true -> :none
    end
  end

  defp prefix?(differences, side, short, long) do
    last = :lists.foldl(&max_number/2, nil, Map.keys(short))
    other = if side == :a, do: :b, else: :a

    :lists.any(fn {_number, kind} -> kind == {:only, other} end, differences) and
      :lists.all(
        fn
          {number, {:only, ^other}} ->
            last == nil or number > last

          {number, :content} ->
            number == last and fewer?(Map.get(short, number), Map.get(long, number))

          _difference ->
            false
        end,
        differences
      )
  end

  defp max_number(number, nil), do: number
  defp max_number(number, last), do: max(number, last)

  defp fewer?({_hash_short, _time_short, short, _digest_short}, {_, _, long, _}),
    do: short < long

  defp fewer?(_short, _long), do: false
end
