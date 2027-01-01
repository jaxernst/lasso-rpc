defmodule LassoCore.LogGapTest.Data do
  @moduledoc false

  @address <<0xAA::160>>
  @topic <<0x11::256>>

  def criteria(opts \\ %{}) do
    Map.merge(
      %{"address" => hex(@address), "topics" => [hex(@topic)]},
      opts
    )
  end

  def request(span, opts \\ []) do
    %{
      criteria: Keyword.get(opts, :criteria, criteria()),
      span: span,
      values: Keyword.get(opts, :values, 1),
      operator: Keyword.get(opts, :operator, "one")
    }
  end

  @doc "The block at a height, on the chain unless `fork` names another."
  def hash(number, fork \\ 0), do: <<fork::128, number::128>>

  def header(number, opts \\ []) do
    fork = Keyword.get(opts, :fork, 0)
    operator = Keyword.get(opts, :operator, "one")

    %{
      number: number,
      hash: hash(number, fork),
      on_chain: Keyword.get(opts, :on_chain, true),
      bloom: Keyword.get(opts, :bloom, :maybe),
      fill: Keyword.get(opts, :fill, 300),
      from: Keyword.get(opts, :from, "#{operator}_a"),
      operator: operator
    }
  end

  @doc "A row with its decoded object, which `fields` adds to."
  def row(number, index \\ 0, opts \\ []) do
    {{hash(number, Keyword.get(opts, :fork, 0)), index}, number,
     {number, index, Keyword.get(opts, :address, @address), Keyword.get(opts, :topics, [@topic]),
      Keyword.get(opts, :data, ""), Keyword.get(opts, :removed, false)},
     Map.merge(%{"logIndex" => hex(<<index>>)}, Keyword.get(opts, :fields, %{}))}
  end

  @doc "A second answer whose rows are all in the held blooms, except the keys in `ruled_out`."
  def answer(rows, opts \\ []) do
    carried =
      if is_list(rows), do: Map.new(rows, fn {key, _, _, _} -> {key, true} end), else: %{}

    %{
      operator: Keyword.get(opts, :operator, "two"),
      rows: rows,
      carried: Map.drop(carried, Keyword.get(opts, :ruled_out, []))
    }
  end

  def block(number, from \\ "one_a", fork \\ 0),
    do: %{number: number, hash: hash(number, fork), from: from}

  def gap(numbers, reason \\ :no_answer),
    do: %{result: :gap, reason: reason, blocks: Enum.map(numbers, &block/1)}

  def replaced(blocks), do: %{result: :replaced, reason: nil, blocks: blocks}
  def agreed(blocks), do: %{result: :agreed, reason: nil, blocks: blocks}

  def unchecked(reason, agreed \\ []),
    do: %{result: :unchecked, reason: reason, blocks: agreed}

  def not_needed, do: %{result: :not_needed, reason: nil, blocks: []}

  def hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end

