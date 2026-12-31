defmodule Lasso.LogsPrunedRefusalTest do
  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @old_logs [%{fromBlock: "0x7b", toBlock: "0x7c"}]

  # go-ethereum's refusal of logs below its pruned history.
  @pruned {200, %{code: 4444, message: "pruned history unavailable"}}

  @other_clients [
    {"reth",
     {200,
      %{
        code: 4444,
        message: "pruned history unavailable: requested 123, earliest available 500"
      }}},
    {"Erigon",
     {200,
      %{
        code: -32_000,
        message:
          "old data not available due to pruning: requested block 123, " <>
            "history is available from block 500"
      }}}
  ]

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      case request["method"] do
        "eth_chainId" ->
          reply(conn, 200, request, %{result: "0x" <> Integer.to_string(opts[:chain], 16)})

        "eth_getLogs" ->
          send(opts[:observer], {:called, opts[:name]})
          answer(conn, request, opts[:reply])

        "eth_getProof" ->
          send(opts[:observer], {:proof_requested, opts[:name], request["params"]})
          answer(conn, request, opts[:reply])

        _other ->
          reply(conn, 200, request, %{result: "0x1312d00"})
      end
    end

    defp answer(conn, request, :serve), do: reply(conn, 200, request, %{result: []})

    defp answer(conn, request, {:result, result}),
      do: reply(conn, 200, request, %{result: result})

    defp answer(conn, request, {:sleep, ms}) do
      Process.sleep(ms)
      reply(conn, 200, request, %{result: []})
    end

    defp answer(conn, request, {status, error}), do: reply(conn, status, request, %{error: error})

    defp reply(conn, status, request, payload) do
      send_resp(
        conn,
        status,
        Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
      )
    end
  end

  defmodule WSUpstream do
    def init(req, state), do: {:cowboy_websocket, req, state}
    def websocket_init(state), do: {:ok, state}

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)
      payload = Map.merge(answer(request, state), %{jsonrpc: "2.0", id: request["id"]})
      {:reply, {:text, Jason.encode!(payload)}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}
    def websocket_info(_message, state), do: {:ok, state}

    defp answer(%{"method" => "eth_chainId"}, state),
      do: %{result: "0x" <> Integer.to_string(state.chain, 16)}

    defp answer(%{"method" => "eth_subscribe"}, _state), do: %{result: "0x1"}
    defp answer(%{"method" => "eth_unsubscribe"}, _state), do: %{result: true}

    defp answer(%{"method" => "eth_getLogs"}, state) do
      send(state.observer, {:called, state.name <> ":ws"})
      {_status, error} = state.reply
      %{error: error}
    end

    defp answer(_request, _state), do: %{result: "0x1312d00"}
  end

  setup do
    chain = 740_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = ChainHelper.put_chain("public", chain, %{display_name: "Pruned logs", providers: []})
    %{chain: chain}
  end

  test "an old logs read passes three pruned refusals to reach the archive", %{chain: chain} do
    refusers =
      for priority <- 1..3 do
        add_upstream(chain, "full-#{priority}", priority, @pruned)
      end

    archive = add_upstream(chain, "archive", 4, :serve)
    await_reference_head(chain)

    response = rpc(chain, "eth_getLogs", @old_logs)
    assert %{"result" => []} = response, inspect(response)

    for refusing <- refusers, do: assert_receive({:called, ^refusing})
    assert_receive {:called, ^archive}

    attempts = response["lasso_meta"]["attempted_channels"]
    assert length(attempts) == 4, inspect(response["lasso_meta"])
    assert Jason.encode!(List.last(attempts)) =~ archive

    candidates = response["lasso_meta"]["candidate_providers"]

    assert Enum.any?(candidates, &String.starts_with?(&1, archive)),
           inspect(response["lasso_meta"])
  end

  test "a historical proof refusal falls back without penalizing the first provider", %{
    chain: chain
  } do
    # Reth v1.3.12 returns invalid params when a proof exceeds its configured window.
    # https://github.com/paradigmxyz/reth/blob/v1.3.12/crates/rpc/rpc-eth-types/src/error/mod.rs#L178-L185
    refusal =
      {200, %{code: -32_602, message: "distance to target block exceeds maximum proof window"}}

    params = ["0x0000000000000000000000000000000000000001", [], "0x1312918"]

    proof = %{
      "address" => hd(params),
      "balance" => "0x1",
      "accountProof" => [],
      "storageProof" => []
    }

    first =
      add_upstream(chain, "recent-proof", 1, refusal, %{
        capabilities: %{limits: %{history_from: %{state: %{age: 1_900_000}}}}
      })

    archive = add_upstream(chain, "archive-proof", 2, {:result, proof})
    await_reference_head(chain)

    instance = Catalog.lookup_instance_id("public", chain, first)
    assert is_binary(instance)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :failure],
        fn _event, _measurements, metadata, pid -> send(pid, {:breaker_failure, metadata}) end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert %{"result" => ^proof, "lasso_meta" => %{"attempted_channels" => [_, _]}} =
             rpc(chain, "eth_getProof", params)

    assert_receive {:proof_requested, ^first, ^params}
    assert_receive {:proof_requested, ^archive, ^params}
    refute_receive {:breaker_failure, %{instance_id: ^instance, transport: :http}}, 200
  end

  for {client, reply} <- @other_clients do
    test "an old logs read passes three #{client} pruned refusals to reach the archive", %{
      chain: chain
    } do
      reply = unquote(Macro.escape(reply))

      refusers =
        for priority <- 1..3 do
          add_upstream(chain, "full-#{priority}", priority, reply)
        end

      archive = add_upstream(chain, "archive", 4, :serve)
      await_reference_head(chain)

      assert %{"result" => []} = rpc(chain, "eth_getLogs", @old_logs)
      assert drain_calls() == refusers ++ [archive]
    end
  end

  # None of these wordings matches the pruned or archival patterns: the first two
  # are not capability refusals, and the third is one without history-loss wording.
  @unrecognised [
    {"an opaque server error", {200, %{code: -32_000, message: "upstream processing failed"}}},
    {"an inexact block-window refusal",
     {200,
      %{
        code: -32_002,
        message: "keyless requests are served for the most recent 10000 blocks only"
      }}},
    {"an old-block refusal without pruned wording",
     {200,
      %{
        code: -32_000,
        message: "history lookups for old blocks are not supported on this endpoint"
      }}}
  ]

  # Near the exact client refusals, but not one: other 4444 texts, Nethermind's capitalised
  # form, Erigon's state-read form, and wording no client sends.
  @inexact_pruned [
    {"4444 with another text", {200, %{code: 4444, message: "missing trie node"}}},
    {"capitalised 4444", {200, %{code: 4444, message: "Pruned history unavailable"}}},
    {"Erigon's state-read refusal",
     {200,
      %{
        code: -32_000,
        message:
          "Pruned history unavailable: old data not available due to pruning: " <>
            "requested block 123, history is available from block 500"
      }}},
    {"an unsent pruned wording",
     {200, %{code: -32_000, message: "history pruned for the requested block"}}}
  ]

  # Range wording that also names archive access: a broad match would free each one.
  @range_with_archive [
    {"range wording with archive text 1",
     {200,
      %{
        code: -32_000,
        message:
          "eth_getLogs is limited to 10000 blocks on the free tier; upgrade for archive access"
      }}},
    {"range wording with archive text 2",
     {200,
      %{
        code: -32_000,
        message: "requested range is too large: archive queries are not served on this plan"
      }}},
    {"range wording with archive text 3",
     {200,
      %{
        code: -32_000,
        message: "invalid block range; historical logs not indexed beyond 10000 blocks"
      }}},
    {"range wording with archive text 4",
     {200,
      %{
        code: -32_000,
        message: "exceeds limit of 10000 blocks; archive node required for older ranges"
      }}}
  ]

  @counted [
    {"a logs range limit", {200, %{code: -32_000, message: "block range too large"}}},
    {"a rate limit", {200, %{code: -32_005, message: "rate limit exceeded"}}}
    | @unrecognised ++ @inexact_pruned ++ @range_with_archive
  ]

  for {label, reply} <- @counted do
    test "#{label} spends a dispatch, so the read stops at three", %{chain: chain} do
      reply = unquote(Macro.escape(reply))

      refusers =
        for priority <- 1..3 do
          add_upstream(chain, "full-#{priority}", priority, reply)
        end

      archive = add_upstream(chain, "archive", 4, :serve)
      await_reference_head(chain)

      response = rpc(chain, "eth_getLogs", @old_logs)
      assert %{"error" => _} = response, inspect(response)

      for refusing <- refusers, do: assert_receive({:called, ^refusing})
      refute_receive {:called, ^archive}, 200
      assert length(response["lasso_meta"]["attempted_channels"]) == 3, inspect(response)
    end
  end

  test "a timeout spends a dispatch, so the read stops at three", %{chain: chain} do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, "eth_getLogs", 1_500))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)

    [{_label, filler} | _] = @unrecognised
    slow = add_upstream(chain, "slow", 1, {:sleep, 5_000})

    failing =
      for priority <- 2..3 do
        add_upstream(chain, "full-#{priority}", priority, filler)
      end

    archive = add_upstream(chain, "archive", 4, :serve)
    await_reference_head(chain)

    response = rpc(chain, "eth_getLogs", @old_logs)
    assert %{"error" => _} = response, inspect(response)

    for upstream <- [slow | failing], do: assert_receive({:called, ^upstream})
    refute_receive {:called, ^archive}, 200
    assert length(response["lasso_meta"]["attempted_channels"]) == 3, inspect(response)
  end

  test "repeated old logs reads learn the full nodes' cutoff and try the archive first", %{
    chain: chain
  } do
    refusers =
      for priority <- 1..3 do
        add_upstream(chain, "full-#{priority}", priority, @pruned)
      end

    archive = add_upstream(chain, "archive", 4, :serve)
    await_reference_head(chain)

    assert %{"result" => []} = rpc(chain, "eth_getLogs", @old_logs)
    assert drain_calls() == refusers ++ [archive]

    {outcome, walks} =
      Enum.reduce_while(1..8, {:walked, []}, fn _read, {:walked, walks} ->
        assert %{"result" => []} = rpc(chain, "eth_getLogs", @old_logs)

        case drain_calls() do
          [^archive] -> {:halt, {:archive_first, walks}}
          called -> {:cont, {:walked, [called | walks]}}
        end
      end)

    assert outcome == :archive_first, inspect(Enum.reverse(walks))
  end

  test "dual-transport full nodes each refuse once before the archive answers", %{chain: chain} do
    previous = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, previous) end)

    refusers =
      for priority <- 1..5 do
        add_dual_upstream(chain, "full-#{priority}", priority, @pruned)
      end

    archive = add_upstream(chain, "archive", 6, :serve)
    await_reference_head(chain)
    # Lets each full node's upstream socket connect, so both transports are candidates.
    Process.sleep(1_500)

    assert %{"result" => []} = rpc(chain, "eth_getLogs", @old_logs)
    called = drain_calls()

    assert Enum.map(called, &String.trim_trailing(&1, ":ws")) == refusers ++ [archive],
           inspect(called)
  end

  test "a refusal then a hung archive cut by the deadline keeps the deadline error", %{
    chain: chain
  } do
    put_logs_timeout(1_000)
    refusing = add_upstream(chain, "full", 1, @pruned)
    archive = add_upstream(chain, "archive", 2, {:sleep, 5_000})
    await_reference_head(chain)

    response = rpc(chain, "eth_getLogs", @old_logs)

    assert %{"error" => %{"code" => -32_007, "message" => "Request timeout"}} = response,
           inspect(response)

    assert %{"category" => "deadline_expired"} =
             List.last(response["lasso_meta"]["attempted_channels"])

    assert drain_calls() == [refusing, archive]
  end

  # Learned cutoffs defer full nodes without removing them, so repeated reads still ask each.
  for nodes <- [3, 6, 10] do
    test "with #{nodes} pruned nodes and no archive every old logs read asks each node once", %{
      chain: chain
    } do
      nodes = unquote(nodes)

      ids =
        for priority <- 1..nodes do
          add_upstream(chain, "full-#{priority}", priority, @pruned)
        end

      await_reference_head(chain)
      {_status, %{message: message}} = @pruned

      for _read <- 1..4 do
        assert %{"error" => %{"message" => ^message}} = rpc(chain, "eth_getLogs", @old_logs)
        assert Enum.sort(drain_calls()) == Enum.sort(ids)
      end
    end
  end

  defp put_logs_timeout(ms) do
    previous = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :method_timeouts, Map.put(previous, "eth_getLogs", ms))
    on_exit(fn -> Application.put_env(:lasso, :method_timeouts, previous) end)
  end

  defp add_dual_upstream(chain, name, priority, reply) do
    ref = {__MODULE__, :ws, chain, name}
    state = %{chain: chain, name: "#{name}-#{chain}", reply: reply, observer: self()}
    dispatch = :cowboy_router.compile([{:_, [{"/", WSUpstream, state}]}])
    {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)
    ws_url = "ws://127.0.0.1:#{:ranch.get_port(ref)}/"
    add_upstream(chain, name, priority, reply, %{ws_url: ws_url})
  end

  defp drain_calls do
    receive do
      {:called, name} -> [name | drain_calls()]
    after
      0 -> []
    end
  end

  defp await_reference_head(chain) do
    Lasso.Test.Eventually.assert_eventually(
      fn ->
        match?(
          {:ok, %{qualification: :qualified, reference_height: height}}
          when is_integer(height) and height > 0x7C,
          Lasso.Providers.HeadEvidence.snapshot("public", chain)
        )
      end,
      timeout: 30_000
    )
  end

  defp add_upstream(chain, name, priority, reply, endpoints \\ %{}) do
    id = "#{name}-#{chain}"
    ref = {__MODULE__, chain, name}

    {:ok, _} =
      Plug.Cowboy.http(
        Upstream,
        [chain: chain, name: id, reply: reply, observer: self()],
        ref: ref,
        port: 0
      )

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    assert {:ok, ^id} =
             Providers.add_provider(
               chain,
               Map.merge(endpoints, %{
                 id: id,
                 name: name,
                 priority: priority,
                 url: "http://127.0.0.1:#{:ranch.get_port(ref)}"
               }),
               validate: false
             )

    id
  end

  defp rpc(chain, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}?include_meta=body",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    assert response.status == 200
    Jason.decode!(response.body)
  end
end
