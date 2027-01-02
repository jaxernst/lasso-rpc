defmodule LassoCore.LogBloomTest do
  # Every filter here is matched against the bloom of one block's logs, built bit by bit from the
  # yellow paper's rule. `log_proof_test.exs` checks the same code against real blocks.
  use ExUnit.Case, async: true

  import Bitwise

  alias Lasso.RPC.LogProof
  alias LassoCore.LogBloom

  @a "0x" <> String.duplicate("aa", 20)
  @a2 "0x" <> String.duplicate("a2", 20)
  @b "0x" <> String.duplicate("bb", 20)
  @x "0x" <> String.duplicate("ee", 32)
  @t0 "0x" <> String.duplicate("10", 32)
  @t1 "0x" <> String.duplicate("11", 32)
  @t5 "0x" <> String.duplicate("15", 32)

  # One log at A with topics [T0, T1], and one at B with topic [T5].
  @logged [@a, @t0, @t1, @b, @t5]

  vectors = [
    {"no filter", %{}, :maybe},
    {"a logged address", %{"address" => @a}, :maybe},
    {"an absent address", %{"address" => @a2}, :no},
    {"alternatives with one logged address", %{"address" => [@a2, @a]}, :maybe},
    {"an empty address list and a logged topic", %{"address" => [], "topics" => [@t0]}, :maybe},
    {"an absent topic", %{"topics" => [@x]}, :no},
    {"a wildcard before a logged topic", %{"topics" => [nil, @t1]}, :maybe},
    {"a wildcard before an absent topic", %{"topics" => [nil, @x]}, :no},
    {"topic alternatives with one logged", %{"topics" => [[@x, @t0]]}, :maybe},
    {"a logged address with an absent topic", %{"address" => @a, "topics" => [@x]}, :no},
    {"an absent address with a logged topic", %{"address" => @a2, "topics" => [@t0]}, :no},
    {"a topic logged at another position", %{"address" => @a, "topics" => [@t1]}, :maybe},
    {"a topic from another log", %{"address" => @a, "topics" => [@t5]}, :maybe}
  ]

  for {label, filter, expected} <- vectors do
    test "#{label}: #{expected}" do
      filter = compile(unquote(Macro.escape(filter)))
      assert LogBloom.match(filter, bloom(@logged)) == unquote(expected)
    end
  end

  test "an address with any one of its three bits unset was not logged" do
    <<bits::2048>> = bloom([@a])
    set = for bit <- 0..2047, (bits >>> bit &&& 1) == 1, do: bit
    assert length(set) == 3

    for bit <- set do
      missing_one = <<bxor(bits, 1 <<< bit)::2048>>
      assert LogBloom.match(compile(%{"address" => @a}), missing_one) == :no
    end
  end

  test "a full bloom rules nothing out" do
    full = :binary.copy(<<0xFF>>, 256)
    assert LogBloom.match(compile(%{"address" => @a2}), full) == :maybe
    assert LogBloom.fill(full) == 2048
  end

  test "an all-zero, short, long, hex or missing bloom is unknown, whatever the filter" do
    hex = "0x" <> Base.encode16(bloom(@logged), case: :lower)

    for filter <- [%{}, %{"address" => @a2}],
        bloom <- [<<0::2048>>, <<1::2040>>, <<1::2056>>, <<1::2047>>, hex, "", nil, 1] do
      assert LogBloom.match(compile(filter), bloom) == :unknown
    end
  end

  test "an unreadable filter has no bits" do
    for filter <- [%{"topics" => [[]]}, %{"address" => "0x12"}, %{"topic" => @t0}, nil] do
      assert {:unverified, _reason} = LogProof.compile_bloom(filter)
    end
  end

  test "the shortest group of alternatives" do
    for {filter, shortest} <- [
          {%{}, nil},
          {%{"topics" => [nil, nil]}, nil},
          {%{"address" => @a}, 1},
          {%{"address" => [@a, @a]}, 1},
          {%{"address" => [@a, @a2, @b]}, 3},
          {%{"address" => [@a, @a2, @b], "topics" => [nil, [@t0, @t1]]}, 2}
        ] do
      assert compile(filter).shortest == shortest
    end
  end

  test "a group without values rules nothing out" do
    logged = ExKeccak.hash_256(:binary.copy(<<0xAA>>, 20))
    absent = ExKeccak.hash_256(:binary.copy(<<0xA2>>, 20))

    for {groups, expected, shortest} <- [
          {[[]], :maybe, nil},
          {[[], [logged]], :maybe, 1},
          {[[absent], []], :no, 1}
        ] do
      compiled = LogBloom.compile(groups)
      assert LogBloom.match(compiled, bloom(@logged)) == expected
      assert compiled.shortest == shortest
    end
  end

  test "fill counts the set bits" do
    assert LogBloom.fill(<<0::2048>>) == 0
    assert LogBloom.fill(<<1::1, 0::2046, 1::1>>) == 2
    assert LogBloom.fill(<<0x7F, 0::2040>>) == 7
    assert LogBloom.fill(bloom([@a])) == 3
    assert LogBloom.fill(<<1::2040>>) == :unknown
    assert LogBloom.fill(nil) == :unknown
  end

  defp compile(filter) do
    {:ok, compiled} = LogProof.compile_bloom(filter)
    compiled
  end

  defp bloom(values) do
    bits =
      for "0x" <> hex <- values,
          <<pair::16 <- binary_part(ExKeccak.hash_256(Base.decode16!(hex, case: :lower)), 0, 6)>>,
          reduce: 0,
          do: (bits -> bits ||| 1 <<< (pair &&& 2047))

    <<bits::2048>>
  end
end
