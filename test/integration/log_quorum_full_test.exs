defmodule Lasso.Integration.LogQuorumFullTest do
  @moduledoc """
  Wide `eth_getLogs` ranges on a chain under `verify_logs: full`, served by local fake upstreams
  that count every logs call. Each range is compared with one provider of another operator, a
  difference is settled by proof, and the client metadata says how the served answer was
  compared.
  """
  use ExUnit.Case, async: false

  import Lasso.Test.LogUpstreams

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Test.Harness.Rpc

  @moduletag :integration

  @deposit "0x" <> String.duplicate("dd", 20)
  @from 0x1000
  @to 0x1009

  setup do: setup_quorum()

  describe "two operators" do
    test "that agree serve the lane's answer, compared and still unverified",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", rows()}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "b" => 1}
      assert sends(0) == 1
      assert %{"status" => "compared", "peer" => "b"} == meta["log_check"]["comparison"]

      assert %{"completeness" => "unverified", "log_contents" => "unverified"} =
               meta["log_check"]

      assert meta["selected_provider"]["id"] == "a"
      assert_released(context)
    end

    test "that agree describe no comparison once the host rewrites the result",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
      Application.put_env(:lasso, :reply_callback, fn _reply, _context -> {:ok, []} end)
      on_exit(fn -> Application.delete_env(:lasso, :reply_callback) end)

      {:ok, response} =
        request(chain, filter(), 5_000, "/rpc/priority/#{chain}?include_meta=body")

      assert %{"result" => [], "lasso_meta" => meta} = Jason.decode!(response.body)
      assert %{"completeness" => "unverified"} = meta["log_check"]
      refute Map.has_key?(meta["log_check"], "comparison")
      assert_received {:outcome, %{chain_id: ^chain, outcome: :compared}}
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "a peer helper killed mid-send serves the lane and releases the peer's capacity",
         %{chain: chain} = context do
      capacity = Application.get_env(:lasso, :provider_capacity)
      on_exit(fn -> Application.put_env(:lasso, :provider_capacity, capacity) end)
      :persistent_term.put(Lasso.Test.LogUpstreams.Lease, self())
      on_exit(fn -> :persistent_term.erase(Lasso.Test.LogUpstreams.Lease) end)
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", {:slow, 300, rows()}, quiet},
        {"b", {:slow, 200, rows()}, quiet}
      ])

      peer = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "b")
      Application.put_env(:lasso, :provider_capacity, Lasso.Test.LogUpstreams.Lease)

      path = "/rpc/priority/#{chain}?include_meta=body"
      task = Task.async(fn -> request(chain, filter(), 5_000, path) end)
      assert_receive {:upstream, "b", _handler}, 1_000
      Enum.each(peers(), &Process.exit(&1, :kill))

      assert {:ok, response} = Task.await(task)
      assert %{"result" => result, "lasso_meta" => meta} = Jason.decode!(response.body)
      assert result == rows()

      assert %{"status" => "not_compared", "reason" => "peer_failed"} =
               meta["log_check"]["comparison"]

      assert_receive {:lease_released, ^peer}, 1_000
      assert_released(context, :killed)
    end

    test "a peer helper killed mid-send leaves a failed lane its own error",
         %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", {:slow, 300, {:error, -32_603, "lane failed"}}, quiet},
        {"b", {:slow, 1_000, rows()}, quiet}
      ])

      task = Task.async(fn -> request(chain, filter(), 5_000) end)
      assert_receive {:upstream, "b", _handler}, 1_000
      Enum.each(peers(), &Process.exit(&1, :kill))

      assert {:ok, %{status: 200} = response} = Task.await(task)
      assert %{"error" => %{"code" => -32_603}} = Jason.decode!(response.body)
      assert_released(context, :killed)
    end

    test "a peer helper killed after its report leaves a failed lane its own error",
         %{chain: chain, reclaimed: reclaimed} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", {:gated, {:error, -32_603, "lane failed"}}, quiet},
        {"b", rows(), quiet}
      ])

      task = Task.async(fn -> request(chain, filter(), 5_000) end)
      assert_receive {:upstream, "a", gated}, 1_000
      assert_receive {:upstream, "b", _handler}, 1_000
      await_report()
      Enum.each(peers(), &Process.exit(&1, :kill))
      await(fn -> UpstreamAdmission.stats().reclaimed > reclaimed end)
      send(gated, :release)

      assert {:ok, %{status: 200} = response} = Task.await(task)
      assert %{"error" => %{"message" => "lane failed"}} = Jason.decode!(response.body)
      assert_released(context, :killed)
    end

    test "a peer that reports before the lane leaves no helper while the caller lives",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      add_upstreams(chain, [{"a", {:gated, rows()}, quiet}, {"b", rows(), quiet}])
      opts = %Lasso.RPC.RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
      test = self()

      caller =
        spawn(fn ->
          {:ok, _, ctx} =
            Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter()], opts)

          send(test, {:comparison, ctx.log_quorum.status})
          Process.sleep(:infinity)
        end)

      assert_receive {:upstream, "a", gated}, 1_000
      assert_receive {:upstream, "b", _handler}, 1_000
      await_report()
      send(gated, :release)

      assert_receive {:comparison, :compared}, 2_000
      await(fn -> peers() == [] end)
      assert Process.alive?(caller)
      Process.exit(caller, :kill)
      assert_released(context, :any)
    end

    test "a profile removed before the failed lane's retry ends the peer and releases its capacity",
         %{chain: chain} = context do
      capacity = Application.get_env(:lasso, :provider_capacity)
      on_exit(fn -> restore(:provider_capacity, capacity) end)
      :persistent_term.put(Lasso.Test.LogUpstreams.Lease, self())
      on_exit(fn -> :persistent_term.erase(Lasso.Test.LogUpstreams.Lease) end)
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", {:gated, logs(:server_error)}, quiet},
        {"b", {:slow, 3_000, rows()}, quiet},
        {"c", rows(), quiet}
      ])

      profile = "log-quorum-#{chain}"
      on_exit(fn -> Lasso.Config.ConfigStore.remove_profile(profile) end)

      :ok =
        Lasso.Testing.ChainHelper.put_chain(profile, chain, %{
          display_name: "Log quorum",
          verify_logs: "full",
          providers:
            for {name, priority} <- [{"a", 1}, {"b", 2}, {"c", 3}] do
              url = "http://#{name}.localhost:#{port(chain, name)}"
              Map.merge(quiet, %{id: name, name: name, url: url, priority: priority})
            end
        })

      peer = Lasso.Providers.Catalog.lookup_instance_id(profile, chain, "b")
      Application.put_env(:lasso, :provider_capacity, Lasso.Test.LogUpstreams.Lease)

      path = "/rpc/profile/#{profile}/priority/#{chain}"
      task = Task.async(fn -> request(chain, filter(), 5_000, path) end)
      assert_receive {:upstream, "a", gated}, 1_000
      assert_receive {:upstream, "b", _handler}, 1_000
      :ok = Lasso.Config.ConfigStore.remove_profile(profile)
      send(gated, :release)

      assert {:ok, response} = Task.await(task)
      assert %{"error" => %{"message" => message}} = Jason.decode!(response.body)
      assert message =~ "not found"
      assert_receive {:lease_released, ^peer}, 1_000
      assert_released(context, :any)
    end

    test "that differ with nothing to prove it end in a retryable error",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", tl(rows())}, {"b", rows()}])

      assert %{"error" => error} = meta(chain)
      assert %{"code" => -32_000, "data" => %{"reason" => "sources_disagree"}} = error
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "end in the same error when the lane holds every row of the peer's and nothing proves either",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

      assert %{dispute: :unsettled} = meta(chain)

      assert_released(context)
    end
  end

  describe "a lane whose URLs name two operators" do
    test "asks no peer and serves its answer as not compared", %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows(), %{ws_url: "ws://127.0.0.1:1/"}}, {"b", rows()}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert sends(0) == 0

      assert %{"status" => "not_compared", "reason" => "operator_unknown"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "serves its own fork as with the check off", %{chain: chain} = context do
      block = block()
      side = moved(block, %{"extraData" => "0x01"})

      add_upstreams(chain, [
        {"a", rows_of(side), Map.put(fixture(side), :ws_url, "ws://127.0.0.1:1/")},
        {"b", rows_of(block), fixture(block)},
        {"c", rows_of(block), fixture(block)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(side)
      assert meta["selected_provider"]["id"] == "a"
      assert calls() == %{"a" => 1}

      assert %{"status" => "not_compared", "reason" => "operator_unknown"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end
  end

  describe "a proof" do
    test "that disproves the peer serves the lane as the other disproven",
         %{chain: chain} = context do
      block = block()

      add_upstreams(chain, [
        {"a", block["logs"], fixture(block)},
        {"b", tl(block["logs"]), fixture(block)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{
               "status" => "other_disproven",
               "peer" => "b",
               "differing_blocks" => 1,
               "proven_blocks" => 1
             } == meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "that disproves the lane serves the peer's answer as the other disproven",
         %{chain: chain} = context do
      block = block()

      add_upstreams(chain, [
        {"a", tl(block["logs"]), fixture(block)},
        {"b", block["logs"], fixture(block)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "other_disproven", "proven_blocks" => 1} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "that disproves the peer on one block and leaves another unproven ends in the error",
         %{chain: chain} = context do
      block = block()
      [extra] = rows([block_number() - 1])
      lane = [extra | block["logs"]]

      add_upstreams(chain, [{"a", lane, fixture(block)}, {"b", tl(block["logs"]), fixture(block)}])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert_released(context)
    end

    test "that reads a header but not its receipts still disproves a false timestamp",
         %{chain: chain} = context do
      canonical = block()
      below = at(canonical, block_number() - 1)
      stamped = fn time -> Enum.map(rows_of(canonical), &Map.put(&1, "blockTimestamp", time)) end
      served = fixture(blocks([below, Map.put(canonical, "receipts", nil)]))

      honest = rows_of(below) ++ stamped.(canonical["header"]["timestamp"])

      add_upstreams(chain, [
        {"a", rows_of(below) ++ stamped.("0x1"), served},
        {"b", honest, served}
      ])

      assert %{"result" => ^honest, "lasso_meta" => meta} = meta(chain, block_filter())
      assert %{"status" => "other_disproven", "peer" => "b"} = meta["log_check"]["comparison"]

      assert_released(context, :any)
    end

    # What each side's rows give as their timestamp, by key: the block's own, or false.
    for {name, lane, peer, expected} <- [
          {"alone and false on the lane", [alias: :false_time], [exact: :true_time],
           {"b", "other_disproven", nil}},
          {"alone and false on the peer", [exact: :true_time], [alias: :false_time],
           {"a", "other_disproven", nil}},
          {"false beside a true blockTimestamp", [exact: :true_time, alias: :false_time],
           [exact: :true_time], {"b", "other_disproven", nil}},
          {"true beside a false blockTimestamp", [exact: :false_time, alias: :true_time],
           [exact: :true_time], {"b", "other_disproven", nil}},
          {"false on both sides", [alias: :false_time], [alias: :false_time], :both_disproven},
          {"alone and true", [alias: :true_time], [exact: :true_time], {"a", "settled", nil}},
          {"true beside a true blockTimestamp", [exact: :true_time, alias: :true_time],
           [exact: :true_time], {"a", "settled", nil}},
          {"absent, with no blockTimestamp on the lane", [], [exact: :true_time],
           {"a", "compared", nil}},
          {"false on the lane, with no evidence to read", [alias: :false_time],
           [exact: :true_time], {"a", "not_compared", "unread"}}
        ] do
      test "holds a BlockTimestamp to the header, #{name}", %{chain: chain} = context do
        block = block()
        expected = unquote(Macro.escape(expected))

        rows = fn stamps ->
          times = %{true_time: block["header"]["timestamp"], false_time: "0x1"}
          keys = %{exact: "blockTimestamp", alias: "BlockTimestamp"}
          given = Map.new(stamps, fn {key, time} -> {keys[key], times[time]} end)
          for row <- rows_of(block), do: row |> Map.delete("blockTimestamp") |> Map.merge(given)
        end

        served =
          if match?({_, _, "unread"}, expected),
            do: %{fixture(block) | block: :absent},
            else: fixture(block)

        sides = %{"a" => rows.(unquote(lane)), "b" => rows.(unquote(peer))}
        add_upstreams(chain, for({id, rows} <- sides, do: {id, rows, served}))
        reply = meta(chain, block_filter())

        case expected do
          {id, status, reason} ->
            assert %{"result" => result, "lasso_meta" => meta} = reply
            assert result == sides[id]
            comparison = meta["log_check"]["comparison"]
            assert {status, reason} == {comparison["status"], comparison["reason"]}

          reason ->
            assert %{dispute: ^reason} = reply
        end

        assert_released(context, :any)
      end
    end

    # A key given twice survives only as JSON text: a decoded map keeps the last value, and clients
    # differ on which they read.
    for {name, stamps, false?} <- [
          {"false then true", [exact: :false_time, exact: :true_time], true},
          {"true then false", [exact: :true_time, exact: :false_time], true},
          {"false then true, beside a true BlockTimestamp",
           [exact: :false_time, exact: :true_time, alias: :true_time], true},
          {"true then false, beside a true BlockTimestamp",
           [exact: :true_time, exact: :false_time, alias: :true_time], true},
          {"false then true, after a true BlockTimestamp",
           [alias: :true_time, exact: :false_time, exact: :true_time], true},
          {"true twice", [exact: :true_time, exact: :true_time], false}
        ],
        side <- ["a", "b"] do
      test "holds every blockTimestamp of a row to the header, #{name} from #{side}",
           %{chain: chain} = context do
        block = block()
        times = %{true_time: block["header"]["timestamp"], false_time: "0x1"}
        keys = %{exact: "blockTimestamp", alias: "BlockTimestamp"}

        given =
          for {key, time} <- unquote(stamps), do: ~s(,"#{keys[key]}":"#{times[time]}")

        repeated =
          for row <- rows_of(block) do
            json = row |> Map.delete("blockTimestamp") |> Jason.encode!()
            String.trim_trailing(json, "}") <> Enum.join(given) <> "}"
          end

        raw = {:raw, "[" <> Enum.join(repeated, ",") <> "]"}
        rows = &if(&1 == unquote(side), do: raw, else: rows_of(block))
        add_upstreams(chain, for(id <- ["a", "b"], do: {id, rows.(id), fixture(block)}))

        assert %{"result" => [_ | _], "lasso_meta" => meta} = meta(chain, block_filter())

        {served, status} =
          if unquote(false?),
            do: {if(unquote(side) == "a", do: "b", else: "a"), "other_disproven"},
            else: {"a", "settled"}

        assert meta["selected_provider"]["id"] == served
        assert meta["log_check"]["comparison"]["status"] == status
        assert_released(context, :any)
      end
    end

    # The second provider gives an altered block before an earlier one the first has no rows in.
    test "that disproves a peer whose rows are out of order leaves the block only it has open",
         %{chain: chain} = context do
      top = block()
      below = at(top, block_number() - 1)
      served = fixture(blocks([below, top]))

      add_upstreams(chain, [
        {"a", rows_of(top), served},
        {"b", tl(rows_of(top)) ++ rows_of(below), served}
      ])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert_released(context)
    end

    test "that disproves both sides ends in a retryable error", %{chain: chain} = context do
      block = block()
      [_first | rest] = block["logs"]
      fewer = Enum.drop(block["logs"], -1)
      assert rest != [] and fewer != rest

      add_upstreams(chain, [{"a", rest, fixture(block)}, {"b", fewer, fixture(block)}])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "that runs out of time ends in a retryable error", %{chain: chain} = context do
      block = block()
      slow = Map.put(fixture(block), :evidence_ms, 800)
      add_upstreams(chain, [{"a", [], slow}, {"b", block["logs"], slow}])

      {elapsed_us, reply} = :timer.tc(fn -> meta(chain, block_filter()) end)
      assert %{dispute: :proof_late} = reply
      assert elapsed_us < 1_200_000

      # Evidence reads still out at the deadline finish for the cache.
      Process.sleep(1_500)
      assert_released(context, :any)
    end
  end

  test "proofs in flight on all their slots leave the rest to one-block checks",
       %{chain: chain} = context do
    # Eight wide proofs in flight, as the node's evidence slots count them.
    :ets.update_counter(:lasso_log_evidence, :proof_fetches, {2, 8}, {:proof_fetches, 0})
    on_exit(fn -> :ets.update_counter(:lasso_log_evidence, :proof_fetches, {2, -8, 0, 0}) end)

    block = block()
    add_upstreams(chain, [{"a", block["logs"], fixture(block)}, {"b", [], fixture(block)}])

    {elapsed_us, reply} = :timer.tc(fn -> meta(chain, block_filter()) end)
    assert %{dispute: :proof_late} = reply
    assert elapsed_us > 400_000

    one = %{"fromBlock" => hex(block_number()), "toBlock" => hex(block_number())}
    assert %{"lasso_meta" => meta} = meta(chain, one)
    assert %{"completeness" => "verified"} = meta["log_check"]
    assert_released(context)
  end

  test "wide proofs holding every evidence and header slot leave one-block checks their evidence",
       %{chain: chain} do
    hang = &(&1 |> Map.put(:evidence_ms, 3_000) |> Map.put(:by_number, {:slow, 3_000}))
    hangs = for _ <- 1..4, do: new_chain()
    for c <- hangs, do: split_cell(c, hang)
    narrow = [chain | for(_ <- 1..23, do: new_chain())]
    block = block()

    slow = Map.put(fixture(block), :evidence_ms, 200)
    for c <- narrow, do: add_upstreams(c, [{"a", block["logs"], slow}, {"b", [], slow}])

    ask = fn c, filter ->
      {:ok, response} = request(c, filter, 10_000, "/rpc/priority/#{c}?include_meta=body")
      Jason.decode!(response.body)
    end

    hung = for c <- hangs, do: Task.async(fn -> ask.(c, block_filter()) end)
    Process.sleep(100)
    one = %{"fromBlock" => hex(block_number()), "toBlock" => hex(block_number())}
    replies = Task.await_many(for(c <- narrow, do: Task.async(fn -> ask.(c, one) end)), 10_000)

    assert Enum.all?(
             replies,
             &match?(%{"lasso_meta" => %{"log_check" => %{"completeness" => "verified"}}}, &1)
           )

    Task.await_many(hung, 10_000)
  end

  # Sides whose rows name different blocks are told apart by one third instance's headers by
  # number; it is agreement, not proof.
  describe "sides on different blocks" do
    setup do
      block = block()
      %{canonical: block, side: moved(block, %{"extraData" => "0x01"})}
    end

    test "serve the lane, unsettled, when a third instance names its block",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", rows_of(canonical), fixture(canonical)},
        {"b", rows_of(side), fixture(side)},
        {"c", rows_of(canonical), fixture(canonical)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(canonical)
      assert meta["selected_provider"]["id"] == "a"

      assert %{"status" => "not_compared", "reason" => "unsettled", "peer" => "b"} =
               meta["log_check"]["comparison"]

      assert meta["log_check"]["completeness"] == "unverified"
      assert_released(context)
    end

    test "stay disputed when only an instance of unknown operator names the lane's block",
         %{chain: chain, canonical: canonical, side: side} = context do
      unknown = Map.put(fixture(canonical), :ws_url, "ws://127.0.0.1:1/")

      add_upstreams(chain, [
        {"a", rows_of(canonical), fixture(canonical)},
        {"b", rows_of(side), fixture(side)},
        {"c", rows_of(canonical), unknown}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    # The first instance asked at the height names the lane's block but lacks its receipts, so the
    # first evidence is the peer's block, and only a read of the lane's own block by hash shows the
    # row the lane left out.
    test "never serve a lane its own block's receipts contradict, though a third instance names it",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", tl(rows_of(canonical)), fixture(canonical)},
        {"b", rows_of(side), Map.put(fixture(canonical), :by_number, blocks([side]))},
        {"c", rows_of(canonical), Map.put(fixture(canonical), :by_hash, :absent)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context, :any)
    end

    test "never serve a lane its own block's receipts contradict, though the peer's header names it",
         %{chain: chain, canonical: canonical, side: side} = context do
      peer = Map.merge(fixture(side), %{by_number: blocks([canonical]), by_hash: :absent})

      unknown =
        Map.merge(fixture(canonical), %{
          by_number: blocks([side]),
          ws_url: "ws://127.0.0.1:1/"
        })

      add_upstreams(chain, [
        {"a", tl(rows_of(canonical)), fixture(canonical)},
        {"b", rows_of(side), peer},
        {"c", rows_of(side), unknown}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(side)

      assert %{"status" => "other_disproven"} = meta["log_check"]["comparison"]

      assert_released(context, :any)
    end

    # The peer's row at the top names an empty block under a false timestamp. The lane has no rows
    # there, though its own header and the third instance's name a block that holds some.
    test "never serve a lane without the rows of the block its own header names",
         %{chain: chain, canonical: canonical} = context do
      below = at(canonical, block_number() - 1)
      below_side = moved(below, %{"extraData" => "0x01"})
      empty = emptied(canonical)
      name = %{"blockHash" => empty["header"]["hash"], "blockTimestamp" => "0x1"}
      false_row = canonical |> rows_of() |> hd() |> Map.merge(name)

      add_upstreams(chain, [
        {"a", rows_of(below), fixture(blocks([below, canonical]))},
        {"b", rows_of(below_side) ++ [false_row], fixture(blocks([below_side, empty]))},
        {"c", rows_of(below) ++ rows_of(canonical), fixture(blocks([below, canonical]))}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
               meta(chain, block_filter())

      assert dispute == :unsettled

      assert_released(context, :any)
    end

    # The lane's own header names a block that holds rows, but the first two instances asked for it
    # fail, so its receipts are read only to judge the peer's row, whose own header disowns it.
    test "never serve a lane without the rows of a block read to judge the peer",
         %{chain: chain, canonical: canonical, side: side} = context do
      false_row = canonical |> rows_of() |> hd() |> Map.put("blockTimestamp", "0x1")
      failing = Map.merge(fixture(canonical), %{by_number: :absent, by_hash: :error})
      peer = Map.merge(fixture(side), %{by_hash: :absent})

      add_upstreams(chain, [
        {"a", [], Map.put(fixture(canonical), :by_hash, :absent)},
        {"b", [false_row], peer},
        {"c", rows_of(canonical), failing},
        {"d", rows_of(canonical), failing},
        {"e", rows_of(canonical), Map.put(fixture(canonical), :by_number, :absent)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
               meta(chain, block_filter())

      assert dispute == :unsettled

      assert_released(context, :any)
    end

    test "never serve a lane whose rows name two blocks at one height",
         %{chain: chain, canonical: canonical, side: side} = context do
      false_row = canonical |> rows_of() |> hd() |> Map.put("blockTimestamp", "0x1")

      add_upstreams(chain, [
        {"a", [false_row, side |> rows_of() |> List.last()], fixture(side)},
        {"b", [], fixture(canonical)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
               meta(chain, block_filter())

      assert dispute == :unsettled

      assert_released(context, :any)
    end

    # No block is found by hash, so only the lane's own header, read by number, dates its rows.
    test "never serve a lane its own header dates otherwise",
         %{chain: chain, canonical: canonical, side: side} = context do
      misdated = Enum.map(rows_of(canonical), &Map.put(&1, "blockTimestamp", "0x1"))

      add_upstreams(chain, [
        {"a", misdated, Map.put(fixture(canonical), :by_hash, :absent)},
        {"b", rows_of(side), Map.put(fixture(side), :by_hash, :absent)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(side)
      assert %{"status" => "other_disproven"} = meta["log_check"]["comparison"]

      assert_released(context, :any)
    end

    for {field, value} <- [{"blockTimestamp", "0xzz"}, {"topics", nil}] do
      test "never serve a lane whose altered row also gives #{field} that does not read",
           %{chain: chain, canonical: canonical} = context do
        [first | rest] = rows_of(canonical)
        altered = Map.put(first, "data", "0x" <> String.duplicate("ab", 32))

        add_upstreams(chain, [
          {"a", [Map.put(altered, unquote(field), unquote(value)) | rest], fixture(canonical)},
          {"b", rest, fixture(canonical)}
        ])

        assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
                 meta(chain, block_filter())

        assert dispute == :both_disproven

        assert_released(context, :any)
      end
    end

    test "never serve a peer's rows of another block over a lane whose rows name two",
         %{chain: chain, canonical: canonical, side: side} = context do
      mixed = [canonical |> rows_of() |> hd(), side |> rows_of() |> List.last()]
      either = {:blocks, %{side: side, canonical: canonical}}

      add_upstreams(chain, [
        {"a", mixed, fixture(canonical)},
        {"b", rows_of(side), fixture(side)},
        {"c", rows_of(canonical), Map.put(fixture(either), :by_number, blocks([canonical]))}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
               meta(chain, block_filter())

      assert dispute == :third_named_other

      assert_released(context, :any)
    end

    # The lane is rightly empty, though its own header and one other instance's lag on a block with
    # rows. A header read to judge the peer's false row names the lane's empty block.
    test "never disprove a lane without rows whose own header one of two other instances disputes",
         %{chain: chain, canonical: canonical, side: side} = context do
      false_row = side |> rows_of() |> hd() |> Map.put("blockTimestamp", "0x1")
      either = {:blocks, %{side: side, canonical: canonical}}

      add_upstreams(chain, [
        {"a", [], fixture(canonical)},
        {"b", [false_row], fixture(side)},
        {"c", rows_of(canonical), Map.put(fixture(either), :by_number, blocks([canonical]))},
        {"d", [], fixture(blocks([emptied(canonical)]))}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}, dispute: dispute} =
               meta(chain, block_filter())

      assert dispute == :unsettled

      assert_released(context, :any)
    end

    # The lane is rightly empty at the top, though its own header and the third instance's still
    # name the block the peer's rows are of. A fourth names the lane's block at both heights.
    test "never serve a lane without rows where another holds some, though a fourth instance names its block",
         %{chain: chain, canonical: canonical} = context do
      below = at(canonical, block_number() - 1)
      below_side = moved(below, %{"extraData" => "0x01"})
      empty = emptied(canonical)

      add_upstreams(chain, [
        {"a", rows_of(below), fixture(blocks([below, canonical]))},
        {"b", rows_of(below_side) ++ rows_of(canonical),
         fixture(blocks([below_side, canonical]))},
        {"c", rows_of(canonical), fixture(blocks([canonical]))},
        {"d", rows_of(below), fixture(blocks([below, empty]))}
      ])

      assert %{dispute: :unsettled} = meta(chain, block_filter())

      assert_released(context, :any)
    end

    test "stay disputed when a third instance names the peer's block",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", rows_of(side), fixture(side)},
        {"b", rows_of(canonical), fixture(canonical)},
        {"c", rows_of(canonical), fixture(canonical)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "stay disputed where one side has no rows and a third instance names its empty block",
         %{chain: chain, canonical: canonical} = context do
      empty = emptied(canonical)
      side = moved(canonical, %{"extraData" => "0x01"})

      add_upstreams(chain, [
        {"a", [], fixture(empty)},
        {"b", rows_of(side), fixture(side)},
        {"c", [], fixture(empty)}
      ])

      assert %{dispute: :unsettled} = meta(chain, block_filter())

      assert_released(context)
    end

    test "serve the side a third instance names at every height",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      below_side = moved(below, %{"extraData" => "0x01"})
      honest = rows_of(below) ++ rows_of(canonical)

      add_upstreams(chain, [
        {"a", honest, fixture(blocks([below, canonical]))},
        {"b", rows_of(below_side) ++ rows_of(side), fixture(blocks([below_side, side]))},
        {"c", honest, fixture(blocks([below, canonical]))}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == honest

      assert %{"status" => "not_compared", "reason" => "unsettled"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    for {name, third} <- [
          {"with no third instance", :none},
          {"with a third instance on its own branch", :own_branch},
          {"whose third instance's headers are late", :late}
        ] do
      test "stay disputed #{name}",
           %{chain: chain, canonical: canonical, side: side} = context do
        third =
          case unquote(third) do
            :none ->
              []

            :own_branch ->
              branch = moved(canonical, %{"extraData" => "0x02"})
              [{"c", rows_of(branch), fixture(branch)}]

            :late ->
              [{"c", rows_of(canonical), Map.put(fixture(canonical), :evidence_ms, 2_000)}]
          end

        add_upstreams(chain, [
          {"a", rows_of(canonical), fixture(canonical)},
          {"b", rows_of(side), fixture(side)} | third
        ])

        assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
                 meta(chain, block_filter())

        # Evidence reads still out at the deadline finish for the cache, and one cut off there
        # is reclaimed.
        if unquote(third) == :late,
          do: Process.sleep(2_500) && assert_released(context, :any),
          else: assert_released(context)
      end
    end

    test "stay disputed when the third instance names one side's block at one height and the other's at another",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      below_side = moved(below, %{"extraData" => "0x01"})

      add_upstreams(chain, [
        {"a", rows_of(below) ++ rows_of(canonical), fixture(blocks([below, canonical]))},
        {"b", rows_of(below_side) ++ rows_of(side), fixture(blocks([below_side, side]))},
        {"c", rows_of(below) ++ rows_of(side), fixture(blocks([below, side]))}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "stay disputed with more differing heights than the proof checks",
         %{chain: chain, canonical: canonical} = context do
      heights = for n <- (block_number() - 8)..block_number(), do: at(canonical, n)
      sides = for block <- heights, do: moved(block, %{"extraData" => "0x01"})
      honest = Enum.flat_map(heights, &rows_of/1)

      add_upstreams(chain, [
        {"a", honest, fixture(blocks(heights))},
        {"b", Enum.flat_map(sides, &rows_of/1), fixture(blocks(sides))},
        {"c", honest, fixture(blocks(heights))}
      ])

      wide = %{block_filter() | "fromBlock" => hex(block_number() - 8)}

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = meta(chain, wide)
      assert_released(context)
    end

    # One side is disproven below on its own header, and the sides name different blocks at the
    # top. A third instance's header there decides whether the side left may be served.
    for {name, lane_side?} <- [{"the lane", true}, {"the peer", false}] do
      test "stay disputed when #{name} is left over a disproven side and a third instance names another block",
           %{chain: chain, canonical: canonical, side: side} = context do
        below = at(canonical, block_number() - 1)
        other = moved(canonical, %{"extraData" => "0x02"})
        left = {rows_of(below) ++ rows_of(side), fixture(blocks([below, side]))}
        disproven = {tl(rows_of(below)) ++ rows_of(other), fixture(blocks([below, other]))}
        {a, b} = if unquote(lane_side?), do: {left, disproven}, else: {disproven, left}

        add_upstreams(chain, [
          {"a", elem(a, 0), elem(a, 1)},
          {"b", elem(b, 0), elem(b, 1)},
          {"c", rows_of(below) ++ rows_of(canonical), fixture(blocks([below, canonical]))}
        ])

        assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
                 meta(chain, block_filter())

        assert_released(context)
      end
    end

    test "stay disputed when a third instance names another block and returns no header elsewhere",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      other = moved(canonical, %{"extraData" => "0x02"})

      add_upstreams(chain, [
        {"a", tl(rows_of(below)) ++ rows_of(other), fixture(blocks([below, other]))},
        {"b", rows_of(below) ++ rows_of(side), fixture(blocks([below, side]))},
        {"c", rows_of(canonical), fixture(blocks([canonical]))}
      ])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert_released(context)
    end

    test "serve the lane unsettled over a disproven peer where other operators' headers name its blocks",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      other = moved(canonical, %{"extraData" => "0x02"})
      left = rows_of(below) ++ rows_of(side)

      add_upstreams(chain, [
        {"a", left, fixture(blocks([below, side]))},
        {"b", tl(rows_of(below)) ++ rows_of(other), fixture(blocks([below, side]))},
        {"c", rows_of(below) ++ rows_of(canonical), fixture(blocks([below, canonical]))}
      ])

      assert %{"result" => ^left, "lasso_meta" => meta} = meta(chain, block_filter())

      assert %{"status" => "not_compared", "reason" => "unsettled"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "stay disputed when the lane left has no rows where a third instance names a block with rows",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      other = moved(canonical, %{"extraData" => "0x02"})

      add_upstreams(chain, [
        {"a", rows_of(below), fixture(blocks([below, emptied(side)]))},
        {"b", tl(rows_of(below)) ++ rows_of(other), fixture(blocks([below, other]))},
        {"c", rows_of(below) ++ rows_of(canonical), fixture(blocks([below, canonical]))}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "stay disputed when the third instance's headers come after the proof",
         %{chain: chain, canonical: canonical, side: side} = context do
      below = at(canonical, block_number() - 1)
      other = moved(canonical, %{"extraData" => "0x02"})
      late = Map.put(fixture(blocks([below, canonical])), :by_number, {:slow, 1_000})

      add_upstreams(chain, [
        {"a", rows_of(below) ++ rows_of(side), fixture(blocks([below, side]))},
        {"b", tl(rows_of(below)) ++ rows_of(other), fixture(blocks([below, other]))},
        {"c", rows_of(below) ++ rows_of(canonical), late}
      ])

      assert %{dispute: :proof_late} = meta(chain, block_filter())
      assert_released(context, :any)
    end

    test "settle four-height disagreements on other chains while two disagreements' reads hang",
         %{chain: chain} do
      hangs = [new_chain(), new_chain()]
      victims = [chain | for(_ <- 1..5, do: new_chain())]
      hang = &(&1 |> Map.put(:evidence_ms, 3_000) |> Map.put(:by_number, {:slow, 3_000}))
      for c <- hangs, do: split_cell(c, hang)
      [{honest, filter} | _] = for c <- victims, do: forked_heights(c, 4)

      ask = fn c, filter ->
        {:ok, response} = request(c, filter, 10_000, "/rpc/priority/#{c}")
        Jason.decode!(response.body)
      end

      hung = for c <- hangs, do: Task.async(fn -> ask.(c, block_filter()) end)
      Process.sleep(30)

      results =
        Task.await_many(for(c <- victims, do: Task.async(fn -> ask.(c, filter) end)), 10_000)

      assert Enum.all?(results, &match?(%{"result" => ^honest}, &1))
      Task.await_many(hung, 10_000)
    end

    # Each provider's answer is complete for the branch it names at the top, and one is altered
    # below. That says nothing about which branch owns the top.
    for {name, lane_altered?, third, expected} <- [
          {"a disproven peer, when a third instance names the lane's block", false, :names,
           :served},
          {"a disproven peer, when a third instance has no header there", false, :silent, :error},
          {"a disproven peer, with no third instance", false, :none, :error},
          {"a disproven lane, when a third instance names the lane's block", true, :names,
           :error},
          {"a disproven lane, with no third instance", true, :none, :error}
        ] do
      test "at the top are not settled by #{name}, disproven below",
           %{chain: chain, canonical: canonical} = context do
        below = at(canonical, block_number() - 1)
        other = moved(canonical, %{"extraData" => "0x02"})
        honest = rows_of(below) ++ rows_of(canonical)
        altered = &if(&1, do: tl(rows_of(below)), else: rows_of(below))
        lane = altered.(unquote(lane_altered?)) ++ rows_of(canonical)

        third =
          case unquote(third) do
            :names -> [{"c", honest, fixture(blocks([below, canonical]))}]
            :silent -> [{"c", honest, fixture(blocks([]))}]
            :none -> []
          end

        add_upstreams(chain, [
          {"a", lane, fixture(blocks([below, canonical]))},
          {"b", altered.(not unquote(lane_altered?)) ++ rows_of(other),
           fixture(blocks([below, other]))}
          | third
        ])

        case {unquote(expected), meta(chain, block_filter())} do
          {:served, %{"result" => ^honest, "lasso_meta" => meta}} ->
            assert meta["selected_provider"]["id"] == "a"

            assert %{"status" => "not_compared", "reason" => "unsettled"} =
                     meta["log_check"]["comparison"]

          {:error, reply} ->
            assert %{dispute: :unsettled} = reply
        end

        assert_released(context)
      end
    end
  end

  # Each "<name>.localhost" host is an operator of its own; "127.0.0.1" is one shared operator.
  # A row at or past a block's last receipt, such as a bridge deposit some chains add to a
  # block's logs, cannot be judged by the block's receipts, so the side with it never loses on it
  # and never wins on it: when it is the only difference in a block both answers have rows in, the
  # lane is served as with the check off.
  # Each side's own header is read at the heights where the sides differ. Rows that their own
  # provider's header does not name disprove that side, and a third instance may back only the
  # lane: agreement between the peer and a third instance is no proof, since in a reorg every
  # lagging provider holds the same abandoned block. The lane's rows here are canonical over
  # [below, top] unless a case says otherwise; "stale" rows are of an abandoned branch.
  describe "a side read against its own header" do
    setup do
      top = block()
      below = at(top, block_number() - 1)
      top_side = moved(top, %{"extraData" => "0x01"})
      below_side = moved(below, %{"extraData" => "0x01"})

      %{
        honest: rows_of(below) ++ rows_of(top),
        below_rows: rows_of(below),
        low: fixture(blocks([below])),
        stale: rows_of(below_side) ++ rows_of(top_side),
        other:
          rows_of(moved(below, %{"extraData" => "0x02"})) ++
            rows_of(moved(top, %{"extraData" => "0x02"})),
        top_stale: rows_of(below) ++ rows_of(top_side),
        canon: fixture(blocks([below, top])),
        orphan: fixture(blocks([below_side, top_side])),
        split: Map.put(fixture(blocks([below, top])), :by_number, blocks([below_side, top_side])),
        top_split: Map.put(fixture(blocks([below, top])), :by_number, blocks([below, top_side])),
        top_orphan: fixture(blocks([below, top_side])),
        none: fixture(blocks([])),
        branches: %{
          canon: blocks([below, top]),
          orphan: blocks([below_side, top_side]),
          low: blocks([below])
        }
      }
    end

    # One provider answers logs from one node and headers by number from another: its logs are
    # honest, abandoned or missing the top block, against a header node that is right, abandoned
    # or behind, on either side. Its opponent is right, holds an abandoned top block, or is behind,
    # and a third instance is right, abandoned or absent. The canonical top block holds rows or
    # none, so honest logs may be rightly empty there, and heads are unknown or known, with a
    # behind opponent's head below the range, so that it is never the peer. Whatever the cell:
    #
    # - the peer is never served, and no answer is called disproven;
    # - a wrong answer is marked `not_compared` unless the lane and the peer share it;
    # - an honest lane that a canonical third backs, or that holds every row of every other
    #   provider's, ends in the error only where one provider has rows at a height another has
    #   none at. No header tells an omission there from another branch, so even a lane a canonical
    #   third backs ends in the error, where off would have served it.
    for top <- [:rows, :empty],
        logs <- [:honest, :stale, :lagging],
        not (top == :empty and logs == :lagging),
        headers <- [:canon, :orphan, :low],
        side <- [:lane, :peer],
        other <- [:honest, :top_stale, :behind],
        third <- [:canon, :orphan, :absent],
        heads <- [:unknown, :known] do
      test "split #{logs} logs, #{headers} headers on the #{side}, other #{other}, " <>
             "third #{third}, top #{top}, heads #{heads}",
           %{chain: chain} = context do
        quiet = &Map.put(&1, :background_observations, false)
        top = block()
        below = at(top, block_number() - 1)
        top_side = moved(top, %{"extraData" => "0x01"})
        below_side = moved(below, %{"extraData" => "0x01"})
        canon_top = if unquote(top) == :empty, do: emptied(top), else: top

        branches = %{
          canon: blocks([below, canon_top]),
          orphan: blocks([below_side, top_side]),
          top_orphan: blocks([below, top_side]),
          low: blocks([below])
        }

        rows = %{
          honest: rows_of(below) ++ rows_of(canon_top),
          stale: rows_of(below_side) ++ rows_of(top_side),
          top_stale: rows_of(below) ++ rows_of(top_side),
          lagging: rows_of(below),
          behind: rows_of(below)
        }

        on = %{
          honest: :canon,
          stale: :orphan,
          top_stale: :top_orphan,
          lagging: :low,
          behind: :low
        }

        split =
          branches[on[unquote(logs)]]
          |> fixture()
          |> Map.put(:by_number, branches[unquote(headers)])
          |> quiet.()

        faulty = {rows[unquote(logs)], split}
        other = {rows[unquote(other)], quiet.(fixture(branches[on[unquote(other)]]))}

        [{lane_rows, lane_up}, {peer_rows, peer_up}] =
          if unquote(side) == :lane, do: [faulty, other], else: [other, faulty]

        third =
          case unquote(third) do
            :canon -> [{"c", rows.honest, quiet.(fixture(branches.canon))}]
            :orphan -> [{"c", rows.stale, quiet.(fixture(branches.orphan))}]
            :absent -> []
          end

        upstreams = [{"a", lane_rows, lane_up}, {"b", peer_rows, peer_up}] ++ third
        add_upstreams(chain, upstreams)

        if unquote(heads) == :known do
          behind = if unquote(side) == :lane, do: "b", else: "a"

          put_heights(
            chain,
            for {id, _, _} <- upstreams do
              if unquote(other) == :behind and id == behind,
                do: {id, block_number() - 1},
                else: {id, block_number() + 2}
            end
          )
        end

        reply = meta(chain, block_filter())
        comparison = get_in(reply, ["lasso_meta", "log_check", "comparison"]) || %{}
        honest_lane? = lane_rows == rows.honest
        others = for {id, rows, _up} <- upstreams, id != "a", do: rows

        if Map.has_key?(reply, "result") do
          shared? = Enum.member?(others, reply["result"]) and reply["result"] == lane_rows
          refute comparison["status"] == "other_disproven"
          refute comparison["peer"] == reply["lasso_meta"]["selected_provider"]["id"]

          if reply["result"] != rows.honest and not shared?,
            do: assert(comparison["status"] == "not_compared")

          if honest_lane?, do: assert(reply["result"] == rows.honest)
        else
          assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply
          holds_all? = Enum.all?(others, &(&1 -- lane_rows == []))
          heights = &MapSet.new(&1, fn row -> row["blockNumber"] end)
          one_sided? = Enum.any?(others, &(heights.(&1) != heights.(lane_rows)))

          refute honest_lane? and not one_sided? and (unquote(third) == :canon or holds_all?),
                 "an honest lane ended in the dispute error, reason #{reply.dispute}"
        end

        assert_released(context, :any)
      end
    end

    # The abandoned rows are on the peer, then on the lane, with a third instance on the abandoned
    # branch, or on a provider whose headers by number come from a node on another branch than its
    # logs. A provider's own header convicts no logs: rows it disowns are judged by the receipts
    # of the block they name. A lane whose block another operator's header names, the peer's own
    # included, is served marked as settling nothing, and without that the request ends in the
    # error. Nothing backs the peer.
    for {name, upstreams, expected} <- [
          {"on the peer and the third instance",
           [{"a", :honest, :canon}, {"b", :stale, :orphan}, {"c", :stale, :orphan}], :disputed},
          {"on the lane and the third instance",
           [{"a", :stale, :orphan}, {"b", :honest, :canon}, {"c", :stale, :orphan}],
           {"a", :stale}},
          {"in peer rows its own header disowns",
           [{"a", :honest, :canon}, {"b", :stale, :canon}, {"c", :stale, :orphan}],
           {"a", :honest}},
          {"in lane rows its own header disowns",
           [{"a", :stale, :canon}, {"b", :honest, :canon}, {"c", :stale, :orphan}],
           {"a", :stale}},
          {"at the top of peer rows its own header disowns",
           [{"a", :honest, :canon}, {"b", :top_stale, :canon}, {"c", :top_stale, :top_orphan}],
           {"a", :honest}},
          {"at the top of lane rows its own header disowns",
           [{"a", :top_stale, :canon}, {"b", :honest, :canon}, {"c", :top_stale, :top_orphan}],
           {"a", :top_stale}},
          {"on the peer, with the lane's header node there and a third on the canonical branch",
           [{"a", :honest, :split}, {"b", :stale, :orphan}, {"c", :honest, :canon}],
           {"a", :honest}},
          {"on the peer, the lane's header node and the third instance",
           [{"a", :honest, :split}, {"b", :stale, :orphan}, {"c", :stale, :orphan}], :disputed},
          {"on the peer and the lane's header node, with no third operator",
           [{"a", :honest, :split}, {"b", :stale, :orphan}], :disputed},
          {"at the top of the peer, with the lane's header node there",
           [{"a", :honest, :top_split}, {"b", :top_stale, :top_orphan}, {"c", :honest, :canon}],
           {"a", :honest}},
          {"on the lane and the peer's header node",
           [{"a", :stale, :orphan}, {"b", :honest, :split}, {"c", :honest, :canon}],
           {"a", :stale}}
        ] do
      test "an abandoned block after a reorg is never served as settled, #{name}",
           %{chain: chain} = context do
        add_upstreams(
          chain,
          for(
            {id, rows, headers} <- unquote(Macro.escape(upstreams)),
            do: {id, context[rows], context[headers]}
          )
        )

        reply = meta(chain, block_filter())
        comparison = get_in(reply, ["lasso_meta", "log_check", "comparison"]) || %{}

        case unquote(Macro.escape(expected)) do
          :disputed ->
            assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply

          {served, rows} ->
            assert reply["result"] == context[rows]
            assert reply["lasso_meta"]["selected_provider"]["id"] == served
            assert %{"status" => "not_compared", "reason" => "unsettled"} = comparison
        end

        assert_released(context, :any)
      end
    end

    # A peer whose rows name a block nobody can produce is unproven, not disproven, and its own
    # header naming a third block backs neither side, so the dispute stays.
    test "a peer whose own header names a third block, rows on a block nobody has, stays in dispute",
         %{chain: chain} = context do
      add_upstreams(chain, [
        {"a", context.stale, context.orphan},
        {"b", context.other, context.canon},
        {"c", context.honest, context.canon}
      ])

      path = "/rpc/priority/#{chain}?include_meta=body"
      {:ok, response} = request(chain, block_filter(), 5_000, path)

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               Jason.decode!(response.body)

      assert_received {:outcome, %{outcome: :disputed, reason: :unsettled}}
      assert_released(context, :any)
    end

    for {name, upstreams, expected} <- [
          {"a peer its own header disowns backs the lane when the third instance names nothing",
           [{"a", :honest, :canon}, {"b", :stale, :canon}, {"c", :stale, :none}],
           {"not_compared", "unsettled"}},
          {"a peer its own header disowns backs the lane without a third operator",
           [{"a", :honest, :canon}, {"b", :stale, :canon}], {"not_compared", "unsettled"}},
          {"a peer its own header disowns backs the lane a third instance names",
           [{"a", :honest, :canon}, {"b", :stale, :canon}, {"c", :honest, :canon}],
           {"not_compared", "unsettled"}},
          {"sides that agree are served whatever a third instance names",
           [{"a", :honest, :canon}, {"b", :honest, :canon}, {"c", :stale, :orphan}],
           {"compared", nil}}
        ] do
      test name, %{chain: chain} = context do
        add_upstreams(
          chain,
          for(
            {id, rows, headers} <- unquote(Macro.escape(upstreams)),
            do: {id, context[rows], context[headers]}
          )
        )

        reply = meta(chain, block_filter())
        refute reply["result"] == context.stale
        refute reply["result"] == context.top_stale

        case unquote(Macro.escape(expected)) do
          :disputed ->
            assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply

          {status, reason} ->
            assert %{"result" => result, "lasso_meta" => meta} = reply
            assert result == context.honest
            assert meta["selected_provider"]["id"] == "a"
            assert %{"status" => ^status} = comparison = meta["log_check"]["comparison"]
            assert comparison["reason"] == reason
        end

        assert_released(context, :any)
      end
    end

    test "rows only the lane has, where the peer's own header finds no block, stay in dispute",
         %{chain: chain} = context do
      top = block()
      below = at(top, block_number() - 1)
      below_side = moved(below, %{"extraData" => "0x01"})
      peer = Map.put(fixture(blocks([below_side])), :by_number, blocks([below]))

      add_upstreams(chain, [
        {"a", context.honest, context.canon},
        {"b", rows_of(below_side), peer}
      ])

      assert %{dispute: :unsettled} = meta(chain, block_filter())

      assert_released(context, :any)
    end

    # One side has no rows in the top block. Either its provider left them out, or that block was
    # abandoned, the block now there is empty, and the provider's header by number comes from a
    # node still on the abandoned one. The reads are the same, so neither answer replaces the other.
    for {name, short, third} <- [
          {"left it out", :canon, :none},
          {"left it out, with a third instance holding it", :canon, :canon},
          {"is right and its header stale", :moved_on, :none},
          {"is right, its header and a third instance stale", :moved_on, :canon},
          {"is right, its header stale and a third instance right", :moved_on, :moved_on}
        ],
        side <- [:lane, :peer] do
      test "a block only one answer has rows in ends in the error when the #{side} without them #{name}",
           %{chain: chain} = context do
        top = block()
        now = blocks([at(top, block_number() - 1), emptied(top)])
        {:blocks, held} = context.canon.block

        ups = %{
          canon: context.canon,
          moved_on: Map.put(fixture(now), :by_number, {:blocks, held})
        }

        short = {context.below_rows, ups[unquote(short)]}
        long = {context.honest, context.canon}

        [{lane_rows, lane_up}, {peer_rows, peer_up}] =
          if unquote(side) == :lane, do: [short, long], else: [long, short]

        third =
          case unquote(third) do
            :none -> []
            :canon -> [{"c", context.honest, context.canon}]
            :moved_on -> [{"c", context.below_rows, fixture(now)}]
          end

        add_upstreams(chain, [{"a", lane_rows, lane_up}, {"b", peer_rows, peer_up} | third])

        assert %{dispute: :unsettled} = meta(chain, block_filter())
        assert_released(context, :any)
      end
    end

    test "a lane whose own header disowns its rows is not convicted by a fetch that never started",
         %{chain: chain} = context do
      late = Map.put(context.canon, :evidence_ms, 2_000)

      add_upstreams(chain, [
        {"a", context.stale, context.canon},
        {"b", context.honest, context.canon},
        {"c", context.honest, late}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      Process.sleep(2_200)
      assert_released(context, :any)
    end

    test "a peer whose own header lacks the lane's top block is no proof that it is behind",
         %{chain: chain} = context do
      quiet = &Map.put(&1, :background_observations, false)
      low = quiet.(context.low)

      add_upstreams(chain, [
        {"a", context.honest, quiet.(context.canon)},
        {"b", context.below_rows, low},
        {"c", context.below_rows, low}
      ])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context, :any)
    end

    # Two calls to one provider can land on nodes a block apart, so a null own header under a
    # fresh head at or above the block is a gap in its header service, not lag.
    for side <- [:lane, :peer] do
      test "a #{side} whose own header lacks the top block under its fresh head ends in the error",
           %{chain: chain} = context do
        quiet = &Map.put(&1, :background_observations, false)
        short = {context.below_rows, quiet.(context.low)}
        long = {context.honest, quiet.(context.canon)}

        [{lane_rows, lane_up}, {peer_rows, peer_up}] =
          if unquote(side) == :lane, do: [short, long], else: [long, short]

        add_upstreams(chain, [{"a", lane_rows, lane_up}, {"b", peer_rows, peer_up}])
        put_heights(chain, [{"a", block_number() + 2}, {"b", block_number() + 2}])

        assert %{dispute: :header_gap} = meta(chain, block_filter())
        assert_released(context, :any)
      end
    end

    test "a lane holding every row of a peer that reached its blocks stays an error when the third evidence is late",
         %{chain: chain} = context do
      quiet = &Map.put(&1, :background_observations, false)

      add_upstreams(chain, [
        {"a", context.honest, quiet.(context.canon)},
        {"b", context.below_rows, quiet.(context.canon)},
        {"c", context.honest, Map.put(quiet.(context.canon), :evidence_ms, 2_000)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      Process.sleep(2_500)
      assert_released(context, :any)
    end

    test "a peer holding rows the lane lacks stays an error when the third evidence is late",
         %{chain: chain} = context do
      quiet = &Map.put(&1, :background_observations, false)

      add_upstreams(chain, [
        {"a", context.below_rows, quiet.(context.canon)},
        {"b", context.honest, quiet.(context.canon)},
        {"c", context.honest, Map.put(quiet.(context.canon), :evidence_ms, 2_000)}
      ])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      Process.sleep(2_500)
      assert_released(context, :any)
    end
  end

  describe "a side with rows past the block's receipts" do
    for {name, complete, late, third?} <- [
          {"the lane, against the peer and a third", "a", nil, true},
          {"the peer, against the lane and a third", "b", nil, true},
          {"the lane, its own evidence late", "a", "a", true},
          {"the lane, the peer's evidence late", "a", "b", true},
          {"the lane, against the peer only", "a", nil, false},
          {"the peer, against the lane only", "b", nil, false}
        ] do
      test "beside ordinary rows is served from #{name} as with the check off",
           %{chain: chain} = context do
        block = block()
        evidence = &if(&1 == unquote(late), do: late(block), else: fixture(block))

        rows =
          &if(&1 == unquote(complete),
            do: rows_of(block) ++ [deposit(block)],
            else: rows_of(block)
          )

        ups = [{"a", rows.("a"), evidence.("a")}, {"b", rows.("b"), evidence.("b")}]
        ups = if unquote(third?), do: ups ++ [{"c", rows_of(block), fixture(block)}], else: ups
        add_upstreams(chain, ups)

        assert_beyond(chain, block_filter(), rows.("a"))
        if unquote(late), do: Process.sleep(2_200)
        assert_released(context)
      end
    end

    for {name, complete} <- [{"the lane", "a"}, {"the peer", "b"}] do
      test "alone in its block, from #{name}, ends in the error",
           %{chain: chain} = context do
        block = block()
        filter = Map.put(block_filter(), "address", @deposit)
        rows = &if(&1 == unquote(complete), do: [deposit(block)], else: [])

        add_upstreams(chain, [
          {"a", rows.("a"), fixture(block)},
          {"b", rows.("b"), fixture(block)},
          {"c", [], fixture(block)}
        ])

        assert %{dispute: :unsettled} = meta(chain, filter)
        assert_released(context)
      end
    end

    for {name, complete} <- [{"the lane", "a"}, {"the peer", "b"}] do
      test "in two blocks is served from #{name} as with the check off",
           %{chain: chain} = context do
        canonical = block()
        below = at(canonical, block_number() - 1)
        both = fixture(blocks([below, canonical]))
        short = rows_of(below) ++ rows_of(canonical)
        full = rows_of(below) ++ [deposit(below)] ++ rows_of(canonical) ++ [deposit(canonical)]
        rows = &if(&1 == unquote(complete), do: full, else: short)

        add_upstreams(chain, [
          {"a", rows.("a"), both},
          {"b", rows.("b"), both},
          {"c", short, both}
        ])

        assert_beyond(chain, block_filter(), rows.("a"))
        assert_released(context)
      end
    end

    # The complete providers also list the deposit's receipt, so their receipts miss the header's
    # root and only the providers without the row give evidence.
    for {name, complete, others} <- [
          {"the lane, a complete third and one without the row", "a",
           [{"c", :complete}, {"d", :short}]},
          {"the peer, a complete third and one without the row", "b",
           [{"c", :complete}, {"d", :short}]},
          {"the lane and only a complete third", "a", [{"c", :complete}]},
          {"the lane and a third without the row", "a", [{"c", :short}]}
        ] do
      test "whose receipts miss the root is served from #{name} as with the check off",
           %{chain: chain} = context do
        block = block()
        full = {rows_of(block) ++ [deposit(block)], fixture(with_receipt(block))}
        short = {rows_of(block), fixture(block)}
        side = &if(&1 == unquote(complete), do: full, else: short)
        ups = for name <- ["a", "b"], do: Tuple.insert_at(side.(name), 0, name)

        rest =
          for {name, kind} <- unquote(others),
              do: Tuple.insert_at(if(kind == :complete, do: full, else: short), 0, name)

        add_upstreams(chain, ups ++ rest)

        assert_beyond(chain, block_filter(), elem(side.("a"), 0))
        assert_released(context)
      end
    end
  end

  describe "a side whose operator has a second endpoint" do
    setup do
      block = block()
      empty = emptied(block)

      %{
        canonical: block,
        side: moved(block, %{"extraData" => "0x01"}),
        empty: empty,
        fake: moved(block, %{"extraData" => "0x01"})
      }
    end

    test "never lets the peer's sibling corroborate the peer's fork",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(
        chain,
        [
          {"a", rows_of(canonical), fixture(canonical)},
          {"b", rows_of(side), fixture(side)},
          {"b2", rows_of(side), fixture(side)}
        ],
        same_host(["b", "b2"])
      )

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "serves the lane when an instance of another operator names its block",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(
        chain,
        [
          {"a", rows_of(canonical), fixture(canonical)},
          {"b", rows_of(side), fixture(side)},
          {"b2", rows_of(side), fixture(side)},
          {"c", rows_of(canonical), fixture(canonical)}
        ],
        same_host(["b", "b2"])
      )

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(canonical)

      assert %{"status" => "not_compared", "reason" => "unsettled", "peer" => "b"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "never lets the lane's sibling corroborate the lane's fork",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(
        chain,
        [
          {"a", rows_of(side), fixture(side)},
          {"a2", rows_of(side), fixture(side)},
          {"b", rows_of(canonical), fixture(canonical)}
        ],
        same_host(["a", "a2"])
      )

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "with distinct operators lets the third corroborate",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", rows_of(canonical), fixture(canonical)},
        {"b", rows_of(side), fixture(side)},
        {"b2", rows_of(canonical), fixture(canonical)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(canonical)

      assert %{"status" => "not_compared", "reason" => "unsettled"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    for {name, fourth?} <- [{"alone", false}, {"beside an honest fourth", true}] do
      test "never settles the peer's fabricated rows on its sibling's evidence, #{name}",
           %{chain: chain, empty: empty, fake: fake} = context do
        late = Map.put(fixture(empty), :evidence_ms, 2_000)

        upstreams = [
          {"a", [], late},
          {"b", rows_of(fake), fixture(fake)},
          {"b2", rows_of(fake), fixture(fake)}
        ]

        upstreams =
          if unquote(fourth?), do: upstreams ++ [{"c", [], fixture(empty)}], else: upstreams

        add_upstreams(chain, upstreams, same_host(["b", "b2"]))

        reply = meta(chain, block_filter())
        refute reply["result"] == rows_of(fake)
        refute match?(%{"status" => "settled"}, reply["lasso_meta"]["log_check"]["comparison"])
        Process.sleep(2_500)
        assert_released(context, :any)
      end
    end

    test "with a third of another operator never serves fabricated rows",
         %{chain: chain, empty: empty, fake: fake} = context do
      late = Map.put(fixture(empty), :evidence_ms, 2_000)

      add_upstreams(chain, [
        {"a", [], late},
        {"b", rows_of(fake), fixture(fake)},
        {"c", [], fixture(empty)}
      ])

      reply = meta(chain, block_filter())
      refute reply["result"] == rows_of(fake)
      Process.sleep(2_500)
      assert_released(context, :any)
    end
  end

  # A third instance's evidence matching one side shows its rows belong to a real block, not
  # that the block is canonical. A check that did not finish clears no conflict, whichever side
  # has the rows.
  describe "a proof whose other side's header is late" do
    for {name, lane, peer} <- [
          {"never serves the lane's rows", :logs, :empty},
          {"never serves the peer's rows", :empty, :logs}
        ] do
      test name, %{chain: chain} = context do
        block = block()

        side = fn
          :logs -> {block["logs"], fixture(block)}
          :empty -> {[], Map.put(fixture(block), :evidence_ms, 2_000)}
        end

        {lane_logs, lane_up} = side.(unquote(lane))
        {peer_logs, peer_up} = side.(unquote(peer))

        add_upstreams(chain, [
          {"a", lane_logs, lane_up},
          {"b", peer_logs, peer_up},
          {"c", block["logs"], fixture(block)}
        ])

        assert %{dispute: :proof_late} = meta(chain, block_filter())
        assert_released(context, :any)
      end
    end
  end

  # Only receipts disprove an answer, and the peer is served only when the lane failed or receipts
  # disprove the lane. Here the lane's header node lags, is null, or stands on another
  # branch than its logs, its reads by hash fail, the canonical top block holds rows or none, and
  # heads are unknown or fresh above the range.
  describe "a first provider whose header service differs from its logs" do
    setup do
      top = block()
      below = at(top, block_number() - 1)
      top_side = moved(top, %{"extraData" => "0x01"})
      empty = emptied(top)

      %{
        rows: %{
          full: rows_of(below) ++ rows_of(top),
          below: rows_of(below),
          stale: rows_of(below) ++ rows_of(top_side)
        },
        branches: %{
          canon: blocks([below, top]),
          empty: blocks([below, empty]),
          orphan: blocks([below, top_side]),
          lagging: blocks([below]),
          none: blocks([])
        }
      }
    end

    for {name, upstreams, heads, expected} <- [
          {"a rightly empty lane whose header lags, beside a peer and third on the orphan, " <>
             "ends in the error when heads are unknown",
           [
             {"a", :below, :empty, by_number: :lagging},
             {"b", :stale, :orphan},
             {"c", :stale, :orphan}
           ], :unknown, {:error, :header_gap}},
          {"the same with fresh heads ends in the error",
           [
             {"a", :below, :empty, by_number: :lagging},
             {"b", :stale, :orphan},
             {"c", :stale, :orphan}
           ], :fresh, {:error, :header_gap}},
          {"the same without a third ends in the error",
           [{"a", :below, :empty, by_number: :lagging}, {"b", :stale, :orphan}], :fresh,
           {:error, :header_gap}},
          {"a rightly empty lane whose header node has no blocks ends in the error under fresh heads",
           [{"a", :below, :empty, by_number: :absent}, {"b", :stale, :orphan}], :fresh,
           {:error, :header_gap}},
          {"a rightly empty lane with a coherent header beside a peer and third on the orphan " <>
             "ends in the error",
           [{"a", :below, :empty}, {"b", :stale, :orphan}, {"c", :stale, :orphan}], :fresh,
           {:error, :unsettled}},
          {"a lane whose logs and header both miss the top under a fresh head ends in the error",
           [
             {"a", :below, :canon, by_number: :lagging},
             {"b", :full, :canon},
             {"c", :full, :canon}
           ], :fresh, {:error, :header_gap}},
          {"a lane truly behind, its head below the top, ends in the error beside the complete peer",
           [{"a", :below, :lagging}, {"b", :full, :canon}, {"c", :full, :canon}], :lane_behind,
           {:error, :header_gap}},
          {"a complete lane beside a peer whose header lags under a fresh head ends in the error",
           [
             {"a", :full, :canon},
             {"b", :below, :canon, by_number: :lagging},
             {"c", :full, :canon}
           ], :fresh, {:error, :header_gap}},
          {"an honest lane on an orphan header node, its reads by hash refused, is served as a " <>
             "canonical third backs it",
           [
             {"a", :full, :canon, by_number: :orphan, by_hash: :error},
             {"b", :stale, :orphan},
             {"c", :full, :canon, by_hash: :error}
           ], :unknown, {"a", :full, "unsettled"}},
          {"the same with reads by hash finding nothing",
           [
             {"a", :full, :canon, by_number: :orphan, by_hash: :absent},
             {"b", :stale, :orphan},
             {"c", :full, :canon, by_hash: :absent}
           ], :unknown, {"a", :full, "unsettled"}},
          {"an honest lane on an orphan header node, its reads by hash refused, without a third, " <>
             "is never lost to the peer",
           [{"a", :full, :canon, by_number: :orphan, by_hash: :error}, {"b", :stale, :orphan}],
           :unknown, {:error, :unsettled}},
          {"the same with its reads by hash finding nothing",
           [{"a", :full, :canon, by_number: :orphan, by_hash: :absent}, {"b", :stale, :orphan}],
           :unknown, {:error, :unsettled}},
          {"the same with a third that refuses reads by hash and names nothing",
           [
             {"a", :full, :canon, by_number: :orphan, by_hash: :error},
             {"b", :stale, :orphan},
             {"c", :full, :none, by_hash: :error}
           ], :unknown, {:error, :unsettled}},
          {"an honest lane on an orphan header node with reads by hash working, without a third",
           [{"a", :full, :canon, by_number: :orphan}, {"b", :stale, :orphan}], :unknown,
           {:error, :unsettled}}
        ] do
      test name, %{chain: chain} = context do
        quiet = %{background_observations: false}

        upstreams =
          for spec <- unquote(Macro.escape(upstreams)) do
            {id, rows, branch, opts} =
              case spec do
                {id, rows, branch} -> {id, rows, branch, []}
                {id, rows, branch, opts} -> {id, rows, branch, opts}
              end

            config =
              context.branches[branch]
              |> fixture()
              |> Map.merge(quiet)
              |> then(fn config ->
                case opts[:by_number] do
                  nil -> config
                  :absent -> Map.put(config, :by_number, :absent)
                  by_number -> Map.put(config, :by_number, context.branches[by_number])
                end
              end)
              |> then(&if(opts[:by_hash], do: Map.put(&1, :by_hash, opts[:by_hash]), else: &1))

            {id, context.rows[rows], config}
          end

        add_upstreams(chain, upstreams)

        case unquote(heads) do
          :unknown ->
            :ok

          :fresh ->
            put_heights(chain, for({id, _, _} <- upstreams, do: {id, block_number() + 5}))

          :lane_behind ->
            put_heights(chain, [
              {"a", block_number() - 1},
              {"b", block_number() + 5},
              {"c", block_number() + 5}
            ])
        end

        path = "/rpc/priority/#{chain}?include_meta=body"
        {:ok, response} = request(chain, block_filter(), 10_000, path)
        reply = Jason.decode!(response.body)

        case unquote(Macro.escape(expected)) do
          {:error, reason} ->
            assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply
            assert_received {:outcome, %{outcome: :disputed, reason: ^reason}}

          {served, rows, reason} ->
            assert reply["result"] == context.rows[rows]
            assert reply["lasso_meta"]["selected_provider"]["id"] == served

            assert %{"status" => "not_compared", "reason" => ^reason} =
                     reply["lasso_meta"]["log_check"]["comparison"]
        end

        assert_released(context, :any)
      end
    end
  end

  describe "a lane that answered over a WebSocket" do
    setup do
      client = Application.get_env(:lasso, :ws_client_module)
      on_exit(fn -> restore(:ws_client_module, client) end)
      Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
      :ok
    end

    test "that left out a log gives way to the peer, disproven by receipts",
         %{chain: chain} = context do
      block = block()
      fewer = Enum.drop(block["logs"], -1)
      socket = Map.put(fixture(block), :transport, :ws)
      add_upstreams(chain, [{"a", fewer, socket}, {"b", block["logs"], fixture(block)}])
      connected(chain, "a")

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "other_disproven", "peer" => "b", "proven_blocks" => 1} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "whose own header, read over that socket, lacks the top block ends in the error",
         %{chain: chain} = context do
      top = block()
      below = at(top, block_number() - 1)
      honest = rows_of(below) ++ rows_of(top)
      quiet = %{background_observations: false}
      canon = Map.merge(fixture(blocks([below, top])), quiet)
      low = Map.merge(fixture(blocks([below])), Map.put(quiet, :transport, :ws))

      add_upstreams(chain, [
        {"a", rows_of(below), low},
        {"b", honest, canon},
        {"c", honest, canon}
      ])

      connected(chain, "a")

      assert %{dispute: :header_gap} = meta(chain, block_filter())
      assert_received {:socket_header, "a"}

      assert_released(context, :any)
    end

    test "too large to read is served at once, not compared", %{chain: chain} = context do
      limit = Application.get_env(:lasso, :log_quorum_max_bytes)
      on_exit(fn -> restore(:log_quorum_max_bytes, limit) end)
      Application.put_env(:lasso, :log_quorum_max_bytes, 64)
      add_upstreams(chain, [{"a", rows(), :ws}, {"b", {:slow, 1_000, rows()}}])
      connected(chain, "a")

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert meta["selected_provider"]["id"] == "a"

      assert %{"status" => "not_compared", "reason" => "too_large"} =
               meta["log_check"]["comparison"]

      assert_released(context, :any)
    end

    test "is served after its socket closes while the peer is out", %{chain: chain} = context do
      add_upstreams(chain, [{"a", {:closing, rows()}, :ws}, {"b", {:slow, 300, rows()}}])
      connected(chain, "a")

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert meta["selected_provider"]["id"] == "a"
      assert %{"status" => "compared", "peer" => "b"} = meta["log_check"]["comparison"]
      assert_released(context)
    end
  end

  # A reply over the size limit whose digests the HTTP transport could not take is unreadable, not
  # too large: only an answer without transport digests is read again or skipped for its size.
  test "a peer's oversized answer whose digests are unreadable leaves the lane served",
       %{chain: chain} = context do
    limit = Application.get_env(:lasso, :log_quorum_max_bytes)
    on_exit(fn -> restore(:log_quorum_max_bytes, limit) end)
    Application.put_env(:lasso, :log_quorum_max_bytes, 64)
    [first, second, third] = rows()
    "0x" <> number = second["blockNumber"]
    unreadable = [first, Map.put(second, "blockNumber", "0x0" <> number), third]
    add_upstreams(chain, [{"a", rows()}, {"b", unreadable}])

    assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
    assert result == rows()

    assert %{"status" => "not_compared", "reason" => "unreadable"} =
             meta["log_check"]["comparison"]

    assert_released(context, :any)
  end

  describe "a side that is only behind" do
    test "is not an error when the short side's head is below the missing tail",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, Map.put(quiet, :block, :absent)}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to - 1}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "not_compared", "reason" => "behind", "not_compared_from" => @to} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "is not behind on a lower head alone, its own header unread",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to - 1}])

      assert %{dispute: :unsettled} = meta(chain)
      assert_released(context)
    end

    test "is not behind when the short side's head has reached the missing tail",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to + 5}])

      assert %{dispute: :unsettled} = meta(chain)

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    # The short side's head reaches the missing tail only after its send, so a later head would end
    # in a dispute.
    test "is judged on the head the short side had when its attempt was sent",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      absent = Map.put(quiet, :block, :absent)
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", {:gated, short}, absent}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to - 1}])

      path = "/rpc/priority/#{chain}?include_meta=body"
      reply = Task.async(fn -> request(chain, filter(), 5_000, path) end)
      assert_receive {:upstream, "b", gated}, 2_000
      put_heights(chain, [{"b", @to + 1}])
      send(gated, :release)

      {:ok, response} = Task.await(reply)
      assert %{"result" => result, "lasso_meta" => meta} = Jason.decode!(response.body)
      assert result == rows()

      assert %{
               "status" => "not_compared",
               "reason" => "behind",
               "peer" => "b",
               "not_compared_from" => @to
             } = meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "is not behind when the short side's lower head is stale", %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}])
      put_stale_height(chain, "b", @to - 1)

      assert %{dispute: :unsettled} = meta(chain)

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "is held to the lane answer the comparison held when recovery restores it",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{fixture(block) | head: number - 1}
      host = same_host(["a", "c"])

      add_upstreams(
        chain,
        [{"a", [], behind}, {"c", nil, fixture(block)}, {"b", block["logs"], fixture(block)}],
        host
      )

      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}, {"c", number + 0x100}])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert calls() == %{"a" => 1, "b" => 1, "c" => 1}

      assert_released(context)
    end

    test "is an error when the lane's own header names the peer's block",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{fixture(block) | head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", block["logs"], fixture(block)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert calls() == %{"a" => 1, "b" => 1}

      assert_released(context)
    end

    test "is an error when the lane's header read finds no block",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{block: :absent, head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", block["logs"], fixture(block)}])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context)
    end

    test "is an error when only the peer's own operator holds its block",
         %{chain: chain} = context do
      block = block()
      peer = moved(block, %{"extraData" => "0x01"})
      number = block_number()

      add_upstreams(chain, [
        {"a", [], %{block: :absent, head: number - 1}},
        {"b", rows_of(peer), fixture(peer)}
      ])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context)
    end

    test "is an error when another operator's header names another block above where the lane stops",
         %{chain: chain} = context do
      top = block()
      number = block_number()
      [first, below] = for n <- [number - 2, number - 1], do: at(top, n)
      side = moved(top, %{"extraData" => "0x01"})
      longer = [first, below, side]

      add_upstreams(chain, [
        {"a", rows_of(first), %{fixture(blocks([first])) | head: number - 2}},
        {"b", Enum.flat_map(longer, &rows_of/1), fixture(blocks(longer))},
        {"c", [], fixture(blocks([first, below, top]))}
      ])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context)
    end

    test "is an error when another operator's header names another block where the lane stops",
         %{chain: chain} = context do
      block = block()
      peer = moved(block, %{"extraData" => "0x01"})
      number = block_number()

      add_upstreams(chain, [
        {"a", [], %{block: :absent, head: number - 1}},
        {"b", rows_of(peer), fixture(peer)},
        {"c", [], fixture(blocks([emptied(block)]))}
      ])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context)
    end

    test "is an error when the lane's own header names another block where it stops",
         %{chain: chain} = context do
      block = block()
      peer = moved(block, %{"extraData" => "0x01"})
      number = block_number()
      lane = %{fixture(emptied(block)) | head: number - 1}
      add_upstreams(chain, [{"a", [], lane}, {"b", rows_of(peer), fixture(peer)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert_released(context)
    end

    test "is an error when both answers are contradicted, though the lane's head is below",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{fixture(block) | head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", tl(block["logs"]), fixture(block)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "is an error when the proof contradicts the peer's longer answer",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{block: :absent, head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", tl(block["logs"]), fixture(block)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{dispute: :unsettled} = meta(chain, block_filter())
      assert calls() == %{"a" => 1, "b" => 1}

      assert_released(context)
    end

    test "is an error when the proof contradicts the lane's longer answer",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{block: :absent, head: number - 1}
      add_upstreams(chain, [{"a", tl(block["logs"]), fixture(block)}, {"b", [], behind}])
      put_heights(chain, [{"a", number + 0x100}, {"b", number - 1}])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} =
               meta(chain, block_filter())

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "is an error when the peer's header read finds no block",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      absent = %{block: :absent, head: number + 0x100}
      add_upstreams(chain, [{"a", block["logs"], fixture(block)}, {"b", [], absent}])

      assert %{dispute: :header_gap} = meta(chain, block_filter())

      assert_released(context)
    end
  end

  describe "a peer that" do
    test "is late is cut off, its bytes come back and the lane is served",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", {:slow, 3_000, rows()}}])

      {elapsed_us, reply} = :timer.tc(fn -> meta(chain) end)
      assert %{"result" => result, "lasso_meta" => meta} = reply
      assert result == rows()
      assert elapsed_us < 1_500_000

      assert %{"status" => "not_compared", "reason" => "peer_late"} =
               meta["log_check"]["comparison"]

      assert_released(context, 1)
    end

    test "is cut off mid-reply returns its bytes and the lane is served",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", {:cut, rows()}}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()

      assert %{"status" => "not_compared", "reason" => "peer_late"} =
               meta["log_check"]["comparison"]

      assert_released(context, 1)
    end

    for {name, behaviour, reason} <- [
          {"fails", :server_error, "peer_failed"},
          {"refuses the range", :range_refused, "peer_range"},
          {"rate limits", :rate_limited, "peer_failed"}
        ] do
      test "#{name} leaves the lane's answer served, not compared", %{chain: chain} = context do
        observe_terminals(chain)

        add_upstreams(chain, [
          {"a", rows(), %{background_observations: false}},
          {"b", logs(unquote(behaviour)), %{background_observations: false}}
        ])

        assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
        assert result == rows()
        assert calls() == %{"a" => 1, "b" => 1}

        assert %{"status" => "not_compared", "reason" => unquote(reason)} =
                 meta["log_check"]["comparison"]

        assert_receive {:terminal, "a", :success}, 1_000
        assert_released(context)
      end
    end

    for {name, lane, expected} <- [
          {"answer", :rows, quote(do: {rows(), nil})},
          {"refusal", :invalid_params, {nil, "invalid params"}}
        ] do
      test "is never sent, its provider being full, leaves the lane its own #{name}",
           %{chain: chain} = context do
        quiet = %{background_observations: false}
        add_upstreams(chain, [{"a", {:gated, logs(unquote(lane))}, quiet}, {"b", rows(), quiet}])
        port = :ranch.get_port({Lasso.Test.LogUpstreams, chain, "b"})
        held = fill({:http, "b.localhost", port})

        task = Task.async(fn -> request(chain, filter(), 5_000) end)
        assert_receive {:upstream, "a", gated}, 1_000
        await_report()
        send(gated, :release)

        assert {:ok, %{status: 200} = response} = Task.await(task)
        Enum.each(held, &UpstreamAdmission.release/1)
        reply = Jason.decode!(response.body)

        assert {reply["result"], reply["error"]["message"]} == unquote(expected)
        assert sends(0) == 1
        assert calls() == %{}
        assert_released(context)
      end
    end

    test "fails before a behind lane's recovery does leaves the lane's answer its own record",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      quiet = %{background_observations: false}
      behind = Map.merge(quiet, %{fixture(block) | head: number - 1})
      ahead = Map.merge(quiet, fixture(block))

      observe_terminals(chain)

      add_upstreams(
        chain,
        [
          {"a", {:gated, []}, behind},
          {"c", :server_error, ahead},
          {"b", {:error, -32_603, "peer failed"}, ahead}
        ],
        same_host(["a", "c"])
      )

      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}, {"c", number + 0x100}])

      filter = Map.put(block_filter(), "address", @deposit)
      task = Task.async(fn -> request(chain, filter, 5_000) end)
      assert_receive {:upstream, "a", gated}, 1_000
      assert_receive {:upstream, "b", _handler}, 1_000
      await_report()
      send(gated, :release)

      assert {:ok, %{status: 200} = response} = Task.await(task)
      assert %{"result" => []} = Jason.decode!(response.body)
      assert calls() == %{"c" => 1}
      assert_receive {:terminal, "a", :success}, 1_000
      assert_released(context)
    end
  end

  describe "no peer is sent" do
    for {name, upstreams, host, reason} <- [
          {"on the lane's own operator", [{"b", %{}}], "127.0.0.1", "no_peer"},
          {"with a request budget whose burst would drop below half",
           [{"b", %{request_budget: %{requests_per_second: 1, burst: 1}}}], nil, "no_peer"},
          {"past its block range limit",
           [{"b", %{capabilities: %{limits: %{max_block_range: 5}}}}], nil, "peer_params"},
          {"without the range's history",
           [{"b", %{capabilities: %{limits: %{history_from: %{block: @to + 1}}}}}], nil,
           "no_peer"}
        ] do
      test "#{name}", %{chain: chain} = context do
        peers = for {name, config} <- unquote(Macro.escape(upstreams)), do: {name, rows(), config}
        add_upstreams(chain, [{"a", rows()} | peers], &(unquote(host) || "#{&1}.localhost"))

        assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
        assert result == rows()
        assert calls() == %{"a" => 1}
        assert sends(0) == 0

        assert %{"status" => "not_compared", "reason" => unquote(reason)} ==
                 meta["log_check"]["comparison"]

        assert_released(context)
      end
    end

    test "while the node's response bytes are over half its limit", %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
      %{response_byte_limit: limit, response_limit: each} = UpstreamAdmission.stats()

      leases =
        for index <- 0..div(limit, 2 * each) do
          {:ok, lease} = UpstreamAdmission.acquire({__MODULE__, index}, "held-#{index}")
          :ok = UpstreamAdmission.reserve_response(lease, each)
          lease
        end

      reply = meta(chain)
      Enum.each(leases, &UpstreamAdmission.release/1)

      assert %{"result" => result, "lasso_meta" => meta} = reply
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert %{"reason" => "node_busy"} = meta["log_check"]["comparison"]
      assert_released(context)
    end

    test "while over half the node's attempt slots are in flight", %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
      %{node_limit: limit} = UpstreamAdmission.stats()

      leases =
        for index <- 0..div(limit, 2) do
          {:ok, lease} = UpstreamAdmission.acquire({__MODULE__, index}, "held-#{index}")
          lease
        end

      reply = meta(chain)
      Enum.each(leases, &UpstreamAdmission.release/1)

      assert %{"result" => result, "lasso_meta" => meta} = reply
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert %{"reason" => "node_busy"} = meta["log_check"]["comparison"]
      assert_released(context)
    end

    test "to a provider learned to refuse the method", %{chain: chain} = context do
      refusal = {:error, -32_601, "the method eth_getLogs does not exist/is not available"}
      add_upstreams(chain, [{"a", rows()}, {"b", refusal}])

      # Only a request at the head shows a refusal of the method as a whole.
      at_head = %{filter() | "fromBlock" => "latest", "toBlock" => "latest"}
      for _request <- 1..3, do: request(chain, at_head, 5_000, "/rpc/provider/b/#{chain}")
      calls()

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert %{"reason" => "no_peer"} = meta["log_check"]["comparison"]
      assert_released(context)
    end
  end

  test "a candidate whose head is below the range's end is asked only when no other is ready",
       %{chain: chain} = context do
    quiet = %{background_observations: false}
    add_upstreams(chain, [{"a", rows(), quiet}, {"b", rows(), quiet}, {"c", rows(), quiet}])
    put_heights(chain, [{"a", @to + 5}, {"b", @to - 1}, {"c", @to + 5}])

    assert %{"lasso_meta" => meta} = meta(chain)
    assert calls() == %{"a" => 1, "c" => 1}
    assert %{"status" => "compared", "peer" => "c"} = meta["log_check"]["comparison"]
    assert_released(context)
  end

  for {name, config} <- [
        {"past its block range limit", %{capabilities: %{limits: %{max_block_range: 5}}}},
        {"without the range's history",
         %{capabilities: %{limits: %{history_from: %{block: @to + 1}}}}},
        {"with a request budget whose burst would drop below half",
         %{request_budget: %{requests_per_second: 1, burst: 1}}}
      ] do
    test "a candidate #{name} is passed over for the next peer", %{chain: chain} = context do
      add_upstreams(chain, [
        {"a", rows()},
        {"b", rows(), unquote(Macro.escape(config))},
        {"c", rows()}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "c" => 1}
      assert sends(0) == 1
      assert %{"status" => "compared", "peer" => "c"} == meta["log_check"]["comparison"]
      assert_released(context)
    end
  end

  test "an answer over the size limit for a second read is still compared",
       %{chain: chain} = context do
    max = Application.get_env(:lasso, :log_quorum_max_bytes)
    on_exit(fn -> restore(:log_quorum_max_bytes, max) end)
    Application.put_env(:lasso, :log_quorum_max_bytes, 64)
    add_upstreams(chain, [{"a", tl(rows())}, {"b", rows()}])

    assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = meta(chain)
    assert calls() == %{"a" => 1, "b" => 1}
    assert_released(context)
  end

  test "a budgeted peer with most of its burst free is asked", %{chain: chain} = context do
    budget = %{request_budget: %{requests_per_second: 1_000, burst: 1_000}}
    add_upstreams(chain, [{"a", rows()}, {"b", rows(), budget}])

    assert %{"lasso_meta" => meta} = meta(chain)
    assert calls() == %{"a" => 1, "b" => 1}
    assert %{"status" => "compared"} = meta["log_check"]["comparison"]
    assert_released(context)
  end

  test "concurrent comparisons spend at most half a budgeted peer's burst",
       %{chain: chain} = context do
    quiet = %{background_observations: false}
    budget = Map.put(quiet, :request_budget, %{requests_per_second: 1 / 86_400, burst: 4})
    add_upstreams(chain, [{"a", {:slow, 100, rows()}, quiet}, {"b", rows(), budget}])

    replies =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Jason.decode!(get_logs(chain))["result"] end) end)
      |> Task.await_many(5_000)

    assert Enum.all?(replies, &(&1 == rows()))
    assert %{"a" => 8} = calls = calls()
    assert Map.get(calls, "b", 0) <= 2
    assert_released(context, :any)
  end

  test "a budgeted peer whose last free call another request took is left to the lane",
       %{chain: chain} = context do
    capacity = Application.get_env(:lasso, :provider_capacity)
    on_exit(fn -> restore(:provider_capacity, capacity) end)
    quiet = %{background_observations: false}
    budget = Map.put(quiet, :request_budget, %{requests_per_second: 1 / 86_400, burst: 2})
    add_upstreams(chain, [{"a", logs(:server_error), quiet}, {"b", rows(), budget}])

    # Both requests read b's budget before either spends from it.
    b = Lasso.Providers.Catalog.lookup_instance_id("public", chain, "b")
    :persistent_term.put(Lasso.Test.LogUpstreams.Rendezvous, {b, :counters.new(1, [])})
    on_exit(fn -> :persistent_term.erase(Lasso.Test.LogUpstreams.Rendezvous) end)
    Application.put_env(:lasso, :provider_capacity, Lasso.Test.LogUpstreams.Rendezvous)

    replies =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> Jason.decode!(get_logs(chain))["result"] end) end)
      |> Task.await_many(5_000)

    assert replies == [rows(), rows()]
    assert calls() == %{"a" => 2, "b" => 2}
    assert sends(0) == 1
    assert_released(context)
  end

  test "a candidate peer whose breaker is busy never delays the lane", %{chain: chain} do
    timeouts = Application.get_env(:lasso, :method_timeouts)
    on_exit(fn -> restore(:method_timeouts, timeouts) end)
    Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => 2_000})
    CircuitBreakerHelper.put_cooldown(50)
    quiet = %{background_observations: false}
    add_upstreams(chain, [{"a", rows(), quiet}, {"b", rows(), quiet}])

    breaker = {Lasso.Providers.Catalog.lookup_instance_id("public", chain, "b"), :http}
    CircuitBreakerHelper.force_open(breaker)
    CircuitBreakerHelper.assert_circuit_breaker_state(breaker, :half_open)
    [{pid, _}] = Registry.lookup(Lasso.Registry, {:circuit_breaker, "#{elem(breaker, 0)}:http"})
    :sys.suspend(pid)
    on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)

    {elapsed_us, reply} = :timer.tc(fn -> meta(chain) end)
    :sys.resume(pid)

    assert %{"result" => result, "lasso_meta" => meta} = reply
    assert result == rows()
    assert elapsed_us < 1_000_000

    assert %{"status" => "not_compared", "reason" => "peer_circuit"} =
             meta["log_check"]["comparison"]

    assert calls() == %{"a" => 1}
  end

  describe "the lane" do
    test "that fails over is compared on the provider that answered",
         %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", logs(:server_error), quiet},
        {"b", rows(), quiet},
        {"c", rows(), quiet}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "b" => 1, "c" => 1}
      assert meta["selected_provider"]["id"] == "c"
      assert %{"status" => "compared", "peer" => "b"} == meta["log_check"]["comparison"]
      assert_released(context)
    end

    test "that fails serves the peer's answer, not compared", %{chain: chain} = context do
      quiet = %{background_observations: false}
      add_upstreams(chain, [{"a", logs(:server_error), quiet}, {"b", rows(), quiet}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "not_compared", "reason" => "lane_failed"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "that answers invalid params returns that error at once and cancels the peer",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      add_upstreams(chain, [{"a", logs(:invalid_params), quiet}, {"b", logs(:late), quiet}])

      {elapsed_us, reply} = :timer.tc(fn -> meta(chain) end)
      assert %{"error" => %{"code" => -32_602}} = reply
      assert elapsed_us < 1_000_000
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context, :any)
    end

    test "that answers invalid params after the peer answered releases the peer's answer",
         %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", logs(:slow_invalid_params), quiet},
        {"b", rows(), quiet}
      ])

      assert %{"error" => %{"code" => -32_602}} = meta(chain)
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "that is refused its range serves the peer and releases the lane's error bytes",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      add_upstreams(chain, [{"a", logs(:range_refused), quiet}, {"b", rows(), quiet}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert meta["log_check"]["comparison"]["reason"] == "lane_failed"
      assert_released(context)
    end

    # A compared request may answer otherwise than the check off in two ways. A range or size
    # refusal from any provider wins over every other error. Otherwise the last failure is the
    # one from the latest send, and the peer sent second may be a candidate the walk alone tries
    # later, such as a sibling of the lane's operator, or never sends, such as one past its
    # declared limit, where the check off answers the generic exhaustion error.
    for {name, siblings, sibling?} <- [
          {"three operators", [], false},
          {"the lane's sibling second", ["a", "b"], true}
        ] do
      @tag timeout: 900_000
      test "and every provider refusing follow the error rule in every order, #{name}" do
        kinds = [:size, :cap, :range, :declared, :invalid, :s500, :s429]
        host = same_host(unquote(siblings))
        sibling? = unquote(sibling?)

        wrong =
          for x <- kinds,
              y <- kinds,
              z <- kinds,
              order = [x, y, z],
              full = refused(order, "full", host),
              off = refused(order, "off", host),
              not allowed?(order, full, off, sibling?),
              do: {order, kind_of(full), kind_of(off)}

        assert wrong == []
      end
    end

    for {name, others} <- [{"one other provider", ["b"]}, {"two other providers", ["b", "c"]}] do
      test "that stalls fails over as with the check off, with #{name}",
           %{chain: chain} = context do
        timeouts = Application.get_env(:lasso, :method_timeouts)
        on_exit(fn -> restore(:method_timeouts, timeouts) end)
        Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => 2_000})
        quiet = %{background_observations: false}
        others = unquote(others)

        add_upstreams(chain, [{"a", logs(:stall), quiet} | Enum.map(others, &{&1, rows(), quiet})])

        {elapsed_us, reply} = :timer.tc(fn -> meta(chain) end)
        assert %{"result" => result, "lasso_meta" => meta} = reply
        assert result == rows()
        assert elapsed_us < 2_000_000
        assert Map.keys(calls()) == ["a" | others]

        if others == ["b", "c"] do
          assert meta["selected_provider"]["id"] == "c"
          assert %{"status" => "compared", "peer" => "b"} == meta["log_check"]["comparison"]
        else
          assert %{"status" => "not_compared", "reason" => "lane_failed"} =
                   meta["log_check"]["comparison"]
        end

        assert_released(context, :any)
      end
    end

    # The check never costs an answer: wherever one provider stalls, refuses, fails or drops the
    # connection, first or second, the request answers right whenever the check off answers.
    @tag timeout: 600_000
    test "and the peer answer whenever the check off does, whatever one provider does" do
      timeouts = Application.get_env(:lasso, :method_timeouts)
      on_exit(fn -> restore(:method_timeouts, timeouts) end)
      Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => 2_000})

      lost =
        for fault <- [:stall, :rate_limited, :server_error, :dropped],
            providers <- [2, 3],
            at <- [0, 1],
            order = List.replace_at(List.duplicate(:rows, providers), at, fault),
            off = answered(order, "off"),
            match?({:result, _}, off),
            full = answered(order, "full"),
            full != off,
            do: {order, full}

      assert lost == []
    end

    test "and the peer both failing return an upstream error, never a dispute",
         %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", logs(:server_error), quiet},
        {"b", logs(:server_error), quiet}
      ])

      assert %{"error" => error} = meta(chain)
      refute get_in(error, ["data", "reason"]) == "sources_disagree"
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "and the peer both failing hand a WebSocket client the peer's error with its bytes",
         %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", {:error, -32_603, "lane failed"}, quiet},
        {"b", {:slow, 100, {:error, -32_603, "peer failed"}}, quiet}
      ])

      port = LassoWeb.Endpoint.config(:http)[:port]
      wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/priority/#{chain}")
      on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)

      Rpc.send!(wire, "eth_getLogs", [filter()], 7)
      assert_receive {:rpc_frame, _, {:text, raw}}, 5_000

      assert %{"id" => 7, "error" => %{"code" => -32_603, "message" => "peer failed"}} =
               Jason.decode!(raw)

      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end
  end

  test "the wait for a peer ends before the request's deadline", %{chain: chain} = context do
    timeouts = Application.get_env(:lasso, :method_timeouts)
    on_exit(fn -> restore(:method_timeouts, timeouts) end)
    Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => 700})
    add_upstreams(chain, [{"a", {:slow, 400, rows()}}, {"b", logs(:hang)}])

    {elapsed_us, reply} = :timer.tc(fn -> meta(chain) end)
    assert %{"result" => result} = reply
    assert result == rows()
    assert elapsed_us < 700_000
    assert_released(context, :any)
  end

  test "a caller that leaves holds nothing", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 1_000, rows()}}, {"b", logs(:late)}])
    opts = %Lasso.RPC.RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}

    request =
      spawn(fn ->
        Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter()], opts)
      end)

    assert_receive {:upstream, "b", _handler}, 1_000
    Process.exit(request, :kill)
    assert_released(context, :any)
  end

  for {name, lane, peer} <- [
        {"they agree", :rows, :rows},
        {"the peer is late", :rows, :late},
        {"they differ", :rows, :fewer},
        {"the lane fails", :server_error, :rows},
        {"both fail", :server_error, :server_error},
        {"the peer refuses the range", :rows, :range_refused}
      ] do
    test "the request process keeps no message after #{name}", %{chain: chain} = context do
      quiet = %{background_observations: false}

      add_upstreams(chain, [
        {"a", logs(unquote(lane)), quiet},
        {"b", logs(unquote(peer)), quiet}
      ])

      opts = %Lasso.RPC.RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}
      test = self()

      spawn(fn ->
        Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter()], opts)
        Process.sleep(3_500)
        send(test, {:mailbox, Process.info(self(), :messages)})
      end)

      assert_receive {:mailbox, {:messages, []}}, 10_000
      assert_released(context, :any)
    end
  end

  describe "without acting quorum" do
    test "a range under three blocks calls the lane alone", %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows([@from])}, {"b", rows([@from])}])

      assert %{"lasso_meta" => meta} = meta(chain, %{filter() | "toBlock" => hex(@from + 1)})
      assert calls() == %{"a" => 1}
      refute Map.has_key?(meta["log_check"], "comparison")
      assert_released(context)
    end

    test "a range under three blocks passes over a BlockTimestamp as before",
         %{chain: chain} = context do
      block = block()
      rows = Enum.map(rows_of(block), &Map.put(&1, "BlockTimestamp", "0x1"))
      add_upstreams(chain, [{"a", rows, fixture(block)}, {"b", rows_of(block), fixture(block)}])
      one = %{"fromBlock" => hex(block_number()), "toBlock" => hex(block_number())}

      assert %{"result" => ^rows, "lasso_meta" => meta} = meta(chain, one)
      assert %{"completeness" => "verified"} = meta["log_check"]
      assert_released(context, :any)
    end

    test "a chain without verify_logs full calls the lane alone", %{chain: chain} = context do
      :ok = put_chain(chain, "off")
      add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])
      tracer = trace_spawns()

      assert %{"result" => result} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert sends(0) == 0
      refute_received {:outcome, _}
      assert spawned(tracer) == []
      assert_released(context)
    end
  end

  # The peer's helper has sent its report: it waits for the request to take the bytes, or it has
  # ended because the report held none.
  defp await_report do
    delivered = [
      current_function: {Lasso.RPC.Response.Capacity, :deliver, 4},
      status: :waiting
    ]

    await(fn ->
      Enum.all?(peers(), &(Process.info(&1, [:current_function, :status]) in [delivered, nil]))
    end)
  end

  # Holds every request slot an origin has.
  defp fill(origin, held \\ []) do
    case UpstreamAdmission.acquire(origin, "held") do
      {:ok, lease} -> fill(origin, [lease | held])
      {:error, :upstream_capacity} -> held
    end
  end

  # Tells the test which provider each of the chain's requests ends on, and how.
  defp observe_terminals(chain) do
    observer = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :request, :terminal],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain,
          do: send(observer, {:terminal, metadata.provider_id, metadata.result})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_beyond(chain, filter, lane_rows) do
    assert %{"result" => result, "lasso_meta" => meta} = meta(chain, filter)
    assert result == lane_rows
    assert meta["selected_provider"]["id"] == "a"

    assert %{"status" => "not_compared", "reason" => "beyond_receipts"} =
             meta["log_check"]["comparison"]
  end

  defp late(block), do: Map.put(fixture(block), :evidence_ms, 2_000)

  # A row at the transaction index one past the block's last receipt, naming the block.
  defp deposit(block) do
    [row | _] = rows_of(block)

    Map.merge(row, %{
      "address" => @deposit,
      "topics" => [],
      "data" => "0x01",
      "transactionIndex" => hex(length(block["receipts"])),
      "logIndex" => hex(length(block["logs"]) + 7),
      "transactionHash" => "0x" <> String.duplicate("ee", 32)
    })
  end

  defp with_receipt(block) do
    deposit = deposit(block)

    receipt =
      Map.merge(List.last(block["receipts"]), %{
        "transactionIndex" => deposit["transactionIndex"],
        "transactionHash" => deposit["transactionHash"],
        "logs" => [deposit]
      })

    %{block | "receipts" => block["receipts"] ++ [receipt]}
  end

  defp refused(order, level, host) do
    chain = new_chain()
    :ok = put_chain(chain, level)
    add_upstreams(chain, Enum.zip_with(order, ["a", "b", "c"], &refusal/2), host)
    {:ok, response} = request(chain, filter(), 8_000)
    _ = calls()
    drop_chain(chain, ["a", "b", "c"])

    case Jason.decode!(response.body) do
      %{"error" => error} -> Map.take(error, ["code", "message", "data"])
      body -> {:result, body["result"]}
    end
  end

  defp answered(order, level) do
    chain = new_chain()
    :ok = put_chain(chain, level)
    names = Enum.take(["a", "b", "c"], length(order))
    quiet = %{background_observations: false}
    add_upstreams(chain, Enum.zip_with(order, names, &{&2, logs(&1), quiet}))
    {:ok, response} = request(chain, filter(), 8_000)
    _ = calls()
    drop_chain(chain, names)

    case Jason.decode!(response.body) do
      %{"result" => result} -> {:result, result}
      %{"error" => error} -> Map.take(error, ["code", "message"])
    end
  end

  # A range refusal Lasso recognizes and answers in the provider's own words.
  @own_words "You can make eth_getLogs requests with up to a 2K block range"

  defp refusal(kind, name) do
    quiet = %{background_observations: false}

    case kind do
      :declared ->
        {name, rows(), Map.put(quiet, :capabilities, %{limits: %{max_block_range: 5}})}

      :size ->
        {name,
         {:error, -32_602,
          "Log response size exceeded. You can make eth_getLogs requests with up to a 2K block range and no limit on the response size, or you can request any block range with a cap of 10K logs in the response."},
         quiet}

      :cap ->
        {name, logs(:range_refused), quiet}

      :range ->
        {name, {:error, -32_000, @own_words}, quiet}

      :invalid ->
        {name, logs(:invalid_params), quiet}

      :s500 ->
        {name, :server_error, quiet}

      :s429 ->
        {name, :rate_limited, quiet}
    end
  end

  # Lasso answers a size refusal with the range advice a `:cap` refusal gets.
  @refusals [:size, :cap, :range]

  defp allowed?(_order, same, same, _siblings?), do: true

  defp allowed?(order, full, off, siblings?) do
    sent = Enum.reject(order, &(&1 == :declared))
    kind = kind_of(full)

    cond do
      Enum.any?(sent, &(&1 in @refusals)) ->
        kind in @refusals and (kind in sent or (kind == :cap and :size in sent))

      siblings? or kind_of(off) == :exhausted ->
        kind in sent

      true ->
        false
    end
  end

  defp kind_of(%{"data" => %{"reason" => "log_range_too_large"}}), do: :cap
  defp kind_of(%{"data" => %{"reason" => "upstream_attempts_exhausted"}}), do: :exhausted
  defp kind_of(%{"message" => @own_words}), do: :range
  defp kind_of(%{"message" => "invalid params"}), do: :invalid
  defp kind_of(%{"code" => -32_002}), do: :s500
  defp kind_of(%{"code" => -32_005}), do: :s429
  defp kind_of(_reply), do: :other

  defp same_host(names), do: &if(&1 in names, do: "127.0.0.1", else: "#{&1}.localhost")

  defp connected(chain, name) do
    assert_receive {:socket, ^name}, 5_000
    socket = Lasso.Providers.Catalog.lookup_instance_id("public", chain, name)
    await(fn -> Lasso.RPC.Transport.WebSocket.Connection.status(socket).connected end)
  end

  # One provider on a fork at every one of the newest heights whose own headers by number name
  # the canonical blocks, beside an honest provider and an honest third instance.
  defp forked_heights(chain, width) do
    top = block()
    canon = for i <- (width - 1)..0//-1, do: at(top, block_number() - i)
    orphan = Enum.map(canon, &moved(&1, %{"extraData" => "0x01"}))
    honest = Enum.flat_map(canon, &rows_of/1)
    by_number = Map.put(fixture(blocks(orphan)), :by_number, blocks(canon))

    add_upstreams(chain, [
      {"a", honest, fixture(blocks(canon))},
      {"b", Enum.flat_map(orphan, &rows_of/1), by_number},
      {"c", honest, fixture(blocks(canon))}
    ])

    range = %{"fromBlock" => hex(block_number() - width + 1), "toBlock" => hex(block_number())}
    {honest, range}
  end

  # A disagreement at the newest two heights: the lane has no rows at the top, the peer is on an
  # abandoned branch whose own headers name the canonical blocks, and a third instance is
  # canonical. `slow` changes each fixture.
  defp split_cell(chain, slow) do
    top = block()
    below = at(top, block_number() - 1)
    canon = blocks([below, emptied(top)])
    side = &moved(&1, %{"extraData" => "0x01"})
    quiet = &Map.put(&1, :background_observations, false)

    add_upstreams(chain, [
      {"a", rows_of(below), quiet.(slow.(fixture(blocks([below]))))},
      {"b", rows_of(side.(below)) ++ rows_of(side.(top)),
       quiet.(slow.(Map.put(fixture(blocks([side.(below), side.(top)])), :by_number, canon)))},
      {"c", rows_of(below), quiet.(slow.(fixture(canon)))}
    ])
  end

  # The reply, after checking that the operator event counted the comparison its metadata names. A
  # dispute error carries the event's reason under `:dispute`.
  defp meta(chain, filter \\ filter()) do
    {:ok, response} = request(chain, filter, 5_000, "/rpc/priority/#{chain}?include_meta=body")
    assert response.status == 200
    reply = Jason.decode!(response.body)

    case reply do
      %{"lasso_meta" => %{"log_check" => %{"comparison" => comparison}}} ->
        assert_received {:outcome, %{chain_id: ^chain, outcome: outcome, reason: reason}}
        assert to_string(outcome) == comparison["status"]
        assert (reason && to_string(reason)) == comparison["reason"]
        reply

      %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} ->
        assert_received {:outcome, %{outcome: :disputed, reason: reason}}

        assert reason in [
                 :unsettled,
                 :proof_late,
                 :both_disproven,
                 :third_named_other,
                 :header_gap
               ]

        Map.put(reply, :dispute, reason)

      %{"error" => _error} ->
        assert_received {:outcome, %{outcome: :not_compared}}
        reply

      _unchanged ->
        refute_received {:outcome, _}
        reply
    end
  end
end
