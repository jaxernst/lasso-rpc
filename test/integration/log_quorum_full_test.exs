defmodule Lasso.Integration.LogQuorumFullTest do
  @moduledoc """
  Wide `eth_getLogs` ranges on a chain under `verify_logs: full`, with `:lasso, :log_quorum`
  unset, served by local fake upstreams that count every logs call. Each range is compared with
  one provider of another operator, a difference is settled by proof, and the client metadata
  says how the served answer was compared.
  """
  use ExUnit.Case, async: false

  import Lasso.Test.LogUpstreams

  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Test.CircuitBreakerHelper

  @moduletag :integration

  @from 0x1000
  @to 0x1009

  setup do: setup_quorum(nil)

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

    test "that differ with nothing to prove it end in a retryable error",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

      assert %{"error" => error} = meta(chain)
      assert %{"code" => -32_000, "data" => %{"reason" => "sources_disagree"}} = error
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end
  end

  describe "a proof" do
    test "that disproves the peer serves the lane as the other disproven",
         %{chain: chain} = context do
      block = block()
      add_upstreams(chain, [{"a", block["logs"], fixture(block)}, {"b", [], fixture(block)}])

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
      add_upstreams(chain, [{"a", [], fixture(block)}, {"b", block["logs"], fixture(block)}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "other_disproven", "proven_blocks" => 1} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "that disproves the peer on one block and leaves another unproven serves the lane",
         %{chain: chain} = context do
      block = block()
      [extra] = rows([block_number() - 1])
      lane = [extra | block["logs"]]
      add_upstreams(chain, [{"a", lane, fixture(block)}, {"b", [], fixture(block)}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == lane

      assert %{"status" => "other_disproven", "differing_blocks" => 2, "proven_blocks" => 1} =
               meta["log_check"]["comparison"]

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
      add_upstreams(chain, [{"a", block["logs"], slow}, {"b", [], slow}])

      {elapsed_us, reply} = :timer.tc(fn -> meta(chain, block_filter()) end)
      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply
      assert elapsed_us < 1_200_000

      # Evidence reads still out at the deadline finish for the cache.
      Process.sleep(1_500)
      assert_released(context)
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
    assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = reply
    assert elapsed_us > 400_000

    one = %{"fromBlock" => hex(block_number()), "toBlock" => hex(block_number())}
    assert %{"lasso_meta" => meta} = meta(chain, one)
    assert %{"completeness" => "verified"} = meta["log_check"]
    assert_released(context)
  end

  # Sides whose rows name different blocks are told apart by one third instance's headers by
  # number; it is agreement, not proof.
  describe "sides on different blocks" do
    setup do
      block = block()
      %{canonical: block, side: moved(block, %{"extraData" => "0x01"})}
    end

    test "serve the lane when a third instance names its block, corroborated",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", rows_of(canonical), fixture(canonical)},
        {"b", rows_of(side), fixture(side)},
        {"c", rows_of(canonical), fixture(canonical)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(canonical)
      assert meta["selected_provider"]["id"] == "a"

      assert %{"status" => "corroborated", "reason" => "fork", "peer" => "b"} =
               meta["log_check"]["comparison"]

      assert meta["log_check"]["completeness"] == "unverified"
      assert_released(context)
    end

    test "serve the peer when a third instance names its block, corroborated",
         %{chain: chain, canonical: canonical, side: side} = context do
      add_upstreams(chain, [
        {"a", rows_of(side), fixture(side)},
        {"b", rows_of(canonical), fixture(canonical)},
        {"c", rows_of(canonical), fixture(canonical)}
      ])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == rows_of(canonical)
      assert meta["selected_provider"]["id"] == "b"

      assert %{"status" => "corroborated", "reason" => "fork"} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "serve the side without rows where a third instance names its empty block",
         %{chain: chain, canonical: canonical} = context do
      empty = moved(canonical, %{"logsBloom" => "0x" <> String.duplicate("00", 256)})
      side = moved(canonical, %{"extraData" => "0x01"})

      add_upstreams(chain, [
        {"a", [], fixture(empty)},
        {"b", rows_of(side), fixture(side)},
        {"c", [], fixture(empty)}
      ])

      assert %{"result" => [], "lasso_meta" => meta} = meta(chain, block_filter())
      assert %{"status" => "corroborated", "reason" => "fork"} = meta["log_check"]["comparison"]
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
      assert %{"status" => "corroborated"} = meta["log_check"]["comparison"]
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
  end

  # A side whose only difference is a missing tail is behind, not in dispute, when its own
  # provider lacks the first missing block.
  # A side matched on every differing block by a third instance's evidence is served when the
  # other side's own header read does not arrive in time.
  describe "a proof whose other side's header is late" do
    for {name, lane, peer, served} <- [
          {"settles the lane", :logs, :empty, "a"},
          {"settles the peer", :empty, :logs, "b"}
        ] do
      test name, %{chain: chain} = context do
        block = block()

        side = fn
          :logs, _late -> {block["logs"], fixture(block)}
          :empty, late -> {[], Map.put(fixture(block), :evidence_ms, late)}
        end

        {lane_logs, lane_up} = side.(unquote(lane), 2_000)
        {peer_logs, peer_up} = side.(unquote(peer), 2_000)

        add_upstreams(chain, [
          {"a", lane_logs, lane_up},
          {"b", peer_logs, peer_up},
          {"c", block["logs"], fixture(block)}
        ])

        assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
        assert result == block["logs"]
        assert meta["selected_provider"]["id"] == unquote(served)

        assert %{"status" => "settled", "reason" => "header_unread"} =
                 meta["log_check"]["comparison"]

        assert_released(context, :any)
      end
    end
  end

  describe "a side that is only behind" do
    test "is not an error when the short side's head is below the missing tail",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to - 1}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "not_compared", "reason" => "behind", "not_compared_from" => @to} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "is an error when the short side's head has reached the missing tail",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}, {"b", @to + 5}])

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = meta(chain)
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "is judged on the head the short side had when its attempt was sent",
         %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", {:slow, 400, short}, quiet}, {"b", rows(), quiet}])
      put_heights(chain, [{"a", @to - 1}, {"b", @to + 5}])

      path = "/rpc/priority/#{chain}?include_meta=body"
      reply = Task.async(fn -> request(chain, filter(), 5_000, path) end)
      assert_receive {:upstream, "a", _handler}, 2_000
      put_heights(chain, [{"a", @to + 1}])

      {:ok, response} = Task.await(reply)
      assert %{"result" => result, "lasso_meta" => meta} = Jason.decode!(response.body)
      assert result == short

      assert %{"status" => "not_compared", "reason" => "behind", "not_compared_from" => @to} =
               meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "is an error when the short side's lower head is stale", %{chain: chain} = context do
      quiet = %{background_observations: false}
      short = rows([@from, @from + 4])
      add_upstreams(chain, [{"a", rows(), quiet}, {"b", short, quiet}])
      put_heights(chain, [{"a", @to + 5}])
      put_stale_height(chain, "b", @to - 1)

      assert %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} = meta(chain)
      assert calls() == %{"a" => 1, "b" => 1}
      assert_released(context)
    end

    test "is proven on the lane answer the comparison held when recovery restores it",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{fixture(block) | head: number - 1}
      host = fn name -> if name == "b", do: "localhost", else: "127.0.0.1" end

      add_upstreams(
        chain,
        [{"a", [], behind}, {"c", nil, fixture(block)}, {"b", block["logs"], fixture(block)}],
        host
      )

      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}, {"c", number + 0x100}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"
      assert calls() == %{"a" => 1, "b" => 1, "c" => 1}

      assert %{"status" => "other_disproven", "peer" => "b"} = meta["log_check"]["comparison"]

      assert_released(context)
    end

    test "serves the peer's longer answer as the other disproven when the proof decides the tail",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{fixture(block) | head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", block["logs"], fixture(block)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "other_disproven", "peer" => "b", "proven_blocks" => 1} ==
               Map.delete(meta["log_check"]["comparison"], "differing_blocks")

      assert_released(context)
    end

    test "serves the peer's longer answer as behind when the lane's header read finds no block",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{block: :absent, head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", block["logs"], fixture(block)}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]
      assert meta["selected_provider"]["id"] == "b"

      assert %{"status" => "compared", "reason" => "behind", "not_compared_from" => ^number} =
               meta["log_check"]["comparison"]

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

    test "serves the behind lane's answer when the proof contradicts the peer's longer one",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      behind = %{block: :absent, head: number - 1}
      add_upstreams(chain, [{"a", [], behind}, {"b", tl(block["logs"]), fixture(block)}])
      put_heights(chain, [{"a", number - 1}, {"b", number + 0x100}])

      assert %{"result" => [], "lasso_meta" => meta} = meta(chain, block_filter())
      assert meta["selected_provider"]["id"] == "a"
      assert calls() == %{"a" => 1, "b" => 1}

      assert %{"status" => "not_compared", "reason" => "behind", "not_compared_from" => ^number} =
               meta["log_check"]["comparison"]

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

    test "serves the lane's longer answer when the peer's own header read finds no block",
         %{chain: chain} = context do
      block = block()
      number = block_number()
      absent = %{block: :absent, head: number + 0x100}
      add_upstreams(chain, [{"a", block["logs"], fixture(block)}, {"b", [], absent}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain, block_filter())
      assert result == block["logs"]

      assert %{"status" => "compared", "reason" => "behind", "not_compared_from" => ^number} =
               meta["log_check"]["comparison"]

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

    for {name, behaviour, reason} <- [
          {"fails", :server_error, "peer_failed"},
          {"refuses the range", :range_refused, "peer_range"},
          {"rate limits", :rate_limited, "peer_failed"}
        ] do
      test "#{name} leaves the lane's answer served, not compared", %{chain: chain} = context do
        add_upstreams(chain, [
          {"a", rows(), %{background_observations: false}},
          {"b", logs(unquote(behaviour)), %{background_observations: false}}
        ])

        assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
        assert result == rows()
        assert calls() == %{"a" => 1, "b" => 1}

        assert %{"status" => "not_compared", "reason" => unquote(reason)} =
                 meta["log_check"]["comparison"]

        assert_released(context)
      end
    end
  end

  describe "no peer is sent" do
    for {name, upstreams, host, reason} <- [
          {"on the lane's own operator", [{"b", %{}}], "127.0.0.1", "no_peer"},
          {"with a request budget whose burst would drop below half",
           [{"b", %{request_budget: %{requests_per_second: 1, burst: 1}}}], "localhost",
           "no_peer"},
          {"past its block range limit",
           [{"b", %{capabilities: %{limits: %{max_block_range: 5}}}}], "localhost",
           "peer_params"},
          {"without the range's history",
           [{"b", %{capabilities: %{limits: %{history_from: %{block: @to + 1}}}}}], "localhost",
           "no_peer"}
        ] do
      test "#{name}", %{chain: chain} = context do
        peers = for {name, config} <- unquote(Macro.escape(upstreams)), do: {name, rows(), config}
        add_upstreams(chain, [{"a", rows()} | peers], fn _name -> unquote(host) end)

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

  test "an answer over the observation size limit is still compared", %{chain: chain} = context do
    max = Application.get_env(:lasso, :log_quorum_max_bytes)
    on_exit(fn -> restore(:log_quorum_max_bytes, max) end)
    Application.put_env(:lasso, :log_quorum_max_bytes, 64)
    add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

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

    for {name, refusals} <- [
          {"result caps first", [:size, :cap, :range]},
          {"a block range limit first", [:range, :cap, :size]},
          {"a declared limit and two result caps", [:declared, :size, :cap]}
        ] do
      test "and every provider refusing the width return the range error, #{name}",
           %{chain: chain} = context do
        quiet = %{background_observations: false}

        refusals =
          for {refusal, name} <- Enum.zip(unquote(refusals), ["a", "b", "c"]) do
            case refusal do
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
                {name, {:error, -32_000, "exceed maximum block range: 5000"}, quiet}
            end
          end

        add_upstreams(chain, refusals)

        assert %{"error" => %{"code" => -32_005, "data" => %{"reason" => "log_range_too_large"}}} =
                 meta(chain)

        assert_released(context)
      end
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

    test "a chain without verify_logs full calls the lane alone", %{chain: chain} = context do
      :ok = put_chain(chain, "off")
      add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

      assert %{"result" => result} = meta(chain)
      assert result == rows()
      assert calls() == %{"a" => 1}
      assert_released(context)
    end

    test "the node setting at observe serves the lane alone", %{chain: chain} = context do
      Application.put_env(:lasso, :log_quorum, :observe)
      add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

      assert %{"result" => result, "lasso_meta" => meta} = meta(chain)
      assert result == rows()
      refute Map.has_key?(meta["log_check"], "comparison")
      assert_released(context)
    end
  end

  # The reply, after checking that the operator event counted the comparison its metadata names.
  defp meta(chain, filter \\ filter()) do
    {:ok, response} = request(chain, filter, 5_000, "/rpc/priority/#{chain}?include_meta=body")
    assert response.status == 200
    reply = Jason.decode!(response.body)

    case reply do
      %{"lasso_meta" => %{"log_check" => %{"comparison" => comparison}}} ->
        assert_received {:outcome, %{chain_id: ^chain, outcome: outcome, reason: reason}}
        assert to_string(outcome) == comparison["status"]
        assert (reason && to_string(reason)) == comparison["reason"]

      %{"error" => %{"data" => %{"reason" => "sources_disagree"}}} ->
        assert_received {:outcome, %{outcome: :disputed, reason: reason}}
        assert reason in [:unsettled, :proof_late, :both_disproven]

      %{"error" => _error} ->
        assert_received {:outcome, %{outcome: :not_compared}}

      _unchanged ->
        refute_received {:outcome, _}
    end

    reply
  end
end
