defmodule LassoCore.LogSplitTest do
  use ExUnit.Case, async: true

  alias LassoCore.LogSplit

  @settings %{
    split?: true,
    max_pieces: 8,
    window: 4,
    floor_ms: 250,
    first_try_percent: LassoCore.Budget.first_try_percent()
  }

  defp provider(id, span, fields \\ []) do
    Map.merge(
      %{
        id: id,
        operator: id,
        declared: span,
        served: nil,
        oldest: nil,
        rest_until: nil,
        budget: nil
      },
      Map.new(fields)
    )
  end

  defp read(from, to, fields \\ []) do
    Map.merge(
      %{
        from: from,
        to: to,
        head: to + 100_000,
        block_time_ms: 2_000,
        now_ms: 0,
        deadline_ms: 5_000,
        compare?: false,
        failed: [],
        whole: :none
      },
      Map.new(fields)
    )
  end

  defp plan(read, providers, settings \\ @settings), do: LogSplit.plan(read, providers, settings)

  describe "whether a read is split" do
    test "never with splitting off" do
      assert :whole == plan(read(1, 50_000), [provider("a", 100)], %{@settings | split?: false})
    end

    test "never when two ready providers take the range whole" do
      assert :whole == plan(read(1, 5_000), [provider("a", 5_000), provider("b", 10_000)])
    end

    test "not before the whole send when one provider takes the range" do
      providers = [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]
      assert :whole == plan(read(1, 50_000), providers)
    end

    test "a provider with no known span may take the range whole" do
      assert :whole == plan(read(1, 50_000), [provider("a", nil), provider("b", 10_000)])
    end

    test "after the whole send fails, a provider with no known span is tried at half the width" do
      read = read(1, 30_000, whole: :failed)

      assert {:pieces, %{span: 15_000, pieces: [{1, 15_000}, {15_001, 30_000}], sends: 17}} =
               plan(read, [provider("f", nil)])

      assert {:pieces, %{span: 7_500, sends: 17}} =
               plan(read, [provider("f", nil, served: 7_500)])
    end

    test "before the whole send a span served by an earlier read limits nothing" do
      assert :whole == plan(read(1, 30_000), [provider("f", nil, served: 7_500)])
    end

    test "the allowance is the pieces and nine more only when a ready provider declares its span" do
      read = read(1, 30_000, whole: :failed)

      assert {:pieces, %{span: 15_000, sends: 11}} =
               plan(read, [provider("f", nil), provider("c", 15_000)])

      assert {:pieces, %{span: 15_000, sends: 17}} =
               plan(%{read | failed: ["c"]}, [provider("f", nil), provider("c", 15_000)])
    end

    test "pieces one provider alone takes count at the next-narrower width, within the cap" do
      alone = [provider("a", 100, operator: :x), provider("b", 49, operator: :x)]
      assert {:pieces, %{span: 100, sends: 16}} = plan(read(1, 300), alone)
      assert {:pieces, %{span: 100, sends: 17}} = plan(read(1, 700), alone)

      shared = [provider("a", 100, operator: :x), provider("c", 100, operator: :x)]

      assert {:pieces, %{span: 100, sends: 12}} =
               plan(read(1, 300), shared ++ [provider("b", 49, operator: :x)])

      assert {:pieces, %{span: 100, sends: 12}} = plan(read(1, 300), [provider("a", 100)])
    end

    test "after the one whole taker's send fails, into pieces two operators take" do
      providers = [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]

      assert {:pieces, plan} = plan(read(1, 50_000, failed: ["a"], whole: :failed), providers)
      assert plan.span == 10_000
      assert plan.paired?
      assert plan.sends == 14

      assert plan.pieces == [
               {1, 10_000},
               {10_001, 20_000},
               {20_001, 30_000},
               {30_001, 40_000},
               {40_001, 50_000}
             ]
    end

    test "up front when the only whole taker rests" do
      providers = [
        provider("a", 50_000, rest_until: 1_000),
        provider("b", 10_000),
        provider("c", 10_000)
      ]

      assert {:pieces, %{span: 10_000}} = plan(read(1, 50_000), providers)
    end

    test "up front under comparison when two operators take each piece" do
      providers = [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]

      assert {:pieces, %{span: 10_000, paired?: true}} =
               plan(read(1, 50_000, compare?: true), providers)
    end

    test "whole under comparison when no two operators take pieces that fit" do
      providers = [provider("a", 50_000), provider("b", 101), provider("c", 101)]
      assert :whole == plan(read(1, 50_000, compare?: true), providers)
    end
  end

  describe "piece size" do
    test "the widest one operator takes when two operators' span needs more than the cap" do
      providers = [provider("a", 2_001), provider("b", 101)]

      assert {:pieces, plan} = plan(read(1_000, 5_999), providers)
      assert plan.span == 2_001
      refute plan.paired?
      assert plan.pieces == [{1_000, 1_997}, {1_998, 3_998}, {3_999, 5_999}]
    end

    test "a read the one wide provider failed is refused when the rest needs more than the cap" do
      providers = [provider("a", 2_001), provider("b", 101)]

      assert :whole == plan(read(1, 1_000), providers)
      assert {:range, 808} == plan(read(1, 1_000, failed: ["a"], whole: :failed), providers)
    end

    test "two providers of one operator are not a pair" do
      providers = [provider("a", 10_000, operator: :x), provider("b", 10_000, operator: :x)]
      assert {:pieces, %{span: 10_000, paired?: false}} = plan(read(1, 50_000), providers)
    end

    test "a provider whose operator is unknown pairs with no one" do
      providers = [provider("a", 10_000), provider("b", 10_000, operator: nil)]
      assert {:pieces, %{paired?: false}} = plan(read(1, 50_000), providers)
    end

    test "providers whose operators are both unknown are neither one operator nor a pair" do
      providers = [provider("a", 10_000, operator: nil), provider("b", 5_000, operator: nil)]
      assert {:pieces, %{span: 10_000, paired?: false}} = plan(read(1, 50_000), providers)
    end

    test "a declared span wins over a served one, and a served one counts without it" do
      assert {:pieces, %{span: 10_000}} =
               plan(read(1, 50_000), [
                 provider("a", 10_000, served: 50_000),
                 provider("b", 10_000)
               ])

      assert :whole ==
               plan(read(1, 50_000), [provider("a", nil, served: 50_000), provider("b", 10_000)])
    end
  end

  describe "refusals with zero calls" do
    test "more pieces than the cap names the most pieces that fit times the span" do
      providers = [provider("a", 5_000), provider("b", 5_000)]
      assert {:range, 40_000} == plan(read(1, 50_000), providers)
    end

    test "budgets that cover fewer pieces name fewer" do
      providers = [provider("a", 10_000, budget: 2), provider("b", 10_000, budget: 1)]
      assert {:range, 30_000} == plan(read(1, 50_000), providers)
    end

    test "a deadline that covers fewer pieces names fewer" do
      providers = [provider("a", 10_000), provider("b", 10_000)]
      assert {:range, 40_000} == plan(read(1, 50_000, deadline_ms: 500), providers)
    end

    test "pieces are read four at once, so the deadline admits four pieces for each floor" do
      providers = [provider("a", 1_000), provider("b", 1_000)]
      settings = %{@settings | max_pieces: 128}

      assert {:pieces, %{pieces: pieces}} = LogSplit.plan(read(1, 76_000), providers, settings)
      assert length(pieces) == 76
      assert {:range, 76_000} == LogSplit.plan(read(1, 80_000), providers, settings)

      assert {:range, 19_000} ==
               LogSplit.plan(read(1, 80_000), providers, %{settings | window: 1})
    end

    test "a refusal names today's size with splitting off and the widest admitted range with it on" do
      providers = [provider("a", 10_000), provider("b", 10_000)]
      read = read(1, 200_000)

      assert 10_000 == LogSplit.size(read, providers, %{@settings | split?: false})
      assert 80_000 == LogSplit.size(read, providers, @settings)
    end

    test "every provider that holds the blocks resting is busy until the first rest ends" do
      providers = [
        provider("a", 50_000, rest_until: 3_000),
        provider("b", 10_000, rest_until: 2_000)
      ]

      assert {:busy, 2_000} == plan(read(1, 50_000), providers)
    end

    test "an old range that only a resting provider holds is busy, not too wide" do
      providers = [
        provider("a", 50_000, rest_until: 2_000),
        provider("b", 10_000, oldest: 40_000),
        provider("c", 10_000, oldest: 40_000)
      ]

      assert {:busy, 2_000} == plan(read(1, 50_000), providers)
    end

    test "no provider that holds the blocks is read as today" do
      assert :whole == plan(read(1, 50_000), [provider("a", 10_000, oldest: 60_000)])
    end
  end

  describe "the newest blocks" do
    test "a chain can change about a minute of blocks below its head, never fewer than seven" do
      assert 1_000 == LogSplit.depth(60)
      assert 30 == LogSplit.depth(2_000)
      assert 7 == LogSplit.depth(12_000)
    end

    test "the unsettled tail is one piece, with no seam inside the depth" do
      providers = [provider("a", 2_001), provider("b", 2_001)]
      read = read(1, 5_000, head: 5_000, block_time_ms: 60)

      assert {:pieces, plan} = plan(read, providers)
      assert {from, 5_000} = :lists.last(plan.pieces)
      assert from <= 5_000 - 1_000 + 1
    end

    test "on a 200 ms chain a provider narrower than the newest minute gets no piece of a read ending at the head" do
      providers = [provider("a", 98), provider("b", 10_000)]
      settings = %{@settings | max_pieces: 64}
      after_whole = [failed: ["b"], whole: :failed, block_time_ms: 200]
      assert 300 == LogSplit.depth(200)

      assert {:pieces, %{span: 98, pieces: pieces}} =
               plan(read(1, 5_000, after_whole), providers, settings)

      assert length(pieces) == 52

      assert {:range, 98} ==
               plan(read(1, 5_000, [head: 5_000] ++ after_whole), providers, settings)

      newest = read(1, 20_000, head: 20_000, block_time_ms: 200)
      assert {:pieces, plan} = plan(newest, providers, settings)
      assert plan.span == 10_000
      assert plan.pieces == [{1, 10_000}, {10_001, 20_000}]
    end

    test "a tail wider than every ready span is refused, naming that span" do
      providers = [provider("a", 2_001), provider("b", 101)]
      assert {:range, 2_001} == plan(read(1, 5_000, head: 5_000, block_time_ms: 20), providers)
    end
  end

  describe "after a whole send ran out of its share of the time" do
    setup do
      %{providers: [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]}
    end

    test "the whole send gets the first try's share of the time left" do
      read = read(1, 50_000)

      assert LogSplit.whole_ms(read, @settings) ==
               div(5_000 * LassoCore.Budget.first_try_percent(), 100)

      assert 4_000 == LogSplit.whole_ms(read, %{@settings | first_try_percent: 80})
    end

    test "pieces when the time left covers them at the floor", %{providers: providers} do
      settings = %{@settings | first_try_percent: 60}
      timed_out = LogSplit.whole_ms(read(1, 50_000), settings)
      read = read(1, 50_000, failed: ["a"], whole: :timeout, now_ms: timed_out)

      assert {:pieces, %{span: 10_000}} = plan(read, providers, settings)
    end

    test "the read's own error, with no further calls, when it doesn't", %{providers: providers} do
      settings = %{@settings | first_try_percent: 90}
      timed_out = LogSplit.whole_ms(read(1, 50_000), settings)
      read = read(1, 50_000, failed: ["a"], whole: :timeout, now_ms: timed_out)

      assert :today == plan(read, providers, settings)
    end
  end

  describe "whether the whole send is cut to its share" do
    test "not when two providers take the range whole, since a timeout leaves one that does" do
      refute LogSplit.cut?(
               read(1, 3_000),
               [provider("a", 3_000), provider("b", 3_000)],
               @settings
             )
    end

    test "not when one provider takes the range and no other holds it" do
      refute LogSplit.cut?(read(1, 3_000), [provider("a", 3_000)], @settings)
      refute LogSplit.cut?(read(1, 3_000), [provider("a", nil, served: 3_000)], @settings)
    end

    test "not for one block, which is never split" do
      refute LogSplit.cut?(read(7, 7), [provider("a", nil), provider("b", nil)], @settings)
    end

    test "when the one whole taker's timeout leaves pieces for the rest" do
      providers = [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]
      assert LogSplit.cut?(read(1, 50_000), providers, %{@settings | first_try_percent: 60})
    end

    test "not when the time after the share cannot cover those pieces" do
      providers = [provider("a", 50_000), provider("b", 10_000), provider("c", 10_000)]
      refute LogSplit.cut?(read(1, 50_000), providers, %{@settings | first_try_percent: 90})
    end

    test "when providers with no known span would be tried at half the width" do
      assert LogSplit.cut?(read(1, 3_000), [provider("a", nil), provider("b", nil)], @settings)
    end
  end

  describe "joined/2" do
    defp row(number, index, hash \\ nil),
      do: %{
        "blockNumber" => "0x" <> Integer.to_string(number, 16),
        "logIndex" => "0x" <> Integer.to_string(index, 16),
        "blockHash" => hash || "0xh" <> Integer.to_string(number)
      }

    test "consecutive pieces whose rows keep their blocks join" do
      assert LogSplit.joined(
               [
                 {{1, 10}, [row(2, 0), row(2, 1), row(10, 0)]},
                 {{11, 20}, []},
                 {{21, 30}, [row(21, 0)]}
               ],
               {99, "0x0"}
             ) == :ok
    end

    test "every row at the last block must carry the anchor's hash, in any letter case" do
      pieces = [{{1, 10}, [row(9, 0), row(10, 0, "0xAB"), row(10, 1, "0xab")]}]
      assert LogSplit.joined(pieces, {10, "0xab"}) == :ok
      assert LogSplit.joined(pieces, {10, "0xcd"}) == {:error, :off_anchor}
    end

    row = fn number, index, hash ->
      %{
        "blockNumber" => "0x" <> Integer.to_string(number, 16),
        "logIndex" => "0x" <> Integer.to_string(index, 16),
        "blockHash" => hash || "0xh" <> Integer.to_string(number)
      }
    end

    for {name, pieces, reason} <- [
          {"a row outside its piece", [{{1, 10}, [row.(11, 0, nil)]}, {{11, 20}, []}],
           :outside_piece},
          {"rows out of order across pieces",
           [
             {{1, 10}, [row.(10, 1, nil)]},
             {{11, 20}, [row.(11, 0, nil)]},
             {{5, 9}, [row.(6, 0, nil)]}
           ], :unordered},
          {"a log twice", [{{1, 10}, [row.(3, 0, nil), row.(3, 0, nil)]}], :unordered},
          {"one hash at two heights",
           [{{1, 10}, [row.(3, 0, "0xaa")]}, {{11, 20}, [row.(12, 0, "0xaa")]}],
           :hash_at_two_heights},
          {"an unreadable row", [{{1, 10}, [%{"blockNumber" => "x"}]}], :unreadable},
          {"a piece that is not a list", [{{1, 10}, nil}], :unreadable}
        ] do
      test "#{name} fails the read" do
        assert LogSplit.joined(unquote(Macro.escape(pieces)), {99, "0x0"}) ==
                 {:error, unquote(reason)}
      end
    end
  end

  test "a piece keeps the error its read would end with: final, then size, then rest, then any" do
    assert LogSplit.stronger?(:retry, nil)
    assert LogSplit.stronger?(:final, :size)
    assert LogSplit.stronger?(:size, :rate)
    assert LogSplit.stronger?(:rate, :retry)
    assert LogSplit.stronger?(:retry, :retry)
    refute LogSplit.stronger?(:retry, :final)
    refute LogSplit.stronger?(:size, :final)
    refute LogSplit.stronger?(:rate, :size)
  end

  test "an attempt gets 60 % of the time left, no more than leaves each later round the floor, and never under it" do
    assert LogSplit.share(5_000, 1, 250) == 3_000
    assert LogSplit.share(5_000, 4, 250) == 3_000
    assert LogSplit.share(2_000, 4, 250) == 1_200
    assert LogSplit.share(1_500, 4, 250) == 750
    assert LogSplit.share(1_000, 4, 250) == 250
    assert LogSplit.share(100, 1, 250) == 250
  end

  test "a read fits when each round left and the closing header read get the floor" do
    assert LogSplit.fits?(1_000, 3, 250)
    refute LogSplit.fits?(999, 3, 250)
    assert LogSplit.fits?(250, 0, 250)
  end
end
