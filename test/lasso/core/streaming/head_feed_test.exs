defmodule Lasso.Core.Streaming.HeadFeedTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Streaming.HeadFeed

  describe "a quiet feed" do
    test "moves to the first provider ahead of it" do
      assert HeadFeed.choose(:quiet, [{"b", 100}, {"c", 103}, {"d", 104}], 100, 5) ==
               {:move, "c"}
    end

    test "stays when providers answer and none is ahead" do
      assert HeadFeed.choose(:quiet, [{"b", 100}, {"c", nil}, {"d", 98}], 100, 5) == :stay
    end

    test "skips a provider that is itself too far behind" do
      assert HeadFeed.choose(:quiet, [{"b", 101}, {"c", 150}], 100, 5) == {:move, "c"}
    end

    test "moves on when nobody answers" do
      assert HeadFeed.choose(:quiet, [{"b", nil}, {"c", nil}], 100, 5) == {:move, "b"}
    end

    test "prefers a provider that answered when it has delivered nothing" do
      assert HeadFeed.choose(:quiet, [{"b", nil}, {"c", 100}], nil, 5) == {:move, "c"}
    end

    test "compares heights without a known block time" do
      assert HeadFeed.choose(:quiet, [{"b", 101}, {"c", 150}], 100, nil) == {:move, "b"}
    end

    test "stays when there is no other provider" do
      assert HeadFeed.choose(:quiet, [], 100, 5) == :stay
    end
  end

  describe "a feed that fell behind" do
    test "moves only to a provider that far ahead" do
      assert HeadFeed.choose(:behind, [{"b", 104}, {"c", 105}], 100, 5) == {:move, "c"}
      assert HeadFeed.choose(:behind, [{"b", 104}, {"c", 104}], 100, 5) == :stay
    end

    test "stays without a comparison" do
      assert HeadFeed.choose(:behind, [{"b", nil}], 100, 5) == :stay
      assert HeadFeed.choose(:behind, [{"b", 150}], nil, 5) == :stay
      assert HeadFeed.choose(:behind, [{"b", 150}], 100, nil) == :stay
    end
  end
end
