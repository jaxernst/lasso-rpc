defmodule LassoCore.LogCompareTest.Blocks do
  @moduledoc false

  def block(number, opts \\ []) do
    {number, Keyword.get(opts, :hash, "h" <> Integer.to_string(number)),
     Keyword.get(opts, :timestamp, 1_700_000_000 + number), Keyword.get(opts, :count, 2),
     Keyword.get(opts, :digest, "d" <> Integer.to_string(number))}
  end

  def blocks(numbers), do: Enum.map(numbers, &block/1)
end

defmodule LassoCore.LogCompareTest do
  @moduledoc """
  Vectors for `LassoCore.LogCompare.compare/3` over block digests as data, and a property that
  a list of digests agrees with itself however it is split into slices.
  """
  use ExUnit.Case, async: true

  import LassoCore.LogCompareTest.Blocks

  alias LassoCore.LogCompare

  @range {100, 199}

  @vectors [
    {"identical answers agree", blocks([100, 150, 199]), blocks([100, 150, 199]), :agree},
    {"two empty answers agree", [], [], :agree},
    {"blocks outside the range are not read", blocks([90, 100, 150, 250]), blocks([100, 150]),
     :agree},
    {"other rows under the same block hash differ in content", blocks([100, 150]),
     [block(100), block(150, digest: "other")], {:differ, [{150, :content}], :none}},
    {"a missing log differs in content", [block(100, count: 3, digest: "x"), block(150)],
     [block(100, count: 2, digest: "y"), block(150)], {:differ, [{100, :content}], :none}},
    {"another block hash at the same height is a fork", blocks([100, 150]),
     [block(100), block(150, hash: "0xother")], {:differ, [{150, :fork}], :none}},
    {"a fork wins over different rows", [block(150)],
     [block(150, hash: "0xother", digest: "other")], {:differ, [{150, :fork}], :none}},
    {"a block missing in the middle is one-sided", blocks([100, 150, 199]), blocks([100, 199]),
     {:differ, [{150, {:only, :a}}], :none}},
    {"a block only the second holds", blocks([100, 199]), blocks([100, 150, 199]),
     {:differ, [{150, {:only, :b}}], :none}},
    {"an answer that stops early is cut short", blocks([100, 150, 199]), blocks([100, 150]),
     {:differ, [{199, {:only, :a}}], :b}},
    {"an answer cut inside its last block is cut short",
     [block(100), block(150, count: 5, digest: "full"), block(199)],
     [block(100), block(150, count: 3, digest: "part")],
     {:differ, [{150, :content}, {199, {:only, :a}}], :b}},
    {"an empty answer beside a full one is cut short at the start", [], blocks([100, 150]),
     {:differ, [{100, {:only, :b}}, {150, {:only, :b}}], :a}},
    {"a shorter tail with more rows in its last block is not a prefix",
     [block(100), block(150, count: 3, digest: "x"), block(199)],
     [block(100), block(150, count: 5, digest: "y")],
     {:differ, [{150, :content}, {199, {:only, :a}}], :none}},
    {"a gap before the tail is not a prefix", blocks([100, 150, 199]), blocks([150]),
     {:differ, [{100, {:only, :a}}, {199, {:only, :a}}], :none}},
    {"a fork before the tail is not a prefix", blocks([100, 150, 199]),
     [block(100, hash: "0xother"), block(150)],
     {:differ, [{100, :fork}, {199, {:only, :a}}], :none}},
    {"an unreadable digest beside a readable one may hide a difference",
     [block(150, digest: :unreadable)], [block(150)], {:differ, [{150, :content}], :none}},
    {"so may two unreadable digests", [block(150, digest: :unreadable)],
     [block(150, digest: :unreadable)], {:differ, [{150, :content}], :none}},
    {"an unreadable block hash names no block both answers do", [block(150, hash: :unreadable)],
     [block(150)], {:differ, [{150, :unbound}], :none}},
    {"two unreadable block hashes name none either", [block(150, hash: :unreadable)],
     [block(150, hash: :unreadable)], {:differ, [{150, :unbound}], :none}},
    {"nor does a missing block hash beside a present one", [block(150, hash: :missing)],
     [block(150)], {:differ, [{150, :unbound}], :none}},
    {"unreadable rows without a block hash are bound to none", [block(150, hash: :missing)],
     [block(150, hash: :missing, digest: :unreadable)], {:differ, [{150, :unbound}], :none}},
    {"a block only one side has, under no readable hash, is bound to none",
     [block(100), block(150, hash: :unreadable)], [block(100)],
     {:differ, [{150, :unbound}], :none}},
    {"nor is one under no hash", [block(100), block(150, hash: :missing)], [block(100)],
     {:differ, [{150, :unbound}], :none}},
    {"nor is one whose rows don't read", [block(100), block(150, digest: :unreadable)],
     [block(100)], {:differ, [{150, :unbound}], :none}},
    {"a block only one side has may lack a readable timestamp",
     [block(100), block(150, timestamp: :unreadable)], [block(100)],
     {:differ, [{150, {:only, :a}}], :b}},
    {"two missing block hashes compare the rows", [block(150, hash: :missing)],
     [block(150, hash: :missing)], :agree},
    {"another timestamp on both sides differs in content", blocks([100, 150]),
     [block(100), block(150, timestamp: 1)], {:differ, [{150, :content}], :none}},
    {"a fork wins over another timestamp", [block(150)],
     [block(150, hash: "0xother", timestamp: 1)], {:differ, [{150, :fork}], :none}},
    {"a timestamp in milliseconds on the other side is equal", blocks([100, 150]),
     [block(100), block(150, timestamp: (1_700_000_000 + 150) * 1_000)], :agree},
    {"a timestamp in milliseconds on this side is equal",
     [block(100, timestamp: (1_700_000_000 + 100) * 1_000), block(150)], blocks([100, 150]),
     :agree},
    {"a timestamp in milliseconds with a fraction of the second is equal", blocks([100, 150]),
     [block(100), block(150, timestamp: (1_700_000_000 + 150) * 1_000 + 999)], :agree},
    {"a timestamp a second off the other's in milliseconds differs", blocks([100, 150]),
     [block(100), block(150, timestamp: (1_700_000_000 + 151) * 1_000)],
     {:differ, [{150, :content}], :none}},
    {"a timestamp 1,000 times too small differs", blocks([100, 150]),
     [block(100), block(150, timestamp: div(1_700_000_000 + 150, 1_000))],
     {:differ, [{150, :content}], :none}},
    {"a timestamp in microseconds beside one in milliseconds differs",
     [block(100), block(150, timestamp: (1_700_000_000 + 150) * 1_000)],
     [block(100), block(150, timestamp: (1_700_000_000 + 150) * 1_000_000)],
     {:differ, [{150, :content}], :none}},
    {"a timestamp on one side only is equal", blocks([100, 150]),
     [block(100), block(150, timestamp: :missing)], :agree},
    {"an unreadable timestamp is unread", blocks([100, 150]),
     [block(100), block(150, timestamp: :unreadable)], {:differ, [{150, :unread}], :none}},
    {"two unreadable timestamps are unread", [block(150, timestamp: :unreadable)],
     [block(150, timestamp: :unreadable)], {:differ, [{150, :unread}], :none}},
    {"an unreadable timestamp beside a missing one is unread",
     [block(150, timestamp: :unreadable)], [block(150, timestamp: :missing)],
     {:differ, [{150, :unread}], :none}},
    {"an oddly given timestamp that agrees is unread",
     [block(150, timestamp: {:partial, 1_700_000_150})], [block(150)],
     {:differ, [{150, :unread}], :none}},
    {"an oddly given timestamp beside a missing one is unread",
     [block(150, timestamp: {:partial, 1})], [block(150, timestamp: :missing)],
     {:differ, [{150, :unread}], :none}},
    {"an oddly given timestamp that disagrees differs in content",
     [block(150, timestamp: {:partial, 1})], [block(150)], {:differ, [{150, :content}], :none}},
    {"two oddly given timestamps that disagree differ in content",
     [block(150, timestamp: {:partial, 1})], [block(150, timestamp: {:partial, 2})],
     {:differ, [{150, :content}], :none}},
    {"unreadable timestamps without a block hash are unread",
     [block(150, hash: :missing, timestamp: :unreadable)], [block(150, hash: :missing)],
     {:differ, [{150, :unread}], :none}},
    {"an unreadable timestamp hides no missing log", [block(150, timestamp: :unreadable)],
     [block(150, count: 1, digest: "other")], {:differ, [{150, :content}], :none}},
    {"an unreadable timestamp hides no altered log", [block(150, timestamp: :unreadable)],
     [block(150, digest: "other")], {:differ, [{150, :content}], :none}},
    {"an unreadable digest hides no missing log", [block(150, digest: :unreadable)],
     [block(150, count: 1)], {:differ, [{150, :content}], :none}},
    {"an unreadable digest hides no other timestamp", [block(150, digest: :unreadable)],
     [block(150, timestamp: 1)], {:differ, [{150, :content}], :none}},
    {"two unreadable digests hide no missing log", [block(150, digest: :unreadable)],
     [block(150, count: 1, digest: :unreadable)], {:differ, [{150, :content}], :none}},
    {"other rows where one side names no block are bound to none", [block(150, hash: :missing)],
     [block(150, digest: "other")], {:differ, [{150, :unbound}], :none}},
    {"a missing log where a block hash is unreadable is bound to none",
     [block(150, hash: :unreadable)], [block(150, count: 1, digest: "other")],
     {:differ, [{150, :unbound}], :none}},
    {"other rows where neither side names a block are bound to none",
     [block(150, hash: :missing)], [block(150, hash: :missing, digest: "other")],
     {:differ, [{150, :unbound}], :none}},
    {"a repeated block is out of order", blocks([100, 150, 150]), blocks([100, 150]),
     {:differ, [{150, :order}], :none}},
    {"a descending answer is out of order", blocks([199, 150, 100]), blocks([100, 150, 199]),
     {:differ, [{100, :order}, {150, :order}], :none}},
    {"a block out of order that only one side has names that side",
     [block(150, digest: "other"), block(100)], [block(150)],
     {:differ, [{100, {:order, :a}}, {150, :content}], :none}},
    {"a repeated block that only one side has names that side", blocks([100]),
     blocks([100, 150, 150]), {:differ, [{150, {:order, :b}}], :none}},
    {"an unreadable first answer", :unreadable, blocks([100]), {:unreadable, [:a]}},
    {"an unreadable second answer", blocks([100]), :unreadable, {:unreadable, [:b]}},
    {"two unreadable answers", :unreadable, :unreadable, {:unreadable, [:a, :b]}}
  ]

  for {name, a, b, expected} <- @vectors do
    @a a
    @b b
    @expected expected
    test name do
      assert LogCompare.compare(@a, @b, @range) == @expected
    end
  end

  test "a timestamp reads as seconds, from milliseconds above 99,999,999,999" do
    for {value, seconds} <- [
          {1_700_000_150, 1_700_000_150},
          {1_700_000_150_000, 1_700_000_150},
          {1_700_000_150_999, 1_700_000_150},
          {99_999_999_999, 99_999_999_999},
          {100_000_000_000, 100_000_000},
          {1_700_000, 1_700_000},
          {1_700_000_150_000_000, 1_700_000_150_000},
          {:missing, :missing},
          {:unreadable, :unreadable},
          {{:partial, 1_700_000_150_000}, 1_700_000_150}
        ],
        do: assert(LogCompare.seconds(value) == seconds, inspect(value))
  end

  test "swapping the sides swaps every side in the result" do
    for {_name, a, b, expected} <- @vectors do
      assert LogCompare.compare(b, a, @range) == swap(expected)
    end
  end

  test "a list agrees with itself however it is sliced and joined" do
    for seed <- 1..200 do
      :rand.seed(:exsss, {seed, seed, seed})
      numbers = 100..199 |> Enum.filter(fn _n -> :rand.uniform(3) == 1 end)

      list =
        Enum.map(numbers, fn n ->
          block(n, count: :rand.uniform(40), digest: :crypto.strong_rand_bytes(32))
        end)

      joined = list |> slices() |> Enum.flat_map(& &1)

      assert LogCompare.compare(list, joined, @range) == :agree
      assert LogCompare.compare(joined, list, @range) == :agree

      unless list == [] do
        {n, hash, timestamp, count, _digest} = Enum.random(list)
        changed = List.keyreplace(joined, n, 0, {n, hash, timestamp, count, "changed"})
        assert {:differ, [{^n, :content}], :none} = LogCompare.compare(list, changed, @range)
      end
    end
  end

  defp slices([]), do: []

  defp slices(list) do
    {slice, rest} = Enum.split(list, :rand.uniform(length(list)))
    [slice | slices(rest)]
  end

  defp swap(:agree), do: :agree
  defp swap({:unreadable, sides}), do: {:unreadable, sides |> Enum.map(&other/1) |> Enum.sort()}

  defp swap({:differ, differences, cut}) do
    differences =
      Enum.map(differences, fn
        {n, {one_sided, side}} -> {n, {one_sided, other(side)}}
        difference -> difference
      end)

    {:differ, differences, if(cut == :none, do: :none, else: other(cut))}
  end

  defp other(:a), do: :b
  defp other(:b), do: :a
end
