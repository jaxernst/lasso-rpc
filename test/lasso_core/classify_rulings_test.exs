defmodule LassoCore.ClassifyRulingsTest do
  @moduledoc """
  Pins approved rulings 6 and 7: either apostrophe negates a quota phrase, and the
  classifier reads a message's first 4,096 bytes, cut back to a whole code point.
  """
  use ExUnit.Case, async: true

  alias LassoCore.Classify

  test "a contraction negates a quota phrase with either apostrophe" do
    refute Classify.quota_exhausted?("daily limit isn't exceeded")
    refute Classify.quota_exhausted?("daily limit isn’t exceeded")
    assert Classify.quota_exhausted?("daily limit exceeded")
  end

  # An accented letter written as a base letter and a combining mark is one grapheme of two
  # code points and three bytes.
  @accented "e\u0301"

  test "a quota phrase past the first 4,096 bytes is not read" do
    message = String.duplicate(@accented, 1_400) <> " daily limit exceeded"

    assert byte_size(String.duplicate(@accented, 1_400)) == 4_200
    refute Classify.quota_exhausted?(message)

    assert Classify.quota_exhausted?(
             String.duplicate(@accented, 1_300) <> " daily limit exceeded"
           )
  end

  test "the cut falls back to a whole code point" do
    # 4,095 ASCII bytes leave room for one byte of a two-byte letter, which is dropped.
    assert Classify.bounded_message(String.duplicate("a", 4_095) <> "\u00E9z") ==
             String.duplicate("a", 4_095)

    assert Classify.bounded_message(String.duplicate("a", 4_094) <> "\u00E9z") ==
             String.duplicate("a", 4_094) <> "\u00E9"

    assert byte_size(Classify.bounded_message(String.duplicate("\u20AC", 1_400))) == 4_095
  end

  test "bytes that are not UTF-8 are kept at the cut unless they begin an unfinished sequence" do
    stray = String.duplicate("a", 4_095) <> <<0xBF, 0xBF>>
    assert Classify.bounded_message(stray) == String.duplicate("a", 4_095) <> <<0xBF>>

    lead = String.duplicate("a", 4_095) <> <<0xE2, 0x82, 0xAC>>
    assert Classify.bounded_message(lead) == String.duplicate("a", 4_095)
  end

  test "archival wording is read within the first 4,096 graphemes" do
    error = %{category: :block_not_available, http_status: nil, resolution: nil}

    assert Classify.constraint_kind(
             Map.put(error, :message, String.duplicate(@accented, 4_000) <> " missing trie node")
           ) == :archival

    refute Classify.constraint_kind(
             Map.put(error, :message, String.duplicate(@accented, 4_096) <> " missing trie node")
           )

    assert Classify.constraint_kind(
             Map.put(error, :message, String.duplicate("a", 4_090) <> "pruned")
           ) == :archival

    assert Classify.constraint_kind(
             Map.put(error, :message, String.duplicate("a", 4_091) <> "pruned")
           ) == nil

    refute Classify.constraint_kind(Map.put(error, :message, "header not found"))
  end
end