defmodule LassoCore.LogGapTest do
  @moduledoc """
  Vectors for `LassoCore.LogGap`: when a second provider is asked, who may be, and which of the
  two answers is served.
  """
  use ExUnit.Case, async: true

  import LassoCore.LogGapTest.Data

  alias LassoCore.{LogGap, LogProof}

  @one {:range, 100, 100}
  @wide {:range, 1, 100}

  # {name, request, held headers, heights with a row, {what to do, finding}}
  @first [
    {"an empty block its bloom rules out agrees", request(@one), [header(100, bloom: :no)], [],
     {:serve, agreed([block(100)])}},
    {"an empty block its bloom doesn't rule out is asked about", request(@one), [header(100)], [],
     {:ask, gap([100])}},
    {"a block with a row needs nothing", request(@one), [header(100)], [100],
     {:serve, not_needed()}},
    {"a row at the only height needs no header", request(@one), [], [100],
     {:serve, not_needed()}},
    {"no header held", request(@one), [], [], {:serve, unchecked(:no_header)}},
    {"no header held in a wide range with some rows", request(@wide), [], [40, 41],
     {:serve, unchecked(:no_header)}},
    {"a header held outside the range is no header", request(@one), [header(101)], [],
     {:serve, unchecked(:no_header)}},
    {"a header without a usable bloom", request(@one), [header(100, bloom: :unknown)], [],
     {:serve, unchecked(:no_bloom)}},
    {"a row the bloom rules out is a row all the same", request(@one), [header(100, bloom: :no)],
     [100], {:serve, not_needed()}},
    {"a bloom at the limit for one value", request(@one), [header(100, fill: 598)], [],
     {:ask, gap([100])}},
    {"a bloom over the limit for one value", request(@one), [header(100, fill: 599)], [],
     {:serve, unchecked(:bloom_full)}},
    {"a bloom at the limit for ten values", request(@one, values: 10), [header(100, fill: 277)],
     [], {:ask, gap([100])}},
    {"a bloom over the limit for ten values", request(@one, values: 10), [header(100, fill: 278)],
     [], {:serve, unchecked(:bloom_full)}},
    {"a full bloom that still rules the filter out agrees", request(@one),
     [header(100, fill: 1900, bloom: :no)], [], {:serve, agreed([block(100)])}},
    {"a filter naming no values is asked about however full the bloom",
     request(@one, values: nil), [header(100, fill: 1900)], [], {:ask, gap([100])}},
    {"a bloom of unknown fill is not asked about", request(@one), [header(100, fill: :unknown)],
     [], {:serve, unchecked(:bloom_full)}},
    {"only the newest two heights are looked at", request(@wide),
     [header(100, bloom: :no), header(99, bloom: :no), header(98)], [],
     {:serve, agreed([block(100), block(99)])}},
    {"a row at each of the newest two heights needs no header", request(@wide), [], [99, 100],
     {:serve, not_needed()}},
    {"the newest header has not arrived", request(@wide), [header(99, bloom: :no)], [],
     {:serve, unchecked(:no_header, [block(99)])}},
    {"the newest block missing from a wide range", request(@wide),
     [header(100), header(99), header(98, bloom: :no)], [40, 99], {:ask, gap([100])}},
    {"two suspect heights, newest first", request(@wide), [header(99), header(100)], [40],
     {:ask, gap([100, 99])}},
    {"a height that agreed beside an unchecked one is listed, not agreed", request(@wide),
     [header(100, fill: 1900), header(99, bloom: :no)], [],
     {:serve, unchecked(:bloom_full, [block(99)])}},
    {"two blocks at the newest height above one that agrees", request(@wide),
     [
       header(100, bloom: :no),
       header(100, fork: 1, operator: "three"),
       header(99, bloom: :no)
     ], [], {:serve, unchecked(:contested, [block(99)])}},
    {"the older height unchecked below one that agrees", request(@wide),
     [header(100, bloom: :no)], [], {:serve, unchecked(:no_header, [block(100)])}},
    {"a row at one height and agreement at the other", request(@wide), [header(99, bloom: :no)],
     [100], {:serve, agreed([block(99)])}},
    {"a suspect height outweighs a full bloom", request(@wide),
     [header(100, fill: 1900), header(99)], [], {:ask, gap([99])}},
    {"two blocks at the newest height", request(@one),
     [header(100), header(100, fork: 1, operator: "three")], [], {:serve, unchecked(:contested)}},
    {"two blocks at the newest height, one ruling the filter out", request(@one),
     [header(100), header(100, fork: 1, operator: "three", bloom: :no)], [],
     {:serve, unchecked(:contested)}},
    {"a replaced block beside a suspect one on the chain", request(@one),
     [header(100, fork: 1, on_chain: false, bloom: :no), header(100)], [],
     {:serve, unchecked(:contested)}},
    {"a replaced block beside one on the chain that rules the filter out", request(@one),
     [header(100, fork: 1, on_chain: false), header(100, bloom: :no)], [],
     {:serve, unchecked(:contested)}},
    {"a block not on the held chain", request(@one), [header(100, on_chain: false)], [],
     {:serve, unchecked(:contested)}},
    {"a row at a contested height needs nothing", request(@one),
     [header(100), header(100, fork: 1)], [100], {:serve, not_needed()}},
    {"a search by the held header's hash", request({:hash, hash(100)}),
     [header(100), header(101)], [], {:ask, gap([100])}},
    {"a search by a hash not held", request({:hash, hash(100, 1)}), [header(100)], [],
     {:serve, unchecked(:no_header)}},
    {"a search by hash with rows", request({:hash, hash(100, 1)}), [], [100],
     {:serve, not_needed()}},
    {"a search by hash of one of two blocks held at a height", request({:hash, hash(100)}),
     [header(100), header(100, fork: 1)], [], {:serve, unchecked(:contested)}},
    {"a search by the hash of a replaced block", request({:hash, hash(100, 1)}),
     [header(100), header(100, fork: 1, on_chain: false)], [], {:serve, unchecked(:contested)}}
  ]

  for {name, request, held, present, expected} <- @first do
    @request request
    @held held
    @present Map.new(present, &{&1, true})
    @expected expected
    test "first: #{name}" do
      assert LogGap.first(@request, @held, @present) == @expected
      assert LogGap.first(@request, Enum.reverse(@held), @present) == @expected
    end
  end

  # {name, first operator, held headers, candidate's operator, whether it may be asked}
  @candidates [
    {"another operator", "one", [header(100)], "two", true},
    {"the first provider's operator under another name", "one", [header(100)], "one", false},
    {"the operator of the only header", "one", [header(100, operator: "two")], "two", false},
    {"the operator of one of two headers", "one", [header(100), header(100, operator: "two")],
     "two", true},
    {"a candidate of unknown operator", "one", [header(100)], nil, false},
    {"a first provider of unknown operator", nil, [header(100, operator: "three")], "two", false},
    {"a header of unknown operator", "one", [header(100, operator: nil)], "two", false},
    {"a header of another height", "one", [header(100, operator: "two"), header(99)], "two",
     false}
  ]

  for {name, first, held, candidate, expected} <- @candidates do
    @first_operator first
    @held held
    @candidate candidate
    @expected expected
    test "who may be asked: #{name}" do
      request = request(@one, operator: @first_operator)
      assert LogGap.may_answer?(request, gap([100]), @held, @candidate) == @expected
    end
  end

  # {name, request, gap, headers held now, first rows, second answer, {which to serve, finding}}
  @second [
    {"the newest block's logs replace an empty answer", request(@one), gap([100]), [header(100)],
     [], answer([row(100), row(100, 1)]), {:second, replaced([block(100)])}},
    {"the newest block's logs complete a wide answer", request(@wide), gap([100]),
     [header(100), header(99)], [row(40), row(99)], answer([row(40), row(99), row(100)]),
     {:second, replaced([block(100)])}},
    {"a row it adds further back has a held header too", request(@wide), gap([100]),
     [header(100), header(70)], [], answer([row(70), row(100)]),
     {:second, replaced([block(100), block(70)])}},
    {"two empty heights are filled", request(@wide), gap([100, 99]), [header(100), header(99)],
     [row(40)], answer([row(40), row(99), row(100)]),
     {:second, replaced([block(100), block(99)])}},
    {"one of two suspect heights is filled", request(@wide), gap([100, 99]),
     [header(100), header(99)], [], answer([row(99)]), {:second, replaced([block(99)])}},
    {"a third operator's header supports it", request(@one), gap([100]),
     [header(100, operator: "two"), header(100, operator: "three")], [], answer([row(100)]),
     {:second, replaced([block(100, "three_a")])}},
    {"a search by hash", request({:hash, hash(100)}), gap([100]), [header(100), header(101)], [],
     answer([row(100)]), {:second, replaced([block(100)])}},

    # 1. Every row of the first answer is kept.
    {"a row of the first answer is missing", request(@wide), gap([100]), [header(100)],
     [row(40), row(41)], answer([row(40), row(100)]), {:first, gap([100], :rows_missing)}},
    {"a row of the first answer is in another block", request(@wide), gap([100]), [header(100)],
     [row(40)], answer([row(40, 0, fork: 1), row(100)]), {:first, gap([100], :rows_missing)}},
    {"a row of the first answer has other data", request(@wide), gap([100]), [header(100)],
     [row(40)], answer([row(40, 0, data: "x"), row(100)]), {:first, gap([100], :rows_differ)}},
    {"a row of the first answer has another timestamp", request(@wide), gap([100]), [header(100)],
     [row(40, 0, fields: %{"blockTimestamp" => "0x1"})],
     answer([row(40, 0, fields: %{"blockTimestamp" => "0x2"}), row(100)]),
     {:first, gap([100], :rows_differ)}},
    {"a row of the first answer has lost a field", request(@wide), gap([100]), [header(100)],
     [row(40, 0, fields: %{"blockTimestamp" => "0x1"})], answer([row(40), row(100)]),
     {:first, gap([100], :rows_differ)}},
    {"a row of the first answer has gained a field", request(@wide), gap([100]), [header(100)],
     [row(40)], answer([row(40, 0, fields: %{"extra" => nil}), row(100)]),
     {:first, gap([100], :rows_differ)}},
    {"a row of the first answer has a number of another type", request(@wide), gap([100]),
     [header(100)], [row(40, 0, fields: %{"extra" => [1]})],
     answer([row(40, 0, fields: %{"extra" => [1.0]}), row(100)]),
     {:first, gap([100], :rows_differ)}},
    {"a row of the first answer differs and none is added", request(@wide), gap([100]),
     [header(100)], [row(40)], answer([row(40, 0, fields: %{"extra" => nil})]),
     {:first, gap([100], :rows_differ)}},
    {"one row of the first answer is missing and another differs", request(@wide), gap([100]),
     [header(100)], [row(40), row(41)], answer([row(41, 0, fields: %{"extra" => nil}), row(100)]),
     {:first, gap([100], :rows_missing)}},
    {"the rows both answers have are the same, whatever fields the added one has", request(@wide),
     gap([100]), [header(100)], [row(40, 0, fields: %{"blockTimestamp" => "0x1"})],
     answer([
       row(40, 0, fields: %{"blockTimestamp" => "0x1"}),
       row(100, 0, fields: %{"extra" => 1})
     ]), {:second, replaced([block(100)])}},

    # 2. Every added row has its own support.
    {"the same empty answer", request(@one), gap([100]), [header(100)], [], answer([]),
     {:first, gap([100], :same_answer)}},
    {"an added row at a height with no header held", request(@wide), gap([100]), [header(100)],
     [row(40)], answer([row(40), row(60), row(100)]), {:first, gap([100], :no_header)}},
    {"an added row in a block the first answer has rows of", request(@wide), gap([100]),
     [header(100), header(99)], [row(99)], answer([row(99), row(99, 1), row(100)]),
     {:first, gap([100], :partial_block)}},
    {"an added row of another block", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 0, fork: 1)]), {:first, gap([100], :different_block)}},
    {"one of the added rows is of another block", request(@one), gap([100]), [header(100)], [],
     answer([row(100), row(100, 1, fork: 1)]), {:first, gap([100], :different_block)}},
    {"an added row from another address", request(@one), gap([100]), [header(100)], [],
     answer([row(100), row(100, 1, address: <<0xBB::160>>)]), {:first, gap([100], :filter)}},
    {"an added row with another topic", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 0, topics: [<<0x22::256>>])]), {:first, gap([100], :filter)}},
    {"an added row some clients leave out",
     request(@one, criteria: criteria(%{"topics" => [hex(<<0x11::256>>), nil]})), gap([100]),
     [header(100)], [], answer([row(100)]), {:first, gap([100], :filter)}},
    {"an added row marked removed", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 0, removed: true)]), {:first, gap([100], :filter)}},
    {"an added row past the range", request(@one), gap([100]), [header(100), header(101)], [],
     answer([row(100), row(101)]), {:first, gap([100], :filter)}},
    {"an added row the header's bloom rules out", request(@one), gap([100]), [header(100)], [],
     answer([row(100), row(100, 1)], ruled_out: [{hash(100), 1}]),
     {:first, gap([100], :bloom_disagrees)}},
    {"the held block has no usable bloom now", request(@one), gap([100]),
     [header(100, bloom: :unknown)], [], answer([row(100)], ruled_out: [{hash(100), 0}]),
     {:first, gap([100], :bloom_disagrees)}},

    # 3. The gap itself is filled.
    {"rows only at another held height", request(@wide), gap([100]), [header(100), header(99)],
     [], answer([row(99)]), {:first, gap([100], :not_at_gap)}},

    # 4. The block is still on the newest chain heard of.
    {"the block was replaced while the second provider answered", request(@one), gap([100]),
     [header(100, on_chain: false), header(100, fork: 1)], [], answer([row(100)]),
     {:first, gap([100], :contested)}},
    {"another block claims the height while the second provider answers", request(@one),
     gap([100]), [header(100), header(100, fork: 1, operator: "three")], [], answer([row(100)]),
     {:first, gap([100], :contested)}},
    {"the block left the chain while the second provider answered", request(@one), gap([100]),
     [header(100, on_chain: false)], [], answer([row(100)]), {:first, gap([100], :contested)}},
    {"the logs are the replaced block's and the chain's block is held too", request(@one),
     gap([100]), [header(100, fork: 1, on_chain: false), header(100)], [],
     answer([row(100, 0, fork: 1)]), {:first, gap([100], :contested)}},
    {"the logs are the chain's block's and a replaced one is held too", request(@one), gap([100]),
     [header(100, fork: 1, on_chain: false, operator: "three"), header(100)], [],
     answer([row(100)]), {:first, gap([100], :contested)}},
    {"another height it adds rows at has two blocks", request(@wide), gap([100]),
     [header(100), header(70), header(70, fork: 1, on_chain: false)], [],
     answer([row(70), row(100)]), {:first, gap([100], :contested)}},
    {"the header was dropped while the second provider answered", request(@one), gap([100]), [],
     [], answer([row(100)]), {:first, gap([100], :no_header)}},
    {"another block took the height and the second answer has its logs", request(@one),
     gap([100]), [header(100, fork: 1)], [], answer([row(100, 0, fork: 1)]),
     {:first, gap([100], :not_at_gap)}},
    {"the header and the second answer share a replaced block nothing held contradicts",
     request(@one), %{gap([100]) | blocks: [block(100, "one_a", 1)]}, [header(100, fork: 1)], [],
     answer([row(100, 0, fork: 1)]), {:second, replaced([block(100, "one_a", 1)])}},

    # 5. Three known operators, with the header's not the second provider's.
    {"only the second provider's operator sent the header", request(@one), gap([100]),
     [header(100, operator: "two")], [], answer([row(100)]),
     {:first, gap([100], :no_other_operator)}},
    {"the second provider is the first's operator", request(@one), gap([100]),
     [header(100, operator: "three")], [], answer([row(100)], operator: "one"),
     {:first, gap([100], :no_other_operator)}},
    {"the first provider's operator is unknown", request(@one, operator: nil), gap([100]),
     [header(100)], [], answer([row(100)]), {:first, gap([100], :no_other_operator)}},
    {"the second provider's operator is unknown", request(@one), gap([100]), [header(100)], [],
     answer([row(100)], operator: nil), {:first, gap([100], :no_other_operator)}},
    {"the header's operator is unknown", request(@one), gap([100]),
     [header(100, operator: nil, from: "one_a")], [], answer([row(100)]),
     {:first, gap([100], :no_other_operator)}},

    # 6. A search by hash only takes that block.
    {"a search by hash answered from another block", request({:hash, hash(100)}), gap([100]),
     [header(100)], [], answer([row(100, 0, fork: 1)]), {:first, gap([100], :filter)}},

    # A second provider that lies.
    {"NOT CAUGHT: an invented log in the held block that its bloom leaves room for is served",
     request(@one), gap([100]), [header(100)], [], answer([row(100, 0, data: "invented")]),
     {:second, replaced([block(100)])}},
    {"an invented log under a wrong block hash", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 0, fork: 7, data: "invented")]), {:first, gap([100], :different_block)}},
    {"an invented log the bloom rules out", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 0, data: "invented")], ruled_out: [{hash(100), 0}]),
     {:first, gap([100], :bloom_disagrees)}},

    # Answers that don't read.
    {"an unreadable first answer", request(@one), gap([100]), [header(100)], :unreadable,
     answer([row(100)]), {:first, gap([100], :unreadable_answer)}},
    {"an unreadable second answer", request(@one), gap([100]), [header(100)], [],
     answer(:unreadable), {:first, gap([100], :unreadable_answer)}},
    {"a second answer out of order", request(@one), gap([100]), [header(100)], [],
     answer([row(100, 1), row(100)]), {:first, gap([100], :disordered)}},
    {"a first answer out of order that repeats a row", request(@wide), gap([100]), [header(100)],
     [row(41), row(40), row(40)], answer([row(40), row(41), row(100)]),
     {:second, replaced([block(100)])}},
    {"a second answer that repeats a row", request(@one), gap([100]), [header(100)], [],
     answer([row(100), row(100)]), {:first, gap([100], :disordered)}},
    {"a second answer that adds a row under the key of one it keeps", request(@wide), gap([100]),
     [header(100)], [row(99)], answer([put_elem(row(99), 1, 98), row(99), row(100)]),
     {:first, gap([100], :disordered)}}
  ]

  for {name, request, gap, held, first, answer, expected} <- @second do
    @request request
    @gap gap
    @held held
    @first_rows first
    @answer answer
    @expected expected
    test "second: #{name}" do
      assert LogGap.second(@request, @gap, @held, @first_rows, @answer) == @expected
      assert LogGap.second(@request, @gap, Enum.reverse(@held), @first_rows, @answer) == @expected
    end
  end

  test "an answer's decoded rows read as bytes and integers" do
    decoded = %{
      "address" => hex(<<0xAA::160>>),
      "topics" => [hex(<<0x11::256>>)],
      "data" => "0x",
      "blockNumber" => "0x64",
      "blockHash" => hex(hash(100)),
      "transactionHash" => hex(<<100::256>>),
      "transactionIndex" => "0x0",
      "logIndex" => "0x0"
    }

    assert LogProof.rows([decoded]) == {:ok, [put_elem(row(100), 3, <<100::256>>)]}

    assert LogProof.rows([Map.delete(decoded, "logIndex")]) ==
             {:unverified, :malformed_answer}

    assert LogProof.rows([Map.put(decoded, :repeated, true)]) ==
             {:unverified, :malformed_answer}

    assert LogProof.rows(nil) == {:unverified, :malformed_answer}
  end
end
