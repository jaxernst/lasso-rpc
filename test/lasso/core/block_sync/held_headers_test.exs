defmodule Lasso.BlockSync.HeldHeadersTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.Providers.{Catalog, ChainIdentity}

  setup do
    chain = System.unique_integer([:positive])
    assert HeldHeaders.at(chain, 0) == []
    {:ok, chain: chain}
  end

  test "holds nothing for a chain until someone asks" do
    chain = System.unique_integer([:positive])
    header = header(10)
    HeldHeaders.put(chain, "a", header)
    assert HeldHeaders.at(chain, 10) == []
    HeldHeaders.put(chain, "a", header)
    assert [%{number: 10}] = HeldHeaders.at(chain, 10)
  end

  test "a height gives each instance's header, bloom and parent", %{chain: chain} do
    ours = header(10, bloom: <<5::2048>>)
    theirs = header(10, bloom: <<9::2048>>)
    HeldHeaders.put(chain, "a", ours)
    HeldHeaders.put(chain, "b", ours)
    HeldHeaders.put(chain, "c", theirs)
    HeldHeaders.put(chain, "a", header(11))

    held = HeldHeaders.at(chain, 10)

    assert Enum.sort(for h <- held, do: {h.instance_id, h.hash, h.bloom}) == [
             {"a", hash(ours), <<5::2048>>},
             {"b", hash(ours), <<5::2048>>},
             {"c", hash(theirs), <<9::2048>>}
           ]

    assert Enum.all?(held, &(&1.parent_hash == <<0::256>>))
    assert HeldHeaders.at(chain + 1, 10) == []
  end

  test "a header that doesn't hash to its own hash is not held", %{chain: chain} do
    header = header(10)
    HeldHeaders.put(chain, "a", %{header | "logsBloom" => hex(<<2::2048>>)})
    HeldHeaders.put(chain, "a", Map.delete(header, "hash"))
    HeldHeaders.put(chain, "a", Map.take(header, ["number", "hash", "logsBloom"]))
    HeldHeaders.put(chain, "a", header(10, bloom: <<1::4096>>))
    assert HeldHeaders.at(chain, 10) == []
  end

  test "a header with a field over its size is not held, though it hashes to its own hash", %{
    chain: chain
  } do
    long = :binary.copy(<<1>>, 100_000)

    for opts <- [
          [receipts_root: long],
          [receipts_root: <<>>],
          [parent: long],
          [bloom: long],
          [timestamp: 0x10000000000000000]
        ] do
      header = header(10, opts)
      assert {:verified, _header} = Lasso.RPC.LogProof.verify_header(header)
      HeldHeaders.put(chain, "a", header)
      assert HeldHeaders.at(chain, 10) == []
    end

    too_high = header(0x10000000000000000)
    HeldHeaders.put(chain, "a", too_high)
    assert HeldHeaders.at(chain, 0x10000000000000000) == []

    HeldHeaders.put(chain, "a", header(10, timestamp: 0xFFFFFFFFFFFFFFFF))
    assert [%{timestamp: 0xFFFFFFFFFFFFFFFF}] = HeldHeaders.at(chain, 10)
  end

  test "a header is held without its list of transactions", %{chain: chain} do
    hashes = for n <- 1..3, do: hex(<<n::256>>)
    HeldHeaders.put(chain, "a", Map.put(header(10), "transactions", hashes))
    assert [held] = HeldHeaders.at(chain, 10)
    refute Map.has_key?(held, :transactions)
  end

  test "real Ethereum, Base and Arbitrum headers are held", %{chain: chain} do
    paths = Path.wildcard("test/lasso_core/log_proof/*.json.gz")
    assert length(paths) == 4

    for path <- paths do
      %{"header" => header} = path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()
      "0x" <> number = header["number"]
      HeldHeaders.put(chain, "a", header)

      assert [held] = HeldHeaders.at(chain, String.to_integer(number, 16))
      assert held.hash == hash(header)
      assert hex(held.bloom) == header["logsBloom"]
      assert HeldHeaders.on_chain?(chain, held.hash)
    end
  end

  test "an instance keeps its last 64 headers, whatever heights it claims", %{chain: chain} do
    HeldHeaders.put(chain, "liar", header(0xFFFFFFFFFFFFFFFF))
    for number <- 1..80, do: HeldHeaders.put(chain, "a", header(number))
    for number <- 1..64, do: HeldHeaders.put(chain, "liar", header(number))

    held = fn number -> chain |> HeldHeaders.at(number) |> Enum.map(& &1.instance_id) end
    assert held.(16) == ["liar"]
    assert held.(17) == ["a", "liar"]
    assert held.(80) == ["a"]
    assert held.(0xFFFFFFFFFFFFFFFF) == []
  end

  test "a removed instance has no headers", %{chain: chain} do
    header = header(10)
    HeldHeaders.put(chain, "a", header)
    HeldHeaders.put(chain, "b", header)
    HeldHeaders.remove_instance(chain, "a")
    assert [%{instance_id: "b"}] = HeldHeaders.at(chain, 10)
    HeldHeaders.remove_instance(chain, "b")
    refute HeldHeaders.on_chain?(chain, hash(header))
  end

  test "an instance found on another chain has no headers", %{chain: chain} do
    wrong = "wrong-chain-#{chain}"
    [one, two] = chain_of(1, 2)
    HeldHeaders.put(chain, "a", one)
    HeldHeaders.put(chain, wrong, two)
    assert HeldHeaders.on_chain?(chain, hash(two))

    probe = ChainIdentity.capture(wrong, %{generation: Catalog.active_generation()})
    ChainIdentity.record(probe, :rejected)

    assert HeldHeaders.at(chain, 2) == []
    refute HeldHeaders.on_chain?(chain, hash(two))
    assert HeldHeaders.on_chain?(chain, hash(one))
  end

  describe "on_chain?/2" do
    test "the newest block and its held ancestors, across instances", %{chain: chain} do
      [one, two, three] = chain_of(1, 3)
      HeldHeaders.put(chain, "a", one)
      HeldHeaders.put(chain, "b", two)
      HeldHeaders.put(chain, "a", three)

      for header <- [one, two, three], do: assert(HeldHeaders.on_chain?(chain, hash(header)))
      refute HeldHeaders.on_chain?(chain, <<1::256>>)
    end

    test "a replaced block leaves the chain, at the same height or a lower one", %{chain: chain} do
      [one, two, three] = chain_of(1, 3)
      Enum.each([one, two, three], &HeldHeaders.put(chain, "a", &1))

      replacement = header(2, parent: hash(one), bloom: <<7::2048>>)
      HeldHeaders.put(chain, "a", replacement)

      assert HeldHeaders.on_chain?(chain, hash(replacement))
      assert HeldHeaders.on_chain?(chain, hash(one))
      refute HeldHeaders.on_chain?(chain, hash(two))
      refute HeldHeaders.on_chain?(chain, hash(three))
    end

    test "a head that can't be held doesn't let another instance's old block be newest", %{
      chain: chain
    } do
      [x100, x101] = chain_of(100, 101)
      y102 = header(102, parent: <<7::256>>)
      HeldHeaders.put(chain, "a", x100)
      HeldHeaders.put(chain, "a", x101)
      HeldHeaders.put(chain, "b", x100)
      assert HeldHeaders.on_chain?(chain, hash(x100))

      HeldHeaders.put(chain, "a", Map.delete(y102, "logsBloom"))
      refute HeldHeaders.on_chain?(chain, hash(x101))
      refute HeldHeaders.on_chain?(chain, hash(x100))
      refute HeldHeaders.on_chain?(chain, hash(y102))

      HeldHeaders.put(chain, "b", y102)
      assert HeldHeaders.on_chain?(chain, hash(y102))
      refute HeldHeaders.on_chain?(chain, hash(x100))
    end

    test "an instance that never sends blooms doesn't stop another's blocks from counting", %{
      chain: chain
    } do
      headers = chain_of(1, 3)

      for header <- headers do
        HeldHeaders.put(chain, "bare", Map.delete(header, "logsBloom"))
        refute HeldHeaders.on_chain?(chain, hash(header))
        HeldHeaders.put(chain, "a", header)
        assert HeldHeaders.on_chain?(chain, hash(header))
      end

      assert HeldHeaders.on_chain?(chain, hash(hd(headers)))
    end

    test "a head without a readable height leaves its instance without a newest block", %{
      chain: chain
    } do
      [one, two] = chain_of(1, 2)
      HeldHeaders.put(chain, "b", one)

      for number <- [nil, "0x", "2", "0x10000000000000000"] do
        HeldHeaders.put(chain, "a", two)
        assert HeldHeaders.on_chain?(chain, hash(two))
        HeldHeaders.put(chain, "a", %{two | "number" => number})
        refute HeldHeaders.on_chain?(chain, hash(two))
        assert HeldHeaders.on_chain?(chain, hash(one))
      end
    end

    test "each block is newest when instances disagree, until one is built on", %{chain: chain} do
      [one, ours, next] = chain_of(1, 3)
      theirs = header(2, parent: hash(one), bloom: <<7::2048>>)
      HeldHeaders.put(chain, "a", one)
      HeldHeaders.put(chain, "a", ours)
      HeldHeaders.put(chain, "b", theirs)
      assert HeldHeaders.on_chain?(chain, hash(ours))
      assert HeldHeaders.on_chain?(chain, hash(theirs))

      HeldHeaders.put(chain, "a", next)
      assert HeldHeaders.on_chain?(chain, hash(ours))
      refute HeldHeaders.on_chain?(chain, hash(theirs))
    end

    test "a missing header ends the walk", %{chain: chain} do
      [one, _missed, three] = chain_of(1, 3)
      HeldHeaders.put(chain, "a", one)
      HeldHeaders.put(chain, "a", three)
      assert HeldHeaders.on_chain?(chain, hash(three))
      refute HeldHeaders.on_chain?(chain, hash(one))
    end
  end

  defp chain_of(first, last) do
    Enum.map_reduce(first..last, <<0::256>>, fn number, parent ->
      header = header(number, parent: parent)
      {header, hash(header)}
    end)
    |> elem(0)
  end

  defp header(number, opts \\ []),
    do: Lasso.Testing.Headers.build(number, opts)

  defp hash(%{"hash" => "0x" <> hex}), do: Base.decode16!(hex, case: :mixed)
  defp hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)
end
