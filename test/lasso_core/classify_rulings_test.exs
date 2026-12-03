defmodule LassoCore.ClassifyRulingsTest do
  @moduledoc """
  Base behaviour that proposed rulings 6 and 7 would change, kept until they are approved.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Classify

  test "a contraction negates a quota phrase with either apostrophe" do
    refute Classify.quota_exhausted?("daily limit isn't exceeded")
    refute Classify.quota_exhausted?("daily limit isn’t exceeded")
    assert Classify.quota_exhausted?("daily limit exceeded")
  end

  test "the classifier reads a message's first 4,096 graphemes" do
    # An accented letter written as a base letter and a combining mark is one grapheme of two
    # code points and three bytes.
    accented = String.duplicate("é", 4_095)
    bounded = Classify.bounded_message(accented <> "xy")

    assert bounded == accented <> "x"
    assert byte_size(bounded) == 4_095 * 3 + 1
  end
end
