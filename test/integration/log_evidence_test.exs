defmodule Lasso.Integration.LogEvidenceTest do
  @moduledoc """
  `eth_getLogs` answers checked against a real Arbitrum block's header and receipts, served
  by local fake upstreams that count every logs and evidence call.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Providers
  alias Lasso.RPC.{AttemptProjection, ChainState}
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
  # Has logs in the pair's second block only, and the first block's bloom rules it out.
  @second_only "0x0000000071727de22e5e9d8baf0edac6f37da032"
  @fork "0x" <> String.duplicate("03", 32)
  @renamed "0x" <> String.duplicate("ab", 32)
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

    defp logs_for({:by_address, logs}, [filter]), do: Map.fetch!(logs, filter["address"])
    defp logs_for({:by_block, logs}, [filter]), do: Map.fetch!(logs, filter["fromBlock"])

    defp logs_for({:then, served, first, later}, _params) do
      first? = :counters.get(served, 1) == 0
      :counters.add(served, 1, 1)
      if first?, do: first, else: later
    end

    defp logs_for(logs, _params), do: logs

    defp evidence(conn, request, {:slow, ms, block}, part) do
      Process.sleep(ms)
      evidence(conn, request, block, part)
    end

    defp evidence(conn, request, {:slow_at, ref, ms, block}, part) do
      if hd(request["params"]) == ref, do: Process.sleep(ms)
      evidence(conn, request, block, part)
    end

    # Another answer for one block, by number or hash.
    defp evidence(conn, request, {:at, ref, there, block}, part),
      do: evidence(conn, request, if(hd(request["params"]) == ref, do: there, else: block), part)

    # The answer waits until the test opens the gate.
    defp evidence(conn, request, {:gated, gate, block}, part) do
      if :counters.get(gate, 1) == 0 do
        Process.sleep(5)
        evidence(conn, request, {:gated, gate, block}, part)
      else
        evidence(conn, request, block, part)
      end
    end

    defp evidence(conn, request, {:then, served, first, later}, part) do
      block = if :counters.get(served, 1) == 0, do: first, else: later
      :counters.add(served, 1, 1)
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

      case Enum.find(blocks, fn {n, block} -> ref in [n, hash(block)] end) do
        {_number, block} -> evidence(conn, request, block, part)
        nil -> reply(conn, request, nil)
      end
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

    defp evidence(conn, request, {:null_receipts, block}, :header),
      do: evidence(conn, request, block, :header)

    defp evidence(conn, request, {:null_receipts, _block}, :receipts),
      do: reply(conn, request, nil)

    # Under a hash, the upstream answers another block's header.
    defp evidence(conn, %{"method" => "eth_getBlockByHash"} = request, {:by_hash, other, _}, _),
      do: reply(conn, request, other["header"])

    defp evidence(conn, request, {:by_hash, _other, block}, part),
      do: evidence(conn, request, block, part)

    defp evidence(conn, request, :garbage, :header),
      do: reply(conn, request, %{"hash" => "nope", "number" => "x"})

    defp evidence(conn, request, :garbage, :receipts), do: reply(conn, request, "garbage")
    # Like a node, an upstream has no block under a hash it does not hold.
    defp evidence(
           conn,
           %{"params" => [<<"0x", _::binary-size(64)>> = ref | _]} = request,
           %{"header" => %{"hash" => hash}},
           _part
         )
         when ref != hash,
         do: reply(conn, request, nil)

    defp evidence(conn, request, %{"header" => header}, :header), do: reply(conn, request, header)

    defp evidence(conn, request, %{"receipts" => receipts}, :receipts),
      do: reply(conn, request, receipts)

    defp hash({:no_receipts, block}), do: hash(block)
    defp hash({:null_receipts, block}), do: hash(block)
    defp hash({:moved, block, _other}), do: hash(block)
    defp hash(%{"header" => %{"hash" => hash}}), do: hash
    defp hash(_failing), do: nil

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

  defmodule OtherProfileScope do
    @behaviour Lasso.Observability.MetricsScope

    @impl true
    def bound(%{profile: "log-evidence-other-" <> _, provider_id: _} = meta),
      do: %{meta | profile: "custom", provider_id: "custom"}

    def bound(meta), do: meta

    @impl true
    def export_route?(profile), do: not String.starts_with?(profile, "log-evidence-other-")
  end

  setup context do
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

    :ok = put_chain("public", chain, Map.get(context, :verify_logs, "full"))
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

  test "a repeated read with another filter reads only the block's header", %{chain: chain} do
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
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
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

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["retries"] == 1
      assert_verdict({:contradicted, unquote(reason)}, :independent)
      assert_verdict({:unverified, :own_evidence}, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1,
               {"a", "eth_getBlockByNumber"} => 1
             }
    end
  end

  # An empty answer names no block, so its provider is asked for no header, and no other provider
  # is asked for the logs.
  test "an empty answer at a block whose evidence has logs ends in the dispute error", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}], number() + 2)

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert_omitted(response)
    assert response["lasso_meta"]["retries"] == 0

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  # The chain's block has none of the wanted logs, and `a` says so. Its header call reaches a node
  # still on the abandoned block that `b` holds, whose receipts do have some. Evidence from `b`
  # leaves the conflict open; evidence from `c` agrees with `a`.
  for {others, outcome} <- [{~w(b), :error}, {~w(b c), :error}, {~w(c b), :served}] do
    test "logs of an abandoned block never replace a right empty answer whose header read is stale, then #{Enum.join(others, ", ")}",
         %{chain: chain} do
      others = %{"b" => {"b", expected(), block()}, "c" => {"c", [], without_wanted()}}
      add_upstreams(chain, [{"a", [], block()} | Enum.map(unquote(others), &others[&1])])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

      case unquote(outcome) do
        :error ->
          assert_omitted(response)

        :served ->
          assert response["result"] == []
          assert response["lasso_meta"]["selected_provider"]["id"] == "a"
          assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      end
    end
  end

  # The same answer when it is false. Nothing tells it from the right one above, so it is not
  # repaired even though every other provider has the logs, and a retry can end the same way.
  test "a false empty answer is an error, not repaired, beside two providers on its block", %{
    chain: chain
  } do
    others = for name <- ~w(b c), do: {name, expected(), block()}
    add_upstreams(chain, [{"a", [], block()} | others])

    for _retry <- 1..2, do: assert_omitted(get_logs(chain, %{"address" => @wanted}))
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
    assert_verdict({:unverified, :own_evidence}, :same_source)
  end

  test "a row invented in a block whose bloom excludes the filter is refused", %{chain: chain} do
    invented = [Map.put(hd(expected()), "address", @absent)]
    add_upstreams(chain, [{"a", invented, block()}, {"b", [], block()}])

    assert %{"result" => []} =
             get_logs(chain, %{"address" => @absent}, "/rpc/provider/b/#{chain}")

    assert_verdict({:unverified, :own_evidence}, :same_source)
    calls()

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:contradicted, :extra}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a row invented in an uncached block whose bloom excludes the filter is refused", %{
    chain: chain
  } do
    invented = [Map.put(hd(expected()), "address", @absent)]
    add_upstreams(chain, [{"a", invented, block()}, {"b", [], block()}])

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict({:contradicted, :extra}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 2,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a liar first whose invented block no one else names ends in the dispute error", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"l", forged_rows(), invented(:absent_log)},
      {"a", [], block(), no_logs},
      {"b", [], block()}
    ])

    assert unchecked(chain, %{"address" => @absent})["result"] == forged_rows()
    assert_dispute(get_logs(chain, %{"address" => @absent}))
    assert_verdict({:unverified, :sources_disagree}, :independent)
  end

  for order <- [~w(b c), ~w(b a c)] do
    test "a right empty answer beside a forked evidence source is an error, #{Enum.join(order, ", ")}",
         %{chain: chain} do
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

      forked =
        if "a" in unquote(order),
          do: {"a", [], invented(:absent_log)},
          else: {"a", [], invented(:absent_log), no_logs}

      add_upstreams(chain, [{"b", [], block()}, forked, {"c", [], block()}])

      assert_omitted(get_logs(chain, %{"address" => @absent}))
    end
  end

  test "an empty answer from an alternate with no header route leaves the dispute standing", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"x", :server_error, block()},
      {"a", forged_rows(), invented(:absent_log)},
      {"b", [], block(), no_logs},
      {"c", [], block()}
    ])

    route(chain, %{"eth_getBlockByNumber" => %{"only" => ["a", "b"]}})

    assert_dispute(get_logs(chain, %{"address" => @absent}))
    refute Map.has_key?(calls(), {"c", "eth_getBlockByNumber"})
  end

  test "rows from an alternate with no header route are judged on the other side", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"b", expected(), block()},
      {"l", expected(), invented(:empty_bloom), no_logs},
      {"c", expected(), block()}
    ])

    route(chain, %{"eth_getBlockByNumber" => %{"only" => ["l", "b"]}})

    path = "/rpc/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :sources_disagree}, :independent)
  end

  test "an empty answer from behind matching the disputed source is not served", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"a", expected(), block()},
      {"l", [], invented(:empty_bloom), no_logs},
      {"b", [], :null}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
  end

  test "an empty answer whose own header names a third block matches neither side", %{
    chain: chain
  } do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"b", [], block()},
      {"a", [], invented(:absent_log), no_logs},
      {"c", [], invented(:empty_bloom)}
    ])

    assert_dispute(get_logs(chain, %{"address" => @absent}))
  end

  test "an empty two-block answer whose headers name one block of each side is not served", %{
    chain: chain
  } do
    [first, second] = pair()
    [at_first, at_second] = Enum.map(pair(), & &1["header"]["number"])
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    forked = %{at_first => invented(:absent_log, first), at_second => fork_of(second)}

    add_upstreams(
      chain,
      [
        {"b", [], {:blocks, pair_blocks()}},
        {"a", [], {:blocks, forked}, no_logs},
        {"c", [], {:blocks, %{forked | at_second => second}}}
      ],
      pair_head()
    )

    filter = Map.put(pair_filter(), "address", @absent)
    assert_dispute(get_logs(chain, filter, nil, false))
  end

  test "a liar's logs never replace an empty answer from behind", %{chain: chain} do
    honest = {:then, :counters.new(1, []), :error, block()}

    add_upstreams(chain, [
      {"a", [], :null},
      {"b", [], honest},
      {"l", forged_rows(), invented(:absent_log)}
    ])

    assert_omitted(get_logs(chain, %{"address" => @absent}))
  end

  test "an answer another operator backs is served unverified beside a source of another block",
       %{chain: chain} do
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(chain, [
      {"b", expected(), block()},
      {"a", expected(), invented(:empty_bloom), no_logs},
      {"c", expected(), block()}
    ])

    get_logs(chain, %{"address" => @wanted}, "/rpc/provider/c/#{chain}")
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert calls()[{"c", "eth_getBlockReceipts"}] == 1

    path = "/rpc/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :sources_disagree}, :independent)

    flush_verdicts()
    get_logs(chain, %{"address" => @wanted}, "/rpc/provider/c/#{chain}")
    assert_verdict({:unverified, :own_evidence}, :same_source)
  end

  test "a two-block answer another operator backs at a forked height is served unverified", %{
    chain: chain
  } do
    [first, second] = pair()
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    forked = %{first["header"]["number"] => fork_of(first), second["header"]["number"] => second}

    add_upstreams(
      chain,
      [
        {"b", first["logs"] ++ second["logs"], {:blocks, pair_blocks()}},
        {"a", [], {:blocks, forked}, no_logs},
        {"c", first["logs"], {:blocks, pair_blocks()}}
      ],
      pair_head()
    )

    response = get_logs(chain, pair_filter(), meta_path(chain), false)
    assert response["result"] == first["logs"] ++ second["logs"]
    assert response["lasso_meta"]["selected_provider"]["id"] == "b"
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
  end

  test "an alternate naming other blocks than a liar first never replaces it", %{chain: chain} do
    [first, second] = pair()
    [n1, n2] = for b <- pair(), do: b["header"]["number"]
    forks = %{n1 => moved(first), n2 => moved(second)}
    logs = first["logs"] ++ second["logs"]

    add_upstreams(
      chain,
      [
        {"l", lies(logs, forks), {:blocks, forks}},
        {"a", logs, {:blocks, %{n1 => first, n2 => :error}}},
        {"b", logs, {:blocks, pair_blocks()}}
      ],
      pair_head()
    )

    assert_dispute(get_logs(chain, pair_filter(), nil, false))
  end

  test "an alternate that supplied the evidence never replaces a forked first answer", %{
    chain: chain
  } do
    fork = moved(block())

    add_upstreams(chain, [
      {"l", lies(expected(), %{block()["header"]["number"] => fork}), fork},
      {"a", expected(), block()},
      {"b", expected(), block()}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    assert_verdict({:unverified, :sources_disagree}, :independent)
  end

  for {label, third} <- [
        {"names another block", quote(do: moved(block(), "0x02"))},
        {"never arrives", quote(do: {:slow, 1_000, block()})}
      ] do
    test "an alternate's own match is not served when the third header #{label}", %{
      chain: chain
    } do
      fork = moved(block())

      add_upstreams(chain, [
        {"l", lies(expected(), %{block()["header"]["number"] => fork}), fork},
        {"a", expected(), block()},
        {"b", :server_error, unquote(third)}
      ])

      assert_dispute(get_logs(chain, %{"address" => @wanted}))
    end
  end

  test "an answer another operator backs is served unverified before a forked source answers", %{
    chain: chain
  } do
    fork = moved(block())
    lies = lies(expected(), %{block()["header"]["number"] => fork})

    add_upstreams(chain, [
      {"a", expected(), block()},
      {"l", lies, fork},
      {"b", expected(), block()}
    ])

    response =
      get_logs(chain, %{"address" => @wanted}, "/rpc/priority/#{chain}?include_meta=body")

    assert response["result"] == expected()
    assert response["lasso_meta"]["selected_provider"]["id"] == "a"
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    refute Map.has_key?(calls(), {"l", "eth_getLogs"})
  end

  # One provider lagging on the block a reorg abandoned holds it consistently: its header,
  # receipts and logs. Whichever provider is asked first, the caller gets the new block's logs or
  # the retryable dispute error, never the abandoned block's logs.
  for order <- [~w(l a h), ~w(l h a), ~w(a l h), ~w(a h l), ~w(h l a), ~w(h a l)] do
    test "an abandoned block is never served as settled, asking #{Enum.join(order, ", ")}", %{
      chain: chain
    } do
      fork = moved(block())
      abandoned = lies(expected(), %{block()["header"]["number"] => fork})

      providers = %{
        "l" => {"l", abandoned, fork},
        "a" => {"a", expected(), block()},
        "h" => {"h", expected(), block()}
      }

      add_upstreams(chain, Enum.map(unquote(order), &providers[&1]), number())

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

      if Map.has_key?(response, "error") do
        assert_dispute(response)
      else
        assert response["result"] == expected()
        refute response["lasso_meta"]["selected_provider"]["id"] == "l"
      end
    end
  end

  test "two providers on the same replaced block at the tip verify its logs", %{chain: chain} do
    fork = moved(block())
    lies = lies(expected(), %{block()["header"]["number"] => fork})

    # Two different operators on the same block that is later replaced is the stated limit of
    # verified, beside the abandoned-block tests above: both name the block, so its logs are
    # verified. The honest provider comes last and is never asked to name it.
    add_upstreams(
      chain,
      [{"r1", lies, fork}, {"r2", lies, fork}, {"h", expected(), block()}],
      number()
    )

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["result"] == lies
    assert response["lasso_meta"]["selected_provider"]["id"] == "r1"
    assert response["lasso_meta"]["log_check"]["completeness"] == "verified"
    refute Enum.any?(Map.keys(calls()), &match?({"h", _}, &1))
  end

  describe "a header by number naming another block than the rows" do
    # Every provider's logs, receipts and reads by hash are honest; the split providers answer
    # eth_getBlockByNumber with a side block at the rows' height. No header proves logs wrong, so
    # right logs are served whichever provider answers, as they are with the check off.
    for {lane, split} <- [{"a", ~w(b)}, {"a", ~w(b c)}, {"b", ~w(b)}, {"b", ~w(b c)}],
        {kind, address, rows} <- [{"logs", @wanted, :expected}, {"empty", @absent, :empty}] do
      test "#{kind} are served beside #{Enum.join(split, " and ")} on a side header, #{lane} answering",
           %{chain: chain} do
        rows = if unquote(rows) == :expected, do: expected(), else: []
        others = Enum.reject(~w(a b c), &(&1 == unquote(lane)))

        add_upstreams(
          chain,
          for name <- [unquote(lane) | others] do
            evidence = if name in unquote(split), do: split_block(), else: block()
            {name, rows, evidence}
          end
        )

        filter = %{"address" => unquote(address)}
        assert unchecked(chain, filter)["result"] == rows
        response = get_logs(chain, filter, meta_path(chain))
        assert response["result"] == rows
        check = response["lasso_meta"]["log_check"]

        case {unquote(rows), unquote(lane)} do
          {:empty, _lane} ->
            assert check["completeness"] == "unverified"
            assert_verdict({:unverified, :unnamed}, :independent)

          {:expected, "a"} ->
            assert check["completeness"] == "unverified"
            assert_verdict({:unverified, :sources_disagree}, :independent)

          {:expected, "b"} ->
            assert check["completeness"] == "verified"
            assert_verdict(:matched, :independent)
        end

        Process.sleep(150)
        refute Enum.any?(verdicts(), &(&1.reason == :different_block))
      end
    end

    # While the held answer's block is disputed and not disproven, an alternate naming another
    # block never replaces it, whoever backs that alternate. With the check off the first answer
    # is served either way; with it on, both orders end in the retryable error.
    for {label, first, others} <- [
          {"an honest first answer", :honest, [:abandoned, :abandoned]},
          {"an abandoned first answer", :abandoned, [:honest, :honest]}
        ] do
      test "two providers on one block never replace #{label} naming another", %{chain: chain} do
        fork = moved(block())
        abandoned = lies(expected(), %{block()["header"]["number"] => fork})
        spec = %{honest: {expected(), block()}, abandoned: {abandoned, fork}}

        upstreams =
          for {kind, name} <- Enum.zip([unquote(first) | unquote(others)], ~w(a b c)) do
            {logs, evidence} = spec[kind]
            {name, logs, evidence}
          end

        add_upstreams(chain, upstreams, number())

        first_logs = elem(spec[unquote(first)], 0)
        assert unchecked(chain, %{"address" => @wanted})["result"] == first_logs
        assert_dispute(get_logs(chain, %{"address" => @wanted}, meta_path(chain)))
      end
    end

    # A right answer ends in the retryable error only when no other operator stands behind its
    # block, by its header or its rows, whether or not that block's receipts can be read.
    for receipts <- [:read, :unread],
        {third, outcome} <- [{:none, :error}, {:header, :served}, {:rows, :served}] do
      test "a right answer beside one side header, receipts #{receipts}, backed by #{third}, is #{outcome}",
           %{chain: chain} do
        right = if unquote(receipts) == :read, do: block(), else: {:null_receipts, block()}
        side = side_of(right)

        third =
          case unquote(third) do
            :none -> []
            :header -> [{"c", :server_error, right}]
            :rows -> [{"c", expected(), side}]
          end

        add_upstreams(chain, [{"a", expected(), right}, {"b", :server_error, side}] ++ third)

        assert unchecked(chain, %{"address" => @wanted})["result"] == expected()
        response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

        case unquote(outcome) do
          :error ->
            assert_dispute(response)

          :served ->
            assert response["result"] == expected()
            assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
        end
      end
    end

    test "rows the named block's receipts contradict are refused though another operator backs it",
         %{chain: chain} do
      add_upstreams(chain, [
        {"a", bad(:altered), block()},
        {"b", :server_error, side_of(block())},
        {"c", :server_error, block()}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      refute response["result"] == bad(:altered)
      assert_verdict({:contradicted, :altered}, :independent)
    end

    # A route that answered another block's header has failed lately, so it backs nothing by
    # header; another operator's rows naming the block still do.
    for {third, outcome} <- [{:none, :error}, {:rows, :served}] do
      test "a header for another block under the named hash leaves the rows unproven, backed by #{third}",
           %{chain: chain} do
        wrong = {:by_hash, moved(block(), "0x02"), block()}
        side = {:blocks, %{block()["header"]["number"] => moved(block())}}
        third = if unquote(third) == :rows, do: [{"c", expected(), side}], else: []

        add_upstreams(chain, [{"a", expected(), wrong}, {"b", :server_error, side}] ++ third)
        response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

        case unquote(outcome) do
          :error ->
            assert_dispute(response)

          :served ->
            assert response["result"] == expected()
            assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
        end
      end
    end

    # Both side providers answer null for the right block's hash, and the right provider reads no
    # headers, so nothing reads that block's receipts.
    for first <- [:right, :side] do
      test "two providers on another block holding nothing under the right hash, #{first} first",
           %{chain: chain} do
        number = block()["header"]["number"]
        side = {:blocks, %{number => moved(block())}}
        side_rows = lies(expected(), %{number => moved(block())})
        right = [{"a", expected(), block(), no_headers()}]
        sides = [{"b", side_rows, side}, {"c", side_rows, side}]

        add_upstreams(
          chain,
          if(unquote(first) == :right, do: right ++ sides, else: sides ++ right)
        )

        response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

        case unquote(first) do
          :right -> assert_dispute(response)
          :side -> assert response["result"] == side_rows
        end
      end
    end

    for {label, rows} <- [
          {"altered", quote(do: bad(:altered))},
          {"omitting a log", quote(do: bad(:omitted))},
          {"naming an invented block",
           quote(do: lies(expected(), %{block()["header"]["number"] => invented(:empty_bloom)}))}
        ] do
      test "logs #{label} beside side headers are still caught", %{chain: chain} do
        wrong = unquote(rows)

        add_upstreams(chain, [
          {"a", wrong, block()},
          {"b", expected(), split_block()},
          {"c", expected(), split_block()}
        ])

        assert unchecked(chain, %{"address" => @wanted})["result"] == wrong
        response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

        if unquote(label) == "naming an invented block" do
          assert_dispute(response)
        else
          assert response["result"] == expected()
          refute response["lasso_meta"]["selected_provider"]["id"] == "a"
        end
      end
    end
  end

  test "rows naming a block their upstream no longer holds end in the dispute error", %{
    chain: chain
  } do
    fork = moved(block())
    number = block()["header"]["number"]

    add_upstreams(chain, [
      {"a", lies(expected(), %{number => fork}), {:then, :counters.new(1, []), fork, block()}},
      {"b", expected(), block()}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    refute_received {:verdict, _, %{provider_id: "a", verdict: :contradicted}}
  end

  test "a two-block answer another operator backs beside a source forked at both heights is served unverified",
       %{chain: chain} do
    [first, second] = pair()
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
    forked = Map.new(pair(), &{&1["header"]["number"], fork_of(&1)})

    add_upstreams(
      chain,
      [
        {"b", first["logs"] ++ second["logs"], {:blocks, pair_blocks()}},
        {"a", [], {:blocks, forked}, no_logs},
        {"c", first["logs"], {:blocks, pair_blocks()}}
      ],
      pair_head()
    )

    response = get_logs(chain, pair_filter(), meta_path(chain), false)
    assert response["result"] == first["logs"] ++ second["logs"]
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
  end

  # Receipts for one height of a two-block range cannot be read; the other height's still judge
  # the rows there.
  for unread <- [:first, :second], dispute? <- [false, true], rows <- [:altered, :right] do
    test "a two-block answer with #{rows} rows beside the #{unread} block's unread receipts, dispute #{dispute?}",
         %{chain: chain} do
      [first, second] = pair()
      {gone, kept} = if unquote(unread) == :first, do: {first, second}, else: {second, first}

      held = %{
        gone["header"]["number"] => {:null_receipts, gone},
        kept["header"]["number"] => kept
      }

      honest = first["logs"] ++ second["logs"]

      answer =
        case unquote(rows) do
          :right ->
            honest

          :altered ->
            Enum.map(honest, fn log ->
              if log == hd(kept["logs"]),
                do: Map.put(log, "data", "0x" <> String.duplicate("ff", 32)),
                else: log
            end)
        end

      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      forked = {:blocks, Map.new(pair(), &{&1["header"]["number"], moved(&1)})}

      others =
        if unquote(dispute?),
          do: [{"x", [], forked, no_logs}, {"c", [], {:blocks, held}, no_logs}],
          else: [{"b", honest, {:blocks, held}}]

      add_upstreams(chain, [{"a", answer, {:blocks, held}} | others], pair_head())
      response = get_logs(chain, pair_filter(), meta_path(chain), false)

      case unquote(rows) do
        :right ->
          assert response["result"] == honest
          assert response["lasso_meta"]["selected_provider"]["id"] == "a"
          assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"

        :altered ->
          refute response["result"] == answer
          assert_verdict({:contradicted, :altered}, :independent)
      end
    end
  end

  # The rows at the block whose receipts are in hand name another block, or leave its logs out;
  # the other block's receipts cannot be read.
  for unread <- [:first, :second],
      rows <- [:other_block, :omitted] do
    test "a two-block answer with #{rows} rows beside the #{unread} block's unread receipts",
         %{chain: chain} do
      [first, second] = pair()
      {gone, kept} = if unquote(unread) == :first, do: {first, second}, else: {second, first}

      held = %{
        gone["header"]["number"] => {:null_receipts, gone},
        kept["header"]["number"] => kept
      }

      honest = first["logs"] ++ second["logs"]

      answer =
        case unquote(rows) do
          :other_block ->
            Enum.map(honest, fn log ->
              if log in kept["logs"], do: Map.put(log, "blockHash", @fork), else: log
            end)

          :omitted ->
            honest -- kept["logs"]
        end

      add_upstreams(
        chain,
        [{"a", answer, {:blocks, held}}, {"b", honest, {:blocks, held}}],
        pair_head()
      )

      response = get_logs(chain, pair_filter(), meta_path(chain), false)

      case unquote(rows) do
        :other_block -> assert_dispute(response)
        :omitted -> assert_omitted(response)
      end
    end
  end

  test "a two-block answer with the second block's logs first is refused", %{chain: chain} do
    [first, second] = pair()
    honest = first["logs"] ++ second["logs"]
    evidence = {:blocks, pair_blocks()}

    add_upstreams(
      chain,
      [{"a", second["logs"] ++ first["logs"], evidence}, {"b", honest, evidence}],
      pair_head()
    )

    response = get_logs(chain, pair_filter(), meta_path(chain), false)
    assert response["result"] == honest
    assert response["lasso_meta"]["selected_provider"]["id"] == "b"
    assert_verdict({:contradicted, :order}, :independent)
  end

  test "rows leaving out a log at one block refuse at once, whatever the own header at the other",
       %{chain: chain} do
    [first, second] = pair()
    honest = first["logs"] ++ second["logs"]
    only_first = {:blocks, %{first["header"]["number"] => first}}

    add_upstreams(
      chain,
      [{"a", tl(first["logs"]), only_first}, {"b", honest, {:blocks, pair_blocks()}}],
      pair_head()
    )

    response = get_logs(chain, pair_filter(), meta_path(chain), false)
    assert response["result"] == honest
    assert_verdict({:contradicted, :missing}, :independent)
  end

  # The evidence holds logs at both heights, on a fork the answer's own provider is not on. Another
  # operator's header naming the answer's block changes nothing, since the answer names none.
  for backed? <- [true, false] do
    test "an empty answer beside a source of forks at both blocks is an error, not refused, backed #{backed?}",
         %{chain: chain} do
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      own = {:blocks, pair_blocks()}
      forked = Map.new(pair(), &{&1["header"]["number"], invented(:absent_log, &1)})
      backer = if unquote(backed?), do: [{"c", [], own, no_logs}], else: []

      add_upstreams(
        chain,
        [{"a", [], own}, {"b", [], {:blocks, forked}, no_logs}] ++ backer,
        pair_head()
      )

      filter = Map.put(pair_filter(), "address", @absent)
      assert_omitted(get_logs(chain, filter, meta_path(chain), false))
    end
  end

  # The answer's rows name a fork at the first block. At the second, one row names the first
  # block's hash and, under a miscased key, the second's, so it names no single block and only
  # the fork needs backing. The answer itself is never served.
  for {backing, outcome} <- [rows: :backer, header: :dispute, none: :dispute] do
    test "a fork beside a row naming no single block, the fork backed by #{backing}",
         %{chain: chain} do
      [first, second] = pair()
      {rows, forks} = forked_beside_unclear(first, second)
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      backed = lies(honest_pair(), forks)

      others =
        case unquote(backing) do
          :rows -> [{"c", backed, {:blocks, forks}}]
          :header -> [{"c", [], {:blocks, forks}, no_logs}]
          :none -> []
        end

      add_upstreams(
        chain,
        [{"a", rows, {:blocks, forks}}, {"b", [], {:blocks, pair_blocks()}, no_logs}] ++ others,
        pair_head()
      )

      response = get_logs(chain, pair_filter(), meta_path(chain), false)

      case unquote(outcome) do
        :backer ->
          assert response["result"] == backed
          assert response["lasso_meta"]["selected_provider"]["id"] == "c"
          assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"

        :dispute ->
          assert_dispute(response)
      end

      assert_verdict({:unverified, :sources_disagree}, :independent)
      refute_received {:verdict, _, %{verdict: :matched}}
    end
  end

  for alternative? <- [true, false] do
    test "a log left out of a fork beside a row naming no single block is refused, honest alternative #{alternative?}",
         %{chain: chain} do
      [first, second] = pair()
      {rows, forks} = forked_beside_unclear(first, second)
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      right = {:blocks, pair_blocks()}

      others =
        if unquote(alternative?),
          do: [{"b", honest_pair(), right}, {"c", [], right, no_logs}],
          else: [{"b", [], right, no_logs}, {"c", [], {:blocks, forks}, no_logs}]

      add_upstreams(chain, [{"a", tl(rows), {:blocks, forks}} | others], pair_head())

      response = get_logs(chain, pair_filter(), meta_path(chain), false)

      if unquote(alternative?) do
        assert response["result"] == honest_pair()
        assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      else
        refute Map.has_key?(response, "result")
        assert response["error"]["message"] == "Upstream logs contradict block evidence"
      end

      # The fork's receipts prove it, so the basis is that of whoever holds the fork.
      basis = if unquote(alternative?), do: :same_source, else: :independent
      assert_verdict({:contradicted, :missing}, basis)
    end
  end

  test "a backing read that is no longer needed leaves its request no message", %{chain: chain} do
    [_first, second] = pair()
    forks = Map.new(pair(), &{&1["header"]["number"], moved(&1)})
    right = {:blocks, pair_blocks()}

    add_upstreams(
      chain,
      [
        {"a", [], {:blocks, forks}},
        {"b", [], right},
        {"c", [], {:slow_at, second["header"]["number"], 200, right}}
      ],
      pair_head()
    )

    await_head(chain, pair_head())
    {ctx, channels} = direct(chain, pair_filter())

    ctx = %{
      ctx
      | started_at_us: System.monotonic_time(:microsecond),
        request: %{budget: %{deadline_us: 30_000_000}}
    }

    raw = Jason.encode!(%{jsonrpc: "2.0", id: 1, result: lies(honest_pair(), forks)})
    {:ok, answer} = Lasso.RPC.Response.from_bytes(raw)
    channel = Enum.find(channels, &(&1.provider_id == "a"))
    walk = %{ctx: ctx, channel: channel, rest: [], attempt: %{decision: {:ok, answer}}}

    plan = Lasso.RPC.LogEvidence.start(nil, walk)
    {finding, plan} = Lasso.RPC.LogEvidence.check(plan, walk)
    :ok = Lasso.RPC.LogEvidence.close(plan)

    # c names another block at the first height, so its read of the second isn't waited for.
    assert finding.verdict == {:unverified, :sources_disagree}
    assert calls()[{"c", "eth_getBlockByNumber"}] == 2
    refute_receive {:DOWN, _ref, :process, _pid, {:evidence, _read}}, 400
  end

  test "a source of both disputed blocks is asked once for each block the answer names", %{
    chain: chain
  } do
    forks = Map.new(pair(), &{&1["header"]["number"], moved(&1)})

    add_upstreams(
      chain,
      [
        {"a", lies(honest_pair(), forks), {:blocks, forks}, no_headers()},
        {"b", honest_pair(), {:blocks, pair_blocks()}}
      ],
      pair_head()
    )

    assert_dispute(get_logs(chain, pair_filter(), nil, false))
    assert calls()[{"b", "eth_getBlockByHash"}] == 2
  end

  # The answer's rows name a side block at the first height and it has none at the second, where
  # the evidence holds logs.
  test "an answer omitting a block inside a dispute is an error, not refused", %{chain: chain} do
    [first, second] = pair()
    side = moved(first)
    rows = named(first["logs"], side["header"]["hash"])
    own = {:blocks, %{first["header"]["number"] => side, second["header"]["number"] => second}}
    right = {:blocks, pair_blocks()}

    add_upstreams(
      chain,
      [{"a", rows, own}, {"b", honest_pair(), right}, {"c", honest_pair(), right}],
      pair_head()
    )

    assert_omitted(get_logs(chain, pair_filter(), meta_path(chain), false))
  end

  test "an answer omitting a block whose own header names a third one ends the request though its side block is backed",
       %{chain: chain} do
    [first, second] = pair()
    side = moved(first)
    rows = Enum.map(first["logs"], &Map.put(&1, "blockHash", side["header"]["hash"]))
    n1 = first["header"]["number"]
    n2 = second["header"]["number"]
    no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

    add_upstreams(
      chain,
      [
        {"a", rows, {:blocks, %{n1 => side, n2 => moved(second, "0x03")}}},
        {"b", first["logs"] ++ second["logs"], {:blocks, pair_blocks()}},
        {"c", [], {:blocks, %{n1 => side, n2 => second}}, no_logs}
      ],
      pair_head()
    )

    assert_dispute(get_logs(chain, pair_filter(), meta_path(chain), false))
    refute Map.has_key?(calls(), {"b", "eth_getLogs"})
  end

  # An answer is held with its rows naming a side block at one height. A later alternate names
  # that side block too, and at the other height it names a new block or has no rows there. It
  # settles nothing, and is not refused as wrong.
  for disputed <- [:first, :second],
      other <- [:new_block, :no_rows] do
    test "an alternate backing the #{disputed} block of a held answer, #{other} at the other, settles nothing",
         %{chain: chain} do
      {d, o, nd, no, side} = held_pair(unquote(disputed))
      side_rows = named(d["logs"], side["header"]["hash"])
      held = by_height([{nd, side_rows}, {no, o["logs"]}])

      rows =
        case unquote(other) do
          :new_block -> named(o["logs"], moved(o, "0x04")["header"]["hash"])
          :no_rows -> []
        end

      alternate = by_height([{nd, side_rows}, {no, rows}])

      add_upstreams(
        chain,
        [
          {"a", held, {:blocks, %{nd => side, no => o}}},
          {"b", honest_pair(), {:blocks, pair_blocks()}},
          {"c", alternate, {:blocks, pair_blocks()}}
        ],
        pair_head()
      )

      assert_dispute(get_logs(chain, pair_filter(), meta_path(chain), false))

      if unquote(other) == :no_rows do
        assert_receive {:verdict, _, %{provider_id: "c", reason: :omitted}}, 2_000
      end

      refute_received {:verdict, _, %{provider_id: "c", verdict: :contradicted}}
    end
  end

  # `a` is held over a side block at the first height and has no rows at the second, where the
  # receipts hold none. `b` invents logs there: they are wrong whichever block is on the chain, so
  # they end nothing, and `c` still backs `a`.
  test "an alternate with invented logs where the held answer has none leaves the rest to back it",
       %{chain: chain} do
    [first, second] = pair()
    [n, m] = for block <- [first, second], do: block["header"]["number"]
    {side, quiet} = {moved(first), quiet(second)}
    held = named(first["logs"], side["header"]["hash"])
    made_up = first["logs"] ++ named(second["logs"], quiet["header"]["hash"])
    others = {:blocks, %{n => first, m => quiet}}

    add_upstreams(
      chain,
      [
        {"a", held, {:blocks, %{n => side, m => quiet}}},
        {"b", made_up, others},
        {"c", held, others}
      ],
      pair_head()
    )

    response = get_logs(chain, pair_filter(), meta_path(chain), false)
    assert response["result"] == held
    assert response["lasso_meta"]["selected_provider"]["id"] == "c"
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_receive {:verdict, _, %{provider_id: "b", verdict: :contradicted}}, 2_000
  end

  # Whichever provider answers and whichever supplies the evidence, the caller gets the right
  # answer or the error, never the fork's logs.
  for strategy <- ["priority", "load-balanced"] do
    test "one forked provider of three can turn a right empty answer into an error, #{strategy}",
         %{chain: chain} do
      add_upstreams(chain, [
        {"a", [], block()},
        {"x", [], invented(:absent_log)},
        {"b", [], block()}
      ])

      for _request <- 1..5 do
        response = get_logs(chain, %{"address" => @absent}, "/rpc/#{unquote(strategy)}/#{chain}")
        if response["result"] != [], do: assert_dispute(response)
        Process.sleep(600)
      end
    end
  end

  test "three providers naming three blocks still end in the dispute error", %{chain: chain} do
    elsewhere = Enum.map(forged_rows(), &Map.put(&1, "blockHash", @fork))

    add_upstreams(chain, [
      {"a", [], block()},
      {"x", forged_rows(), invented(:absent_log)},
      {"b", elsewhere, invented(:empty_bloom)}
    ])

    assert_dispute(get_logs(chain, %{"address" => @absent}))
  end

  test "a liar's logs matching its own invented block never replace an honest answer", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"b", forged_rows(), invented(:absent_log)},
      {"c", [], block()}
    ])

    assert_omitted(get_logs(chain, %{"address" => @absent}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a liar answering after a failed provider is checked against a third route's header", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", :server_error, :server_error},
      {"b", forged_rows(), invented(:absent_log)},
      {"c", [], block()}
    ])

    response = get_logs(chain, %{"address" => @absent})
    refute response["result"] == forged_rows()
    assert_verdict({:unverified, :sources_disagree}, :same_source)
  end

  test "a match on a bloom that rules the filter out is cross-checked too", %{chain: chain} do
    add_upstreams(chain, [
      {"a", :server_error, :server_error},
      {"b", [], invented(:empty_bloom)},
      {"c", [], block()}
    ])

    assert_dispute(get_logs(chain, %{"address" => @absent}))
    assert_verdict({:unverified, :sources_disagree}, :same_source)
  end

  # `b`'s empty answer is held over the block `c` and `e` name. A later empty alternate names a
  # block only through its own header: naming `b`'s it backs it, and naming another it settles
  # nothing.
  for {label, own?} <- [{"names the held block", true}, {"names another block", false}] do
    test "an empty alternate whose own header #{label} is #{if own?, do: "served", else: "refused"}",
         %{chain: chain} do
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      held = invented(:empty_bloom)

      add_upstreams(chain, [
        {"a", :server_error, :server_error},
        {"b", [], held},
        {"c", [], block(), no_logs},
        {"e", [], block(), no_logs},
        {"d", [], if(unquote(own?), do: held, else: block())}
      ])

      response = get_logs(chain, %{"address" => @absent}, meta_path(chain))

      if unquote(own?) do
        assert response["result"] == []
        assert response["lasso_meta"]["selected_provider"]["id"] == "d"
        assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      else
        assert_dispute(response)
      end
    end
  end

  test "a pinned request never joins another request's fetch", %{chain: chain} do
    add_upstreams(chain, [
      {"a", [], block()},
      {"x", [], {:slow, 150, invented(:absent_log)}},
      {"b", [], block()}
    ])

    first = Task.async(fn -> get_logs(chain, %{"address" => @absent}) end)
    Process.sleep(60)

    pinned =
      get_logs(chain, %{"address" => @absent}, "/rpc/provider/b/#{chain}?include_meta=body")

    Task.await(first, 5_000)

    assert pinned["result"] == []
    assert pinned["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :own_evidence}, :same_source)
  end

  test "requests joining a fetch that reads a liar's block never verify its own answer", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"l", forged_rows(), {:slow, 150, invented(:absent_log)}},
      {"c", [], block()}
    ])

    first = Task.async(fn -> get_logs(chain, %{"address" => @absent}) end)
    Process.sleep(60)

    joined =
      1..8
      |> Enum.map(fn _ ->
        Task.async(fn ->
          get_logs(
            chain,
            %{"address" => @absent},
            "/rpc/load-balanced/#{chain}?include_meta=body"
          )
        end)
      end)
      |> Task.await_many(5_000)

    Task.await(first, 5_000)

    for response <- joined, do: refute(response["result"] == forged_rows())
  end

  test "a match on the answerer's own block stands when no other route has a header in time", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), :server_error}])

    assert %{"result" => result} =
             get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}")

    assert result == expected()
    assert_verdict({:unverified, :own_evidence}, :same_source)
  end

  test "a disagreement no other upstream settles ends in a retryable error", %{chain: chain} do
    test = self()
    handler = "log-dispute-#{chain}"
    callback = Application.fetch_env(:lasso, :outcome_callback)
    Application.put_env(:lasso, :outcome_callback, &send(test, {:outcome, &1}))

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :log_evidence, :dispute],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain,
          do: send(test, {:dispute, metadata.profile, metadata.provider_id})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)

      case callback do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    add_upstreams(chain, [{"a", [], block()}, {"b", forged_rows(), invented(:absent_log)}])

    assert_dispute(get_logs(chain, %{"address" => @absent}))
    assert_receive {:dispute, "public", "a"}, 2_000
    assert_receive {:outcome, %{method: "eth_getLogs", log_dispute: true}}, 2_000
    assert %{retriable?: true} = Lasso.RPC.LogEvidence.dispute_error(%Lasso.RPC.Channel{})
  end

  test "two keys that agree on a wrong block end in a dispute, never in refusing an honest answer",
       %{
         chain: chain
       } do
    add_upstreams(chain, [
      {"a", [], block()},
      {"k1", [], invented(:absent_log)},
      {"k2", [], invented(:absent_log)}
    ])

    assert_omitted(get_logs(chain, %{"address" => @absent}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"k1", "eth_getBlockByNumber"} => 1,
             {"k1", "eth_getBlockReceipts"} => 1
           }
  end

  test "an empty answer from a provider behind is an error once the block has logs", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], :null}, {"b", expected(), block()}])

    assert_omitted(get_logs(chain, %{"address" => @wanted}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  # A block is absent only when every route read answered without it: a spare's null after a
  # failed route leaves the rows unproven, so they are never refused for naming it.
  test "rows naming a block one route failed to read are not refused", %{chain: chain} do
    invented = lies(expected(), %{block()["header"]["number"] => invented(:empty_bloom)})

    add_upstreams(chain, [
      {"a", invented, block()},
      {"b", expected(), block()},
      {"c", expected(), :error}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    assert_verdict({:unverified, :sources_disagree}, [:independent, :same_source, :none])
    refute_received {:verdict, _, %{provider_id: "a", verdict: :contradicted}}
  end

  test "rows naming a block no upstream holds are never refused for it", %{chain: chain} do
    fork = moved(block())

    add_upstreams(chain, [
      {"a", lies(expected(), %{block()["header"]["number"] => fork}), block(), no_headers()},
      {"b", expected(), block()},
      {"h", expected(), :null}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    refute_received {:verdict, _, %{provider_id: "a", verdict: :contradicted}}
  end

  test "an empty answer from a provider the profile doesn't route headers to is an error too", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}])
    route(chain, %{"eth_getBlockByNumber" => %{"only" => ["b"]}})

    assert_omitted(get_logs(chain, %{"address" => @wanted}))
  end

  test "a block the cross-check disputed is backed by an operator other than the one that disputed it",
       %{chain: chain} do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"a2", :server_error, block(), %{host: "a.localhost"}},
      {"c", :server_error, split_block()},
      {"d", :server_error, block()}
    ])

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["result"] == expected()
    assert response["lasso_meta"]["selected_provider"]["id"] == "a"
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
  end

  test "an answering provider the profile doesn't route headers to is not asked to name its block",
       %{chain: chain} do
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}])
    route(chain, %{"eth_getBlockByNumber" => %{"only" => ["b"]}})

    response = get_logs(chain, %{"address" => @absent}, meta_path(chain))
    assert response["result"] == []
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :unnamed}, :independent)
    refute Map.has_key?(calls(), {"a", "eth_getBlockByNumber"})
  end

  test "an answering provider whose header is slow costs the wait once, not on every empty answer",
       %{chain: chain} do
    add_upstreams(chain, [{"a", [], {:slow, 2_000, block()}}, {"b", [], block()}])

    times =
      for _ <- 1..3 do
        {us, response} =
          :timer.tc(fn -> get_logs(chain, %{"address" => @absent}, meta_path(chain)) end)

        assert response["result"] == []
        assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
        div(us, 1_000)
      end

    assert [first, second, third] = times
    assert first >= 400
    assert second < 250 and third < 250, inspect(times)
  end

  describe "evidence from one operator" do
    # `b` answers from a block it invented and supplies that block's evidence; `b2` shares its
    # host, so its operator. Every other upstream is its own operator.
    setup do
      fork = moved(block())
      %{fork: fork, lies: lies(expected(), %{block()["header"]["number"] => fork})}
    end

    test "serves an answer another operator backs beside two endpoints of one operator on another block",
         context do
      %{chain: chain, fork: fork, lies: lies} = context

      add_upstreams(chain, [
        {"a", expected(), block(), no_headers()},
        {"b", lies, fork, %{host: "127.0.0.1"}},
        {"b2", lies, fork, %{host: "127.0.0.1"}},
        {"h", expected(), block()}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["selected_provider"]["id"] == "a"
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    end

    test "serves an answer another operator backs beside a source of another block", context do
      %{chain: chain, fork: fork, lies: lies} = context

      add_upstreams(chain, [
        {"a", expected(), block(), no_headers()},
        {"b", lies, fork},
        {"b2", expected(), block()},
        {"h", expected(), block()}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["selected_provider"]["id"] == "a"
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    end

    test "cross-checks a match on evidence from the answering provider's second endpoint",
         context do
      %{chain: chain, fork: fork, lies: lies} = context

      add_upstreams(chain, [
        {"b", lies, fork, %{host: "127.0.0.1"}},
        {"b2", lies, fork, %{host: "127.0.0.1"}},
        {"h", expected(), block(), %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}}
      ])

      assert_dispute(get_logs(chain, %{"address" => @wanted}, meta_path(chain)))
    end

    # `m`'s HTTP URL is its own operator's, but its WebSocket URL is on the answering host.
    test "never verifies a match on evidence from a provider whose URLs name two operators",
         %{chain: chain} do
      add_upstreams(chain, [
        {"a", expected(), block(), Map.merge(no_headers(), %{host: "127.0.0.1"})},
        {"m", expected(), block(), %{ws_host: "127.0.0.1"}}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :own_evidence}, :same_source)
    end

    test "never verifies a match answered by a provider whose URLs name two operators",
         %{chain: chain} do
      add_upstreams(chain, [
        {"a", expected(), block(), Map.merge(no_headers(), %{ws_host: "127.0.0.1"})},
        {"h", expected(), block(), %{host: "127.0.0.1"}}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :own_evidence}, :same_source)
    end

    test "verifies a match from a provider whose URLs name one operator", %{chain: chain} do
      add_upstreams(chain, [
        {"a", expected(), block(), Map.merge(no_headers(), %{ws_host: "a.localhost"})},
        {"h", expected(), block(), %{host: "127.0.0.1", ws_host: "127.0.0.1"}}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == "verified"
      assert_verdict(:matched, :independent)
    end

    test "never verifies an empty answer from an upstream behind on one operator's empty block",
         %{chain: chain} do
      add_upstreams(chain, [{"a", [], :null}, {"b", [], without_wanted()}])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == []
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :unnamed}, :independent)
    end

    test "serves an alternate that lacks rows past the last receipt unverified", %{chain: chain} do
      evidence_only = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

      no_evidence = %{
        capabilities: %{
          unsupported_methods: [
            "eth_getBlockByNumber",
            "eth_getBlockByHash",
            "eth_getBlockReceipts"
          ]
        }
      }

      add_upstreams(chain, [
        {"a", bad(:past), block()},
        {"b", expected(), block(), no_evidence},
        {"c", [], block(), evidence_only}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :beyond_receipts}, :independent)
      assert_verdict(:matched, :independent)
    end

    for {label, third} <- [
          {"alone", :none},
          {"or its second endpoint", :sibling},
          {"beside an honest third operator", :honest}
        ] do
      test "never replaces an answer whose block is slow to read with the source's own match, #{label}",
           context do
        %{chain: chain, fork: fork, lies: lies} = context
        shared = %{host: "127.0.0.1"}

        upstreams =
          case unquote(third) do
            :none -> [{"b", lies, fork}]
            :sibling -> [{"b", lies, fork, shared}, {"b2", lies, fork, shared}]
            :honest -> [{"b", lies, fork}, {"h", expected(), block()}]
          end

        add_upstreams(chain, [{"a", expected(), {:slow, 2_000, block()}} | upstreams])

        response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))

        if unquote(third) == :honest do
          assert response["result"] == expected()
          assert response["lasso_meta"]["selected_provider"]["id"] in ["a", "h"]
          assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
        else
          assert_dispute(response)
        end
      end
    end
  end

  for {label, logs} <- [
        {"a re-cased key", quote(do: with_member(expected(), ~s("Data":"0x")))},
        {"a repeated key", quote(do: repeated(:right))},
        {"a malformed row",
         quote(do: List.update_at(expected(), -1, &Map.put(&1, "data", "0xz")))}
      ] do
    test "#{label} is held and an honest answer is served verified", %{chain: chain} do
      add_upstreams(chain, [{"a", unquote(logs), block()}, {"b", expected(), block()}])

      assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
      assert result == expected()
      assert_verdict({:unverified, :malformed_answer}, :independent)
      assert_verdict({:unverified, :own_evidence}, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1,
               {"a", "eth_getBlockByNumber"} => 1
             }
    end
  end

  for {height, position} <- [{"first", 0}, {"second", 1}],
      {label, change} <- [
        {"missing", quote(do: &Map.delete(&1, "blockHash"))},
        {"null", quote(do: &Map.put(&1, "blockHash", nil))},
        {"malformed", quote(do: &Map.put(&1, "blockHash", "0xzz"))}
      ] do
    test "a #{label} block hash at a range's #{height} block is held and an honest answer is served",
         %{chain: chain} do
      evidence = {:blocks, pair_blocks()}
      number = Enum.at(pair(), unquote(position))["header"]["number"]
      change = unquote(change)

      odd = Enum.map(honest_pair(), &if(&1["blockNumber"] == number, do: change.(&1), else: &1))
      refute odd == honest_pair()
      add_upstreams(chain, [{"a", odd, evidence}, {"b", honest_pair(), evidence}], pair_head())

      response = get_logs(chain, pair_filter(), meta_path(chain), false)
      assert response["result"] == honest_pair()
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_verdict({:unverified, :malformed_answer}, :independent)
    end
  end

  for {height, position} <- [{"first", 0}, {"second", 1}] do
    test "logs whose block number does not read at a range's #{height} block are not refused as missing",
         %{chain: chain} do
      evidence = {:blocks, pair_blocks()}
      number = Enum.at(pair(), unquote(position))["header"]["number"]

      rows =
        Enum.map(
          honest_pair(),
          &if(&1["blockNumber"] == number, do: Map.put(&1, "blockNumber", nil), else: &1)
        )

      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}
      add_upstreams(chain, [{"a", rows, evidence}, {"b", [], evidence, no_logs}], pair_head())

      response = get_logs(chain, pair_filter(), meta_path(chain), false)
      assert response["result"] == rows
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :malformed_answer}, :independent)
    end
  end

  for {height, odd, late} <- [{"first", 0, 1}, {"second", 1, 0}] do
    test "an unreadable block hash at a range's #{height} block is held while the other's evidence is late",
         %{chain: chain} do
      [odd, late] =
        for i <- [unquote(odd), unquote(late)], do: Enum.at(pair(), i)["header"]["number"]

      rows =
        Enum.map(
          honest_pair(),
          &if(&1["blockNumber"] == odd, do: Map.put(&1, "blockHash", nil), else: &1)
        )

      evidence = {:blocks, pair_blocks()}

      # The late block's evidence comes after the wait and before the honest answer.
      add_upstreams(
        chain,
        [
          {"a", rows, evidence},
          {"b", {:slow, 1_000, honest_pair()}, {:slow_at, late, 800, evidence}}
        ],
        pair_head()
      )

      response = get_logs(chain, pair_filter(), meta_path(chain), false)
      assert response["result"] == honest_pair()
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_verdict({:unverified, :malformed_answer}, [:independent, :none])
    end
  end

  test "a repeated key whose last value is wrong on every upstream is refused", %{chain: chain} do
    add_upstreams(chain, [{"a", repeated(:wrong), block()}, {"b", repeated(:wrong), block()}])

    response = get_logs(chain, %{"address" => @wanted})
    assert %{"error" => %{"message" => "Upstream logs contradict block evidence"}} = response
    assert_verdict({:contradicted, :altered}, :independent)
    assert_verdict({:contradicted, :altered}, :same_source)
  end

  test "a repeated key whose last value is right on every upstream is served unverified", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", repeated(:right), block()}, {"b", repeated(:right), block()}])

    path = "/rpc/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert length(response["result"]) == length(expected())
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :malformed_answer}, :independent)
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
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"c", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1
           }
  end

  # `a`'s answer is held while `b` is asked for the logs, and served once `b` fails.
  for {label, reply} <- [
        {"refuses the call", {:refused, -32_000, "header not found"}},
        {"is down", :server_error}
      ] do
    test "a held answer served after the next provider #{label} ends as its own provider's",
         %{chain: chain} do
      test = self()
      handler = "log-evidence-terminal-#{chain}"

      :telemetry.attach(
        handler,
        [:lasso, :rpc, :request, :terminal],
        fn _event, _measurements, metadata, _ ->
          if metadata.chain_id == chain and metadata.method == "eth_getLogs",
            do: send(test, {:terminal, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      add_upstreams(chain, [
        {"a", renamed(expected()), block()},
        {"b", unquote(Macro.escape(reply)), block()}
      ])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == renamed(expected())
      assert response["lasso_meta"]["selected_provider"]["id"] == "a"
      assert_receive {:terminal, terminal}, 2_000

      assert %{provider_id: "a", result: :success, diagnostic: :request_returned} = terminal
      assert %{{"b", "eth_getLogs"} => 1} = calls()
    end
  end

  test "receipts naming another transaction never replace an honest answer", %{chain: chain} do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"x", renamed(expected()), renamed_block()}
    ])

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 1,
             {"x", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "wrong transaction hashes aren't verified on their own upstream's receipts", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"x", renamed(expected()), renamed_block()},
      {"b", expected(), block()}
    ])

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["result"] == expected()
    assert [:unverified] = for(%{provider_id: "x", verdict: verdict} <- verdicts(), do: verdict)
  end

  # `a` has no receipts yet, so the first search's block comes from `x`, which answers both
  # searches. The second finds that block cached and `a` naming it.
  test "wrong transaction hashes aren't verified when the same search is repeated", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"x", renamed(expected()), renamed_block()},
      {"a", expected(), {:null_receipts, block()}}
    ])

    for _search <- 1..2 do
      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    end

    refute Enum.any?(verdicts(), &(&1.verdict == :matched))
  end

  test "wrong transaction hashes aren't verified after a request pinned to their upstream", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"x", renamed(expected()), renamed_block()},
      {"a", expected(), block()}
    ])

    get_logs(chain, %{"address" => @wanted}, "/rpc/provider/x/#{chain}")
    flush_verdicts()

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    refute Enum.any?(verdicts(), &(&1.verdict == :matched))
  end

  test "wrong hashes in a cached block aren't held against an honest answer", %{chain: chain} do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"b", expected(), block()},
      {"x", renamed(expected()), renamed_block()}
    ])

    get_logs(chain, %{"address" => @wanted}, "/rpc/provider/x/#{chain}")
    calls()
    flush_verdicts()

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["completeness"] == "verified"
    assert_verdict(:matched, :independent)

    # The block came from the cache.
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  test "receipts that name no transaction don't verify wrong hashes", %{chain: chain} do
    unnamed =
      Map.update!(block(), "receipts", fn receipts ->
        Enum.map(receipts, &Map.put(&1, "transactionHash", nil))
      end)

    add_upstreams(chain, [{"x", renamed(expected()), renamed_block()}, {"a", expected(), unnamed}])

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    refute Enum.any?(verdicts(), &(&1.provider_id == "x" and &1.verdict == :matched))
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
  end

  test "wrong transaction hashes aren't verified on their own upstream's cached block", %{
    chain: chain
  } do
    first = {:by_address, %{nil => all_logs(), @wanted => :server_error}}
    lies = {:by_address, %{nil => renamed(all_logs()), @wanted => renamed(expected())}}
    add_upstreams(chain, [{"a", first, block()}, {"x", lies, renamed_block()}])

    assert %{"result" => _rows} = get_logs(chain, %{})
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    calls()
    flush_verdicts()

    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    assert response["result"] == renamed(expected())
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :own_evidence}, :same_source)

    # The block came from the cache.
    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"x", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  # `x`'s block stays cached with its wrong list, so an honest answer differs from it, and `x`
  # matching its own list settles nothing.
  test "an upstream's own wrong list can't make it replace a right answer", %{chain: chain} do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"x", renamed(expected()), renamed_block()}
    ])

    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    get_logs(chain, by_hash, "/rpc/provider/x/#{chain}", false)
    calls()
    flush_verdicts()

    response = get_logs(chain, by_hash, meta_path(chain), false)
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"x", "eth_getLogs"} => 1}
  end

  # A cached block stays credited to the upstream it came from, `x`.
  test "rows by hash are verified only on another operator's evidence, read or cached", %{
    chain: chain
  } do
    add_upstreams(chain, [{"x", expected(), block()}, {"b", expected(), block()}])
    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}

    fresh = %{
      {"x", "eth_getLogs"} => 1,
      {"x", "eth_getBlockByHash"} => 1,
      {"x", "eth_getBlockReceipts"} => 1
    }

    for {route, verdict, basis, completeness, calls} <- [
          {"provider/x", {:unverified, :own_evidence}, :same_source, "unverified", fresh},
          {"priority", {:unverified, :own_evidence}, :same_source, "unverified",
           %{{"x", "eth_getLogs"} => 1}},
          {"provider/b", :matched, :independent, "verified", %{{"b", "eth_getLogs"} => 1}}
        ] do
      response = get_logs(chain, by_hash, "/rpc/#{route}/#{chain}?include_meta=body", false)
      assert response["result"] == expected()

      assert %{"filter_match" => "matched", "completeness" => ^completeness} =
               response["lasso_meta"]["log_check"]

      assert_verdict(verdict, basis)
      assert calls() == calls
    end
  end

  # Known limit: nothing proves a transaction hash, so two operators can agree on a wrong one.
  for {label, by_hash?} <- [{"number", false}, {"hash", true}] do
    test "two operators' same wrong hashes replace a right answer by #{label}, unverified",
         %{chain: chain} do
      add_upstreams(chain, [
        {"a", expected(), block()},
        {"x", :server_error, renamed_block()},
        {"y", renamed(expected()), renamed_block(), %{request_budget: @budget.request_budget}}
      ])

      filter =
        if unquote(by_hash?),
          do: %{"address" => @wanted, "blockHash" => block()["header"]["hash"]},
          else: %{"address" => @wanted}

      response = get_logs(chain, filter, meta_path(chain), not unquote(by_hash?))
      assert response["result"] == renamed(expected())
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
      # Its own check matched; the reply is unverified because the upstreams disagreed.
      assert_verdict(:matched, :independent)
    end
  end

  test "a wrong list already cached still lets two operators' wrong hashes win by hash, unverified",
       %{chain: chain} do
    add_upstreams(chain, [
      {"a", expected(), block()},
      {"x", {:then, :counters.new(1, []), renamed(expected()), :server_error}, renamed_block()},
      {"y", renamed(expected()), renamed_block(), %{request_budget: @budget.request_budget}}
    ])

    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    get_logs(chain, by_hash, "/rpc/provider/x/#{chain}", false)
    calls()
    flush_verdicts()

    response = get_logs(chain, by_hash, meta_path(chain), false)
    assert response["result"] == renamed(expected())
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"x", "eth_getLogs"} => 1,
             {"y", "eth_getLogs"} => 1
           }
  end

  # `a` answers and is held, then `b` ends the request one of these ways.
  @refused {:refused, -32_000, "header not found"}
  # Both run in the request's process: once an error has arrived, and once an answer is judged.
  @missing [:lasso, :rpc, :missing_block, :missing]
  @checked [:lasso, :rpc, :log_evidence]
  @held_endings [
    {"served", quote(do: renamed(expected())), Macro.escape(@refused), :served},
    {"served after a final error", quote(do: renamed(expected())),
     Macro.escape({:refused, 3, "execution reverted"}), :served},
    {"replaced", quote(do: List.update_at(expected(), -1, &Map.put(&1, "Data", "0x"))),
     quote(do: expected()), :replaced},
    {"in dispute", quote(do: named(expected(), @fork)), Macro.escape(@refused), :dispute},
    {"left by its caller", quote(do: renamed(expected())), Macro.escape(@refused),
     {:caller_gone, @missing}},
    {"left by its caller as the next answer is checked",
     quote(do: List.update_at(expected(), -1, &Map.put(&1, "Data", "0x"))), quote(do: expected()),
     {:caller_gone, @checked}}
  ]

  for {label, held, next, ending} <- @held_endings do
    test "no response bytes stay charged for a held answer #{label}", %{chain: chain} do
      add_upstreams(chain, [{"a", unquote(held), block()}, {"b", unquote(next), block()}])
      await_no_response_bytes()

      result = end_held(chain, unquote(ending))
      Lasso.RPC.Response.Capacity.release(result, :completed)
      await_no_response_bytes()
    end

    test "each attempt's time counts once for a held answer #{label}", %{chain: chain} do
      add_upstreams(chain, [
        {"a", {:slow, 150, unquote(held)}, block()},
        {"b", {:slow, 400, unquote(next)}, block()}
      ])

      started_us = System.monotonic_time(:microsecond)
      {_tag, _value, ctx} = end_held(chain, unquote(ending))
      elapsed_ms = (System.monotonic_time(:microsecond) - started_us) / 1_000

      assert ctx.upstream_latency_ms >= 550
      assert ctx.upstream_latency_ms <= elapsed_ms
    end
  end

  # The profile goes after the last of these providers answers, before `next` is asked.
  for {label, level, providers, event, last, next, ms} <- [
        {"while an answer is held", "full", quote(do: [{"a", 150, renamed(expected())}]),
         @checked, "a", "b", 150},
        {"after a held answer's alternate fails", "full",
         quote(
           do: [{"a", 150, renamed(expected())}, {"b", 400, unquote(Macro.escape(@refused))}]
         ), @missing, "b", "c", 550},
        {"after a provider fails with the check off", "off",
         quote(do: [{"a", 150, unquote(Macro.escape(@refused))}]), @missing, "a", "b", 150}
      ] do
    test "a profile removed #{label} is refused with nothing charged and each time counted", %{
      chain: chain
    } do
      profile = other_profile(chain, unquote(level))
      asked = for {name, ms, logs} <- unquote(providers), do: {name, {:slow, ms, logs}, block()}
      add_upstreams(chain, asked ++ [{unquote(next), expected(), block()}], nil, profile)
      await_no_response_bytes()

      on_request_event(chain, unquote(event), unquote(last), fn ->
        :ok = Lasso.Config.ConfigStore.remove_profile(profile)
      end)

      started_us = System.monotonic_time(:microsecond)
      result = logs_here(Lasso.Core.Request.ExecutionScope.local(self()), chain, profile)
      elapsed_ms = (System.monotonic_time(:microsecond) - started_us) / 1_000

      assert {:error, %{category: :profile_not_found}, ctx} = result
      assert ctx.upstream_latency_ms >= unquote(ms)
      assert ctx.upstream_latency_ms <= elapsed_ms
      refute Map.has_key?(calls(), {unquote(next), "eth_getLogs"})
      await_no_response_bytes()
    end
  end

  test "wrong hashes by hash aren't verified on their own upstream's block", %{chain: chain} do
    add_upstreams(chain, [{"x", renamed(expected()), renamed_block()}])
    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}

    for _fresh_then_cached <- 1..2 do
      response = get_logs(chain, by_hash, meta_path(chain), false)
      assert response["result"] == renamed(expected())
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :own_evidence}, :same_source)
    end
  end

  for {label, order} <- [{"answered by", ["m", "b"]}, {"read from", ["b", "m"]}] do
    test "rows by hash #{label} an upstream of an unknown operator are never verified", %{
      chain: chain
    } do
      urls = %{"m" => %{ws_host: "127.0.0.1"}, "b" => %{}}
      add_upstreams(chain, for(id <- unquote(order), do: {id, expected(), block(), urls[id]}))

      by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
      response = get_logs(chain, by_hash, meta_path(chain), false)
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :own_evidence}, :same_source)
    end
  end

  test "an empty answer by hash is verified on its own upstream's evidence", %{chain: chain} do
    full = invented(%{"logsBloom" => "0x" <> String.duplicate("ff", 256)}, block()["receipts"])
    blocks = Map.new([block(), full], &{&1["header"]["hash"], &1})
    add_upstreams(chain, [{"a", [], {:blocks, blocks}}])

    # The first bloom rules the filter out; the second admits it, so the receipts are read.
    for {named, reads} <- [
          {block(), %{{"a", "eth_getBlockByHash"} => 1}},
          {full, %{{"a", "eth_getBlockByHash"} => 1, {"a", "eth_getBlockReceipts"} => 1}}
        ],
        calls <- [reads, %{}] do
      by_hash = %{"address" => @absent, "blockHash" => named["header"]["hash"]}
      response = get_logs(chain, by_hash, meta_path(chain), false)
      assert response["result"] == []

      assert %{"completeness" => "verified", "evidence_basis" => "same_source"} =
               response["lasso_meta"]["log_check"]

      assert_verdict(:matched, :same_source)
      assert calls() == Map.put(calls, {"a", "eth_getLogs"}, 1)
    end
  end

  test "a held answer by hash gives way to a match on its own upstream's evidence, unverified",
       %{chain: chain} do
    odd = List.update_at(expected(), -1, &Map.put(&1, "Data", "0x"))
    add_upstreams(chain, [{"a", odd, block()}, {"b", expected(), block()}])

    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    response = get_logs(chain, by_hash, meta_path(chain), false)
    assert response["result"] == expected()
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :malformed_answer}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByHash"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  for {label, stray, reason} <- [
        {"a stray key", quote(do: List.update_at(expected(), -1, &Map.put(&1, "Data", "0x"))),
         :malformed_answer},
        {"a row past the last receipt", quote(do: bad(:past)), :beyond_receipts}
      ] do
    test "wrong hashes without a list never replace an answer held for #{label}", %{chain: chain} do
      held = unquote(stray)
      unlisted = put_in(block(), ["header", "transactions"], nil)
      add_upstreams(chain, [{"a", held, block()}, {"x", renamed(expected()), unlisted}])

      by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
      get_logs(chain, by_hash, "/rpc/provider/x/#{chain}", false)
      calls()
      flush_verdicts()

      response = get_logs(chain, by_hash, meta_path(chain), false)
      assert response["result"] == held
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, unquote(reason)}, :independent)
      assert_verdict({:unverified, :transactions_unlisted}, :same_source)
      assert calls() == %{{"a", "eth_getLogs"} => 1, {"x", "eth_getLogs"} => 1}
    end
  end

  for {label, rows, block} <- [
        {"wrong hashes without a list", quote(do: renamed(bad(:past))),
         quote(do: put_in(block(), ["header", "transactions"], nil))},
        {"a repeated key", quote(do: repeated_before_past()), quote(do: block())}
      ] do
    test "#{label} and a row past the last receipt never replace a held answer", %{chain: chain} do
      odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
      add_upstreams(chain, [{"a", odd, block()}, {"x", unquote(rows), unquote(block)}])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == odd
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :malformed_answer}, :independent)
      assert_verdict({:unverified, :beyond_receipts}, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"x", "eth_getLogs"} => 1,
               {"x", "eth_getBlockByNumber"} => 1,
               {"x", "eth_getBlockReceipts"} => 1
             }
    end
  end

  test "a first answer with a row past the last receipt and no list is held for an alternate", %{
    chain: chain
  } do
    held = renamed(bad(:past))
    unlisted = put_in(block(), ["header", "transactions"], nil)
    add_upstreams(chain, [{"a", held, block()}, {"b", expected(), unlisted}])

    assert get_logs(chain, %{"address" => @wanted})["result"] == held
    assert_verdict({:unverified, :beyond_receipts}, :independent)
    assert_verdict({:unverified, :transactions_unlisted}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a second answer with a row past the last receipt ends the search without a list too", %{
    chain: chain
  } do
    unlisted = put_in(block(), ["header", "transactions"], nil)

    add_upstreams(chain, [
      {"a", bad(:past), block()},
      {"b", renamed(bad(:past)), unlisted},
      {"c", expected(), block()}
    ])

    assert get_logs(chain, %{"address" => @wanted})["result"] == bad(:past)
    assert_verdict({:unverified, :beyond_receipts}, :independent)
    assert_verdict({:unverified, :beyond_receipts}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "wrong hashes without a list beside a row only a bloom judges never replace a held answer",
       %{chain: chain} do
    %{rows: rows, listed: listed, unlisted: unlisted} = bloom_beside_unlisted()
    odd = List.update_at(rows_of_second(), -1, &Map.put(&1, "data", "0xz"))
    add_upstreams(chain, [{"a", odd, listed}, {"x", rows, unlisted}], pair_head())

    filter = Map.put(pair_filter(), "address", @second_only)
    assert get_logs(chain, filter, nil, false)["result"] == odd
    assert_verdict({:unverified, :malformed_answer}, :independent)
    assert_verdict({:unverified, :bloom_only}, :same_source)
    assert %{{"a", "eth_getLogs"} => 1, {"x", "eth_getLogs"} => 1} = calls()
  end

  test "a first answer with such rows is served with no more logs calls", %{chain: chain} do
    %{rows: rows, listed: listed, unlisted: unlisted} = bloom_beside_unlisted()
    add_upstreams(chain, [{"a", rows, listed}, {"x", rows_of_second(), unlisted}], pair_head())

    filter = Map.put(pair_filter(), "address", @second_only)
    assert get_logs(chain, filter, nil, false)["result"] == rows
    assert_verdict({:unverified, :bloom_only}, :independent)
    calls = calls()
    assert calls[{"a", "eth_getLogs"}] == 1
    refute Map.has_key?(calls, {"x", "eth_getLogs"})
  end

  test "a cached block keeps its list of transactions for reads by hash", %{chain: chain} do
    lies = {:by_address, %{nil => all_logs(), @wanted => renamed(expected())}}
    add_upstreams(chain, [{"a", lies, block()}, {"b", :server_error, block()}])
    by_hash = %{"blockHash" => block()["header"]["hash"]}

    assert %{"result" => _rows} = get_logs(chain, by_hash, nil, false)
    assert_verdict(:matched, :independent)

    path = meta_path(chain)
    response = get_logs(chain, Map.put(by_hash, "address", @wanted), path, false)
    assert response["result"] == renamed(expected())
    assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
    assert_verdict({:unverified, :transaction_hash_mismatch}, :independent)
  end

  for {label, list} <- [
        {"no list", quote(do: fn _hashes -> nil end)},
        {"a list of objects", quote(do: &Enum.map(&1, fn hash -> %{"hash" => hash} end))},
        {"a list that ends too soon", quote(do: &Enum.take(&1, 4))},
        {"a list longer than its receipts", quote(do: &(&1 ++ [@renamed]))}
      ] do
    test "a header with #{label} of transactions leaves the answer unverified, with no more calls",
         %{chain: chain} do
      unlisted = update_in(block(), ["header", "transactions"], unquote(list))
      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), unlisted}])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :transactions_unlisted}, :independent)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1
             }
    end
  end

  test "an odd row never lets a liar's own block replace an honest answer", %{chain: chain} do
    odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
    forged = invented(%{"extraData" => "0x01"}, block()["receipts"])
    lies = Enum.map(expected(), &Map.put(&1, "blockHash", forged["header"]["hash"]))
    add_upstreams(chain, [{"a", odd, block()}, {"x", lies, forged}])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    assert_verdict({:unverified, :sources_disagree}, :independent)
    assert_verdict({:unverified, :sources_disagree}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByHash"} => 1,
             {"a", "eth_getBlockReceipts"} => 1,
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

  test "an empty answer for a block above the known head is an error once the block has logs", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}], number() - 1)
    await_head(chain, number() - 1)

    assert_omitted(get_logs(chain, %{"address" => @wanted}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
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

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a header read cut short by the client's timeout isn't held against its provider", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], {:slow, 1_500, block()}}, {"b", [], block()}])
    short = "/rpc/priority/#{chain}?timeout_ms=500"

    # The second request asks a for its header again, so the first left no mark on it.
    for _ <- 1..2 do
      assert get_logs(chain, %{"address" => @absent}, short)["result"] == []
      assert_verdict({:unverified, :unnamed}, :independent)
      assert calls()[{"a", "eth_getBlockByNumber"}] == 1
    end

    assert system_failures(chain, "a") == 0

    # Without the client's timeout, the same read counts.
    assert get_logs(chain, %{"address" => @absent})["result"] == []
    assert calls()[{"a", "eth_getBlockByNumber"}] == 1
    assert system_failures(chain, "a") == 1
  end

  test "a header read that had its whole wait counts under a client's longer timeout", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], {:slow, 1_500, block()}}, {"b", [], block()}])
    path = "/rpc/priority/#{chain}?timeout_ms=4000"

    assert get_logs(chain, %{"address" => @absent}, path)["result"] == []
    assert calls()[{"a", "eth_getBlockByNumber"}] == 1
    assert system_failures(chain, "a") == 1

    assert get_logs(chain, %{"address" => @absent}, path)["result"] == []
    refute Map.has_key?(calls(), {"a", "eth_getBlockByNumber"})
    assert system_failures(chain, "a") == 1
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

  test "a source that ran past the wait is read after the answering one", %{chain: chain} do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, {:slow, 1_500, evidence}}])

    {elapsed_us, response} = :timer.tc(fn -> get_block_logs(chain, first) end)
    assert response["result"] == first["logs"]
    assert_verdict({:unverified, :evidence_late}, :none)
    assert elapsed_us < (Lasso.RPC.LogEvidence.wait_ms() + 750) * 1_000

    # b's reads go on after the answer until its route time runs out, 500 ms after its header.
    # Nobody waits for the block by then, so a is never read for it.
    assert_receive {:upstream, "b", "eth_getBlockReceipts"}, 5_000
    await_no_fetch()

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1
           }

    {elapsed_us, response} = :timer.tc(fn -> get_block_logs(chain, second) end)
    assert response["result"] == second["logs"]
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert elapsed_us < Lasso.RPC.LogEvidence.wait_ms() * 1_000

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a source whose evidence came after the wait is read after the answering one", %{
    chain: chain
  } do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, {:slow, 300, evidence}}])

    assert get_block_logs(chain, first)["result"] == first["logs"]
    assert_verdict({:unverified, :evidence_late}, :none)
    assert_receive {:upstream, "b", "eth_getBlockReceipts"}, 5_000
    Process.sleep(400)
    calls()

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict({:unverified, :own_evidence}, :same_source)
  end

  test "the wait ends 50 ms before the request deadline", %{chain: chain} do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), {:slow, 1_000, block()}}])

    {elapsed_us, response} =
      with_logs_timeout(300, fn ->
        :timer.tc(fn -> get_logs(chain, %{"address" => @wanted}) end)
      end)

    assert response["result"] == expected()
    assert_verdict({:unverified, :evidence_late}, :none)
    assert elapsed_us < 300_000
  end

  test "a request that joins a fetch its first request left still gets the second source", %{
    chain: chain
  } do
    gate = :counters.new(1, [])

    add_upstreams(chain, [
      {"a", expected(), block()},
      {"b", expected(), {:gated, gate, :error}},
      {"c", expected(), block()}
    ])

    with_logs_timeout(300, fn -> get_logs(chain, %{"address" => @wanted}) end)
    assert_verdict({:unverified, :evidence_late}, :none)
    assert_receive {:upstream, "a", "eth_getLogs"}

    # A request joins before it asks for logs, so b fails only once the second has joined.
    second = Task.async(fn -> get_logs(chain, %{"address" => @wanted}) end)
    assert_receive {:upstream, "a", "eth_getLogs"}, 2_000
    :counters.add(gate, 1, 1)

    assert Task.await(second)["result"] == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"b", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
           }
  end

  describe "with every fetch slot of the node taken" do
    test "an empty answer's provider is not asked to name the block until a slot is free", %{
      chain: chain
    } do
      gate = :counters.new(1, [])
      add_upstreams(chain, [{"a", [], block()}, {"b", [], {:gated, gate, block()}}])
      ask = fn -> get_logs(chain, %{"address" => @absent}, meta_path(chain)) end

      response = with_slots_taken("b", gate, ask)
      assert response["result"] == []
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :unnamed}, :independent)
      refute Map.has_key?(calls(), {"a", "eth_getBlockByNumber"})

      # The provider was not marked as failed, so the next request asks it at once.
      response = ask.()
      assert response["result"] == []
      assert response["lasso_meta"]["log_check"]["completeness"] == "verified"
      assert_verdict(:matched, :independent)
      assert calls()[{"a", "eth_getBlockByNumber"}] == 1
    end

    test "a disputed answer's backer is not asked until a slot is free", %{chain: chain} do
      gate = :counters.new(1, [])
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

      add_upstreams(chain, [
        {"b", expected(), block()},
        {"a", expected(), {:gated, gate, invented(:empty_bloom)}, no_logs},
        {"c", expected(), block(), no_logs}
      ])

      # The answer's own block is cached, so the dispute needs only the backer's header.
      get_logs(chain, %{"address" => @wanted}, "/rpc/provider/b/#{chain}")
      assert_verdict({:unverified, :own_evidence}, :same_source)
      ask = fn -> get_logs(chain, %{"address" => @wanted}, meta_path(chain)) end

      assert_dispute(with_slots_taken("a", gate, ask))
      assert_verdict({:unverified, :sources_disagree}, :independent)
      refute Map.has_key?(calls(), {"c", "eth_getBlockByNumber"})

      response = ask.()
      assert response["result"] == expected()
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert calls()[{"c", "eth_getBlockByNumber"}] == 1
    end

    test "an answer its rows show to be missing a log is still refused", %{chain: chain} do
      gate = :counters.new(1, [])

      add_upstreams(chain, [
        {"a", bad(:omitted), block()},
        {"b", expected(), {:gated, gate, block()}}
      ])

      response =
        with_slots_taken("b", gate, fn ->
          get_logs(chain, %{"address" => @wanted}, meta_path(chain))
        end)

      assert response["result"] == expected()
      assert response["lasso_meta"]["selected_provider"]["id"] == "b"
      assert_verdict({:contradicted, :missing}, :independent)
    end
  end

  test "a request whose block the header settled causes no second read of it", %{chain: chain} do
    [first, second] = pair()
    evidence = {:blocks, pair_blocks()}
    [receipts, header] = [:counters.new(1, []), :counters.new(1, [])]
    slow_second = {:at, second["header"]["number"], {:gated, header, evidence}, evidence}

    add_upstreams(
      chain,
      [
        {"a", {:by_address, %{nil => first["logs"], @absent => []}}, evidence},
        {"b", [], {:at, first["header"]["hash"], {:gated, receipts, :error}, slow_second}},
        {"c", [], evidence}
      ],
      pair_head()
    )

    # The first request needs the first block's receipts and gives up on them. The second needs
    # only that block's header, and still waits for the other block when b's receipts fail.
    with_logs_timeout(300, fn -> get_block_logs(chain, first) end)
    assert_verdict({:unverified, :evidence_late}, [:independent, :none])
    assert_receive {:upstream, "a", "eth_getLogs"}

    filter = Map.put(pair_filter(), "address", @absent)
    request = Task.async(fn -> get_logs(chain, filter, nil, false) end)
    assert_receive {:upstream, "a", "eth_getLogs"}, 2_000
    :counters.add(receipts, 1, 1)
    refute_receive {:upstream, "c", _method}, 150
    :counters.add(header, 1, 1)

    assert Task.await(request)["result"] == []
    assert_verdict(:matched, :independent)
  end

  test "a source that ran past the wait is read after a third", %{chain: chain} do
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
    assert_receive {:upstream, "b", "eth_getBlockReceipts"}, 5_000
    await_no_fetch()

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1
           }

    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
           }
  end

  test "a source that runs out of time gives way to a second while the logs are still awaited", %{
    chain: chain
  } do
    add_upstreams(chain, [
      {"a", {:slow, 2_300, expected()}, block()},
      {"b", expected(), {:slow, 4_000, block()}},
      {"c", expected(), block()}
    ])

    assert get_logs(chain, %{"address" => @wanted})["result"] == expected()
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
           }
  end

  test "an answering source that read in time never displaces an independent one", %{
    chain: chain
  } do
    [first, second] = pair()
    logs = pair_logs()
    evidence = {:blocks, pair_blocks()}
    add_upstreams(chain, [{"a", logs, evidence}, {"b", logs, evidence}])

    assert get_block_logs(chain, first, "/rpc/provider/a/#{chain}")["result"] == first["logs"]
    assert_verdict({:unverified, :own_evidence}, :same_source)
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
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }

    # b would come first again; its failure puts it after the answering route.
    assert get_block_logs(chain, second)["result"] == second["logs"]
    assert_verdict({:unverified, :own_evidence}, :same_source)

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

    assert_verdict({:unverified, :own_evidence}, :same_source)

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
    assert_verdict({:unverified, :own_evidence}, :same_source)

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
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }

    # b's failed receipts put it last, so a's header names the cached block.
    assert %{"result" => ^result} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"a", "eth_getBlockByNumber"} => 1}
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

  for {label, budget} <- [
        {"atom", Macro.escape(@budget)},
        {"string", Macro.escape(%{"request_budget" => @budget.request_budget})}
      ] do
    test "a provider with a #{label}-keyed budget is never read for evidence", %{chain: chain} do
      add_upstreams(chain, [
        {"a", expected(), block()},
        {"b", expected(), block(), unquote(budget)}
      ])

      assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
      assert result == expected()
      assert_verdict({:unverified, :own_evidence}, :same_source)

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"a", "eth_getBlockByNumber"} => 1,
               {"a", "eth_getBlockReceipts"} => 1
             }
    end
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

    # Both routes failing keeps their order, so every fetch reads both.
    assert calls() == %{
             {"a", "eth_getLogs"} => 8,
             {"b", "eth_getBlockByNumber"} => 8,
             {"a", "eth_getBlockByNumber"} => 8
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
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "a captured route whose circuit leaves closed is not read, and keeps its trial", %{
    chain: chain
  } do
    CircuitBreakerHelper.put_cooldown(50)
    add_upstreams(chain, [{"a", [], block(), %{background_observations: false}}])
    breaker = {Providers.Catalog.lookup_instance_id("public", chain, "a"), :http}
    handler = "log-evidence-open-#{chain}"
    once = :atomics.new(1, [])
    test = self()

    # Opens a's circuit as its first evidence read is about to be sent, and lets the cooldown
    # pass, so only a half-open trial could admit the read.
    :telemetry.attach(
      handler,
      [:lasso, :rpc, :log_evidence, :read],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain and :atomics.compare_exchange(once, 1, 0, 1) == :ok do
          CircuitBreakerHelper.force_open(breaker)
          Process.sleep(80)
          send(test, {:opened, metadata.profile})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    pinned = "/rpc/provider/a/#{chain}"

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent}, pinned)
    assert_receive {:opened, "public"}, 2_000
    assert calls() == %{{"a", "eth_getLogs"} => 1}

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent}, pinned)
    assert calls()[{"a", "eth_getLogs"}] == 1
    CircuitBreakerHelper.assert_circuit_breaker_state(breaker, :closed)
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
    assert_verdict({:unverified, :own_evidence}, :same_source)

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
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  # `a` left out a log, and its own receipts would show it.
  for {label, only, reserved?} <- [
        {"an evidence method's route leaves out", ["b"], false},
        {"is reserved for logs", nil, true}
      ] do
    test "a pinned provider that #{label} is asked for no evidence", %{chain: chain} do
      add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])
      logs = %{"eth_getLogs" => %{"only" => ["a"]}}

      if unquote(reserved?),
        do: reserve(chain, "a", logs),
        else: route(chain, %{"eth_getBlockByNumber" => %{"only" => unquote(only)}})

      response =
        get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}?include_meta=body")

      assert response["result"] == bad(:omitted)
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert calls() == %{{"a", "eth_getLogs"} => 1}
    end
  end

  # The routes let `a` serve no evidence, so only a block already held can check its answer.
  test "a pinned request by hash is verified on a cached block its routes would not read", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
    route(chain, %{"eth_getBlockReceipts" => %{"only" => ["b"]}})
    by_hash = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    pinned = "/rpc/provider/a/#{chain}?include_meta=body"

    for {path, completeness, reads} <- [
          {pinned, "unverified", %{}},
          {meta_path(chain), "verified",
           %{{"b", "eth_getBlockByHash"} => 1, {"b", "eth_getBlockReceipts"} => 1}},
          {pinned, "verified", %{}}
        ] do
      response = get_logs(chain, by_hash, path, false)
      assert response["result"] == expected()
      assert response["lasso_meta"]["log_check"]["completeness"] == completeness
      assert calls() == Map.put(reads, {"a", "eth_getLogs"}, 1)
    end
  end

  # Only an internal caller can let a pin fail over, so this one asks the pipeline.
  test "a pin that may fail over reads evidence only where the routes allow", %{chain: chain} do
    add_upstreams(chain, for(name <- ~w(a b c), do: {name, expected(), block()}))
    route(chain, %{"eth_getBlockReceipts" => %{"only" => ["c"]}})

    filter = %{"address" => @wanted, "fromBlock" => hex(number()), "toBlock" => hex(number())}

    assert {:ok, _response, _ctx} =
             Lasso.RPC.RequestPipeline.execute_via_channels(
               chain,
               "eth_getLogs",
               [filter],
               %Lasso.RPC.RequestOptions{
                 profile: "public",
                 provider_override: "a",
                 failover_on_override: true,
                 strategy: :priority,
                 timeout_ms: 30_000
               }
             )

    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"c", "eth_getBlockByNumber"} => 1,
             {"c", "eth_getBlockReceipts"} => 1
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

  test "a node whose rows come from a block no one serves ends in the dispute error", %{
    chain: chain
  } do
    forked = Enum.map(expected(), &Map.put(&1, "blockHash", @fork))
    add_upstreams(chain, [{"a", forked, block()}, {"b", expected(), block()}])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    refute_received {:verdict, _, %{provider_id: "a", verdict: :contradicted}}

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByHash"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockByHash"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "an answer held on disagreement never gives way to one naming another block", %{
    chain: chain
  } do
    invented = invented(:empty_bloom)
    forked = lies(expected(), %{block()["header"]["number"] => invented})

    add_upstreams(chain, [
      {"a", forked, invented},
      {"b", expected(), block()},
      {"c", expected(), block()}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    assert_verdict({:unverified, :sources_disagree}, :independent)
  end

  test "a header that disagrees never lets a later false empty pass as matched", %{
    chain: chain
  } do
    invented = invented(:empty_bloom)
    forked = lies(expected(), %{block()["header"]["number"] => invented})

    add_upstreams(chain, [
      {"a", forked, invented},
      {"b", expected(), block()},
      {"c", [], block()}
    ])

    assert_dispute(get_logs(chain, %{"address" => @wanted}))
    assert_verdict({:unverified, :sources_disagree}, :independent)
    calls()

    response = get_logs(chain, %{"address" => @wanted}, "/rpc/provider/c/#{chain}")
    assert_omitted(response, :same_source)

    # c names the block b already supplied, so its receipts are not read again.
    assert calls() == %{{"c", "eth_getLogs"} => 1, {"c", "eth_getBlockByNumber"} => 1}
  end

  test "a block hash request is checked by hash", %{chain: chain} do
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    filter = %{"address" => @wanted, "blockHash" => block()["header"]["hash"]}
    assert %{"result" => result} = get_logs(chain, filter, nil, false)
    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByHash"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
           }
  end

  test "a cached header settles only the filters its bloom rules out", %{chain: chain} do
    hash = block()["header"]["hash"]
    false_empty = {:by_address, %{@absent => [], @wanted => []}}
    honest = {:by_address, %{@absent => [], @wanted => expected()}}
    add_upstreams(chain, [{"a", false_empty, block()}, {"b", honest, block()}])

    for _ <- 1..2 do
      assert %{"result" => []} =
               get_logs(chain, %{"address" => @absent, "blockHash" => hash}, nil, false)

      assert_verdict(:matched, :independent)
    end

    assert calls() == %{{"a", "eth_getLogs"} => 2, {"b", "eth_getBlockByHash"} => 1}

    assert %{"result" => result} =
             get_logs(chain, %{"address" => @wanted, "blockHash" => hash}, nil, false)

    assert result == expected()
    assert_verdict({:contradicted, :missing}, :independent)
  end

  test "a held malformed answer gives way to an answer with a row past the last receipt", %{
    chain: chain
  } do
    odd = List.update_at(expected(), -1, &Map.put(&1, "data", "0xz"))
    longer = bad(:past)
    add_upstreams(chain, [{"a", odd, block()}, {"b", longer, block()}])

    assert %{"result" => ^longer} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :malformed_answer}, :independent)
    assert_verdict({:unverified, :beyond_receipts}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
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
    assert_verdict({:unverified, :own_evidence}, :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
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

  test "a lone provider's empty answer that its own receipts contradict is an error", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}], number() + 2)

    assert_omitted(get_logs(chain, %{"address" => @wanted}), :same_source)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"a", "eth_getBlockByNumber"} => 1,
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

  test "an honest third provider is not asked after an empty answer its evidence contradicts", %{
    chain: chain
  } do
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", expected(), block()}])

    assert_omitted(get_logs(chain, %{"address" => @wanted}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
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

    assert_omitted(get_logs(chain, %{"address" => @wanted}))

    # b's header names the cached block.
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
  end

  # The rows prove the block they name, and say nothing about the other one.
  for {label, kept} <- [{"older", 0}, {"newer", 1}] do
    test "an answer with only the #{label} block of a range is an error", %{chain: chain} do
      evidence = {:blocks, pair_blocks()}
      rows = Enum.at(pair(), unquote(kept))["logs"]
      head = pair_number(List.last(pair())) + 2
      add_upstreams(chain, [{"a", rows, evidence}, {"b", honest_pair(), evidence}], head)

      assert_omitted(get_logs(chain, pair_filter(), nil, false))

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 2,
               {"b", "eth_getBlockReceipts"} => 2
             }
    end
  end

  # The answer is held for a row that does not read, and has none at the height whose evidence is
  # late. That evidence could come later and show logs there, so no alternate replaces it.
  for {height, odd} <- [{"first", 0}, {"second", 1}] do
    test "an answer held at a range's #{height} block, silent where evidence is late, tries no alternate",
         %{chain: chain} do
      odd = Enum.at(pair(), unquote(odd))
      late = Enum.at(pair(), 1 - unquote(odd))["header"]["number"]
      rows = Enum.map(odd["logs"], &Map.put(&1, "blockHash", nil))
      evidence = {:blocks, pair_blocks()}

      add_upstreams(
        chain,
        [{"a", rows, evidence}, {"b", honest_pair(), {:slow_at, late, 800, evidence}}],
        pair_head()
      )

      response = get_logs(chain, pair_filter(), meta_path(chain), false)
      assert response["result"] == rows
      assert response["lasso_meta"]["log_check"]["completeness"] == "unverified"
      assert_verdict({:unverified, :malformed_answer}, [:independent, :none])
      refute Map.has_key?(calls(), {"b", "eth_getLogs"})
    end
  end

  # `a` is held for a row that does not read, and rightly has none at the second height. Its header
  # call reaches a node still on the abandoned block there, whose logs `b` returns, so `a`'s own
  # header would back them against its answer.
  for {label, others, outcome} <- [
        {"alone", ~w(b), :error},
        {"before a right answer", ~w(b c), :error},
        {"after a right answer", ~w(c b), :served}
      ] do
    test "logs of an abandoned block never replace an answer held at a range's other height, #{label}",
         %{chain: chain} do
      [first, second] = pair()
      [n, m] = for block <- [first, second], do: block["header"]["number"]
      quiet = {:blocks, %{n => first, m => quiet(second)}}
      odd = List.update_at(first["logs"], -1, &Map.put(&1, "data", "0xz"))

      upstreams = %{
        "b" => {"b", honest_pair(), quiet},
        "c" => {"c", first["logs"], quiet}
      }

      add_upstreams(
        chain,
        [{"a", odd, {:blocks, pair_blocks()}} | Enum.map(unquote(others), &upstreams[&1])],
        pair_head()
      )

      response = get_logs(chain, pair_filter(), meta_path(chain), false)
      assert_verdict({:unverified, :malformed_answer}, :independent)
      assert response["lasso_meta"]["retries"] == 1

      case unquote(outcome) do
        :served ->
          assert response["result"] == first["logs"]

        :error ->
          assert_dispute(response)
          assert calls()[{"b", "eth_getLogs"}] == 1
      end
    end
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

  test "concurrent requests pinned to one provider share one fetch", %{chain: chain} do
    slow = {:slow, 200, expected()}
    add_upstreams(chain, [{"a", slow, {:slow, 100, block()}}, {"b", slow, block()}])

    results =
      1..3
      |> Enum.map(fn _ ->
        Task.async(fn -> get_logs(chain, %{"address" => @wanted}, "/rpc/provider/a/#{chain}") end)
      end)
      |> Task.await_many(5_000)

    assert Enum.all?(results, &(&1["result"] == expected()))

    assert calls() == %{
             {"a", "eth_getLogs"} => 3,
             {"a", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockReceipts"} => 1
           }
  end

  test "requests over the default transport and over HTTP share one fetch", %{chain: chain} do
    slow = {:slow, 200, expected()}
    add_upstreams(chain, [{"a", slow, block()}, {"b", slow, {:slow, 100, block()}}])

    results =
      for path <- ["/rpc/priority/#{chain}", "/rpc/priority/#{chain}?transport=http"] do
        Task.async(fn -> get_logs(chain, %{"address" => @wanted}, path) end)
      end
      |> Task.await_many(5_000)

    assert Enum.all?(results, &(&1["result"] == expected()))
    assert calls()[{"b", "eth_getBlockByNumber"}] == 1
  end

  test "one profile's invented block never refuses another profile's honest empty answer", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"x", [], invented(:absent_log)}], nil, other)
    add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}])

    get_logs(chain, %{"address" => @absent}, "/rpc/profile/#{other}/priority/#{chain}")
    assert_verdict({:unverified, :omitted}, :same_source)
    calls()

    assert %{"result" => []} = get_logs(chain, %{"address" => @absent})
    assert_verdict(:matched, :independent)

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"a", "eth_getBlockByNumber"} => 1
           }
  end

  test "a numbered read stays credited to the upstream that named the block for its profile", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"a", expected(), block()}])
    add_upstreams(chain, [{"x", expected(), block()}], nil, other)

    assert %{"result" => result} = get_logs(chain, %{"address" => @wanted})
    assert result == expected()
    assert_verdict({:unverified, :own_evidence}, :same_source)

    get_logs(chain, %{"address" => @wanted}, "/rpc/profile/#{other}/priority/#{chain}")
    assert_verdict({:unverified, :own_evidence}, :same_source)
    calls()

    assert %{"result" => ^result} = get_logs(chain, %{"address" => @wanted})
    assert_verdict({:unverified, :own_evidence}, :same_source)
    assert calls() == %{{"a", "eth_getLogs"} => 1, {"a", "eth_getBlockByNumber"} => 1}
  end

  test "an all-zero bloom over receipts with logs proves no empty answer, in either profile", %{
    chain: chain
  } do
    other = other_profile(chain)
    add_upstreams(chain, [{"x", [], invented(:empty_bloom)}], nil, other)
    add_upstreams(chain, [{"a", [], block()}, {"b", expected(), block()}])

    response =
      get_logs(chain, %{"address" => @wanted}, "/rpc/profile/#{other}/priority/#{chain}")

    assert_omitted(response, :same_source)
    calls()

    assert_omitted(get_logs(chain, %{"address" => @wanted}))

    assert calls() == %{
             {"a", "eth_getLogs"} => 1,
             {"b", "eth_getBlockByNumber"} => 1,
             {"b", "eth_getBlockReceipts"} => 1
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

  @tag verify_logs: "off"
  test "verify_logs off makes no evidence read and keeps nothing", %{chain: chain} do
    previous = Application.fetch_env(:lasso, :outcome_callback)

    on_exit(fn ->
      case previous do
        {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
        :error -> Application.delete_env(:lasso, :outcome_callback)
      end
    end)

    test = self()
    Application.put_env(:lasso, :outcome_callback, &send(test, {:outcome, &1}))
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    for _ <- 1..2 do
      response =
        get_logs(chain, %{"address" => @wanted}, "/rpc/priority/#{chain}?include_meta=body")

      assert response["result"] == bad(:omitted)
      assert_receive {:outcome, %{method: "eth_getLogs"} = outcome}, 2_000
      refute Enum.any?([:verify_logs, :log_evidence, :log_dispute], &Map.has_key?(outcome, &1))

      assert response["lasso_meta"]["log_check"] == %{
               "filter_match" => "matched",
               "completeness" => "unverified",
               "log_contents" => "unverified",
               "canonicality" => "unverified"
             }
    end

    refute_receive {:verdict, _measurements, _metadata}, 200
    assert calls() == %{{"a", "eth_getLogs"} => 2}
    assert stored(chain) == []
  end

  for {from, to, completeness} <- [
        {"off", "full", "unverified"},
        {"full", "off", "unverified"},
        {"off", "after", "unverified"},
        {"full", "after", "unverified"},
        {"after", "off", "unverified"},
        {"after", "full", "unverified"}
      ] do
    @tag verify_logs: "off"
    test "a request sent under #{from} keeps it when a reload sets #{to}", %{chain: chain} do
      :ok = put_chain("public", chain, unquote(from))

      add_upstreams(chain, [
        {"a", {:slow, 400, :server_error}, block()},
        {"b", expected(), block()}
      ])

      path = "/rpc/priority/#{chain}?include_meta=body"
      request = Task.async(fn -> get_logs(chain, %{"address" => @wanted}, path) end)
      assert_receive {:upstream, "a", "eth_getLogs"}, 2_000
      reload(chain, %{verify_logs: unquote(to)})

      response = Task.await(request)
      assert response["result"] == expected()

      check = response["lasso_meta"]["log_check"]
      assert check["completeness"] == unquote(completeness)
      assert Map.get(check, "verify_logs", "off") == unquote(from)
      assert verdict_levels() == unquote(if from == "off", do: [], else: [from])

      next = get_logs(chain, %{"address" => @wanted}, path)["lasso_meta"]["log_check"]
      assert Map.get(next, "verify_logs", "off") == unquote(to)
      await_no_check()
    end
  end

  @tag verify_logs: "after"
  test "a request drawn for a check keeps it when a reload changes the share", %{chain: chain} do
    add_upstreams(chain, [
      {"a", {:slow, 400, :server_error}, block()},
      {"b", expected(), block()}
    ])

    request = Task.async(fn -> get_logs(chain, %{"address" => @wanted}) end)
    assert_receive {:upstream, "a", "eth_getLogs"}, 2_000
    reload(chain, %{verify_logs_sample: 1_000_000_000})

    assert Task.await(request)["result"] == expected()
    assert verdict_levels() == ["after"]
    await_no_check()
  end

  test "two profiles on one chain each follow their own verify_logs", %{chain: chain} do
    other = other_profile(chain, "off")
    add_upstreams(chain, [{"a", bad(:omitted), block()}, {"b", expected(), block()}])

    add_upstreams(chain, [{"x", bad(:omitted), block()}, {"y", expected(), block()}], nil, other)

    path = "/rpc/profile/#{other}/priority/#{chain}?include_meta=body"
    response = get_logs(chain, %{"address" => @wanted}, path)
    assert response["result"] == bad(:omitted)
    refute Map.has_key?(response["lasso_meta"]["log_check"], "verify_logs")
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
             {"b", "eth_getBlockReceipts"} => 2,
             {"a", "eth_getBlockByNumber"} => 2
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
    assert read.(block()) == %{{"a", "eth_getLogs"} => 1, {"b", "eth_getBlockByNumber"} => 1}
    assert read.(small) == evidence.()
  end

  test "the cache counts the bytes it holds and keeps no slice of a larger response" do
    bound = 4_096
    Application.put_env(:lasso, :log_evidence_cache_bytes, bound)
    on_exit(fn -> Application.delete_env(:lasso, :log_evidence_cache_bytes) end)
    response = :crypto.strong_rand_bytes(64 * 1_024)
    chain_id = 9_999_001

    for n <- 1..100 do
      header = %{
        hash: binary_part(response, n * 32, 32),
        number: n,
        receipts_root: binary_part(response, n * 32 + 1, 32),
        bloom: binary_part(response, n * 256, 256)
      }

      Lasso.RPC.LogEvidence.Cache.put_header(chain_id, header, "source")
    end

    [{:bytes, counted}] = :ets.lookup(:lasso_log_evidence_cache, :bytes)
    assert counted <= bound

    stored =
      for {_key, seq, value} when is_integer(seq) <- :ets.tab2list(:lasso_log_evidence_cache),
          do: value

    assert stored != []
    assert Enum.all?(stored, &(:binary.referenced_byte_size(&1) == byte_size(&1)))

    assert {:header, %{number: 100, bloom: bloom}, "source"} =
             Lasso.RPC.LogEvidence.Cache.get(chain_id, binary_part(response, 100 * 32, 32))

    assert :binary.referenced_byte_size(bloom) == 256
  end

  test "client metadata reports a match on a block named by hash and whose headers it rests on",
       %{chain: chain} do
    logs = {:by_address, %{@wanted => expected(), @absent => []}}
    add_upstreams(chain, [{"a", logs, block()}, {"b", expected(), block()}])
    hash = String.downcase(block()["header"]["hash"])
    path = "/rpc/provider/a/#{chain}?include_meta=body"

    response = get_logs(chain, %{"address" => @wanted}, path)

    assert response["lasso_meta"]["log_check"] == %{
             "filter_match" => "matched",
             "completeness" => "unverified",
             "log_contents" => "unverified",
             "canonicality" => "unverified",
             "verify_logs" => "full"
           }

    unverified = response["lasso_meta"]["log_check"]
    response = get_logs(chain, %{"address" => @wanted, "blockHash" => hash}, path, false)
    assert response["lasso_meta"]["log_check"] == unverified

    response = get_logs(chain, %{"address" => @absent, "blockHash" => hash}, path, false)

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

  describe "with verify_logs: after" do
    @describetag verify_logs: "after"

    setup %{chain: chain} do
      test = self()
      handler = "log-evidence-dropped-#{chain}"

      :telemetry.attach(
        handler,
        [:lasso, :rpc, :log_evidence, :dropped],
        fn _event, _measurements, metadata, _ ->
          if metadata.chain_id == chain, do: send(test, {:dropped, metadata.reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      await_no_check()
    end

    test "the answer leaves before its evidence, marked as not checked", %{chain: chain} do
      gate = :counters.new(1, [])
      add_upstreams(chain, [{"a", expected(), block()}, {"b", [], {:gated, gate, block()}}])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["result"] == expected()

      assert response["lasso_meta"]["log_check"] == %{
               "filter_match" => "matched",
               "completeness" => "unverified",
               "log_contents" => "unverified",
               "canonicality" => "unverified",
               "verify_logs" => "after"
             }

      refute_received {:verdict, _, _}
      :counters.add(gate, 1, 1)
      assert_receive {:verdict, _, %{verdict: :matched, provider_id: "a", level: "after"}}, 2_000

      assert calls() == %{
               {"a", "eth_getLogs"} => 1,
               {"b", "eth_getBlockByNumber"} => 1,
               {"b", "eth_getBlockReceipts"} => 1
             }

      await_no_check()
    end

    for {reply, reason} <- [omitted: :missing, altered: :altered, extra: :extra] do
      test "an answer proven wrong (#{reason}) is served and logged, and changes no route",
           %{chain: chain} do
        add_upstreams(chain, [
          {"a", bad(unquote(reply)), block()},
          {"b", expected(), block()}
        ])

        log =
          capture_log(fn ->
            assert get_logs(chain, %{"address" => @wanted})["result"] == bad(unquote(reply))
            assert_verdict({:contradicted, unquote(reason)}, :independent)
            await_no_check()
          end)

        assert [line] = proof_lines(log)
        assert line =~ "provider=a chain=#{chain} profile=public reason=#{unquote(reason)}"
        assert line =~ "evidence=independent blocks=#{block()["header"]["hash"]}"
        refute line =~ String.trim_leading(@wanted, "0x")

        assert served_by(chain) == "a"
      end
    end

    # Nothing here is proven by receipts: a left-out block, an answer on a replaced block with and
    # without its receipts, an answer beside a source on another block, and evidence that fails.
    for {label, logs, own, evidence, reason} <- [
          {"an empty answer beside a block with logs", quote(do: []), quote(do: block()),
           quote(do: block()), :omitted},
          {"rows of a replaced block its provider still holds",
           quote(do: rows_of(moved(block()), @wanted)), quote(do: moved(block())),
           quote(do: block()), :sources_disagree},
          {"rows of a replaced block nobody holds", quote(do: rows_of(moved(block()), @wanted)),
           quote(do: block()), quote(do: block()), :sources_disagree},
          {"a right answer beside a source on another block", quote(do: expected()),
           quote(do: block()), quote(do: invented(:empty_bloom)), :sources_disagree},
          {"evidence that errors", quote(do: bad(:omitted)), :error, :error, :evidence_error},
          {"null evidence", quote(do: bad(:omitted)), :null, :null, :evidence_unavailable}
        ] do
      test "#{label} is no proof: no log line", %{chain: chain} do
        add_upstreams(chain, [
          {"a", unquote(logs), unquote(own)},
          {"b", expected(), unquote(evidence)}
        ])

        log =
          capture_log(fn ->
            assert served_by(chain) == "a"
            assert_receive {:verdict, _, %{verdict: :unverified, reason: reason}}, 2_000
            assert reason == unquote(reason)
            await_no_check()
          end)

        assert proof_lines(log) == []
      end
    end

    test "a check cut short by the client's timeout isn't held against its provider", %{
      chain: chain
    } do
      add_upstreams(chain, [{"a", [], {:slow, 1_500, block()}}, {"b", [], block()}])
      short = "/rpc/priority/#{chain}?timeout_ms=500"

      # The second check asks a for its header again, so the first left no mark on it.
      for _ <- 1..2 do
        assert get_logs(chain, %{"address" => @absent}, short)["result"] == []
        assert_verdict({:unverified, :unnamed}, :independent)
        await_no_check()
        assert calls()[{"a", "eth_getBlockByNumber"}] == 1
      end

      assert system_failures(chain, "a") == 0

      # Without the client's timeout, the same read counts.
      assert get_logs(chain, %{"address" => @absent})["result"] == []
      assert_verdict({:unverified, :unnamed}, :independent)
      await_no_check()
      assert calls()[{"a", "eth_getBlockByNumber"}] == 1
      assert system_failures(chain, "a") == 1
    end

    test "an answer not drawn costs no evidence read", %{chain: chain} do
      reload(chain, %{verify_logs_sample: 1_000_000_000})
      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])

      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      assert response["lasso_meta"]["log_check"]["verify_logs"] == "after"
      assert calls() == %{{"a", "eth_getLogs"} => 1}
      refute_received {:verdict, _, _}
    end

    test "a ninth check at once is dropped, and room comes back", %{chain: chain} do
      gate = :counters.new(1, [])
      add_upstreams(chain, [{"a", expected(), block()}, {"b", [], {:gated, gate, block()}}])

      for _request <- 1..9, do: assert(served_by(chain) == "a")
      assert_receive {:dropped, :checks}
      refute_received {:dropped, _}

      :counters.add(gate, 1, 1)
      for _check <- 1..8, do: assert_verdict(:matched, :independent)
      await_no_check()

      assert served_by(chain) == "a"
      assert_verdict(:matched, :independent)
      refute_received {:dropped, _}
      await_no_check()
    end

    test "a check that is killed gives its place back", %{chain: chain} do
      gate = :counters.new(1, [])
      add_upstreams(chain, [{"a", expected(), block()}, {"b", [], {:gated, gate, block()}}])

      for _request <- 1..8, do: assert(served_by(chain) == "a")
      checks = Task.Supervisor.children(Lasso.LogCheckSupervisor)
      assert length(checks) == 8
      Enum.each(checks, &Process.exit(&1, :kill))
      await_no_check()

      :counters.add(gate, 1, 1)
      assert served_by(chain) == "a"
      assert_verdict(:matched, :independent)
      refute_received {:dropped, _}
      await_no_check()
    end

    test "an answer in a reply over 2 MB is served and dropped", %{chain: chain} do
      logs = {:raw, String.duplicate(" ", 2 * 1_024 * 1_024) <> Jason.encode!(expected())}
      add_upstreams(chain, [{"a", logs, block()}, {"b", [], block()}])

      assert get_logs(chain, %{"address" => @wanted})["result"] == expected()
      assert_receive {:dropped, :bytes}
      assert calls() == %{{"a", "eth_getLogs"} => 1}
      refute_received {:verdict, _, _}
    end

    test "an answer is served when the supervisor of checks is down", %{chain: chain} do
      add_upstreams(chain, [{"a", expected(), block()}, {"b", [], block()}])
      :ok = Supervisor.terminate_child(Lasso.Supervisor, Lasso.LogCheckSupervisor)

      on_exit(fn ->
        {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, Lasso.LogCheckSupervisor)
      end)

      assert get_logs(chain, %{"address" => @wanted})["result"] == expected()
      assert_receive {:dropped, :checks}
      assert calls() == %{{"a", "eth_getLogs"} => 1}
      refute_received {:verdict, _, _}
    end

    test "a metrics scope hides one profile's provider in checks and drops", %{chain: chain} do
      # The exporter keeps rows for every chain earlier tests used, up to a cap.
      observer = Lasso.Observability.Prometheus.Observer
      :ok = Supervisor.terminate_child(observer, Lasso.Observability.Prometheus)
      {:ok, _} = Supervisor.restart_child(observer, Lasso.Observability.Prometheus)

      :persistent_term.put(Lasso.Observability.MetricsScope, OtherProfileScope)
      on_exit(fn -> :persistent_term.erase(Lasso.Observability.MetricsScope) end)

      other = other_profile(chain, "after")
      add_upstreams(chain, [{"shown-node", expected(), block()}])
      add_upstreams(chain, [{"hidden-node", expected(), block()}], nil, other)
      paths = [nil, "/rpc/profile/#{other}/priority/#{chain}"]

      for path <- paths do
        assert get_logs(chain, %{"address" => @wanted}, path)["result"] == expected()
        assert_verdict({:unverified, :own_evidence}, :same_source)
      end

      await_no_check()
      :ok = Supervisor.terminate_child(Lasso.Supervisor, Lasso.LogCheckSupervisor)

      on_exit(fn ->
        {:ok, _} = Supervisor.restart_child(Lasso.Supervisor, Lasso.LogCheckSupervisor)
      end)

      for path <- paths do
        assert get_logs(chain, %{"address" => @wanted}, path)["result"] == expected()
        assert_receive {:dropped, :checks}
      end

      body = scrape()

      for provider <- ["custom", "shown-node"] do
        labels = ~s(chain="#{chain}",provider="#{provider}")
        assert body =~ ~s(lasso_log_checks_total{#{labels},level="after",verdict="unverified"} 1)
        assert body =~ ~s(lasso_log_checks_dropped_total{#{labels},reason="checks"} 1)
      end

      refute body =~ "hidden-node"
    end

    # The request waits while what it hands over is copied to the supervisor.
    test "what a check starts with doesn't grow with the chain's providers", %{chain: chain} do
      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
      few = start_words(chain)

      for n <- 1..20 do
        provider = %{id: "x#{n}", name: "x#{n}", priority: 9, url: "http://x#{n}.localhost:1"}
        {:ok, _} = Providers.add_provider("public", chain, provider, validate: false)
      end

      assert_in_delta start_words(chain), few, 20
    end

    # The slow answer leaves at most 250 ms of the request's own limit, too little for a header that
    # takes 300 ms, which the half second a check may wait covers.
    test "a check of a slow answer gets its own time limit", %{chain: chain} do
      evidence = {:slow_at, block()["header"]["number"], 300, block()}
      no_logs = %{capabilities: %{unsupported_methods: ["eth_getLogs"]}}

      add_upstreams(chain, [
        {"a", {:slow, 700, expected()}, block()},
        {"b", [], evidence, no_logs}
      ])

      with_logs_timeout(1_000, fn ->
        assert get_logs(chain, %{"address" => @wanted})["result"] == expected()
      end)

      assert_verdict(:matched, :independent)
      await_no_check()
    end

    test "a pinned request is marked and not checked", %{chain: chain} do
      add_upstreams(chain, [{"a", bad(:altered), block()}, {"b", expected(), block()}])
      path = "/rpc/provider/a/#{chain}?include_meta=body"
      response = get_logs(chain, %{"address" => @wanted}, path)

      assert response["result"] == bad(:altered)
      assert response["lasso_meta"]["log_check"]["verify_logs"] == "after"
      assert calls() == %{{"a", "eth_getLogs"} => 1}
      refute_received {:verdict, _, _}
    end

    # The answer names a block its own provider holds and the other source does not. That block's
    # receipts prove it wrong, so the log names it, not the other source's block.
    test "a proof names the block and the source that prove it", %{chain: chain} do
      own = moved(block())
      altered = named(bad(:altered), own["header"]["hash"])
      add_upstreams(chain, [{"a", altered, own}, {"b", expected(), block()}])

      log =
        capture_log(fn ->
          assert served_by(chain) == "a"
          assert_verdict({:contradicted, :altered}, :same_source)
          await_no_check()
        end)

      assert [line] = proof_lines(log)
      assert line =~ "evidence=same_source blocks=#{own["header"]["hash"]}"
      refute line =~ block()["header"]["hash"]
    end

    test "a proof in a range names only the block it is wrong about", %{chain: chain} do
      [first, second] = pair()
      [log | logs] = second["logs"]
      altered = first["logs"] ++ [Map.put(log, "data", "0x" <> String.duplicate("ff", 32)) | logs]
      evidence = {:blocks, pair_blocks()}
      add_upstreams(chain, [{"a", altered, evidence}, {"b", [], evidence}], pair_head())

      log =
        capture_log(fn ->
          assert get_logs(chain, pair_filter(), nil, false)["result"] == altered
          assert_verdict({:contradicted, :altered}, :independent)
          await_no_check()
        end)

      assert [line] = proof_lines(log)
      assert line =~ second["header"]["hash"]
      refute line =~ first["header"]["hash"]
    end

    # `a` is behind the block, so its empty answer is held while `b` is asked, and served once `b`
    # fails.
    test "an answer restored after a failed recovery is marked and checked", %{chain: chain} do
      behind = %{head: number() - 1}
      upstreams = [{"a", [], block(), behind}, {"b", :server_error, block()}]
      add_upstreams(chain, upstreams, number())
      await_head(chain, number())

      response = get_logs(chain, %{"address" => @absent}, meta_path(chain))
      assert response["result"] == []
      assert response["lasso_meta"]["selected_provider"]["id"] == "a"
      assert response["lasso_meta"]["log_check"]["verify_logs"] == "after"
      assert_receive {:verdict, _, %{verdict: :matched, provider_id: "a", level: "after"}}, 2_000
      assert %{{"a", "eth_getLogs"} => 1, {"b", "eth_getLogs"} => 1} = calls()
      await_no_check()
    end

    test "the operator's stop leaves the answer as at off", %{chain: chain} do
      stop_checks()
      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
      response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
      refute Map.has_key?(response["lasso_meta"]["log_check"], "verify_logs")
      assert calls() == %{{"a", "eth_getLogs"} => 1}
    end

    test "the operator's stop ends a check that has not started", %{chain: chain} do
      add_upstreams(chain, [{"a", expected(), block()}, {"b", expected(), block()}])
      :ok = :sys.suspend(Lasso.LogCheckSupervisor)
      on_exit(fn -> :sys.resume(Lasso.LogCheckSupervisor) end)

      request = Task.async(fn -> get_logs(chain, %{"address" => @wanted}) end)
      await_waiting_check()
      stop_checks()
      :ok = :sys.resume(Lasso.LogCheckSupervisor)

      assert Task.await(request)["result"] == expected()
      await_no_check()
      assert calls() == %{{"a", "eth_getLogs"} => 1}
      refute_received {:verdict, _, _}
    end
  end

  # The heap words copied to the supervisor of checks to start one.
  defp start_words(chain) do
    :ok = :sys.suspend(Lasso.LogCheckSupervisor)
    on_exit(fn -> :sys.resume(Lasso.LogCheckSupervisor) end)
    request = Task.async(fn -> served_by(chain) end)
    await_waiting_check()

    {:messages, [start]} = Process.info(Process.whereis(Lasso.LogCheckSupervisor), :messages)
    words = :erts_debug.flat_size(start)
    :ok = :sys.resume(Lasso.LogCheckSupervisor)
    assert Task.await(request) == "a"
    await_no_check()
    words
  end

  defp stop_checks do
    previous = Application.fetch_env(:lasso, :log_evidence)
    Application.put_env(:lasso, :log_evidence, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:lasso, :log_evidence, value)
        :error -> Application.delete_env(:lasso, :log_evidence)
      end
    end)
  end

  # A suspended supervisor keeps the request to start a check in its mailbox.
  defp await_waiting_check(attempts \\ 100) do
    supervisor = Process.whereis(Lasso.LogCheckSupervisor)

    case Process.info(supervisor, :message_queue_len) do
      {:message_queue_len, waiting} when waiting > 0 ->
        :ok

      _none when attempts > 0 ->
        Process.sleep(20)
        await_waiting_check(attempts - 1)
    end
  end

  defp proof_lines(log),
    do: log |> String.split("\n") |> Enum.filter(&(&1 =~ "contradicts its block's receipts"))

  defp served_by(chain) do
    response = get_logs(chain, %{"address" => @wanted}, meta_path(chain))
    response["lasso_meta"]["selected_provider"]["id"]
  end

  # A check behind an answer gives its place back when it ends, after its verdict.
  defp await_no_check(attempts \\ 100) do
    case Task.Supervisor.children(Lasso.LogCheckSupervisor) do
      [] ->
        :ok

      _running when attempts > 0 ->
        Process.sleep(20)
        await_no_check(attempts - 1)
    end
  end

  # One request by number run in the test's own process, which outlives it, as an internal
  # caller's does.
  defp logs_here(scope, chain, profile \\ "public") do
    filter = %{"address" => @wanted, "fromBlock" => hex(number()), "toBlock" => hex(number())}
    opts = %Lasso.RPC.RequestOptions{profile: profile, strategy: :priority, timeout_ms: 30_000}
    Lasso.RPC.RequestPipeline.execute_owned(scope, chain, "eth_getLogs", [filter], opts)
  end

  defp end_held(chain, ending) do
    scope =
      case ending do
        {:caller_gone, event} -> scope_ending_at(chain, event, "b")
        _live -> Lasso.Core.Request.ExecutionScope.local(self())
      end

    result = logs_here(scope, chain)

    case ending do
      :served -> assert {:ok, _response, %{executed_channel: %{provider_id: "a"}}} = result
      :replaced -> assert {:ok, _response, %{executed_channel: %{provider_id: "b"}}} = result
      :dispute -> assert {:error, %{data: %{reason: :sources_disagree}}, _ctx} = result
      {:caller_gone, _event} -> assert {:error, %{category: :cancelled}, _ctx} = result
    end

    result
  end

  # A caller that dies at `name`'s event, before the request acts on what it answered.
  defp scope_ending_at(chain, event, name) do
    caller = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(caller, :kill) end)

    on_request_event(chain, event, name, fn ->
      monitor = Process.monitor(caller)
      Process.exit(caller, :kill)
      receive do: ({:DOWN, ^monitor, :process, ^caller, _reason} -> :ok)
    end)

    Lasso.Core.Request.ExecutionScope.monitored(self(), caller)
  end

  # Runs `act` in the request's process at `name`'s event.
  defp on_request_event(chain, event, name, act) do
    handler = "request-event-#{chain}"

    :telemetry.attach(
      handler,
      event,
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain and metadata.provider_id == name, do: act.()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # Evidence reads hold bytes for a moment after the request ends.
  defp await_no_response_bytes(attempts \\ 100) do
    case Lasso.Core.Transport.UpstreamAdmission.stats().response_bytes do
      0 ->
        :ok

      _held when attempts > 0 ->
        Process.sleep(20)
        await_no_response_bytes(attempts - 1)

      held ->
        flunk("#{held} response bytes still charged")
    end
  end

  defp assert_dispute(response) do
    assert %{"error" => %{"code" => -32_000, "message" => message, "data" => data}} = response
    assert message == "Upstreams disagree about this block, retry"
    assert data == %{"reason" => "sources_disagree"}
  end

  defp verdicts do
    receive do
      {:verdict, _measurements, metadata} -> [metadata | verdicts()]
    after
      0 -> []
    end
  end

  # The answer has no row in a block whose evidence has logs for it: the request ends in the
  # dispute error, and no provider is called wrong.
  defp assert_omitted(response, basis \\ :independent) do
    assert_dispute(response)
    assert_verdict({:unverified, :omitted}, basis)
    refute_received {:verdict, _, %{verdict: :contradicted}}
  end

  defp flush_verdicts do
    receive do
      {:verdict, _measurements, _metadata} -> flush_verdicts()
    after
      0 -> :ok
    end
  end

  defp assert_verdict(verdict, bases) do
    {tag, reason} = if verdict == :matched, do: {:matched, :none}, else: verdict

    assert_receive {:verdict, _measurements, %{verdict: ^tag, reason: ^reason, basis: basis}},
                   2_000

    assert basis in List.wrap(bases)
  end

  # The level of every verdict until none has come for a while.
  defp verdict_levels do
    receive do
      {:verdict, _measurements, %{level: level}} -> [level | verdict_levels()]
    after
      500 -> []
    end
  end

  defp evidence_reason(:error), do: :evidence_error

  defp evidence_reason(:garbage) do
    {:unverified, reason} = Lasso.RPC.LogProof.verify_block(@garbage_header, "garbage")
    reason
  end

  describe "the named blocks of two wide answers" do
    # In each case a's rows name a block that b, answering honestly from another fork, left out,
    # and c alone serves that block's receipts.

    test "a side whose own header names another block leaves both sides unproven there", %{
      chain: chain
    } do
      add_upstreams(chain, [
        {"a", [], block()},
        {"b", [], invented(:empty_bloom)},
        {"c", [], block()}
      ])

      assert {%{lane: [:unproven], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      calls = calls()
      assert calls[{"b", "eth_getBlockByNumber"}] == 1
      refute Map.has_key?(calls, {"a", "eth_getBlockByNumber"})
      refute Map.has_key?(calls, {"c", "eth_getBlockByNumber"})
    end

    test "an honest side without rows stays unproven when no header comes in time", %{
      chain: chain
    } do
      add_upstreams(chain, [
        {"a", [], block()},
        {"b", [], {:slow_at, hex(number()), 1_000, block()}},
        {"c", [], block()}
      ])

      assert {%{peer: [:unproven]}, ms} = prove(chain, [{number(), {:only, :lane}}], 400)
      assert ms >= 390 and ms < 900
    end

    test "no header is read once the deadline has passed", %{chain: chain} do
      blocks = {:blocks, [{hex(number()), block()}, {hex(other_number()), other_block()}]}
      slow = {:slow_at, other_block()["header"]["hash"], 1_000, blocks}
      add_upstreams(chain, [{"a", [], blocks}, {"b", [], blocks}, {"c", [], slow}])

      assert {%{peer: [:contradicted]}, _ms} = prove(chain, [{number(), {:only, :lane}}])
      assert calls()[{"b", "eth_getBlockByNumber"}] == 1

      handler = "late-header-#{chain}"
      test = self()

      :telemetry.attach(
        handler,
        [:lasso, :rpc, :log_evidence, :read],
        fn _event, _measurements, metadata, _ ->
          if metadata.chain_id == chain, do: send(test, {:read, metadata.method})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # The first block's evidence is cached; the second's is still out at the deadline.
      both = [{other_number(), {:only, :lane}}, {number(), {:only, :lane}}]
      lane = other_block()["logs"] ++ all_logs()

      assert {%{peer: [:unproven, :unproven]}, ms} = prove(chain, both, 150, lane)
      # Each wait rounds down to whole milliseconds, so it can end just before the deadline.
      assert ms >= 140
      refute_receive {:read, "eth_getBlockByNumber"}, 150
    end

    test "a third upstream's header naming another hash leaves a side unproven", %{
      chain: chain
    } do
      split = {:blocks, [{hex(number()), invented(:empty_bloom)}, {"0x0", block()}]}

      add_upstreams(chain, [
        {"a", [], block()},
        {"b", [], block()},
        {"c", [], split},
        {"d", [], split}
      ])

      assert {%{lane: [:matched], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])
    end

    for {third, wait_ms} <- [
          {quote(do: block()), 3_000},
          {quote(do: {:slow, 1_000, block()}), 400}
        ] do
      test "a third upstream's header that is #{if wait_ms == 400, do: "late", else: "the same"} lets the own header convict",
           %{chain: chain} do
        add_upstreams(chain, [
          {"a", [], block()},
          {"b", [], block()},
          {"c", [], block()},
          {"d", [], unquote(third)}
        ])

        assert {%{lane: [:matched], peer: [:contradicted]}, ms} =
                 prove(chain, [{number(), {:only, :lane}}], unquote(wait_ms))

        assert ms < unquote(wait_ms) + 500
        assert calls()[{"d", "eth_getBlockByNumber"}] == 1
      end
    end

    test "a side whose rows are not read by the deadline is unproven", %{chain: chain} do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", [], block()}])
      row = ~s({"blockNumber":"0x1","data":"0x"},)
      long = ~s({"jsonrpc":"2.0","id":1,"result":[) <> String.duplicate(row, 1_000_000) <> "{}]}"

      assert {%{peer: [:unproven]}, ms} =
               prove(chain, [{number(), {:only, :lane}}], 40, all_logs(), long)

      assert ms < 150
    end

    test "a side whose rows cannot be read within the heap cap is unproven", %{chain: chain} do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", [], block()}])
      depth = 2_000_000

      nested =
        ~s({"jsonrpc":"2.0","id":1,"result":[{"blockNumber":"#{hex(number())}","foo":) <>
          String.duplicate("[", depth) <> String.duplicate("]", depth) <> "}]}"

      assert {%{lane: [:matched], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}], 3_000, all_logs(), nested)
    end

    test "only the evidence's supplier confirming the block leaves an honest side unproven", %{
      chain: chain
    } do
      add_upstreams(chain, [{"a", [], :error}, {"b", [], :error}, {"c", [], block()}])

      assert {%{lane: [:matched], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      refute Map.has_key?(calls(), {"c", "eth_getBlockByNumber"})
    end

    test "the side whose rows named the block never confirms it against the other", %{
      chain: chain
    } do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], :error}, {"c", [], block()}])

      assert {%{lane: [:matched], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      refute Map.has_key?(calls(), {"a", "eth_getBlockByNumber"})
    end

    test "a side whose own header names the block it left out is contradicted", %{chain: chain} do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", [], block()}])

      assert {%{lane: [:matched], peer: [:contradicted], facts: %{own_source: own}}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      assert own == %{lane: [], peer: []}
      assert calls()[{"b", "eth_getBlockByNumber"}] == 1
    end

    test "two blocks to confirm take about as long as one", %{chain: chain} do
      blocks = {:blocks, [{hex(number()), block()}, {hex(other_number()), other_block()}]}

      add_upstreams(chain, [{"a", [], blocks}, {"b", [], {:slow, 400, blocks}}, {"c", [], blocks}])

      both = [{other_number(), {:only, :lane}}, {number(), {:only, :lane}}]
      lane = other_block()["logs"] ++ all_logs()

      assert {%{lane: [:matched, :matched], peer: [:contradicted, :contradicted]}, ms} =
               prove(chain, both, 3_000, lane)

      assert ms < 700
    end

    test "evidence from a side's own upstream is named in the facts", %{chain: chain} do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], :error}])

      assert {%{lane: [:matched], peer: [:unproven], facts: %{own_source: own}}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      assert own == %{lane: [number()], peer: []}
    end

    test "a side whose own header read fails is never convicted by another upstream's", %{
      chain: chain
    } do
      add_upstreams(chain, [
        {"a", [], block()},
        {"b", [], :error},
        {"c", [], block()},
        {"d", [], block()}
      ])

      assert {%{lane: [:matched], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])
    end

    test "forked rows with the lane's own header failing leave the lane unproven", %{
      chain: chain
    } do
      forged = invented(:absent_log)

      add_upstreams(chain, [
        {"a", [], :error},
        {"b", [], forged},
        {"c", [], forged},
        {"d", [], forged}
      ])

      assert {%{lane: [:unproven]}, _ms} =
               prove(chain, [{number(), :fork}], 3_000, all_logs(), all_rows(forged))
    end

    for {liar, honest, expected} <- [
          {:peer, :lane, quote(do: %{lane: [:matched], peer: [:contradicted]})},
          {:lane, :peer, quote(do: %{lane: [:contradicted], peer: [:matched]})}
        ] do
      test "a #{liar} on another fork is contradicted by its own header", %{chain: chain} do
        add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", [], block()}])
        rows = %{unquote(honest) => all_logs(), unquote(liar) => all_rows(invented(:absent_log))}

        assert {unquote(expected), _ms} =
                 prove(chain, [{number(), :fork}], 3_000, rows.lane, rows.peer)
      end
    end

    @tag verify_logs: "off"
    test "with verify_logs off nothing is read", %{chain: chain} do
      add_upstreams(chain, [{"a", [], block()}, {"b", [], block()}, {"c", [], block()}])

      assert {%{lane: [:unproven], peer: [:unproven]}, _ms} =
               prove(chain, [{number(), {:only, :lane}}])

      assert calls() == %{}
    end
  end

  # Proves `blocks` of a's answer `lane_rows` against b's `peer_rows`, within `wait_ms`.
  defp prove(chain, blocks, wait_ms \\ 3_000, lane_rows \\ all_logs(), peer_rows \\ []) do
    await_head(chain, number())
    criteria = %{"fromBlock" => hex(other_number()), "toBlock" => hex(number())}
    {ctx, channels} = direct(chain, criteria)

    side = fn name, rows ->
      raw =
        if is_binary(rows), do: rows, else: Jason.encode!(%{jsonrpc: "2.0", id: 1, result: rows})

      {Enum.find(channels, &(&1.provider_id == name)), raw}
    end

    started = System.monotonic_time(:microsecond)
    sides = %{lane: side.("a", lane_rows), peer: side.("b", peer_rows)}

    {:log_proof, verdicts} =
      Lasso.RPC.LogEvidence.prove(ctx, sides, criteria, blocks, started + wait_ms * 1_000)

    {verdicts, div(System.monotonic_time(:microsecond) - started, 1_000)}
  end

  # A logs request's context and channels, for calling the check without a client.
  defp direct(chain, criteria) do
    admission = Lasso.Config.ConfigStore.profile_admission("public")

    opts = %Lasso.RPC.RequestOptions{
      profile: "public",
      profile_admission: admission,
      strategy: :priority,
      timeout_ms: 30_000
    }

    ctx = %{
      Lasso.RPC.RequestContext.new(chain, "eth_getLogs", [criteria], opts)
      | opts: opts,
        verify_logs: "full",
        routing_capture: Lasso.RPC.Selection.capture("public", chain, admission)
    }

    channels =
      Lasso.RPC.Selection.select_channels("public", chain, "eth_getLogs",
        strategy: :priority,
        transport: :http
      )

    {ctx, channels}
  end

  defp other_number,
    do: String.to_integer(String.trim_leading(other_block()["header"]["number"], "0x"), 16)

  # Lets in-flight evidence reads land, then counts each upstream's logs and evidence calls.
  defp stored(chain) do
    for table <- [:lasso_log_evidence, :lasso_log_evidence_cache],
        entry <- :ets.tab2list(table),
        inspect(entry) =~ Integer.to_string(chain),
        do: entry
  end

  defp system_failures(chain, provider) do
    instance = Providers.Catalog.lookup_instance_id("public", chain, provider)
    scope = AttemptProjection.scope_state("public", chain)

    case AttemptProjection.route_state(scope, instance, :http, "system_basic") do
      nil -> 0
      row -> row.total_failures
    end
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

  defp with_logs_timeout(ms, fun) do
    previous = Application.fetch_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => ms})

    try do
      fun.()
    after
      case previous do
        {:ok, timeouts} -> Application.put_env(:lasso, :method_timeouts, timeouts)
        :error -> Application.delete_env(:lasso, :method_timeouts)
      end
    end
  end

  # Runs `ask` with every fetch slot taken from the moment `name`, whose evidence waits at `gate`,
  # is asked for a header. That read's own slot is counted on top, so its end frees none.
  defp with_slots_taken(name, gate, ask) do
    await_no_fetch()
    calls()
    asked = Task.async(ask)
    assert_receive {:upstream, ^name, "eth_getBlockByNumber"}, 2_000
    :ets.update_counter(:lasso_log_evidence, :fetches, 32)

    try do
      :counters.add(gate, 1, 1)
      Task.await(asked)
    after
      :ets.update_counter(:lasso_log_evidence, :fetches, -32)
    end
  end

  # A fetch gives its slot back when it ends, after it has decided whether to read a second route.
  # The first fetch creates the count.
  defp await_no_fetch(attempts \\ 100) do
    case :ets.lookup(:lasso_log_evidence, :fetches) do
      idle when idle in [[], [{:fetches, 0}]] ->
        :ok

      _running when attempts > 0 ->
        Process.sleep(20)
        await_no_fetch(attempts - 1)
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
    :ok =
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

  defp invented(:absent_log), do: invented(:absent_log, block())

  defp invented(:absent_log, base) do
    receipts = base["receipts"]
    index = Enum.find_index(receipts, &(&1["logs"] != []))

    receipts =
      List.update_at(receipts, index, fn receipt ->
        Map.update!(receipt, "logs", fn [log | logs] -> [%{log | "address" => @absent} | logs] end)
      end)

    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)

    invented(
      %{"receiptsRoot" => hash_hex(root), "logsBloom" => "0x" <> String.duplicate("ff", 256)},
      receipts,
      base
    )
  end

  defp invented(changes, receipts), do: invented(changes, receipts, block())

  defp invented(changes, receipts, base) do
    header = Map.merge(base["header"], changes)
    {:ok, encoded, _claim} = LassoCore.LogProof.header(header)
    header = Map.put(header, "hash", hash_hex(ExKeccak.hash_256(encoded)))
    {:verified, _block} = Lasso.RPC.LogProof.verify_block(header, receipts)
    %{"header" => header, "receipts" => receipts}
  end

  # A block at the honest one's height whose receipts hold no log of @wanted.
  defp without_wanted do
    receipts =
      Enum.map(block()["receipts"], fn receipt ->
        Map.update!(receipt, "logs", fn logs ->
          Enum.map(logs, fn log ->
            if String.downcase(log["address"]) == @wanted,
              do: %{log | "address" => @absent},
              else: log
          end)
        end)
      end)

    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)

    invented(
      %{"receiptsRoot" => hash_hex(root), "logsBloom" => "0x" <> String.duplicate("ff", 256)},
      receipts
    )
  end

  # A block at `base`'s height with its transactions and no logs.
  defp quiet(base) do
    receipts = Enum.map(base["receipts"], &Map.put(&1, "logs", []))
    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)
    bloom = "0x" <> String.duplicate("00", 256)
    invented(%{"receiptsRoot" => hash_hex(root), "logsBloom" => bloom}, receipts, base)
  end

  # The fixture's block as a provider on a side branch serves it: its header by number names the
  # side block, while the canonical block stays readable by hash.
  defp split_block, do: side_of(block())

  # On another block at the fixture's height, still serving `right` under its hash.
  defp side_of(right) do
    canon = block()
    {:blocks, %{canon["header"]["number"] => moved(canon), canon["header"]["hash"] => right}}
  end

  # The response with the check off, for comparison.
  defp unchecked(chain, filter) do
    Application.put_env(:lasso, :log_evidence, false)
    response = get_logs(chain, filter, meta_path(chain))
    Application.delete_env(:lasso, :log_evidence)
    response
  end

  # A block at `base`'s height with its receipts and another hash, as on a side branch.
  defp moved(base, extra \\ "0x01"), do: invented(%{"extraData" => extra}, base["receipts"], base)

  # The rows named under the hash `forks` holds at each row's height.
  defp lies(rows, forks),
    do: Enum.map(rows, &Map.put(&1, "blockHash", forks[&1["blockNumber"]]["header"]["hash"]))

  # Rows naming a fork at `first`, whose hash one row of `second` names beside its own under a
  # miscased key, with the blocks their provider holds.
  defp forked_beside_unclear(first, second) do
    forks = Map.put(pair_blocks(), first["header"]["number"], moved(first))
    [log | rest] = second["logs"]

    unclear =
      Map.merge(log, %{
        "blockHash" => first["header"]["hash"],
        "blockhash" => second["header"]["hash"]
      })

    {lies(first["logs"], forks) ++ [unclear | rest], forks}
  end

  # A block at `base`'s height whose bloom claims no logs.
  defp fork_of(base),
    do: invented(%{"logsBloom" => "0x" <> String.duplicate("00", 256)}, base["receipts"], base)

  defp rows_of_second, do: rows_of(List.last(pair()), @second_only)

  # Rows for @second_only: one invented in the first block, whose bloom rules the filter out and
  # whose receipts never arrive, and the second block's under other hashes. With them, the blocks
  # as an upstream serves them, and as one without the second's list of transactions does.
  defp bloom_beside_unlisted do
    [first, second] = pair()
    [n1, n2] = for b <- pair(), do: b["header"]["number"]
    second_rows = rows_of_second()

    invented =
      Map.merge(hd(second_rows), %{
        "blockNumber" => n1,
        "blockHash" => first["header"]["hash"],
        "transactionIndex" => "0x0",
        "logIndex" => "0x0"
      })

    blocks = %{n1 => {:no_receipts, first}, n2 => second}

    %{
      rows: [invented | renamed(second_rows)],
      listed: {:blocks, blocks},
      unlisted: {:blocks, put_in(blocks, [n2, "header", "transactions"], nil)}
    }
  end

  # The rows a provider would answer for @absent from the block `invented(:absent_log)` describes.
  defp forged_rows, do: rows_of(invented(:absent_log), @absent)

  # Every row a provider would answer from `block`.
  defp all_rows(%{"header" => header, "receipts" => receipts}) do
    for receipt <- receipts, log <- receipt["logs"], do: Map.put(log, "blockHash", header["hash"])
  end

  # The rows a provider would answer for `address` from `block`.
  defp rows_of(%{"header" => header, "receipts" => receipts}, address) do
    for receipt <- receipts,
        log <- receipt["logs"],
        String.downcase(log["address"]) == address,
        do: Map.put(log, "blockHash", header["hash"])
  end

  defp hash_hex(bytes), do: "0x" <> Base.encode16(bytes, case: :lower)

  defp held_pair(disputed) do
    [first, second] = pair()
    {d, o} = if disputed == :first, do: {first, second}, else: {second, first}
    {d, o, d["header"]["number"], o["header"]["number"], moved(d)}
  end

  defp named(logs, hash), do: Enum.map(logs, &Map.put(&1, "blockHash", hash))

  defp by_height(heights) do
    heights
    |> Enum.sort_by(fn {n, _rows} -> pair_number(%{"header" => %{"number" => n}}) end)
    |> Enum.flat_map(fn {_n, rows} -> rows end)
  end

  defp honest_pair, do: Enum.flat_map(pair(), & &1["logs"])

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

  # What the cache holds for one verified block: its header and block, each with the upstream
  # that supplied it.
  defp cached_bytes(block, source) do
    {:verified, header} = Lasso.RPC.LogProof.verify_header(block["header"])
    :erlang.external_size({source, header}) + cached_block_bytes(block, source)
  end

  defp cached_block_bytes(block, source) do
    {:verified, verified} = Lasso.RPC.LogProof.verify_block(block["header"], block["receipts"])
    :erlang.external_size({source, verified})
  end

  defp block, do: fixture(@block_path)

  defp meta_path(chain), do: "/rpc/priority/#{chain}?include_meta=body"

  defp no_headers,
    do: %{capabilities: %{unsupported_methods: ["eth_getBlockByNumber", "eth_getBlockByHash"]}}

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

  # The rows with a key repeated in the last one, the wrong value or the right one written last.
  defp repeated(:wrong),
    do: with_member(expected(), ~s("data":"0x#{String.duplicate("ff", 32)}"))

  defp repeated(:right) do
    data = Jason.encode!(List.last(expected())["data"])

    altered =
      List.update_at(expected(), -1, &Map.put(&1, "data", "0x" <> String.duplicate("ff", 32)))

    with_member(altered, ~s("data":#{data}))
  end

  # Those rows with the right value written last, then one past the last receipt.
  defp repeated_before_past do
    {:raw, rows} = repeated(:right)
    past = Jason.encode!(List.last(bad(:past)))
    {:raw, String.trim_trailing(rows, "]") <> "," <> past <> "]"}
  end

  # The fixture's block with its transactions under another hash, in its list and its receipts.
  defp renamed_block do
    block()
    |> Map.update!("receipts", &renamed/1)
    |> update_in(["header", "transactions"], &Enum.map(&1, fn _hash -> @renamed end))
  end

  # Rows or receipts under another transaction's hash, which the receipts root does not cover.
  defp renamed(entries),
    do: Enum.map(entries, &Map.put(&1, "transactionHash", @renamed))

  defp add_upstreams(chain, upstreams, head \\ nil, profile \\ "public") do
    head = head || number() + 0x100

    for {upstream, priority} <- Enum.with_index(upstreams, 1) do
      {name, logs, evidence, config} =
        case upstream do
          {name, logs, evidence} -> {name, logs, evidence, %{}}
          {_name, _logs, _evidence, _config} = upstream -> upstream
        end

      # Each upstream is its own operator, on a host of its own name, unless its config names a
      # shared host. A `ws_host` gives it a WebSocket URL on that host and its own port, and a `head`
      # its own head.
      {host, config} = Map.pop(config, :host, "#{name}.localhost")
      {ws_host, config} = Map.pop(config, :ws_host)
      {head, config} = Map.pop(config, :head, head)

      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(
          Upstream,
          [
            chain: chain,
            name: name,
            logs: logs,
            evidence: evidence,
            head: hex(head),
            observer: self()
          ],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      port = :ranch.get_port(ref)
      config = if ws_host, do: Map.put(config, :ws_url, "ws://#{ws_host}:#{port}"), else: config

      assert {:ok, ^name} =
               Providers.add_provider(
                 profile,
                 chain,
                 Map.merge(config, %{
                   id: name,
                   name: name,
                   priority: priority,
                   url: "http://#{host}:#{port}"
                 }),
                 validate: false
               )
    end
  end

  defp route(chain, routes), do: reload(chain, %{routes: routes})

  # Reserves one provider for the routes that name it.
  defp reserve(chain, name, routes) do
    {:ok, config} = Lasso.Config.ConfigStore.get_chain("public", chain)

    providers =
      for provider <- config.providers do
        provider = Map.from_struct(provider)
        if provider.id == name, do: Map.put(provider, :role, "reserved"), else: provider
      end

    reload(chain, %{routes: routes, providers: providers})
  end

  # Publishes the chain again with `changes` and the providers it has now.
  defp reload(chain, changes) do
    {:ok, config} = Lasso.Config.ConfigStore.get_chain("public", chain)
    providers = Enum.map(config.providers, &Map.from_struct/1)

    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        config |> Map.from_struct() |> Map.put(:providers, providers) |> Map.merge(changes)
      )

    Providers.Catalog.build_from_config()
  end

  defp get_logs(chain, filter, path \\ nil, range? \\ true) do
    number = block()["header"]["number"]

    filter =
      if range?,
        do: Map.merge(%{"fromBlock" => number, "toBlock" => number}, filter),
        else: filter

    post(chain, "eth_getLogs", [filter], path)
  end

  defp scrape do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = Finch.build(:get, "http://127.0.0.1:#{port}/metrics")
    {:ok, %{status: 200, body: body}} = Finch.request(request, Lasso.Finch)
    body
  end

  defp post(chain, method, params, path) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    path = path || "/rpc/priority/#{chain}"
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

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
