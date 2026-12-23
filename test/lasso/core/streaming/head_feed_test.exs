defmodule Lasso.Core.Streaming.HeadFeedTest do
  use ExUnit.Case, async: true

  alias Lasso.Core.Streaming.HeadFeed

  @limits %{max_lag: 5, replay: 50}

  describe "candidates for a quiet feed" do
    test "are the providers ahead of it, in order" do
      assert quiet([{"b", 100}, {"c", 103}, {"d", 101}], 100) == ["c", "d"]
    end

    test "are none when providers answer and none is ahead" do
      assert quiet([{"b", 100}, {"c", nil}, {"d", 98}], 100) == []
    end

    test "put a height too far ahead to replay last" do
      assert quiet([{"b", 9_000_000}, {"c", 101}], 100) == ["c", "b"]
    end

    test "are all of them when nobody answers" do
      assert quiet([{"b", nil}, {"c", nil}], 100) == ["b", "c"]
    end

    test "start with those that answered when nothing has been delivered" do
      assert quiet([{"b", nil}, {"c", 100}], nil) == ["c", "b"]
    end
  end

  describe "candidates for a feed that fell behind" do
    test "are at least the allowed lag ahead and within replay" do
      assert behind([{"b", 104}, {"c", 105}, {"d", 150}, {"e", 151}], 100) == ["c", "d"]
    end

    test "are none without a comparison" do
      assert behind([{"b", nil}], 100) == []
      assert behind([{"b", 120}], nil) == []
      assert HeadFeed.candidates(:behind, [{"b", 120}], 100, %{@limits | max_lag: nil}) == []
    end
  end

  defp quiet(answers, delivered), do: HeadFeed.candidates(:quiet, answers, delivered, @limits)
  defp behind(answers, delivered), do: HeadFeed.candidates(:behind, answers, delivered, @limits)
end
