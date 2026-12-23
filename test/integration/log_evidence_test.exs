defmodule Lasso.Integration.LogEvidenceTest do
  @moduledoc """
  `eth_getLogs` answers checked against a real Arbitrum block's header and receipts, served
  by local fake upstreams that count every logs and evidence call.
  """
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Providers
  alias Lasso.RPC.ChainState
  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @fixtures Path.expand("../lasso_core/log_proof", __DIR__)
  @block_path Path.join(@fixtures, "arbitrum_535543687.json.gz")
  @other_block_path Path.join(@fixtures, "arbitrum_535535424.json.gz")
  @pair_path Path.expand("../fixtures/log_evidence_arbitrum_535545763_pair.json.gz", __DIR__)
  @external_resource @pair_path
  @external_resource @block_path
  @external_resource @other_block_path

  @wanted "0xe844701934d9c6085b292e428f41b911cc0b3872"
  @absent "0x" <> String.duplicate("cc", 20)
  @fork "0x" <> String.duplicate("03", 32)
  @garbage_header %{"hash" => "nope", "number" => "x"}
  @budget %{request_budget: %{requests_per_second: 1_000, burst: 1_000}}

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      if method in ~w(eth_getLogs eth_getBlockByNumber eth_getBlockByHash eth_getBlockReceipts),
        do: send(opts[:observer], {:upstream, opts[:name], method})

      if method in ~w(eth_getBlockByNumber eth_getBlockByHash eth_getBlockReceipts),
        do: send(opts[:observer], {:evidence_ref, opts[:name], method, hd(request["params"])})

      case method do
        "eth_chainId" -> reply(conn, request, "0x" <> Integer.to_string(opts[:chain], 16))
        "eth_getLogs" -> reply(conn, request, logs_for(opts[:logs], request["params"]))
        "eth_getBlockByNumber" -> evidence(conn, request, opts[:evidence], :header)
        "eth_getBlockByHash" -> evidence(conn, request, opts[:evidence], :header)
        "eth_getBlockReceipts" -> evidence(conn, request, opts[:evidence], :receipts)
        _other -> reply(conn, request, opts[:head])
      end
    end

    defp logs_for({:slow, ms, logs}, params) do
      Process.sleep(ms)
      logs_for(logs, params)
    end

    defp logs_for({:switch, key, before, later}, params),
      do: logs_for(switched(key, before, later), params)

    defp logs_for({:by_address, logs}, [filter]), do: Map.fetch!(logs, filter["address"])
    defp logs_for({:by_block, logs}, [filter]), do: Map.fetch!(logs, filter["fromBlock"])
    defp logs_for(logs, _params), do: logs

    defp evidence(conn, request, {:slow, ms, block}, part) do
      Process.sleep(ms)
      evidence(conn, request, block, part)
    end

    defp evidence(conn, request, :error, _part),
      do:
        send_resp(
          conn,
          200,
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: request["id"],
            error: %{code: -32_000, message: "header not found"}
          })
        )

    defp evidence(conn, request, {:blocks, blocks}, part) do
      ref = hd(request["params"])
      {_number, block} = Enum.find(blocks, fn {n, block} -> ref in [n, hash(block)] end)
      evidence(conn, request, block, part)
    end

    defp evidence(conn, request, {:switch, key, before, later}, part),
      do: evidence(conn, request, switched(key, before, later), part)

    # Receipts padded past the size at which Lasso reads them beside the header.
    defp evidence(conn, request, {:padded, {:blocks, blocks}}, part) do
      ref = hd(request["params"])
      {_number, block} = Enum.find(blocks, fn {n, block} -> ref in [n, hash(block)] end)
      evidence(conn, request, {:padded, block}, part)
    end

    defp evidence(conn, request, {:padded, {:moved, block, other}}, :receipts) do
      block = if hd(request["params"]) == hash(block), do: block, else: other
      evidence(conn, request, {:padded, block}, :receipts)
    end

    defp evidence(conn, request, {:padded, %{"receipts" => receipts}}, :receipts),
      do: reply(conn, request, {:raw, Jason.encode!(receipts) <> String.duplicate(" ", 300_000)})

    defp evidence(conn, request, {:padded, block}, :header),
      do: evidence(conn, request, block, :header)

    # Receipts asked for by number come `ms` late; by hash, at once.
    defp evidence(conn, request, {:slow_by_number, ms, block}, :receipts) do
      if byte_size(hd(request["params"])) < 66, do: Process.sleep(ms)
      evidence(conn, request, block, :receipts)
    end

    defp evidence(conn, request, {:slow_by_number, _ms, block}, :header),
      do: evidence(conn, request, block, :header)

    # The header comes `ms` late; receipts at once.
    defp evidence(conn, request, {:slow_header, ms, block}, :header) do
      Process.sleep(ms)
      evidence(conn, request, block, :header)
    end

    defp evidence(conn, request, {:slow_header, _ms, block}, :receipts),
      do: evidence(conn, request, block, :receipts)

    # A header read by the number `number` comes `ms` late.
    defp evidence(conn, request, {:slow_at, number, ms, inner}, :header) do
      if hd(request["params"]) == number, do: Process.sleep(ms)
      evidence(conn, request, inner, :header)
    end

    defp evidence(conn, request, {:slow_at, _number, _ms, inner}, :receipts),
      do: evidence(conn, request, inner, :receipts)

    # The first `n` evidence reads get `first`, every later one `later`.
    defp evidence(conn, request, {:counted, key, n, first, later}, part) do
      seen = :persistent_term.get(key, 0)
      :persistent_term.put(key, seen + 1)
      evidence(conn, request, if(seen < n, do: first, else: later), part)
    end

    # The upstream moves to another block at the height once it has served the header.
    defp evidence(conn, request, {:moved, block, _other}, :header),
      do: evidence(conn, request, block, :header)

    defp evidence(conn, request, {:moved, block, other}, :receipts) do
      block = if hd(request["params"]) == hash(block), do: block, else: other
      evidence(conn, request, block, :receipts)
    end

    defp evidence(conn, _request, :server_error, _part), do: send_resp(conn, 500, "unavailable")
    defp evidence(conn, request, :null, _part), do: reply(conn, request, nil)

    defp evidence(conn, request, {:no_receipts, block}, :header),
      do: evidence(conn, request, block, :header)

    defp evidence(conn, request, {:no_receipts, _block}, :receipts),
      do: evidence(conn, request, :error, :receipts)

    defp evidence(conn, request, :garbage, :header),
      do: reply(conn, request, %{"hash" => "nope", "number" => "x"})

    defp evidence(conn, request, :garbage, :receipts), do: reply(conn, request, "garbage")
    defp evidence(conn, request, %{"header" => header}, :header), do: reply(conn, request, header)

    defp evidence(conn, request, %{"receipts" => receipts}, :receipts),
      do: reply(conn, request, receipts)

    # What an upstream serves before and after the test moves `key` to the chain's next state.
    defp switched(key, before, later),
      do: if(:persistent_term.get(key, false), do: later, else: before)

    defp hash({:no_receipts, block}), do: hash(block)
    defp hash({:moved, block, _other}), do: hash(block)
    defp hash(%{"header" => %{"hash" => hash}}), do: hash

    defp reply(conn, _request, :server_error), do: send_resp(conn, 500, "unavailable")

    defp reply(conn, request, {:refused, code, message}) do
      error = %{code: code, message: message}
      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], error: error}))
    end

    defp reply(conn, request, {:raw, result}) do
      id = Jason.encode!(request["id"])
      send_resp(conn, 200, ~s({"jsonrpc":"2.0","id":#{id},"result":#{result}}))
    end

    defp reply(conn, request, result),
      do:
        send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
  end

  setup do
    chain = 740_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    test = self()
    handler = "log-evidence-#{chain}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :log_evidence],
      fn _event, measurements, metadata, _ ->
        if metadata.chain_id == chain, do: send(test, {:verdict, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = put_chain("public", chain, "full")
    %{chain: chain}
  end

  test "an honest answer is served after one logs call and one evidence read pair", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a repeated read with another filter takes no evidence call", %{chain: chain} do
    logs = {:by_address, %{nil => all_logs(), @wanted => expected()}}
    add_upstreams(chain, [{"a", logs, block()}, {"b", logs, block()}])

    assert %{"result" => result} = get_logs(chain, %{})
    assert result == all_logs()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  for {label, reply, reason} <- [
        {"an omitted log", :omitted, :missing},
        {"an altered log", :altered, :altered},
        {"an extra log", :extra, :extra}
      ] do
    test "#{label} is refused and the honest provider answers", %{chain: chain} do
      add_upstreams(chain, [
        {"a", bad(unquote(reply)), block()},
        {"b", expected(), block()}
      ])

      assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
      assert result == expected()
      assert_verdict({:contradicted, unquote(reason)}, :independent)
      assert_verdict(:matched, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1
             }
    end
  end

  test "a false empty answer is refused when the provider's own header names the block", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}], number() + 2)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "logs short of the filter's trailing null positions are served returned or left out", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", [], block()}])
    topic = hd(hd(expected())["topics"])
    filter = %{"address" => @wanted, "topics" => [topic, nil, nil]}

    assert %{"result" => result} = get_logs(chain, filter)
    assert result == expected()
    assert_verdict(:matched, :independent)

    assert %{"result" => []} = get_logs(chain, filter, "/rpc/provider/b/#{chain}")
    assert_verdict(:matched, [:independent, :same_source])
  end

  test "a pinned provider's stale number hint never convicts an honest empty answer", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"x", [], invented(:absent_log)}])
    read = &get_logs(chain, %{"address" => @absent}, "/rpc/provider/#{&1}/#{chain}")

    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = read.("x")
    assert_verdict({:contradicted, :missing}, :same_source)

    assert calls() == %{
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 2,
             {"x", "eth_getBlockReceipts"} => 1
           }

    # a's header names another block than the hint x left, so the block is read again, from a
    # alone as the pin allows, which cannot settle a's own answer but leaves a fresh hint.
    assert %{"result" => []} = read.("a")
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"a", "eth_getBlockByNumber"} => 2}

    assert %{"result" => []} = read.("a")
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  test "a hint left before a reorg is read again and the answer verified", %{chain: chain} do
    key = moved_key(chain)
    old = {:switch, key, invented(:absent_log), block()}
    rows = {:switch, key, forged_rows(), []}
    add_upstreams(chain, [{"a", rows, old}, {"b", rows, old}, {"c", rows, old}])

    assert %{"result" => forged} = get_logs(chain, %{"address" => @absent})
    assert forged == forged_rows()
    assert_verdict(:matched, :independent)
    calls()

    # b supplied the old block, so the block is read again from c first.
    :persistent_term.put(key, true)
    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockByNumber"} => 1
           }
  end

  test "a hint to an invented block never lets one liar's answer through", %{chain: chain} do
    key = moved_key(chain)
    invented = invented(:empty_bloom)

    add_upstreams(chain, [
      {"a", {:switch, key, [], bad(:altered)}, {:switch, key, invented, block()}},
      {"b", {:switch, key, [], expected()}, {:switch, key, invented, block()}},
      {"c", {:switch, key, [], expected()}, {:switch, key, invented, block()}}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @wanted})
    assert_verdict(:matched, :independent)
    calls()

    # b supplied the invented block, so the real one is read again from c first.
    :persistent_term.put(key, true)
    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :altered}, :independent)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
           }
  end

  test "a liar that answers second never supplies the block its answer is judged against", %{
    chain: chain
  } do
    key = moved_key(chain)
    before = invented(:empty_bloom)
    honest = {:switch, key, before, block()}

    add_upstreams(chain, [
      {"a", {:switch, key, [], :server_error}, honest},
      {"x", {:switch, key, [], forged_rows()}, {:switch, key, before, invented(:absent_log)}},
      {"b", [], honest},
      {"c", [], honest}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)

    :persistent_term.put(key, true)
    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:unverified, :sources_disagree}, :same_source)
    assert_verdict(:matched, :independent)
  end

  test "a liar's block read again never replaces an honest answer when no header confirms it", %{
    chain: chain
  } do
    key = moved_key(chain)
    reads = moved_key({chain, :reads})
    before = invented(:empty_bloom)
    liar = invented(:moved_log)
    honest = {:counted, reads, 1, block(), {:slow, 1_500, block()}}

    add_upstreams(chain, [
      {"a", {:switch, key, [], expected()}, {:switch, key, before, honest}},
      {"x", {:switch, key, [], rows_of(liar, @wanted)}, {:switch, key, before, liar}}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, [:same_source, :independent])

    :persistent_term.put(key, true)
    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :sources_disagree}, [:same_source, :independent])
    assert_receive {:verdict, _, %{verdict: :unverified, reason: reason}}, 2_000
    assert reason in [:unconfirmed, :sources_disagree]
  end

  test "an honest answer still wins when its upstream supplied the second read", %{chain: chain} do
    key = moved_key(chain)
    before = invented(:empty_bloom)

    add_upstreams(chain, [
      {"a", {:switch, key, [], :server_error}, {:switch, key, before, :error}},
      {"x", {:switch, key, [], forged_rows()}, {:switch, key, before, invented(:absent_log)}},
      {"b", [], {:switch, key, before, block()}}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)

    :persistent_term.put(key, true)
    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:unverified, :sources_disagree}, :same_source)
    assert_verdict(:matched, :independent)
  end

  test "a hinted block that cannot be read again keeps the answer held", %{chain: chain} do
    key = moved_key(chain)
    invented = invented(:empty_bloom)

    add_upstreams(chain, [
      {"a", {:switch, key, [], bad(:altered)}, {:switch, key, invented, block()}},
      {"b", {:switch, key, [], expected()}, {:switch, key, invented, :error}},
      {"c", {:switch, key, [], expected()}, {:switch, key, invented, :error}}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @wanted})
    assert_verdict(:matched, :independent)
    calls()

    :persistent_term.put(key, true)
    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:altered)
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict({:unverified, :unconfirmed}, :same_source)
    assert_verdict({:unverified, :unconfirmed}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"c", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 2
           }
  end

  test "a liar's answer on the block it planted is held for an honest one", %{chain: chain} do
    add_upstreams(chain, [
      {"x", forged_rows(), invented(:absent_log)},
      {"a", [], block()},
      {"b", [], block()}
    ])

    read = &get_logs(chain, %{"address" => @absent}, &1)

    assert %{"result" => forged} = read.("/rpc/provider/x/#{chain}")
    assert forged == forged_rows()
    assert_verdict(:matched, :same_source)
    calls()

    # x's answer matches the block it planted, so one header from a, the first other route,
    # disputes it and x's answer is held. a's empty answer misses x's invented log and a's own
    # header names another block, so the block is read again: x has the only quick time, from the
    # pinned read, but supplied the block, so b is read first, and its header's bloom proves a's
    # answer.
    assert %{"result" => []} = read.(nil)
    assert_verdict({:unverified, :sources_disagree}, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"x", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 2,
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1
           }
  end

  test "an honest answer on its own remembered block is served when a liar disputes it", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"x", :server_error, invented(:absent_log)}])
    read = &get_logs(chain, %{"address" => @absent}, &1)

    assert %{"result" => []} = read.("/rpc/provider/a/#{chain}")
    assert_verdict(:matched, :same_source)
    calls()

    assert %{"result" => []} = read.(nil)
    assert_verdict({:unverified, :sources_disagree}, :same_source)
    assert %{{"a", "eth_getLogs"} => 1, {"x", "eth_getBlockByNumber"} => 1} = calls()
  end

  test "a remembered block with no other route to confirm it costs no read", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
    read = fn -> get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}") end

    assert %{"result" => result} = read.()
    assert result == expected()
    assert_verdict(:matched, :same_source)
    calls()

    assert %{"result" => ^result} = read.()
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  test "a row invented in a block whose bloom excludes the filter is refused", %{chain: chain} do
    invented = [Map.put(hd(expected()), "address", @absent)]
    add_upstreams(chain, [{"a", invented, block()}, {"b", [], block()}])

    assert %{"result" => []} =
             get_logs(chain, %{"address" => @absent}, "/rpc/provider/b/#{chain}")

    assert_verdict(:matched, :same_source)
    calls()

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:contradicted, :extra}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a row invented in an uncached block whose bloom excludes the filter is refused", %{
    chain: chain
  } do
    invented = [Map.put(hd(expected()), "address", @absent)]
    add_upstreams(chain, [{"a", invented, block()}, {"b", [], block()}])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:contradicted, :extra}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "one evidence source on another fork never convicts an honest empty answer", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"x", [], invented(:absent_log)},
      {"b", [], block()}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict({:contradicted, :missing}, :same_source)
    assert_verdict({:unverified, :sources_disagree}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 2,
             {"x", "eth_getBlockReceipts"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1
           }
  end

  test "a liar's logs matching its own invented block never replace an honest answer", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"b", forged_rows(), invented(:absent_log)},
      {"c", [], block()}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict(:matched, :same_source)
    assert_verdict({:unverified, :sources_disagree}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"c", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1
           }
  end

  test "two keys that agree on a wrong block never refuse an honest empty answer", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"k1", [], invented(:absent_log)},
      {"k2", [], invented(:absent_log)}
    ])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict({:contradicted, :missing}, :same_source)
    assert_verdict({:contradicted, :missing}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"k1", "eth_getLogs"} => 1,
             {"k1", "eth_getBlockByNumber"} => 2,
             {"k1", "eth_getBlockReceipts"} => 1,
             {"k2", "eth_getLogs"} => 1,
             {"k2", "eth_getBlockByNumber"} => 1
           }
  end

  test "a provider behind is held and replaced by an honest one", %{chain: chain} do
    add_upstreams(chain, [{"a", [], :null}, {"b", expected(), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :unconfirmed}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a repeated key is judged on the value clients read", %{chain: chain} do
    add_upstreams(chain, [
      {"a", with_member(expected(), ~s("data":"0x#{String.duplicate("ff", 32)}")), block()},
      {"b", expected(), block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :altered}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  for {label, logs} <- [
        {"a re-cased key", quote(do: with_member(expected(), ~s("Data":"0x")))},
        {"a malformed row",
         quote(do: List.update_at(expected(), -1, &Map.put(&1, "data", "0xz")))}
      ] do
    test "#{label} is held and an honest answer is served verified", %{chain: chain} do
      add_upstreams(chain, [{"a", unquote(logs), block()}, {"b", expected(), block()}])

      assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
      assert result == expected()
      assert_verdict({:unverified, :malformed_answer}, :independent)
      assert_verdict(:matched, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1
             }
    end
  end

  test "an answer naming another transaction gives way to one others vouch for", %{chain: chain} do
    add_upstreams(chain, [
      {"a", renamed(expected()), block()},
      {"b", expected(), block()},
      {"c", expected(), block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    assert_verdict(:matched, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"c", "eth_getLogs"} => 1
           }
  end

  test "receipts naming another transaction never replace an honest answer", %{chain: chain} do
    liar = Map.update!(block(), "receipts", &renamed/1)
    add_upstreams(chain, [{"a", expected(), block()}, {"x", renamed(expected()), liar}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 1,
             {"x", "eth_getBlockReceipts"} => 1
           }
  end

  test "an odd row never lets a liar's own block replace an honest answer", %{chain: chain} do
    odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
    forged = invented(%{"extraData" => "0x01"}, block()["receipts"])
    lies = Enum.map(expected(), &Map.put(&1, "blockHash", forged["header"]["hash"]))
    add_upstreams(chain, [{"a", odd, block()}, {"x", lies, forged}])

    assert %{"result" => ^odd} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 1,
             {"x", "eth_getBlockReceipts"} => 1
           }
  end

  test "a malformed row with no honest alternate is served unverified", %{chain: chain} do
    odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
    add_upstreams(chain, [{"a", odd, block()}, {"b", odd, block()}])

    assert %{"result" => ^odd} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :malformed_answer}, :independent)
    assert_verdict({:unverified, :malformed_answer}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a lone provider's malformed row is served unverified", %{chain: chain} do
    odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
    add_upstreams(chain, [{"a", odd, block()}])

    assert %{"result" => ^odd} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :malformed_answer}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a poll above the known head reads one header", %{chain: chain} do
    add_upstreams(chain, [{"a", [], :null}, {"b", [], :null}])
    await_head(chain, number())
    future = hex(number() + 0x200)

    assert %{"result" => []} =
             get_logs(chain, %{"fromBlock" => future, "toBlock" => future}, nil, false)

    assert_verdict({:unverified, :evidence_unavailable}, :none)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "a false empty for a block above the known head is replaced by a provider that has it", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}], number() - 1)
    await_head(chain, number() - 1)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a genuine empty answer is proven by the header's bloom without receipts", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "slow evidence leaves the answer intact, and a later read never waits on that fetch", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", bad(:omitted), block()},
      {"b", expected(), {:slow, 1_500, block()}}
    ])

    {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, %{"address" => @wanted}) end)
    assert %{"result" => result} = response
    assert result == bad(:omitted)
    assert_verdict({:unverified, :evidence_late}, [:independent, :none])
    assert elapsed_us < (Lasso.RPC.LogEvidence.wait_ms() + 750) * 1_000

    {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, %{"address" => @wanted}) end)
    assert %{"result" => result} = response
    assert result == bad(:omitted)
    assert_verdict({:unverified, :evidence_late}, [:independent, :none])
    assert elapsed_us < div(Lasso.RPC.LogEvidence.wait_ms(), 2) * 1_000

    assert calls() == %{{"a", "eth_getLogs"} => 2, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "a slow independent source is passed over once its time is known", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, {:slow, 1_500, evidence}}])

    {elapsed_us, response} = :timer.tc(fn -> get_block_logs(chain, first) end)
    assert response["result"] == first["logs"]
    assert_verdict({:unverified, :evidence_late}, :none)
    assert elapsed_us < (Lasso.RPC.LogEvidence.wait_ms() + 750) * 1_000

    # The fetch goes on after the answer: b runs out of route time, then a supplies the block.
    assert_receive {:upstream, "a", "eth_getBlockReceipts"}, 5_000

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }

    {elapsed_us, response} = :timer.tc(fn -> get_block_logs(chain, second) end)
    assert response["result"] == second["logs"]
    assert_verdict(:matched, :same_source)
    assert elapsed_us < Lasso.RPC.LogEvidence.wait_ms() * 1_000

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a slow second source is passed over for a quick third", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}

    add_upstreams(chain, [
      {"a", logs, evidence},
      {"b", logs, {:slow, 1_500, evidence}},
      {"c", logs, evidence}
    ])

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict({:unverified, :evidence_late}, :none)
    assert_receive {:upstream, "c", "eth_getBlockReceipts"}, 5_000
    calls()

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
           }
  end

  test "a quick answering source never displaces an independent one", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}])

    assert get_block_logs(chain, first, "/rpc/provider/a/#{chain}")["result"] == first["logs"]
    assert_verdict(:matched, :same_source)
    calls()

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a source whose receipts fail is not asked on the next cold block", %{chain: chain} do
    [first, second] = pair()
    evidence = {:blocks, pair_blocks()}
    refusing = {:blocks, Map.new(pair_blocks(), fn {n, block} -> {n, {:no_receipts, block}} end)}

    add_upstreams(
      chain,
      [{"a", pair_logs(), evidence}, {"b", pair_logs(), refusing}],
      pair_head()
    )

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }

    # Untimed, b would come first again; its failure puts it after the answering route.
    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a source that moves to another block between its reads still proves the first", %{
    chain: chain
  } do
    moved = {:moved, block(), other_block()}
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), moved}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a provider that serves no logs supplies independent evidence", %{chain: chain} do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block(), no_logs}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a provider the request excludes is never read for evidence", %{chain: chain} do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block(), no_logs}])
    number = block()["header"]["number"]
    filter = %{"address" => @wanted, "fromBlock" => number, "toBlock" => number}

    opts = %Lasso.RPC.RequestOptions{
      timeout_ms: 5_000,
      strategy: :priority,
      exclude_providers: ["b"]
    }

    assert {:ok, _response, _ctx} =
             Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter], opts)

    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a provider the profile does not route header reads to is never read for evidence", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block(), no_logs}])
    route(chain, %{"eth_getBlockByNumber" => %{"only" => ["a"]}})

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a block read after a route switch is credited to the route that supplied it", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), {:no_receipts, block()}}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }

    # a's own block stands once b's header names it too.
    assert %{"result" => ^result} = get_logs(chain, %{"address" => @wanted})
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "a remembered block another route's header named is not asked about again soon", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
    read = &get_logs(chain, %{"address" => @wanted}, &1)

    assert %{"result" => result} = read.("/rpc/provider/a/#{chain}")
    assert_verdict(:matched, :same_source)
    calls()

    # a answers on the block it supplied, so b's header must name it.
    assert %{"result" => ^result} = read.(nil)
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}

    assert %{"result" => ^result} = read.(nil)
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  for label <- ["answers null", "fails", "is slow"] do
    test "a second route whose header #{label} is asked once over three requests", %{
      chain: chain
    } do
      evidence =
        case unquote(label) do
          "answers null" -> :null
          "fails" -> :error
          "is slow" -> {:slow, 1_500, block()}
        end

      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), evidence}])
      read = &get_logs(chain, %{"address" => @wanted}, &1)

      assert %{"result" => result} = read.("/rpc/provider/a/#{chain}")
      assert_verdict(:matched, :same_source)
      calls()

      # b gives no header within the wait, so the match stands and the height remembers it.
      {elapsed_us, response} = :timer.tc(fn -> read.(nil) end)
      assert %{"result" => ^result} = response
      assert_verdict(:matched, :same_source)
      assert elapsed_us < (Lasso.RPC.LogEvidence.wait_ms() + 750) * 1_000
      assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}

      assert %{"result" => ^result} = read.(nil)
      assert_verdict(:matched, :same_source)
      assert calls() == %{{"a", "eth_getLogs"} => 1}
    end
  end

  test "a request left without time to hear the confirming header records nothing", %{
    chain: chain
  } do
    [first, second] = pair()
    [n1, n2] = Enum.map(pair(), & &1["header"]["number"])
    key = moved_key(chain)
    logs = {:switch, key, first["logs"], first["logs"] ++ second["logs"]}
    blocks = {:blocks, pair_blocks()}
    late = {:slow_at, n1, 100, {:slow_at, n2, Lasso.RPC.LogEvidence.wait_ms() - 30, blocks}}
    add_upstreams(chain, [{"a", logs, blocks}, {"b", logs, late}], pair_head())

    assert get_block_logs(chain, first, "/rpc/provider/a/#{chain}")["result"] == first["logs"]
    assert_verdict(:matched, :same_source)
    calls()

    # The range waits on b's late header for the second block, so the first block's confirming
    # header, 100 ms away, does not arrive within what is left of the wait.
    :persistent_term.put(key, true)
    get_logs(chain, pair_filter(), nil, false)
    calls()

    # Nothing was recorded for the first block, so the next range asks b again.
    get_logs(chain, pair_filter(), nil, false)
    assert %{{"b", "eth_getBlockByNumber"} => 1} = calls()
  end

  test "a liar's planted block is held again without another header read", %{chain: chain} do
    add_upstreams(chain, [
      {"x", forged_rows(), invented(:absent_log)},
      {"a", :server_error, block()}
    ])

    read = &get_logs(chain, %{"address" => @absent}, &1)

    assert %{"result" => forged} = read.("/rpc/provider/x/#{chain}")
    assert forged == forged_rows()
    assert_verdict(:matched, :same_source)
    calls()

    # x answers on the block it planted, a's header names another, and a cannot answer the logs,
    # so x's answer is held and served unverified; the next request takes the remembered dispute.
    assert %{"result" => ^forged} = read.(nil)
    assert_verdict({:unverified, :sources_disagree}, :same_source)

    assert calls() == %{
             {"x", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getLogs"} => 1
           }

    assert %{"result" => ^forged} = read.(nil)
    assert_verdict({:unverified, :sources_disagree}, :same_source)
    assert calls() == %{{"x", "eth_getLogs"} => 1, {"a", "eth_getLogs"} => 1}
  end

  test "evidence the first source cannot give is read from a second", %{chain: chain} do
    add_upstreams(chain, [
      {"a", {:slow, 100, bad(:omitted)}, block()},
      {"b", expected(), :error}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  for {label, evidence} <- [{"erroring", :error}, {"garbage", :garbage}] do
    test "#{label} evidence from both sources leaves the answer intact", %{chain: chain} do
      add_upstreams(chain, [
        {"a", {:slow, 100, bad(:omitted)}, unquote(evidence)},
        {"b", expected(), unquote(evidence)}
      ])

      {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, %{"address" => @wanted}) end)
      assert %{"result" => result} = response
      assert result == bad(:omitted)
      assert_verdict({:unverified, evidence_reason(unquote(evidence))}, :none)
      assert elapsed_us < (Lasso.RPC.LogEvidence.wait_ms() + 750) * 1_000

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"a", "eth_getBlockByNumber"} => 1
             }
    end
  end

  test "a budgeted answering provider is never its own second source", %{chain: chain} do
    add_upstreams(chain, [
      {"a", {:slow, 100, bad(:omitted)}, block(), @budget},
      {"b", expected(), :error}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:omitted)
    assert_verdict({:unverified, :evidence_error}, :none)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "a budgeted other provider is never read for evidence", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block(), @budget}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "with every provider budgeted the answer is served without evidence", %{chain: chain} do
    add_upstreams(chain, [
      {"a", bad(:omitted), block(), @budget},
      {"b", expected(), block(), @budget}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:omitted)
    assert_verdict({:unverified, :no_evidence_route}, :none)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  test "failing evidence reads never open the evidence route's breaker", %{chain: chain} do
    add_upstreams(chain, [{"a", [], :server_error}, {"b", [], :server_error}])

    for _read <- 1..8 do
      assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    end

    # Once both routes have failed, a fetch reads one route and no spare.
    assert calls() == %{
             {"a", "eth_getLogs"} => 8,
             {"b", "eth_getBlockByNumber"} => 8,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "evidence reads leave a half-open circuit's next attempt alone", %{chain: chain} do
    CircuitBreakerHelper.put_cooldown(50)

    add_upstreams(chain, [
      {"a", expected(), block()},
      {"b", expected(), block(), %{background_observations: false}}
    ])

    breaker = {Providers.Catalog.lookup_instance_id("public", chain, "b"), :http}
    CircuitBreakerHelper.force_open(breaker)
    CircuitBreakerHelper.assert_circuit_breaker_state(breaker, :half_open)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "an answering provider is read once its breaker has closed", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block(), %{background_observations: false}}])

    # The published snapshot still says half-open after the breaker itself has closed.
    breaker = {Providers.Catalog.lookup_instance_id("public", chain, "a"), :http}
    CircuitBreakerHelper.assert_circuit_breaker_state(breaker, :closed)
    {:ok, snapshot} = Snapshot.lookup(breaker)
    Snapshot.put(%{snapshot | state: :half_open, half_open_inflight: 0})

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "every provider omitting a log is an explicit error", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", bad(:omitted), block()}])

    response = get_logs(chain, %{"address" => @wanted})
    refute Map.has_key?(response, "result")

    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = response
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict({:contradicted, :missing}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a pinned provider with a cold cache is checked against its own evidence", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    response = get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}")
    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = response
    assert_verdict({:contradicted, :missing}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "an honest pinned provider is served", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])

    assert %{"result" => result} =
             get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}")

    assert result == expected()
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "evidence for another block is never used against the answer", %{chain: chain} do
    add_upstreams(chain, [
      {"a", {:slow, 100, bad(:omitted)}, other_block()},
      {"b", expected(), other_block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:omitted)
    assert_verdict({:unverified, :evidence_mismatch}, :none)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a node whose rows come from a block its own header does not name is refused", %{
    chain: chain
  } do
    forked = Enum.map(expected(), &Map.put(&1, "blockHash", @fork))
    add_upstreams(chain, [{"a", forked, block()}, {"b", expected(), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :different_block}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "an answer held on disagreement gives way to one another upstream's evidence matches", %{
    chain: chain
  } do
    forked = Enum.map(expected(), &Map.put(&1, "blockHash", @fork))

    add_upstreams(chain, [
      {"a", forked, invented(:empty_bloom)},
      {"b", expected(), block()},
      {"c", expected(), block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict(:matched, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"c", "eth_getLogs"} => 1
           }
  end

  test "a header that disagrees never lets a later false empty pass as matched", %{
    chain: chain
  } do
    forked = Enum.map(expected(), &Map.put(&1, "blockHash", @fork))

    add_upstreams(chain, [
      {"a", forked, invented(:empty_bloom)},
      {"b", expected(), block()},
      {"c", [], block()}
    ])

    assert %{"result" => ^forked} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict(:matched, :same_source)
    assert_verdict({:contradicted, :missing}, :independent)
    calls()

    response = get_logs(chain, %{"address" => @wanted}, "/rpc/provider/c/#{chain}")
    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = response
    assert_verdict({:contradicted, :missing}, :same_source)

    # c names the block b already supplied, so its receipts are not read again.
    assert calls() == %{{"c", "eth_getLogs"} => 1, {"c", "eth_getBlockByNumber"} => 2}
  end

  test "a block hash request is checked by hash", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    filter = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    assert %{"result" => result} = get_logs(chain, filter, nil, false)
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByHash"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a held false empty gives way to an answer with a row past the last receipt", %{
    chain: chain
  } do
    longer = bad(:past)
    add_upstreams(chain, [{"a", [], :null}, {"b", longer, block()}])

    assert %{"result" => ^longer} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :unconfirmed}, :independent)
    assert_verdict({:unverified, :beyond_receipts}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a row past the last receipt gives way to an alternate that matches the block", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", bad(:past), block()}, {"b", expected(), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :beyond_receipts}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "an alternate matching the block the answering liar supplied replaces its answer", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", bad(:past), block()}, {"b", expected(), :error}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :beyond_receipts}, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1
           }
  end

  test "a second answer with a row past the last receipt ends the search", %{chain: chain} do
    add_upstreams(chain, [
      {"a", bad(:past), block()},
      {"b", bad(:past), block()},
      {"c", expected(), block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:past)
    assert_verdict({:unverified, :beyond_receipts}, :independent)
    assert_verdict({:unverified, :beyond_receipts}, :same_source)

    # c is never asked for logs: one extra logs call, not a walk over every upstream.
    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a lone answer with a row past the last receipt is served unverified", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:past), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:past)
    assert_verdict({:unverified, :beyond_receipts}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a held answer waits on two providers that pruned the block, not on all", %{
    chain: chain
  } do
    pruned = {:refused, 4444, "pruned history unavailable"}
    others = for name <- ~w(b c d e), do: {name, pruned, block()}
    add_upstreams(chain, [{"a", bad(:past), block()} | others])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:past)
    assert_verdict({:unverified, :beyond_receipts}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"c", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a row past the last receipt is served when the alternate fails", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:past), block()}, {"b", :server_error, block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:past)
    assert_verdict({:unverified, :beyond_receipts}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a lone provider's false empty near the head is refused by its own header", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}], number() + 2)

    response = get_logs(chain, %{"address" => @wanted})
    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = response
    assert_verdict({:contradicted, :missing}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 2,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a single provider with no header near the head serves its empty answer unverified", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], :null}], number() + 2)

    assert %{"result" => []} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :evidence_unavailable}, :none)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"a", "eth_getBlockByNumber"} => 1}
  end

  test "false empties from two providers reach an honest third", %{chain: chain} do
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", expected(), block()}])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict({:contradicted, :missing}, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 1,
             {"c", "eth_getLogs"} => 1
           }
  end

  test "a false empty is caught with the block already cached", %{chain: chain} do
    a = {:by_address, %{nil => all_logs(), @wanted => []}}
    b = {:by_address, %{nil => all_logs(), @wanted => expected()}}
    add_upstreams(chain, [{"a", a, block()}, {"b", b, block()}])

    assert %{"result" => result} = get_logs(chain, %{})
    assert result == all_logs()
    assert_verdict(:matched, :independent)
    calls()

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict(:matched, :same_source)

    # One header from a convicts a's answer, the other confirms the block b supplied.
    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getLogs"} => 1
           }
  end

  test "a provider that returns only the older block of a range is refused", %{chain: chain} do
    [first, second] = pair()
    honest = first["logs"] ++ second["logs"]
    evidence = {:blocks, pair_blocks()}
    head = pair_number(second) + 2
    add_upstreams(chain, [{"a", first["logs"], evidence}, {"b", honest, evidence}], head)

    assert %{"result" => ^honest} = get_logs(chain, pair_filter(), nil, false)
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict(:matched, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 2
           }
  end

  test "receipts are read by number beside the header once a chain's receipts are large", %{
    chain: chain
  } do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:padded, {:blocks, pair_blocks()}}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}], pair_head())
    await_head(chain, pair_number(second))

    reads = %{
      {"a", "eth_getLogs"} => 1,
      {"b", "eth_getBlockByNumber"} => 1,
      {"b", "eth_getBlockReceipts"} => 1
    }

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict(:matched, :independent)
    assert calls() == reads
    assert_receive {:evidence_ref, "b", "eth_getBlockReceipts", ref}
    assert String.downcase(ref) == String.downcase(first["header"]["hash"])

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :independent)
    assert calls() == reads
    assert_receive {:evidence_ref, "b", "eth_getBlockReceipts", ref}
    assert String.to_integer(String.trim_leading(ref, "0x"), 16) == pair_number(second)
  end

  test "receipts read beside a slower header wait for it and prove the block", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:slow_header, 100, {:padded, {:blocks, pair_blocks()}}}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}], pair_head())
    await_head(chain, pair_number(second))

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict(:matched, :independent)
    assert_receive {:evidence_ref, "b", "eth_getBlockReceipts", _hash}
    calls()

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :independent)
    assert_receive {:evidence_ref, "b", "eth_getBlockReceipts", ref}
    assert String.to_integer(String.trim_leading(ref, "0x"), 16) == pair_number(second)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a block another profile verified is not read beside its header again", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:padded, {:blocks, pair_blocks()}}
    other = other_profile(chain)
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}], pair_head())
    add_upstreams(chain, [{"x", logs, evidence}, {"y", logs, evidence}], pair_head(), other)
    await_head(chain, pair_number(second))

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict(:matched, :independent)
    calls()

    path = "/rpc/profile/#{other}/priority/#{chain}"
    assert get_block_logs(chain, first, path)["result"] == first["logs"]
    assert_verdict(:matched, :independent)
    assert calls() == %{{"x", "eth_getLogs"} => 1, {"y", "eth_getBlockByNumber"} => 1}
  end

  test "a bloom that rules the filter out answers without the receipts read beside it", %{
    chain: chain
  } do
    blocks = [
      {block()["header"]["number"], block()},
      {other_block()["header"]["number"], other_block()}
    ]

    logs = {:by_address, %{@wanted => expected(), @absent => []}}
    evidence = {:slow_by_number, 1_500, {:padded, {:blocks, blocks}}}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}])
    await_head(chain, number())

    reads = %{
      {"a", "eth_getLogs"} => 1,
      {"b", "eth_getBlockByNumber"} => 1,
      {"b", "eth_getBlockReceipts"} => 1
    }

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)
    assert calls() == reads

    number = other_block()["header"]["number"]
    filter = %{"address" => @absent, "fromBlock" => number, "toBlock" => number}
    {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, filter, nil, false) end)
    assert response["result"] == []
    assert_verdict(:matched, :independent)
    assert elapsed_us < 1_000_000

    # The receipts read beside the header was sent, then stopped once the bloom ruled it out.
    assert calls() == reads
  end

  test "receipts by number for another block are read again by hash", %{chain: chain} do
    other = other_block()
    number = other["header"]["number"]
    logs = {:by_block, %{block()["header"]["number"] => all_logs(), number => other["logs"]}}
    blocks = [{block()["header"]["number"], block()}, {number, {:moved, other, block()}}]

    add_upstreams(chain, [
      {"a", logs, {:padded, {:blocks, blocks}}},
      {"b", logs, {:padded, {:blocks, blocks}}}
    ])

    await_head(chain, number())
    assert get_block_logs(chain, block())["result"] == all_logs()
    assert_verdict(:matched, :independent)
    calls()

    assert get_block_logs(chain, other)["result"] == other["logs"]
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 2
           }
  end

  test "concurrent reads of one cold block share one fetch", %{chain: chain} do
    slow = {:slow, 200, expected()}
    add_upstreams(chain, [{"a", slow, block()}, {"b", slow, {:slow, 100, block()}}])

    results =
      1..3
      |> Enum.map(fn _ -> Task.async(fn -> get_logs(chain, %{"address" => @wanted}) end) end)
      |> Task.await_many(5_000)

    assert Enum.all?(results, &(&1["result"] == expected()))
    for _ <- 1..3, do: assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 3,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "one profile's invented block never refuses another profile's honest empty answer", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"x", [], invented(:absent_log)}], nil, other)
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}])

    get_logs(chain, %{"address" => @absent}, "/rpc/profile/#{other}/priority/#{chain}")
    assert_verdict({:contradicted, :missing}, :same_source)
    calls()

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "a numbered read stays credited to the upstream that named the block for its profile", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"a", expected(), block()}])
    add_upstreams(chain, [{"x", expected(), block()}], nil, other)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :same_source)

    get_logs(chain, %{"address" => @wanted}, "/rpc/profile/#{other}/priority/#{chain}")
    assert_verdict(:matched, :same_source)
    calls()

    assert %{"result" => ^result} = get_logs(chain, %{"address" => @wanted})
    assert_verdict(:matched, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  test "one profile's invented empty bloom never proves another profile's false empty", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"x", [], invented(:empty_bloom)}], nil, other)
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}])

    get_logs(chain, %{"address" => @wanted}, "/rpc/profile/#{other}/priority/#{chain}")
    assert_verdict(:matched, :same_source)
    calls()

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a system read of logs starts no evidence", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])
    number = block()["header"]["number"]
    filter = %{"address" => @wanted, "fromBlock" => number, "toBlock" => number}

    opts = %Lasso.RPC.RequestOptions{
      profile: "public",
      strategy: :priority,
      request_origin: :system,
      timeout_ms: 5_000
    }

    assert {:ok, response, _ctx} =
             Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter], opts)

    assert {:ok, rows} = Lasso.RPC.Response.Success.decode_result(response)
    assert rows == bad(:omitted)
    refute_receive {:verdict, _measurements, _metadata}, 200
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  test "the operator setting turns the check off without a restart, over the profile", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])
    Application.put_env(:lasso, :log_evidence, false)
    on_exit(fn -> Application.delete_env(:lasso, :log_evidence) end)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == bad(:omitted)
    refute_receive {:verdict, _measurements, _metadata}, 200
    assert calls() == %{{"a", "eth_getLogs"} => 1}

    Application.delete_env(:lasso, :log_evidence)
    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
  end

  test "verify_logs off makes no evidence read and keeps nothing", %{chain: chain} do
    :ok = put_chain("public", chain, "off")
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    for _ <- 1..2 do
      response =
        get_logs(chain, %{"address" => @wanted}, "/rpc/priority/#{chain}?include_meta=body")

      assert response["result"] == bad(:omitted)

      assert response["lasso_meta"]["log_check"] == %{
               "filter_match" => "matched",
               "completeness" => "unverified",
               "log_contents" => "unverified",
               "canonicality" => "unverified",
               "verify_logs" => "off"
             }
    end

    refute_receive {:verdict, _measurements, _metadata}, 200
    assert calls() == %{{"a", "eth_getLogs"} => 2}
    assert stored(chain) == []
  end

  test "two profiles on one chain each follow their own verify_logs", %{chain: chain} do
    other = other_profile(chain, "off")
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    add_upstreams(chain, [{"x", bad(:omitted), block()}, {"y", expected(), block()}], nil, other)

    path = "/rpc/profile/#{other}/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert response["result"] == bad(:omitted)
    assert response["lasso_meta"]["log_check"]["verify_logs"] == "off"
    refute_receive {:verdict, _measurements, _metadata}, 200
    assert calls() == %{{"x", "eth_getLogs"} => 1}

    path = "/rpc/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["verify_logs"] == "full"
    assert_verdict({:contradicted, :missing}, :independent)
  end

  test "a two-block range is checked against both blocks", %{chain: chain} do
    [first, second] = pair()
    honest = first["logs"] ++ second["logs"]
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", honest, evidence}, {"b", honest, evidence}], pair_head())

    assert %{"result" => ^honest} = get_logs(chain, pair_filter(), nil, false)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 2
           }
  end

  test "a two-block answer altered in its second block is refused", %{chain: chain} do
    [first, second] = pair()
    honest = first["logs"] ++ second["logs"]
    altered = List.update_at(honest, -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))

    add_upstreams(
      chain,
      [{"a", altered, {:blocks, pair_blocks()}}, {"b", honest, {:blocks, pair_blocks()}}],
      pair_head()
    )

    assert %{"result" => ^honest} = get_logs(chain, pair_filter(), nil, false)
    assert_verdict({:contradicted, :altered}, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 2
           }
  end

  test "a claim left by a dead fetcher is taken over", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _reason}
    :ets.insert(:lasso_log_evidence, {{{chain, "public"}, :claim, {:number, number()}}, dead, 0})

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "the cache gives up its oldest blocks at the byte bound", %{chain: chain} do
    [_first, small] = pair()
    blocks = Map.put(pair_blocks(), block()["header"]["number"], block())
    logs = {:by_block, Map.new(blocks, fn {number, block} -> {number, block["logs"]} end)}

    add_upstreams(
      chain,
      [{"a", logs, {:blocks, blocks}}, {"b", logs, {:blocks, blocks}}],
      pair_head()
    )

    source = Providers.Catalog.lookup_instance_id("public", chain, "b")
    bound = cached_bytes(block(), source) + div(cached_block_bytes(small, source), 2)
    assert cached_bytes(small, source) <= bound
    Application.put_env(:lasso, :log_evidence_cache_bytes, bound)
    on_exit(fn -> Application.delete_env(:lasso, :log_evidence_cache_bytes) end)

    read = fn block ->
      number = block["header"]["number"]
      get_logs(chain, %{"fromBlock" => number, "toBlock" => number}, nil, false)
      calls()
    end

    evidence = fn ->
      %{
        {"a", "eth_getLogs"} => 1,
        {"b", "eth_getBlockByNumber"} => 1,
        {"b", "eth_getBlockReceipts"} => 1
      }
    end

    assert read.(small) == evidence.()
    assert read.(block()) == evidence.()
    assert read.(block()) == %{{"a", "eth_getLogs"} => 1}
    assert read.(small) == evidence.()
  end

  test "the cache counts the bytes it holds and keeps no slice of a larger response" do
    bound = 4_096
    Application.put_env(:lasso, :log_evidence_cache_bytes, bound)
    on_exit(fn -> Application.delete_env(:lasso, :log_evidence_cache_bytes) end)
    response = :crypto.strong_rand_bytes(64 * 1_024)
    scope = {9_999_001, "cache-bytes"}

    for n <- 1..100 do
      header = %{
        hash: binary_part(response, n * 32, 32),
        number: n,
        receipts_root: binary_part(response, n * 32 + 1, 32),
        bloom: binary_part(response, n * 256, 256)
      }

      Lasso.RPC.LogEvidence.Cache.put_header(scope, {:number, n}, header, "source")
    end

    [{:bytes, counted}] = :ets.lookup(:lasso_log_evidence_cache, :bytes)
    assert counted <= bound

    stored =
      for {_key, seq, value} when is_integer(seq) <- :ets.tab2list(:lasso_log_evidence_cache),
          do: value

    assert stored != []
    assert Enum.all?(stored, &(:binary.referenced_byte_size(&1) == byte_size(&1)))

    assert {:header, %{number: 100, bloom: bloom}, "source"} =
             Lasso.RPC.LogEvidence.Cache.get(scope, {:number, 100})

    assert :binary.referenced_byte_size(bloom) == 256
  end

  test "client metadata reports a match and whose headers it rests on", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
    hash = String.downcase(block()["header"]["hash"])

    response =
      get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}?include_meta=body")

    assert response["lasso_meta"]["log_check"] == %{
             "filter_match" => "matched",
             "completeness" => "verified",
             "log_contents" => "verified",
             "canonicality" => "unverified",
             "verify_logs" => "full",
             "evidence_basis" => "same_source",
             "checked_blocks" => [hash]
           }
  end

  test "client metadata reports independent evidence and leaves a gap unverified", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])

    path = "/rpc/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)

    assert %{"completeness" => "verified", "evidence_basis" => "independent"} =
             response["lasso_meta"]["log_check"]

    filter = %{"address" => @wanted, "fromBlock" => hex(number() - 4), "toBlock" => hex(number())}
    response = get_logs(chain, filter, path, false)
    check = response["lasso_meta"]["log_check"]
    assert %{"completeness" => "unverified", "log_contents" => "unverified"} = check
    refute Map.has_key?(check, "evidence_basis")
  end

  test "a wide range is served unchanged as unverified", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    filter = %{"address" => @wanted, "fromBlock" => hex(number() - 4), "toBlock" => hex(number())}
    assert %{"result" => result} = get_logs(chain, filter, nil, false)
    assert result == bad(:omitted)
    assert_verdict({:unverified, :span_too_wide}, :none)
    assert calls() == %{{"a", "eth_getLogs"} => 1}
  end

  defp assert_verdict(verdict, bases) do
    {tag, reason} = if verdict == :matched, do: {:matched, :none}, else: verdict

    assert_receive {:verdict, _measurements, %{verdict: ^tag, reason: ^reason, basis: basis}},
                   2_000

    assert basis in List.wrap(bases)
  end

  defp evidence_reason(:error), do: :evidence_error

  defp evidence_reason(:garbage) do
    {:unverified, reason} = Lasso.RPC.LogProof.verify_block(@garbage_header, "garbage")
    reason
  end

  # Lets in-flight evidence reads land, then counts each upstream's logs and evidence calls.
  defp stored(chain) do
    for table <- [:lasso_log_evidence, :lasso_log_evidence_cache],
        entry <- :ets.tab2list(table),
        inspect(entry) =~ Integer.to_string(chain),
        do: entry
  end

  defp calls do
    Process.sleep(150)
    drain(%{})
  end

  defp drain(acc) do
    receive do
      {:upstream, name, method} -> drain(Map.update(acc, {name, method}, 1, &(&1 + 1)))
    after
      0 -> acc
    end
  end

  defp await_head(chain, target, attempts \\ 100) do
    case ChainState.consensus_height(chain) do
      {:ok, height} when height >= target ->
        :ok

      _not_yet when attempts > 0 ->
        Process.sleep(50)
        await_head(chain, target, attempts - 1)

      other ->
        flunk("no head for chain #{chain}: #{inspect(other)}")
    end
  end

  defp put_chain(profile, chain, level) do
    ChainHelper.put_chain(profile, chain, %{
      display_name: "Log evidence",
      providers: [],
      verify_logs: level
    })
  end

  defp other_profile(chain, level \\ "full") do
    profile = "log-evidence-other-#{chain}"
    :ok = put_chain(profile, chain, level)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
      ChainHelper.remove_chain(profile, chain)
    end)

    profile
  end

  # A self-consistent block at the fixture's height that no chain produced: its header hashes
  # to the hash it claims and its receipts rebuild its receipts root.
  defp invented(:empty_bloom),
    do: invented(%{"logsBloom" => "0x" <> String.duplicate("00", 256)}, block()["receipts"])

  defp invented(:absent_log) do
    receipts = block()["receipts"]
    index = Enum.find_index(receipts, &(&1["logs"] != []))

    receipts =
      List.update_at(receipts, index, fn receipt ->
        Map.update!(receipt, "logs", fn [log | logs] -> [%{log | "address" => @absent} | logs] end)
      end)

    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)

    invented(
      %{"receiptsRoot" => hash_hex(root), "logsBloom" => "0x" <> String.duplicate("ff", 256)},
      receipts
    )
  end

  # The block with its last @wanted log moved to @absent, so its @wanted rows miss that log.
  defp invented(:moved_log) do
    receipts = block()["receipts"]

    index =
      Enum.find_index(Enum.reverse(receipts), fn receipt ->
        Enum.any?(receipt["logs"], &(String.downcase(&1["address"]) == @wanted))
      end)

    receipts =
      List.update_at(receipts, length(receipts) - 1 - index, fn receipt ->
        Map.update!(receipt, "logs", fn logs ->
          position =
            length(logs) - 1 -
              Enum.find_index(Enum.reverse(logs), &(String.downcase(&1["address"]) == @wanted))

          List.update_at(logs, position, &%{&1 | "address" => @absent})
        end)
      end)

    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)

    invented(
      %{"receiptsRoot" => hash_hex(root), "logsBloom" => "0x" <> String.duplicate("ff", 256)},
      receipts
    )
  end

  defp invented(changes, receipts) do
    header = Map.merge(block()["header"], changes)
    {:ok, encoded, _claim} = LassoCore.LogProof.header(header)
    header = Map.put(header, "hash", hash_hex(ExKeccak.hash_256(encoded)))
    {:verified, _block} = Lasso.RPC.LogProof.verify_block(header, receipts)
    %{"header" => header, "receipts" => receipts}
  end

  # The rows a provider would answer for @absent from the block `invented(:absent_log)` describes.
  defp forged_rows, do: rows_of(invented(:absent_log), @absent)

  # The rows a provider would answer for `address` from `block`.
  defp rows_of(%{"header" => header, "receipts" => receipts}, address) do
    for receipt <- receipts,
        log <- receipt["logs"],
        String.downcase(log["address"]) == address,
        do: Map.put(log, "blockHash", header["hash"])
  end

  defp hash_hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)

  defp moved_key(chain) do
    key = {__MODULE__, :moved, chain}
    on_exit(fn -> :persistent_term.erase(key) end)
    key
  end

  defp pair, do: fixture(@pair_path)["blocks"]
  defp pair_blocks, do: Map.new(pair(), &{&1["header"]["number"], &1})
  defp pair_head, do: pair_number(List.last(pair())) + 0x100

  defp pair_number(block),
    do: String.to_integer(String.trim_leading(block["header"]["number"], "0x"), 16)

  defp pair_logs, do: {:by_block, Map.new(pair_blocks(), fn {n, block} -> {n, block["logs"]} end)}

  defp get_block_logs(chain, block, path \\ nil) do
    number = block["header"]["number"]
    get_logs(chain, %{"fromBlock" => number, "toBlock" => number}, path, false)
  end

  defp pair_filter do
    [first, second] = pair()
    %{"fromBlock" => first["header"]["number"], "toBlock" => second["header"]["number"]}
  end

  # What the cache holds for one verified block read by number: its header and block, each
  # with the upstream that supplied it, and the number's hint to its hash with the upstream
  # that named it.
  defp cached_bytes(block, source) do
    {:verified, header} = Lasso.RPC.LogProof.verify_header(block["header"])

    :erlang.external_size({source, header}) + :erlang.external_size({source, header.hash}) +
      cached_block_bytes(block, source)
  end

  defp cached_block_bytes(block, source) do
    {:verified, verified} = Lasso.RPC.LogProof.verify_block(block["header"], block["receipts"])
    :erlang.external_size({source, verified})
  end

  defp block, do: fixture(@block_path)
  defp other_block, do: fixture(@other_block_path)

  defp fixture(path), do: path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()

  defp number, do: String.to_integer(String.trim_leading(block()["header"]["number"], "0x"), 16)
  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

  defp all_logs, do: block()["logs"]
  defp expected, do: Enum.filter(all_logs(), &(String.downcase(&1["address"]) == @wanted))

  defp bad(:omitted), do: Enum.drop(expected(), -1)

  defp bad(:altered),
    do: List.update_at(expected(), -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))

  defp bad(:past) do
    past = %{"transactionIndex" => hex(length(block()["receipts"])), "logIndex" => hex(10_000)}
    expected() ++ [Map.merge(List.last(expected()), past)]
  end

  defp bad(:extra) do
    last = List.last(expected())
    expected() ++ [Map.put(last, "logIndex", hex(length(all_logs()) + 5))]
  end

  # The rows as JSON with `member` written once more into the last row.
  defp with_member(rows, member) do
    [last | rest] = rows |> Enum.map(&Jason.encode!/1) |> Enum.reverse()
    encoded = Enum.reverse([String.trim_trailing(last, "}") <> "," <> member <> "}" | rest])
    {:raw, "[" <> Enum.join(encoded, ",") <> "]"}
  end

  # Rows or receipts under another transaction's hash, which the receipts root does not cover.
  defp renamed(entries),
    do: Enum.map(entries, &Map.put(&1, "transactionHash", "0x" <> String.duplicate("ab", 32)))

  defp add_upstreams(chain, upstreams, head \\ nil, profile \\ "public") do
    head = hex(head || number() + 0x100)

    for {upstream, priority} <- Enum.with_index(upstreams, 1) do
      {name, logs, evidence, config} =
        case upstream do
          {name, logs, evidence} -> {name, logs, evidence, %{}}
          {_name, _logs, _evidence, _config} = upstream -> upstream
        end

      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(
          Upstream,
          [
            chain: chain,
            name: name,
            logs: logs,
            evidence: evidence,
            head: head,
            observer: self()
          ],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 profile,
                 chain,
                 Map.merge(config, %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
                 }),
                 validate: false
               )
    end
  end

  defp route(chain, routes) do
    {:ok, config} = Lasso.Config.ConfigStore.get_chain("public", chain)

    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        Map.merge(Map.from_struct(config), %{
          providers: Enum.map(config.providers, &Map.from_struct/1),
          routes: routes
        })
      )

    Providers.Catalog.build_from_config()
  end

  defp get_logs(chain, filter, path \\ nil, range? \\ true) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    path = path || "/rpc/priority/#{chain}"
    number = block()["header"]["number"]

    filter =
      if range?,
        do: Map.merge(%{"fromBlock" => number, "toBlock" => number}, filter),
        else: filter

    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}#{path}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
