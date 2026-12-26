defmodule Lasso.Integration.LogSplitTest do
  @moduledoc """
  Wide `eth_getLogs` reads on a `log_ranges: split` chain, served by local fake upstreams that hold
  one log per block, refuse ranges wider than their own limit and count every call.
  """
  use ExUnit.Case, async: false

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Providers
  alias Lasso.RPC.ChainState
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @head 50_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]

      if method in ~w(eth_getLogs eth_getBlockByNumber),
        do: send(opts[:observer], {:upstream, opts[:name], method, request["params"]})

      case method do
        "eth_chainId" -> reply(conn, request, hex(opts[:chain]))
        "eth_blockNumber" -> reply(conn, request, hex(opts[:head]))
        "eth_getLogs" -> logs(conn, request, opts)
        "eth_getBlockByNumber" -> header(conn, request, opts)
        _other -> reply(conn, request, nil)
      end
    end

    # Every log read reports how many of this upstream's log reads are in flight as it arrives.
    # With `alone`, a call that arrives while another is answered gets 429.
    defp logs(conn, request, opts) do
      send(opts[:observer], {:in_flight, opts[:name], :atomics.add_get(opts[:in_flight], 1, 1)})

      try do
        alone(conn, request, opts)
      after
        :atomics.sub(opts[:in_flight], 1, 1)
      end
    end

    defp alone(conn, request, opts) do
      case opts[:alone] do
        nil ->
          answer(conn, request, opts)

        calls ->
          if :atomics.add_get(calls, 1, 1) > 1 do
            :atomics.sub(calls, 1, 1)
            rate_limited(conn)
          else
            try do
              answer(conn, request, opts)
            after
              :atomics.sub(calls, 1, 1)
            end
          end
      end
    end

    defp rate_limited(conn),
      do: conn |> put_resp_header("retry-after", "30") |> send_resp(429, "Too Many Requests")

    defp answer(conn, request, opts) do
      [%{"fromBlock" => from, "toBlock" => to}] = request["params"]
      {from, to} = {number(from), number(to)}
      delay = opts[:delay].(from, to)
      Process.sleep(delay)
      if delay > 0, do: send(opts[:observer], {:answered, opts[:name], from})

      fail = opts[:fail].(from, to)

      cond do
        fail == :rate ->
          rate_limited(conn)

        fail == :final ->
          error(conn, request, -32_602, "invalid params")

        fail == :size ->
          size_refused(conn, request)

        match?({:error, _code, _message}, fail) ->
          {:error, code, message} = fail
          error(conn, request, code, message)

        match?({:status, _status, _code, _message}, fail) ->
          {:status, status, code, message} = fail
          body = %{jsonrpc: "2.0", id: request["id"], error: %{code: code, message: message}}

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(body))

        fail ->
          send_resp(conn, 503, "unavailable")

        to - from + 1 > opts[:span] ->
          error(conn, request, -32_000, "block range too large, max is #{opts[:span]}")

        opts[:too_many].(from, to) ->
          error(conn, request, -32_005, "query returned more than 10000 results")

        true ->
          send(opts[:observer], {:served, opts[:name], from, to})
          rows = for n <- opts[:rows].(from, to), do: log(n, opts[:row_hashes].(n), opts[:data])

          if opts[:body],
            do: send_resp(conn, 200, opts[:body].(Jason.encode!(request["id"]), rows)),
            else: reply(conn, request, rows)
      end
    end

    # A size refusal that names no limit, as some providers send it.
    defp size_refused(conn, request) do
      body = %{
        jsonrpc: "2.0",
        id: request["id"],
        error: %{code: -32_602, message: "block range too large"}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(400, Jason.encode!(body))
    end

    defp header(conn, request, opts) do
      [n, _full] = request["params"]
      n = number(n)
      opts[:on_header].()

      # A provider whose head is behind may answer with its own newest block instead.
      shown = n - opts[:header_behind]

      if opts[:null_header].(n),
        do: reply(conn, request, nil),
        else: reply(conn, request, %{"number" => hex(shown), "hash" => opts[:hashes].(shown)})
    end

    def log(n, hash, data \\ "0x"),
      do: %{
        "address" => "0x" <> String.duplicate("aa", 20),
        "topics" => [],
        "data" => data,
        "blockNumber" => hex(n),
        "blockHash" => hash,
        "transactionHash" => "0x" <> String.duplicate("bb", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }

    def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
    def number("0x" <> hex), do: String.to_integer(hex, 16)

    defp reply(conn, request, result),
      do:
        send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))

    defp error(conn, request, code, message),
      do:
        send_resp(
          conn,
          200,
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: request["id"],
            error: %{code: code, message: message}
          })
        )
  end

  defmodule HeldLeases do
    @behaviour Lasso.RPC.ProviderCapacity

    def acquire(:dispatch, _facts) do
      {held, observer} = :persistent_term.get(__MODULE__)
      send(observer, {:leases, :atomics.add_get(held, 1, 1)})
      {:ok, :lease}
    end

    def acquire(_kind, _facts), do: {:ok, nil}

    def release(:lease) do
      {held, _observer} = :persistent_term.get(__MODULE__)
      :atomics.sub(held, 1, 1)
      :ok
    end
  end

  setup do
    chain = 840_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    %{chain: chain}
  end

  test "a range no provider takes whole is read as pieces and joined in block order", %{
    chain: chain
  } do
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}])
    test = self()
    handler = "log-split-#{chain}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :log_split],
      fn _event, totals, meta, _config -> send(test, {:log_split, totals, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    response = get_logs(chain, 10_001, 13_000)

    assert Enum.map(response["result"], & &1["blockNumber"]) ==
             Enum.map(10_001..13_000, &Upstream.hex/1)

    assert_receive {:log_split, %{pieces: 3, sends: 5, most_in_flight: 3}, %{outcome: :served}}

    calls = calls()
    assert length(for {_name, "eth_getLogs", _params} <- calls, do: :piece) == 3
    assert length(for {_name, "eth_getBlockByNumber", _params} <- calls, do: :header) == 2
  end

  test "a read served in pieces after a refused whole send is one client request, a success",
       %{chain: chain} do
    test = self()
    handler = "log-split-requests-#{chain}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :request, :stop],
      fn _event, _measurements, meta, _config ->
        if meta.chain_id == chain,
          do: send(test, {:request, meta.method, meta.request_origin, meta.result})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    whole_refused = fn from, to -> if to - from + 1 == 30_000, do: :size, else: false end
    start(chain, "split", [{"a", 100_000, rows: sparse(), declare: false, fail: whole_refused}])

    assert %{"result" => rows} = get_logs(chain, 15_001, 45_000)
    assert length(rows) == 30
    Process.sleep(200)
    requests = requests()

    assert [{"eth_getLogs", :success}] = for({m, :client, result} <- requests, do: {m, result})

    # Every call after the refused whole send is a piece or header read, recorded as the
    # system's; the whole send is recorded as no request at all.
    reads =
      for {m, :system, _result} <- requests, m in ~w(eth_getLogs eth_getBlockByNumber), do: m

    assert length(reads) == length(calls()) - 1
  end

  describe "the Outcome hook" do
    setup do
      test = self()
      previous = Application.fetch_env(:lasso, :outcome_callback)
      Application.put_env(:lasso, :outcome_callback, &send(test, {:outcome, &1}))

      on_exit(fn ->
        case previous do
          {:ok, callback} -> Application.put_env(:lasso, :outcome_callback, callback)
          :error -> Application.delete_env(:lasso, :outcome_callback)
        end
      end)
    end

    test "gets one billable Outcome for a split read, with every send it started", %{
      chain: chain
    } do
      start(chain, "split", [{"a", 1_000}, {"b", 1_000}])

      assert length(get_logs(chain, 10_001, 13_000)["result"]) == 3_000
      outcome = only_outcome(chain)
      sends = length(calls())

      assert %{
               origin: :client,
               billable?: true,
               ending: :upstream_success,
               upstream_kind: :success,
               served_provider: nil,
               attempts: ^sends,
               dispatch_certainty: :dispatched,
               log_split: %{sends: ^sends, comparison_sends: 0, pieces: [_, _, _]}
             } = outcome
    end

    test "gets a failed split read as not billable, with its sends", %{chain: chain} do
      test = self()
      handler = "log-split-outcome-#{chain}"

      :telemetry.attach(
        handler,
        [:lasso, :rpc, :log_split],
        fn _event, totals, _meta, _config -> send(test, {:log_split, totals}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      start(chain, "split", [{"a", 1_000, fail: :always}, {"b", 1_000, fail: :always}])

      assert get_logs(chain, 10_001, 13_000)["error"]
      assert_receive {:log_split, %{sends: sends, peer_sends: peer_sends}}
      assert sends > 0

      assert %{
               billable?: false,
               served_provider: nil,
               attempts: attempts,
               dispatch_certainty: :indeterminate
             } = only_outcome(chain)

      assert attempts == sends + peer_sends
    end

    test "gets a read sent whole as it would without splitting", %{chain: chain} do
      start(chain, "split", [{"a", 5_000}, {"b", 1_000}])

      assert length(get_logs(chain, 10_001, 13_000)["result"]) == 3_000
      outcome = only_outcome(chain)

      assert %{
               billable?: true,
               ending: :upstream_success,
               upstream_kind: :success,
               served_provider: "a",
               attempts: 1
             } = outcome

      refute Map.has_key?(outcome, :log_split)
    end
  end

  test "with log_ranges off the same read is refused with zero calls", %{chain: chain} do
    start(chain, "single", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]["code"] == -32_005
    assert calls() == []
  end

  test "a read one provider takes whole is sent whole, once", %{chain: chain} do
    start(chain, "split", [{"a", 5_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert length(response["result"]) == 3_000
    assert [{"a", "eth_getLogs", _params}] = calls()
  end

  test "a split read reads its last block's hash before and after the pieces", %{
    chain: chain
  } do
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    headers = for {_name, "eth_getBlockByNumber", params} <- calls(), do: params
    assert headers == [[Upstream.hex(@head), false], [Upstream.hex(@head), false]]
  end

  test "a first header read with no block is read once more from another provider", %{
    chain: chain
  } do
    calls = :atomics.new(1, [])
    first = fn _n -> :atomics.add_get(calls, 1, 1) == 1 end
    start(chain, "split", [{"a", 1_000, null_header: first}, {"b", 1_000, null_header: first}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    headers = for {name, "eth_getBlockByNumber", _params} <- calls(), do: name
    assert [first, second, _closing] = headers
    assert first != second
  end

  test "pieces that together pass one answer's byte limit get the error a whole read that large gets",
       %{chain: chain} do
    # About 6 MB a piece of 1,000 rows, so two pieces fit one answer and three do not.
    start(chain, "split", [{"a", 1_000, data: "0x" <> String.duplicate("ab", 3_000)}])
    baseline = UpstreamAdmission.stats().response_bytes

    assert length(get_logs(chain, 10_001, 12_000)["result"]) == 2_000
    assert settled?(fn -> UpstreamAdmission.stats().response_bytes == baseline end)

    response = get_logs(chain, 10_001, 13_000)
    assert %{"code" => -32_005} = response["error"]
    refute response["result"]
    assert settled?(fn -> UpstreamAdmission.stats().response_bytes == baseline end)
  end

  test "a newest piece read once more counts its bytes once", %{chain: chain} do
    # About 5 MB a piece of 1,000 rows: three pieces fit one answer, and four would not. The
    # newest piece is read twice because a's newest block changes after a served it.
    data = "0x" <> String.duplicate("ab", 2_250)
    headers = :atomics.new(1, [])

    moving = fn n ->
      if n == @head and :atomics.add_get(headers, 1, 1) > 1,
        do: canonical(n + 7_000_000),
        else: canonical(n)
    end

    start(chain, "split", [
      {"a", 1_000, data: data, hashes: moving, row_hashes: &canonical/1},
      {"b", 1_000, data: data}
    ])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
  end

  test "a served read with nothing cancelled counts exactly the sends that went out",
       %{chain: chain} do
    watch_totals(chain)
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}])

    assert length(get_logs(chain, 10_001, 13_000)["result"]) == 3_000
    {sends, _served} = read_calls()

    assert_received {:log_split, %{sends: counted}, %{outcome: :served}}
    assert counted == sends
    assert sends == 5
  end

  test "a split read stops, sending nothing more, once its caller has gone", %{chain: chain} do
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 400 end}])
    caller = spawn(fn -> Process.sleep(:infinity) end)

    spawn(fn ->
      Process.sleep(200)
      Process.exit(caller, :kill)
    end)

    filter = %{"fromBlock" => Upstream.hex(10_001), "toBlock" => Upstream.hex(16_000)}
    opts = %RequestOptions{timeout_ms: 5_000, strategy: :priority, ingress_transport: :ws}

    {elapsed_us, result} =
      :timer.tc(fn ->
        scope = ExecutionScope.monitored(self(), caller)
        RequestPipeline.execute_owned(scope, chain, "eth_getLogs", [filter], opts)
      end)

    assert {:error, %JError{category: :cancelled}, _ctx} = result
    assert elapsed_us < 400_000

    # Six pieces at four at once: only the first four were ever sent.
    Process.sleep(1_000)
    assert length(for {_name, "eth_getLogs", _params} <- calls(), do: :piece) == 4
  end

  test "a piece no provider can serve fails the whole read, never a shorter list", %{
    chain: chain
  } do
    start(chain, "split", [{"a", 1_000, fail: :always}, {"b", 1_000, fail: :always}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]
    refute response["result"]
  end

  test "a piece one provider fails is served by another, and the read stays whole", %{
    chain: chain
  } do
    start(chain, "split", [{"a", 1_000, fail: fn from, _to -> from == 11_001 end}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 13_000)

    assert Enum.map(response["result"], & &1["blockNumber"]) ==
             Enum.map(10_001..13_000, &Upstream.hex/1)

    second = Upstream.hex(11_001)
    served = for {name, "eth_getLogs", [%{"fromBlock" => ^second}]} <- calls(), do: name
    assert served == ["a", "b"]
    assert response["lasso_meta"]["log_split"]["pieces"] == ["a", "b", "a"]
  end

  test "rows outside their piece never reach the client", %{chain: chain} do
    outside = fn from, to -> Enum.concat(from..to, [to + 1]) end
    start(chain, "split", [{"a", 1_000, rows: outside}, {"b", 1_000, rows: outside}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]
    refute response["result"]
  end

  test "under verify_logs full every piece is compared with another operator", %{chain: chain} do
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}], "full")

    response = get_logs(chain, 10_001, 13_000)

    assert Enum.map(response["result"], & &1["blockNumber"]) ==
             Enum.map(10_001..13_000, &Upstream.hex/1)

    assert pieces_sent() == %{
             Upstream.hex(10_001) => ["a", "b"],
             Upstream.hex(11_001) => ["a", "b"],
             Upstream.hex(12_001) => ["a", "b"]
           }
  end

  test "a piece missing a log is never served short", %{chain: chain} do
    short = fn from, to -> Enum.reject(from..to, &(&1 == 11_500)) end
    start(chain, "split", [{"a", 1_000, rows: short}, {"b", 1_000}], "full")

    response = get_logs(chain, 10_001, 13_000)

    case response do
      %{"result" => rows} ->
        assert Enum.map(rows, & &1["blockNumber"]) == Enum.map(10_001..13_000, &Upstream.hex/1)

      %{"error" => _error} ->
        :ok
    end
  end

  test "a read's own sends stay within its pieces and four spare", %{chain: chain} do
    start(chain, "split", [
      {"a", 1_000, fail: :always},
      {"b", 1_000, fail: :always},
      {"c", 1_000}
    ])

    response = get_logs(chain, 10_001, 13_000)

    case response do
      %{"result" => rows} -> assert length(rows) == 3_000
      %{"error" => _error} -> refute response["result"]
    end

    assert length(for {_name, "eth_getLogs", _params} <- calls(), do: :send) <= 3 + 4
  end

  test "a read needing more pieces than allowed is refused with zero calls", %{chain: chain} do
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}])

    response = get_logs(chain, 10_001, 50_000)

    assert response["error"]["code"] == -32_005
    assert calls() == []
  end

  test "a piece too large to answer is halved and the read stays whole", %{chain: chain} do
    dense = fn from, to -> from <= 10_500 and to >= 10_500 and to - from + 1 > 600 end
    start(chain, "split", [{"a", 1_000, too_many: dense}])

    response = get_logs(chain, 10_001, 13_000)

    assert Enum.map(response["result"], & &1["blockNumber"]) ==
             Enum.map(10_001..13_000, &Upstream.hex/1)

    sent = pieces_sent()
    assert sent[Upstream.hex(10_001)] == ["a", "a"]
    assert sent[Upstream.hex(10_501)] == ["a"]
  end

  test "a read whose providers all rest gets the rate error with its retry time, and no send",
       %{chain: chain} do
    start(chain, "split", [{"a", 1_000, fail: :rate}, {"b", 1_000, fail: :rate}])

    assert get_logs(chain, 10_001, 13_000)["error"]
    flush()

    response = get_logs(chain, 10_001, 13_000)

    assert %{"code" => -32_005, "data" => %{"retry_after_ms" => retry}} = response["error"]
    assert retry > 1_000
    assert calls() == []
  end

  test "a piece still too large when the allowance leaves no room to halve it fails the read",
       %{chain: chain} do
    dense = fn from, to -> from <= 10_500 and to >= 10_500 and to - from + 1 > 100 end
    start(chain, "split", [{"a", 1_000, too_many: dense}])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]["code"] == -32_005
    refute response["result"]
    assert length(for {_name, "eth_getLogs", _params} <- calls(), do: :send) <= 3 + 4
  end

  test "a range older than every provider's history is refused as a whole read is, with zero calls",
       %{chain: chain} do
    start(chain, "split", [
      {"a", 1_000, history: %{block: 20_000}},
      {"b", 1_000, history: %{block: 20_000}}
    ])

    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]["message"] =~ "older than the history"
    assert calls() == []
  end

  test "a read more than half its providers' full request budgets cover gets the range error naming the width they do, with zero calls",
       %{chain: chain} do
    budget = %{requests_per_second: 1 / 86_400, burst: 4}

    start(chain, "split", [
      {"a", 1_000, budget: budget},
      {"b", 1_000, budget: budget},
      {"c", 1_000, history: %{block: 30_000}}
    ])

    response = get_logs(chain, 10_001, 20_000)

    assert %{"code" => -32_005, "data" => %{"max_block_range" => 4_000}} = response["error"]
    assert calls() == []
  end

  test "a split read never takes more than half of what a budget holds, so a narrow read beside it is served",
       %{chain: chain} do
    start(chain, "split", [
      {"a", 1_000, budget: %{requests_per_second: 10, burst: 20}, delay: fn _from, _to -> 300 end}
    ])

    wide = Task.async(fn -> get_logs(chain, 10_001, 40_000) end)
    Process.sleep(150)

    assert length(get_logs(chain, 45_001, 45_010)["result"]) == 10

    assert %{"code" => -32_005, "data" => %{"max_block_range" => 10_000}} =
             Task.await(wide)["error"]

    assert length(get_logs(chain, 10_001, 20_000)["result"]) == 10_000
  end

  test "split reads share four places per provider: two wide reads at once keep at most four of its pieces in flight",
       %{chain: chain} do
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 200 end}])

    responses =
      [10_001, 20_001]
      |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 5_999) end) end)
      |> Task.await_many(15_000)

    for response <- responses, do: assert(length(response["result"]) == 6_000)
    assert most_in_flight("a") == 4
  end

  test "a place freed as its piece's process ends goes to the next read", %{chain: chain} do
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 1_000 end}])
    caller = spawn(fn -> Process.sleep(:infinity) end)
    filter = %{"fromBlock" => Upstream.hex(10_001), "toBlock" => Upstream.hex(16_000)}
    opts = %RequestOptions{timeout_ms: 5_000, strategy: :priority, ingress_transport: :ws}

    spawn(fn ->
      Process.sleep(200)
      Process.exit(caller, :kill)
    end)

    scope = ExecutionScope.monitored(self(), caller)

    assert {:error, %JError{category: :cancelled}, _ctx} =
             RequestPipeline.execute_owned(scope, chain, "eth_getLogs", [filter], opts)

    assert length(get_logs(chain, 20_001, 23_000)["result"]) == 3_000
  end

  test "a large read's pieces queue behind a small read's, never ahead of them", %{chain: chain} do
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 300 end}])
    test = self()

    for {from, to} <- [{10_001, 20_000}, {30_001, 32_000}] do
      spawn(fn ->
        response = get_logs(chain, from, to)
        send(test, {:done, from, length(response["result"])})
      end)

      Process.sleep(50)
    end

    assert_receive {:done, 30_001, 2_000}, 5_000
    refute_received {:done, 10_001, _rows}
    assert_receive {:done, 10_001, 10_000}, 5_000
  end

  test "with every place free a read's pieces stay on its first provider", %{chain: chain} do
    watch_totals(chain)
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 100 end}, {"b", 1_000}])

    assert length(get_logs(chain, 10_001, 14_000)["result"]) == 4_000
    assert pieces_sent() |> Map.values() |> List.flatten() |> Enum.uniq() == ["a"]
    assert_received {:log_split, %{moved: 0}, %{outcome: :served}}
  end

  test "five reads at once are served by two providers at 300 ms, never more than four in flight on either",
       %{chain: chain} do
    watch_breaker_failures(chain)
    watch_totals(chain)
    slow = fn _from, _to -> 300 end
    start(chain, "split", [{"a", 1_000, delay: slow}, {"b", 1_000, delay: slow}])

    responses =
      for(n <- 1..5, do: n * 8_000 - 7_999)
      |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 7_999) end) end)
      |> Task.await_many(15_000)

    for response <- responses, do: assert(length(response["result"]) == 8_000)
    assert most_in_flight("a") == 4
    assert most_in_flight("b") == 4
    moved = for _read <- 1..5, do: receive_moved()
    assert Enum.sum(moved) > 0
    refute_received {:breaker_failure, _meta}
    _earlier = calls()

    assert length(get_logs(chain, 45_001, 48_000)["result"]) == 3_000
    assert Enum.uniq(List.flatten(Map.values(pieces_sent()))) == ["a"]
  end

  test "under verify_logs full a moved piece passes over its comparison's operator for another, and every read stays compared",
       %{chain: chain} do
    slow = fn _from, _to -> 300 end

    start(
      chain,
      "split",
      [
        {"a", 1_000, delay: slow},
        {"b", 1_000, delay: slow, host: "b.op"},
        {"c", 1_000, delay: slow, host: "c.op"},
        {"d", 1_000}
      ],
      "full"
    )

    responses = five_reads(chain)

    for response <- responses do
      assert length(response["result"]) == 8_000
      assert response["lasso_meta"]["log_split"]["comparison"] == "compared"
    end

    refute ["b", "c"] in Map.values(pieces_sent())
  end

  test "under verify_logs full a moved piece never goes to its comparison's operator, even when only that operator has room: it waits, and every read stays compared",
       %{chain: chain} do
    slow = fn _from, _to -> 300 end

    start(
      chain,
      "split",
      [
        {"a", 1_000, delay: slow},
        {"b", 1_000, delay: slow, host: "b.op"},
        {"c", 1_000, delay: slow, host: "c.op"}
      ],
      "full"
    )

    for response <- five_reads(chain) do
      assert length(response["result"]) == 8_000
      assert response["lasso_meta"]["log_split"]["comparison"] == "compared"
    end

    refute ["b", "c"] in Map.values(pieces_sent())
  end

  test "a piece waiting for a place holds no capacity lease, so a provider's leases stay with the pieces sending",
       %{chain: chain} do
    previous = Application.get_env(:lasso, :provider_capacity)
    :persistent_term.put(__MODULE__.HeldLeases, {:atomics.new(1, signed: true), self()})
    Application.put_env(:lasso, :provider_capacity, __MODULE__.HeldLeases)
    on_exit(fn -> Application.put_env(:lasso, :provider_capacity, previous) end)
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 300 end}])

    responses =
      [10_001, 20_001]
      |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 7_999) end) end)
      |> Task.await_many(15_000)

    for response <- responses, do: assert(length(response["result"]) == 8_000)
    assert most_leases() in 4..6
  end

  for {label, b} <- [
        {"can't take the piece's width", {"b", 100}},
        {"holds no history for the range", {"b", 1_000, history: %{block: 30_000}}}
      ] do
    test "a free provider that #{label} never takes a piece: the pieces wait for the first",
         %{chain: chain} do
      watch_totals(chain)

      start(chain, "split", [
        {"a", 1_000, delay: fn _from, _to -> 100 end},
        unquote(Macro.escape(b))
      ])

      responses =
        [1, 8_001]
        |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 7_999) end) end)
        |> Task.await_many(15_000)

      for response <- responses, do: assert(length(response["result"]) == 8_000)
      assert most_in_flight("a") == 4
      assert pieces_sent() |> Map.values() |> List.flatten() |> Enum.uniq() == ["a"]
      assert [0, 0] == [receive_moved(), receive_moved()]
    end
  end

  test "two reads planning at once share half of a provider's budget: the second gets the rate error naming the refill",
       %{chain: chain} do
    start(chain, "split", [
      {"a", 1_000, budget: %{requests_per_second: 0.01, burst: 20}},
      {"c", 1_000, history: %{block: 30_000}}
    ])

    responses =
      [10_001, 20_001]
      |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 7_999) end) end)
      |> Task.await_many(15_000)

    assert [served] = for(%{"result" => rows} <- responses, do: rows)
    assert length(served) == 8_000

    assert [%{"code" => -32_005, "data" => %{"retry_after_ms" => retry}}] =
             for(%{"error" => error} <- responses, do: error)

    assert retry > 100_000
    assert length(for {_name, "eth_getLogs", _params} <- calls(), do: :piece) == 8
  end

  test "a read whose own process is killed after its charge gives back the sends it never made",
       %{chain: chain} do
    slow_first = fn from, _to -> if from < 30_000, do: 1_000, else: 0 end

    start(chain, "split", [
      {"a", 1_000, budget: %{requests_per_second: 0.01, burst: 30}, delay: slow_first},
      {"c", 1_000, history: %{block: 45_000}}
    ])

    filter = %{"fromBlock" => Upstream.hex(10_001), "toBlock" => Upstream.hex(22_000)}
    opts = %RequestOptions{timeout_ms: 5_000, strategy: :priority, ingress_transport: :ws}

    test = self()

    root =
      spawn(fn ->
        scope = ExecutionScope.monitored(self(), test)
        RequestPipeline.execute_owned(scope, chain, "eth_getLogs", [filter], opts)
      end)

    Process.sleep(200)
    Process.exit(root, :kill)
    Process.sleep(100)

    assert length(get_logs(chain, 30_001, 40_000)["result"]) == 10_000
  end

  test "a piece that fails for good answers at once with its provider's error and cancels the pieces still running",
       %{chain: chain} do
    slow = fn from, _to -> if from == 12_001, do: 200, else: 1_000 end
    final = fn from, _to -> if from == 12_001, do: :final, else: false end
    start(chain, "split", [{"a", 1_000, fail: final, delay: slow}, {"b", 1_000, delay: slow}])

    watch_totals(chain)

    # The failure comes back after every sibling's request has gone out, so no sibling is
    # cancelled between being counted and reaching the upstream, and the count is exact.
    for _read <- 1..3 do
      {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, 10_001, 13_000) end)

      assert %{"code" => -32_602} = response["error"]
      refute response["result"]
      assert elapsed_us < 1_000_000
      Process.sleep(1_200)
      calls = calls()
      assert length(for {_name, "eth_getLogs", _params} <- calls, do: :send) == 3
      assert_received {:answered, "a", 12_001}
      refute_received {:answered, _name, _from}
      assert_received {:log_split, %{sends: sends, peer_sends: 0}, %{outcome: :error}}
      assert sends == length(calls)
    end
  end

  test "a comparison sent before its piece is cancelled is counted", %{chain: chain} do
    # The oldest piece is answered at once by a and compared on b, which is slow; the newest
    # fails for good on a while that comparison is out.
    final = fn from, _to -> if from == 12_001, do: :final, else: false end
    a_delay = fn from, _to -> if from == 12_001, do: 300, else: 0 end
    b_delay = fn _from, _to -> 1_000 end

    start(
      chain,
      "split",
      [{"a", 1_000, fail: final, delay: a_delay}, {"b", 1_000, delay: b_delay}],
      "full"
    )

    watch_totals(chain)
    response = get_logs(chain, 10_001, 13_000)

    assert response["error"]
    Process.sleep(1_200)
    calls = calls()
    compared = for {"b", "eth_getLogs", _params} <- calls, do: :compared
    own = for {"a", _method, _params} <- calls, do: :sent

    assert compared != []
    assert_received {:log_split, %{sends: sends, peer_sends: peer_sends}, %{outcome: :error}}
    assert {sends, peer_sends} == {length(own), length(compared)}
  end

  test "one provider that refuses a second call at once serves the read whole or answers its rate error, then rests",
       %{chain: chain} do
    start(chain, "split", [{"a", 1_000, alone: true, delay: fn _from, _to -> 200 end}])

    response = get_logs(chain, 10_001, 13_000)

    case response do
      %{"result" => rows} ->
        assert length(rows) == 3_000

      %{"error" => error} ->
        assert error["code"] == -32_005
        assert error["data"]["retry_after_ms"] > 0
    end

    assert length(for {_name, "eth_getLogs", _params} <- calls(), do: :send) <= 3 + 4

    assert get_logs(chain, 10_001, 13_000)["error"]["code"] == -32_005
    assert calls() == []
  end

  # Nothing declared: one provider rate-limits every log read, one refuses past 10,000 blocks,
  # one serves 100,000. A refusal ends a read only when no provider is left to try.
  @undeclared %{
    "rated" => [fail: :rate, declare: false],
    "narrow" => [declare: false],
    "wide" => [declare: false]
  }
  @spans %{"rated" => 100_000, "narrow" => 10_000, "wide" => 100_000}

  for mode <- ["single", "split"],
      order <- [
        ~w(rated narrow wide),
        ~w(rated wide narrow),
        ~w(narrow rated wide),
        ~w(narrow wide rated),
        ~w(wide rated narrow),
        ~w(wide narrow rated)
      ] do
    @order order
    @mode mode
    test "undeclared limits, #{mode}, #{Enum.join(order, " then ")}: ten reads all served whole",
         %{chain: chain} do
      sparse = fn from, to -> Enum.filter(from..to, &(rem(&1, 1_000) == 0)) end

      start(
        chain,
        @mode,
        for(name <- @order, do: {name, @spans[name], [rows: sparse] ++ @undeclared[name]})
      )

      for read <- 1..10 do
        response = get_logs(chain, 5_001, 45_000)

        assert %{"result" => rows} = response, "read #{read}: #{inspect(response["error"])}"
        assert length(rows) == 40, "read #{read}"
      end
    end
  end

  for {label, providers} <- [
        {"alone", [{"f", :flaky}]},
        {"before a rate-limited one", [{"f", :flaky}, {"r", :rated}]},
        {"after a rate-limited one", [{"r", :rated}, {"f", :flaky}]}
      ] do
    @providers providers
    test "a provider refusing wide reads at random, #{label}: each read served whole within 36 sends, or refused naming only a width it served",
         %{chain: chain} do
      watch_totals(chain)

      start(
        chain,
        "split",
        for {name, kind} <- @providers do
          fail = if kind == :flaky, do: flaky(name), else: :rate
          {name, 100_000, rows: sparse(), fail: fail, declare: false}
        end
      )

      for read <- 1..10 do
        response = get_logs(chain, 15_001, 45_000)
        {sends, served} = read_calls()

        case response do
          %{"result" => rows} ->
            assert length(rows) == 30, "read #{read}"

          %{
            "error" =>
              %{"code" => -32_005, "data" => %{"reason" => "log_range_too_large"}} = error
          } ->
            width = error["data"]["max_block_range"]
            assert width == nil or width in served, "read #{read}: #{inspect(error)}"
        end

        assert sends <= 36, "read #{read}"
      end
    end
  end

  test "a provider refusing every width: the range error after at most 36 sends, naming no width",
       %{chain: chain} do
    watch_totals(chain)
    start(chain, "split", [{"z", 100_000, fail: fn _from, _to -> :size end, declare: false}])

    response = get_logs(chain, 15_001, 45_000)
    Process.sleep(1_000)
    {sends, served} = read_calls()

    assert %{"code" => -32_005, "data" => data} = response["error"]
    refute Map.has_key?(data, "max_block_range")
    assert served == []
    assert_received {:log_split, %{sends: counted}, %{outcome: :error}}

    # A send counts as it goes out. The refusal ends the read while up to three siblings are in
    # flight; one ended in the instant between being counted and its bytes leaving counts too.
    assert sends <= counted and counted <= sends + 3
    assert counted <= 36
  end

  test "a read refused for size names the widest width it served", %{chain: chain} do
    around = fn from, to -> if from <= 40_000 and to >= 40_000, do: :size, else: false end
    start(chain, "split", [{"a", 100_000, rows: sparse(), fail: around, declare: false}])

    response = get_logs(chain, 15_001, 45_000)
    {_sends, served} = read_calls()

    assert %{"code" => -32_005, "data" => %{"max_block_range" => 15_000}} = response["error"]
    assert 15_000 in served
  end

  test "a provider refusing every width spends none of the sends another provider's pieces need",
       %{chain: chain} do
    start(chain, "split", [
      {"z", 100_000, fail: fn _from, _to -> :size end, declare: false},
      {"c", 10_000, rows: sparse(), declare: false}
    ])

    response = get_logs(chain, 15_001, 45_000)
    {sends, _served} = read_calls()

    assert %{"result" => rows} = response
    assert length(rows) == 30
    assert sends <= 20
  end

  test "a size refusal teaches no later read: the same width is sent whole again",
       %{chain: chain} do
    refused = :atomics.new(1, [])

    fail = fn from, to ->
      if to - from + 1 == 3_000 and :atomics.add_get(refused, 1, 1) == 1, do: :size, else: false
    end

    start(chain, "split", [{"a", 100_000, fail: fail, declare: false}])

    assert length(get_logs(chain, 10_001, 13_000)["result"]) == 3_000
    flush()

    assert length(get_logs(chain, 20_001, 23_000)["result"]) == 3_000
    sent = for {"a", "eth_getLogs", [filter]} <- calls(), do: filter

    assert [%{"fromBlock" => from, "toBlock" => to}] = sent
    assert {from, to} == {Upstream.hex(20_001), Upstream.hex(23_000)}
  end

  test "a piece started late in a read gets its share of the time left, not less",
       %{chain: chain} do
    # The whole send is refused after 1.5 s; each piece then takes 0.8 s, more than a piece would
    # have if its time were counted from the caller's start.
    slow = fn from, to -> if to - from + 1 == 30_000, do: 1_500, else: 800 end
    whole_refused = fn from, to -> if to - from + 1 == 30_000, do: :size, else: false end

    start(chain, "split", [
      {"a", 100_000, rows: sparse(), declare: false, delay: slow, fail: whole_refused},
      {"b", 10_000, rows: sparse(), declare: false}
    ])

    {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, 15_001, 45_000) end)

    assert %{"result" => rows} = response
    assert length(rows) == 30
    assert elapsed_us > 1_500_000
  end

  # The whole send and its failover end at 60 % of the read's 5 s, 3 s, and its first try gets
  # 60 % of that. Provider a would answer the whole range, correctly, at 3.5 s; long before, the
  # read has dropped that send and read the range as pieces from b, and the client gets that one
  # answer.
  test "a healthy whole answer after the whole send's share of the time is dropped for the pieces'",
       %{chain: chain} do
    watch_totals(chain)
    slow_whole = fn from, to -> if to - from + 1 == 30_000, do: 3_500, else: 0 end

    start(chain, "split", [
      {"a", 100_000, rows: sparse(), declare: false, delay: slow_whole},
      {"b", 10_000, rows: sparse(), declare: false}
    ])

    {elapsed_us, response} = :timer.tc(fn -> get_logs(chain, 15_001, 45_000) end)

    assert %{"result" => rows} = response
    assert Enum.map(rows, & &1["blockNumber"]) == Enum.map(16_000..45_000//1_000, &Upstream.hex/1)
    assert elapsed_us < 3_000_000
    assert_received {:log_split, _totals, %{outcome: :served}}
    pieces = for {"b", "eth_getLogs", _params} <- calls(), do: :piece
    assert pieces != []
  end

  # Provider a answers no log read inside the read's 5 s. Each attempt gets the first try's share
  # of the time left, so the pieces a holds time out with time to spare, and b serves them all,
  # the newest with both of its headers.
  test "a provider that hangs costs one attempt, not the read", %{chain: chain} do
    start(chain, "split", [{"a", 1_000, delay: fn _from, _to -> 8_000 end}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert response["lasso_meta"]["log_split"]["pieces"] == ["b", "b", "b"]
  end

  # Both providers take the range whole and answer it slowly. No timeout on the whole send
  # could become pieces, so it keeps the full deadline, as with splitting off.
  test "a slow whole answer that no pieces could replace keeps the full deadline", %{chain: chain} do
    slow = fn _from, _to -> 2_500 end
    start(chain, "split", [{"a", 3_000, delay: slow}, {"b", 3_000, delay: slow}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert response["lasso_meta"]["log_split"] == nil
  end

  test "a slow whole answer from the only provider keeps the full deadline", %{chain: chain} do
    start(chain, "split", [{"a", 3_000, delay: fn _from, _to -> 2_500 end}])

    assert length(get_logs(chain, @head - 2_999, @head)["result"]) == 3_000
  end

  # a takes the range whole but hangs; b takes pieces. The whole send is cut to its share so the
  # pieces keep the rest, and the cut counts against no one: our cut is no failure of a.
  test "a whole send that hangs where pieces can follow is cut, and the cut is no failure",
       %{chain: chain} do
    watch_breaker_failures(chain)
    watch_attempts(chain)
    start(chain, "split", [{"a", 3_000, delay: fn _from, _to -> 8_000 end}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert response["lasso_meta"]["log_split"]["pieces"] == ["b", "b", "b"]
    assert_receive {:attempt, %{provider_id: "a", outcome: :cancelled}}, 2_000
    refute_receive {:attempt, %{provider_id: "a", outcome: :deadline}}, 500
    refute_received {:breaker_failure, _meta}
  end

  # The price of the cut: a healthy whole answer that comes after the share, where pieces were
  # possible, is cut and the range is read as pieces instead.
  test "a whole answer later than its share is read as pieces where pieces are possible",
       %{chain: chain} do
    start(chain, "split", [{"a", 3_000, delay: fn _from, _to -> 3_100 end}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert response["lasso_meta"]["log_split"]["pieces"] == ["b", "b", "b"]
  end

  # Each piece's rows go into the answer exactly as its provider wrote them: here with fields
  # before and after the result, spaces around every comma, non-ASCII and escaped text in the
  # rows, and an empty middle piece.
  test "a joined answer carries each piece's rows byte for byte", %{chain: chain} do
    note = ~S|"note":"caf\u00e9 café \"q\" ], [ \\"|
    row = fn log -> String.replace_suffix(Jason.encode!(log), "}", "," <> note <> "}") end
    written = fn rows -> Enum.map_join(rows, " , ", row) end

    body = fn id, rows ->
      ~s|{"before":{"k":["]",1]}, "result" : [ | <>
        written.(rows) <> ~s| ] , "jsonrpc":"2.0","id":| <> id <> ~s|,"after":"]"}|
    end

    empty_middle = fn from, to -> if from == 2_001, do: [], else: from..to end
    start(chain, "split", [{"a", 1_000, rows: empty_middle, body: body}])

    port = LassoWeb.Endpoint.config(:http)[:port]
    filter = %{"fromBlock" => Upstream.hex(1_001), "toBlock" => Upstream.hex(4_000)}
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    {:ok, %{body: answer}} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    piece = fn from, to -> written.(for n <- from..to, do: Upstream.log(n, canonical(n))) end
    expected = piece.(1_001, 2_000) <> "," <> piece.(3_001, 4_000)
    assert answer == ~s|{"jsonrpc":"2.0","id":1,"result":[| <> expected <> "]}"
  end

  # a takes 100 blocks and refuses every third log read whatever its width, and b takes 49. On
  # one host name or one address they share an operator, so the pieces are laid at a's width and
  # a piece a refuses, with a plain error or with a rate limit, is cut to b's width. On distinct
  # hosts they are two operators, and the pieces are laid at b's width from the start.
  for {shape, refusal} <- [
        plain: {:error, -32_000, "request timeout on the free tier"},
        rate:
          {:status, 429, 15,
           "You reached Public endpoint rate limit, please upgrade to paid plan"}
      ],
      hosts <- [:one_name, :one_address, :distinct] do
    test "pieces a narrow provider refuses at random are cut to the next width (#{shape}, #{hosts})",
         %{chain: chain} do
      reads = :counters.new(1, [])
      refusal = unquote(Macro.escape(refusal))

      every_third = fn _from, _to ->
        :counters.add(reads, 1, 1)
        if rem(:counters.get(reads, 1), 3) == 0, do: refusal
      end

      start(chain, "split", [
        {"a", 100, [fail: every_third] ++ at(unquote(hosts), "a")},
        {"b", 49, at(unquote(hosts), "b")}
      ])

      for from <- [10_001, 20_001, @head - 299, 30_001] do
        response = get_logs(chain, from, from + 299)
        assert length(response["result"] || []) == 300, inspect(response["error"])
        flush()
      end
    end
  end

  # a declares 5,000 blocks but is rate limited; b and c declare nothing and refuse any answer
  # over 2,000 blocks by its result size. Every read is served from smaller pieces of b and c,
  # whether the three share an operator or not: only a has a known width, so no two form a pair.
  for hosts <- [:one_name, :one_address, :distinct] do
    test "a wide provider that rests leaves the read to pieces the others cut by result size (#{hosts})",
         %{chain: chain} do
      too_many = fn from, to -> to - from + 1 > 2_000 end
      undeclared = [declare: false, too_many: too_many]

      start(chain, "split", [
        {"a", 5_000, [fail: :rate] ++ at(unquote(hosts), "a")},
        {"b", 100_000, undeclared ++ at(unquote(hosts), "b")},
        {"c", 100_000, undeclared ++ at(unquote(hosts), "c")}
      ])

      for from <- [10_001, @head - 4_999, 20_001] do
        response = get_logs(chain, from, from + 4_999)
        assert length(response["result"] || []) == 5_000, inspect(response["error"])
        flush()
      end
    end
  end

  # A fake's address: one host name for all, as `http://localhost:PORT` gives, one IP address for
  # all, or a host of its own.
  defp at(:one_name, _name), do: [address: "localhost"]
  defp at(:one_address, _name), do: [address: "127.0.0.1"]
  defp at(:distinct, _name), do: []

  test "a newest piece that two providers fail is read with both headers from a third",
       %{chain: chain} do
    newest = @head - 999
    fails_newest = fn from, _to -> from == newest end

    start(chain, "split", [
      {"a", 1_000, fail: fails_newest},
      {"b", 1_000, fail: fails_newest},
      {"c", 1_000}
    ])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert List.last(response["lasso_meta"]["log_split"]["pieces"]) == "c"
    calls = calls()
    tail = Upstream.hex(newest)
    readers = for {name, "eth_getLogs", [%{"fromBlock" => ^tail}]} <- calls, do: name
    assert readers == ["a", "b", "c"]
    headers = for {name, "eth_getBlockByNumber", _params} <- calls, do: name
    assert Enum.count(headers, &(&1 == "c")) == 2
  end

  # Under full, a newest piece that a fails moves to b without a. The only other operator, a,
  # cannot check b's rows, so the answer says the newest piece was not compared.
  test "under full, a newest piece that fails moves without its provider and is marked unchecked",
       %{chain: chain} do
    newest = @head - 999
    fails_newest = fn from, _to -> from == newest end

    start(
      chain,
      "split",
      [{"a", 1_000, fail: fails_newest, host: "a.one"}, {"b", 1_000, host: "b.two"}],
      "full"
    )

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert List.last(response["lasso_meta"]["log_split"]["pieces"]) == "b"
    assert response["lasso_meta"]["log_split"]["comparison"] in ~w(none not_compared)
  end

  test "a chain's piece cap decides which reads split", %{chain: chain} do
    start(chain, "split", [{"a", 1_000}, {"b", 1_000}], "off", %{log_range_pieces: 4})

    assert length(get_logs(chain, 10_001, 13_000)["result"]) == 3_000
    flush()

    assert get_logs(chain, 10_001, 15_000)["error"]["code"] == -32_005
    assert calls() == []
  end

  test "a tail rewritten between the two header reads is read again and served once", %{
    chain: chain
  } do
    {hashes, on_header} = reorging(:once)
    upstream = [hashes: hashes, on_header: on_header]
    start(chain, "split", [{"a", 1_000, upstream}, {"b", 1_000, upstream}])

    response = get_logs(chain, @head - 2_999, @head)

    assert Enum.map(response["result"], &{&1["blockNumber"], &1["blockHash"]}) ==
             Enum.map((@head - 2_999)..@head, &{Upstream.hex(&1), hashes.(&1)})

    calls = calls()
    assert length(for {_name, "eth_getBlockByNumber", _params} <- calls, do: :header) == 4
    tail = Upstream.hex(@head - 999)
    assert length(for {_name, "eth_getLogs", [%{"fromBlock" => ^tail}]} <- calls, do: :tail) == 2
  end

  # Both providers answer the newest five blocks' logs from an abandoned branch: those rows
  # carry other block hashes than the header both give for the range's last block. The read
  # checks every row at its last block against the closing header, reads the newest piece once
  # more from the other provider, finds the same rows, and answers with an error. Both headers
  # agree, so the error never says the newest blocks changed.
  test "logs at the newest block from an abandoned branch are never served", %{chain: chain} do
    abandoned = fn n -> if n > @head - 5, do: canonical(n + 7_000_000), else: canonical(n) end
    upstream = [row_hashes: abandoned]
    start(chain, "split", [{"a", 1_000, upstream}, {"b", 1_000, upstream}])

    response = get_logs(chain, @head - 2_999, @head)

    refute response["result"]
    assert response["error"]["message"] =~ "read the range's newest blocks consistently"
    newest = Upstream.hex(@head - 999)
    readers = for {name, "eth_getLogs", [%{"fromBlock" => ^newest}]} <- calls(), do: name
    assert Enum.sort(readers) == ["a", "b"]
  end

  # Provider a answers the newest piece with no logs and, asked again at the end, has no header
  # for the range's last block: the backend that answered it is behind. The read reads the newest
  # piece once more from b and serves every block.
  test "an empty newest piece from a provider without the newest block is read again elsewhere",
       %{chain: chain} do
    behind = fn from, to -> if to == @head, do: [], else: from..to end
    headers = :atomics.new(1, [])
    second = fn n -> n == @head and :atomics.add_get(headers, 1, 1) > 1 end

    start(chain, "split", [
      {"a", 1_000, rows: behind, null_header: second},
      {"b", 1_000}
    ])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert List.last(response["result"])["blockNumber"] == Upstream.hex(@head)
  end

  # Provider a is three blocks behind when the read starts: it has no header for the range's
  # last block and answers the newest piece only up to its own head. By the time the closing
  # header is read it has caught up. The newest piece must come from the provider whose header
  # opened the read, so a short newest piece is never served.
  test "a newest piece from a provider that has caught up since is never served short",
       %{chain: chain} do
    headers = :atomics.new(1, [])
    behind_at_first = fn n -> n == @head and :atomics.add_get(headers, 1, 1) == 1 end
    behind = fn from, to -> from..min(to, @head - 3) end

    start(chain, "split", [
      {"a", 1_000, rows: behind, null_header: behind_at_first},
      {"b", 1_000}
    ])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert List.last(response["result"])["blockNumber"] == Upstream.hex(@head)
  end

  # Provider a is two blocks behind and answers a header read for the range's last block with
  # its own newest block, and the newest piece only up to that block. A header for another height
  # counts as no block, so the newest piece comes from b.
  test "a header for another height than the range's last block opens nothing", %{chain: chain} do
    behind = fn from, to -> from..min(to, @head - 2) end
    start(chain, "split", [{"a", 1_000, rows: behind, header_behind: 2}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert List.last(response["result"])["blockNumber"] == Upstream.hex(@head)
  end

  # Provider a is on a losing branch when the read starts: it has no header for the last block
  # yet, and it answers the newest piece with rows from abandoned blocks below the last block and
  # no row at the last block. It then switches to the canonical branch. Rows below the last block
  # are checked by no hash, so only a newest piece read between two headers from its own provider
  # keeps them out.
  test "abandoned rows below the newest block are never served", %{chain: chain} do
    headers = :atomics.new(1, [])
    switching = fn n -> n == @head and :atomics.add_get(headers, 1, 1) == 1 end

    losing = fn n ->
      if n in (@head - 2)..(@head - 1), do: canonical(n + 7_000_000), else: canonical(n)
    end

    below_last = fn from, to -> Enum.filter(from..to, &(&1 != @head)) end

    start(chain, "split", [
      {"a", 1_000, rows: below_last, row_hashes: losing, null_header: switching},
      {"b", 1_000, rows: below_last}
    ])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 2_999

    assert Enum.all?(
             response["result"],
             &(&1["blockHash"] == canonical(Upstream.number(&1["blockNumber"])))
           )
  end

  # Provider a's newest block changes after it served the newest piece, and b's does not. The
  # opening header, the newest piece and the closing header all move to b together: the closing
  # header goes to the provider that read the newest piece, never to a by routing.
  test "a newest piece whose provider moved on is read again with both headers elsewhere",
       %{chain: chain} do
    headers = :atomics.new(1, [])

    moving = fn n ->
      if n == @head and :atomics.add_get(headers, 1, 1) > 1,
        do: canonical(n + 7_000_000),
        else: canonical(n)
    end

    start(chain, "split", [{"a", 1_000, hashes: moving, row_hashes: &canonical/1}, {"b", 1_000}])

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    calls = calls()
    assert for({name, "eth_getBlockByNumber", _params} <- calls, do: name) == ~w(a a b b)
    newest = Upstream.hex(@head - 999)
    assert for({name, "eth_getLogs", [%{"fromBlock" => ^newest}]} <- calls, do: name) == ~w(a b)
  end

  # Both providers are run by one operator, so no piece can be compared, and a is three blocks
  # behind when the read starts. The newest piece, unpinned because the read is compared, comes
  # back from a short and unchecked: it is read once more from the provider whose header opened
  # the read, and the answer says no piece was compared.
  test "an unchecked newest piece of a compared read is read again pinned and marked unchecked",
       %{chain: chain} do
    headers = :atomics.new(1, [])
    behind_at_first = fn n -> n == @head and :atomics.add_get(headers, 1, 1) == 1 end
    behind = fn from, to -> from..min(to, @head - 3) end

    start(
      chain,
      "split",
      [
        {"a", 1_000, rows: behind, null_header: behind_at_first, host: "a.one"},
        {"b", 1_000, host: "b.one"}
      ],
      "full"
    )

    response = get_logs(chain, @head - 2_999, @head)

    assert length(response["result"]) == 3_000
    assert response["lasso_meta"]["log_split"]["comparison"] in ~w(none not_compared)
  end

  # A 250 ms chain whose profile sets no block time: its unsettled depth is about a minute of
  # blocks, as for head comparison, never the seven blocks of a 12 s chain. Provider b is on
  # another branch for the newest 150 blocks and serves the middle piece. With pieces of 100
  # blocks a seam would fall inside the unsettled depth, so the read must not serve b's rows
  # beside a's.
  test "a fast chain with no block time in its profile never joins two branches" do
    chain = 42_161
    ChainHelper.remove_chain("public", chain)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    other = fn n -> if n > @head - 150, do: canonical(n + 7_000_000), else: canonical(n) end
    middle_fails = fn from, _to -> from == @head - 199 end

    start(
      chain,
      "split",
      [{"a", 100, fail: middle_fails}, {"b", 100, hashes: other}],
      "off",
      %{block_time_ms: :omit}
    )

    response = get_logs(chain, @head - 299, @head)
    rows = response["result"] || []

    assert Enum.all?(rows, &(&1["blockHash"] == canonical(Upstream.number(&1["blockNumber"]))))
    assert rows == [] or length(rows) == 300
  end

  test "a tail that keeps changing fails the read instead of serving a mix", %{chain: chain} do
    {hashes, on_header} = reorging(:every)
    upstream = [hashes: hashes, on_header: on_header]
    start(chain, "split", [{"a", 1_000, upstream}, {"b", 1_000, upstream}])

    response = get_logs(chain, @head - 2_999, @head)

    assert response["error"]
    refute response["result"]
  end

  defp start(chain, split, upstreams, verify \\ "off", settings \\ %{}) do
    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        Map.merge(
          %{
            display_name: "Log split",
            providers: [],
            block_time_ms: 2_000,
            log_ranges: split,
            verify_logs: verify
          },
          settings
        )
        |> Map.reject(fn {_key, value} -> value == :omit end)
      )

    for {spec, priority} <- Enum.with_index(upstreams, 1) do
      {name, span, opts} =
        case spec do
          {name, span} -> {name, span, []}
          {name, span, opts} -> {name, span, opts}
        end

      ref = {__MODULE__, chain, name}

      {:ok, _} =
        Plug.Cowboy.http(
          Upstream,
          [
            chain: chain,
            name: name,
            span: span,
            head: @head,
            fail: fail(opts[:fail]),
            rows: opts[:rows] || fn from, to -> from..to end,
            too_many: opts[:too_many] || fn _from, _to -> false end,
            hashes: opts[:hashes] || (&canonical/1),
            data: opts[:data] || "0x",
            body: opts[:body],
            row_hashes: opts[:row_hashes] || opts[:hashes] || (&canonical/1),
            null_header: opts[:null_header] || fn _n -> false end,
            header_behind: opts[:header_behind] || 0,
            on_header: opts[:on_header] || fn -> :ok end,
            delay: opts[:delay] || fn _from, _to -> 0 end,
            alone: if(opts[:alone], do: :atomics.new(1, [])),
            in_flight: :atomics.new(1, []),
            observer: self()
          ],
          ref: ref,
          port: 0
        )

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      assert {:ok, ^name} =
               Providers.add_provider(
                 "public",
                 chain,
                 %{
                   id: name,
                   name: name,
                   priority: priority,
                   url:
                     "http://#{opts[:address] || "#{opts[:host] || name}.localhost"}:#{:ranch.get_port(ref)}",
                   capabilities: %{
                     limits:
                       Map.merge(
                         if(opts[:declare] == false, do: %{}, else: %{max_block_range: span}),
                         if(opts[:history], do: %{history_from: opts[:history]}, else: %{})
                       )
                   }
                 }
                 |> Map.merge(if(opts[:budget], do: %{request_budget: opts[:budget]}, else: %{})),
                 validate: false
               )
    end

    await_head(chain)
    flush()
  end

  defp fail(nil), do: fn _from, _to -> false end
  defp fail(:always), do: fn _from, _to -> true end
  defp fail(:rate), do: fn _from, _to -> :rate end
  defp fail(fun) when is_function(fun, 2), do: fun

  # Hashes that move for the newest blocks from the given header read on: the tail is rewritten
  # once (`:once`) or on every header read after it (`:every`).
  defp reorging(mode) do
    reads = :counters.new(1, [])

    hashes = fn n ->
      epoch =
        case {mode, :counters.get(reads, 1)} do
          {_mode, read} when read < 2 or n <= @head - 5 -> 0
          {:once, _read} -> 1
          {:every, read} -> read - 1
        end

      canonical(n + epoch * 1_000_000)
    end

    {hashes, fn -> :counters.add(reads, 1, 1) end}
  end

  def canonical(n),
    do: ("0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")) |> String.downcase()

  defp await_head(chain, attempts \\ 100) do
    case ChainState.consensus_height(chain) do
      {:ok, @head} ->
        :ok

      _not_yet when attempts > 0 ->
        Process.sleep(50)
        await_head(chain, attempts - 1)

      other ->
        flunk("no head for chain #{chain}: #{inspect(other)}")
    end
  end

  defp watch_totals(chain) do
    test = self()
    handler = "log-split-totals-#{chain}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :log_split],
      fn _event, totals, meta, _config -> send(test, {:log_split, totals, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp most_leases(most \\ 0) do
    receive do
      {:leases, held} -> most_leases(max(most, held))
    after
      0 -> most
    end
  end

  defp five_reads(chain) do
    for(n <- 1..5, do: n * 8_000 - 7_999)
    |> Enum.map(fn from -> Task.async(fn -> get_logs(chain, from, from + 7_999) end) end)
    |> Task.await_many(20_000)
  end

  defp receive_moved do
    assert_receive {:log_split, %{moved: moved}, %{outcome: :served}}, 1_000
    moved
  end

  defp watch_breaker_failures(chain) do
    handler = {__MODULE__, :breaker, chain}

    :telemetry.attach(
      handler,
      [:lasso, :circuit_breaker, :failure],
      fn _event, _measurements, meta, pid -> send(pid, {:breaker_failure, meta}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp most_in_flight(name, most \\ 0) do
    receive do
      {:in_flight, ^name, count} -> most_in_flight(name, max(most, count))
    after
      0 -> most
    end
  end

  defp calls(acc \\ []) do
    receive do
      {:upstream, name, method, params} -> calls([{name, method, params} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp pieces_sent do
    for {name, "eth_getLogs", [%{"fromBlock" => from}]} <- calls(), reduce: %{} do
      sent -> Map.update(sent, from, [name], &Enum.sort([name | &1]))
    end
  end

  defp flush do
    receive do
      {:upstream, _name, _method, _params} -> flush()
      {:served, _name, _from, _to} -> flush()
    after
      0 -> :ok
    end
  end

  # The sends of the read just made, and the widths of the log reads answered with rows.
  defp settled?(check, tries \\ 50) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> settle_again(check, tries)
    end
  end

  defp settle_again(check, tries) do
    Process.sleep(20)
    settled?(check, tries - 1)
  end

  defp requests(acc \\ []) do
    receive do
      {:request, method, origin, result} -> requests([{method, origin, result} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp read_calls(sends \\ 0, served \\ []) do
    receive do
      {:upstream, _name, _method, _params} -> read_calls(sends + 1, served)
      {:served, _name, from, to} -> read_calls(sends, [to - from + 1 | served])
    after
      100 -> {sends, served}
    end
  end

  # The one Outcome the hook got for a request on this chain.
  defp only_outcome(chain) do
    assert_receive {:outcome, %{chain_id: ^chain} = outcome}, 1_000
    refute_receive {:outcome, %{chain_id: ^chain}}, 200
    outcome
  end

  defp sparse, do: fn from, to -> Enum.filter(from..to, &(rem(&1, 1_000) == 0)) end

  # Refuses reads wider than 10,000 blocks, and about a third of reads of 3,000 blocks or more,
  # for size and with no limit named. Each draw depends on the seed, the range and how many times
  # that range was asked for, never on the order reads arrive in.
  defp flaky(seed) do
    tries = :ets.new(:tries, [:public])

    fn from, to ->
      attempt = :ets.update_counter(tries, {from, to}, 1, {{from, to}, 0})
      width = to - from + 1
      draw = :erlang.phash2({seed, from, to, attempt}, 3)

      if width > 10_000 or (width >= 3_000 and draw == 0), do: :size, else: false
    end
  end

  defp watch_attempts(chain) do
    handler = {__MODULE__, :attempts, chain}

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :attempt, :terminal],
      fn _event, _measurements, meta, pid -> send(pid, {:attempt, meta}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp get_logs(chain, from, to) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    filter = %{"fromBlock" => Upstream.hex(from), "toBlock" => Upstream.hex(to)}
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/priority/#{chain}?include_meta=body",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    Jason.decode!(response.body)
  end
end
