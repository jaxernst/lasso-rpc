defmodule Lasso.Integration.LogQuorumTest do
  @moduledoc """
  Wide `eth_getLogs` ranges under `:lasso, :log_quorum` set to `:observe`, served by local fake
  upstreams that count every logs call. The caller always gets what the lane alone would have
  served, and every lease and response byte is back after each request.
  """
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Registry
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Providers
  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Testing.ChainHelper

  @moduletag :integration

  @address "0x" <> String.duplicate("aa", 20)
  @from 0x1000
  @to 0x1009

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      if request["method"] == "eth_getLogs",
        do: send(opts[:observer], {:upstream, opts[:name], self()})

      case request["method"] do
        "eth_chainId" -> reply(conn, request, "0x" <> Integer.to_string(opts[:chain], 16))
        "eth_getLogs" -> logs(conn, request, opts[:logs])
        _other -> reply(conn, request, opts[:head])
      end
    end

    defp logs(conn, request, {:slow, ms, logs}) do
      Process.sleep(ms)
      logs(conn, request, logs)
    end

    # Sends the head of the reply, then never the rest.
    defp logs(conn, request, {:cut, logs}) do
      body = Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: logs})
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, binary_part(body, 0, div(byte_size(body), 2)))
      Process.sleep(5_000)
      conn
    end

    defp logs(conn, _request, :server_error), do: send_resp(conn, 500, "unavailable")
    defp logs(conn, request, logs), do: reply(conn, request, logs)

    defp reply(conn, request, result),
      do:
        send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
  end

  defmodule SocketUpstream do
    def init(req, opts), do: {:cowboy_websocket, req, opts}

    def websocket_init(opts) do
      send(opts[:observer], {:socket, opts[:name]})
      {:ok, opts}
    end

    def websocket_handle({:text, raw}, opts) do
      request = Jason.decode!(raw)

      if request["method"] == "eth_getLogs",
        do: send(opts[:observer], {:upstream, opts[:name], self()})

      result =
        case request["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_getLogs" -> opts[:logs]
          "eth_subscribe" -> "0x1"
          _other -> opts[:head]
        end

      {:reply, {:text, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})}, opts}
    end

    def websocket_handle(_frame, opts), do: {:ok, opts}
  end

  setup do
    chain = 760_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    previous = Application.get_env(:lasso, :http_client)
    setting = Application.get_env(:lasso, :log_quorum)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :log_quorum, :observe)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      restore(:log_quorum, setting)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok = put_chain(chain, "full")
    test = self()
    handler = "log-quorum-#{chain}"

    :telemetry.attach(
      handler,
      [:lasso, :rpc, :attempt, :terminal],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain, do: send(test, {:attempt, metadata.provider_id})
      end,
      nil
    )

    :telemetry.attach(
      "#{handler}-report",
      [:lasso, :rpc, :log_quorum],
      fn _event, measurements, metadata, _ ->
        if metadata.chain_id == chain, do: send(test, {:quorum, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      :telemetry.detach("#{handler}-report")
    end)

    admission = UpstreamAdmission.stats()
    %{chain: chain, bytes: admission.response_bytes, reclaimed: admission.reclaimed}
  end

  test "the caller gets the lane's own bytes, and the peer of another operator is asked once",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])

    observed = get_logs(chain)
    assert calls() == %{"a" => 1, "b" => 1}

    Application.put_env(:lasso, :log_quorum, :off)
    assert get_logs(chain) == observed
    assert calls() == %{"a" => 1}
    assert_released(context)
  end

  test "an agreed comparison reports both sides, the wait and the peer's cost in one event and the Outcome",
       %{chain: chain} do
    callback = Application.get_env(:lasso, :outcome_callback)
    on_exit(fn -> restore(:outcome_callback, callback) end)
    test = self()

    Application.put_env(:lasso, :outcome_callback, fn
      %{method: "eth_getLogs"} = outcome -> send(test, {:outcome, outcome})
      _outcome -> :ok
    end)

    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
    body = get_logs(chain)

    {measurements, report} = report()
    assert %{verdict: :agreed, reason: nil, differences: [], disproven: []} = report
    assert report.lane == %{provider: "a", operator: "localhost:#{port(chain, "a")}"}
    assert %{provider: "b", result: :answered, us: us, bytes: bytes} = report.peer
    assert bytes == byte_size(body) and us > 0
    assert %{count: 1, sends: 1, proof_reads: 0, peer_bytes: ^bytes, wait_us: wait} = measurements
    assert wait >= 0 and wait < 1_000_000

    assert_receive {:outcome, outcome}, 1_000
    assert outcome.log_quorum == Map.drop(report, [:chain_id, :profile])
    refute inspect(report) =~ @address

    Application.put_env(:lasso, :log_quorum, :off)
    get_logs(chain)
    assert_receive {:outcome, outcome}, 1_000
    refute Map.has_key?(outcome, :log_quorum)
    refute_received {:quorum, _, _}
  end

  test "a lane that differs from its peer is still the answer", %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", tl(rows())}])

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert calls() == %{"a" => 1, "b" => 1}
    assert {_, %{verdict: :disputed, reason: :unsettled, disproven: []} = report} = report()

    assert [%{block: @from, kind: {:only, :a}, lane: :unproven, peer: :unproven}] =
             report.differences

    assert_released(context)
  end

  test "a peer on the lane's own operator is never asked", %{chain: chain} = context do
    Logger.configure(level: :error)
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}], fn _name -> "127.0.0.1" end)

    get_logs(chain)
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :no_peer}, peer: nil}} = report()
    assert_released(context)
  end

  test "a peer with a declared request budget is never asked", %{chain: chain} = context do
    add_upstreams(chain, [
      {"a", rows()},
      {"b", rows(), %{request_budget: %{requests_per_second: 1_000, burst: 1_000}}}
    ])

    get_logs(chain)
    assert calls() == %{"a" => 1}
    assert_released(context)
  end

  test "a range under three blocks is sent as it is without the setting", %{chain: chain} do
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
    narrow = %{filter() | "toBlock" => hex(@from + 1)}

    observed = {get_logs(chain, narrow), calls()}
    Application.put_env(:lasso, :log_quorum, :off)
    assert {get_logs(chain, narrow), calls()} == observed
  end

  test "a chain without verify_logs full is never compared", %{chain: chain} = context do
    :ok = put_chain(chain, "off")
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])

    get_logs(chain)
    assert calls() == %{"a" => 1}
    assert_released(context)
  end

  test "a slow peer is cut off by the wait and its bytes come back", %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", {:slow, 3_000, rows()}}])

    {elapsed_us, body} = :timer.tc(fn -> get_logs(chain) end)
    assert Jason.decode!(body)["result"] == rows()
    assert elapsed_us < 1_500_000

    assert {%{wait_us: wait}, %{reason: :peer_late, peer: %{provider: "b", result: :cut}}} =
             report()

    assert wait > 400_000
    assert_released(context, 1)
  end

  test "a peer cut off mid-reply returns its bytes", %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", {:cut, rows()}}])

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert_released(context, 1)
  end

  test "a helper that dies never fails the request", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 300, rows()}}, {"b", {:slow, 200, rows()}}])
    task = Task.async(fn -> get_logs(chain) end)

    assert_receive {:upstream, "b", _handler}, 1_000
    Enum.each(helpers(), &Process.exit(&1, :kill))

    assert Jason.decode!(Task.await(task))["result"] == rows()
    assert_released(context, :killed)
  end

  test "a caller that leaves during the wait leaves nothing held", %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", {:slow, 3_000, rows()}}])

    assert {:error, %Finch.TransportError{reason: :timeout}} = request(chain, filter(), 300)
    assert_released(context, 1)
  end

  test "a peer through a half-open circuit is never asked", %{chain: chain} = context do
    CircuitBreakerHelper.put_cooldown(50)
    add_upstreams(chain, [{"a", rows()}, {"b", rows(), %{background_observations: false}}])

    breaker = {Providers.Catalog.lookup_instance_id("public", chain, "b"), :http}
    CircuitBreakerHelper.force_open(breaker)
    CircuitBreakerHelper.assert_circuit_breaker_state(breaker, :half_open)

    get_logs(chain)
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :peer_circuit}}} = report()
    assert_released(context)
  end

  test "no peer is sent while response bytes in flight are over half the node's limit",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
    %{response_byte_limit: limit, response_limit: each} = UpstreamAdmission.stats()

    leases =
      for index <- 0..div(limit, 2 * each) do
        {:ok, lease} = UpstreamAdmission.acquire({__MODULE__, index}, "held-#{index}")
        :ok = UpstreamAdmission.reserve_response(lease, each)
        lease
      end

    get_logs(chain)
    Enum.each(leases, &UpstreamAdmission.release/1)
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :node_busy}}} = report()
    assert_released(context)
  end

  test "a peer cut off by the wait is neither a failure nor a latency sample",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", {:slow, 3_000, rows()}}])

    get_logs(chain)
    refute_receive {:attempt, "b"}, 500
    assert_released(context, 1)
  end

  test "a peer that fails reports its failure", %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", :server_error}])

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert_receive {:attempt, "b"}, 1_000
    assert {_, %{reason: :peer_failed, peer: %{result: {:failed, :server_error}}}} = report()
    assert_released(context)
  end

  test "the lane's failover skips the peer's provider", %{chain: chain} = context do
    add_upstreams(chain, [{"a", :server_error}, {"b", rows()}, {"c", rows()}])

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert calls() == %{"a" => 1, "b" => 1, "c" => 1}
    assert {_, %{verdict: :agreed, lane: %{provider: "c"}, peer: %{provider: "b"}}} = report()
    assert_released(context)
  end

  test "a WebSocket lane is refused a peer before one is sent", %{chain: chain} = context do
    client = Application.get_env(:lasso, :ws_client_module)
    on_exit(fn -> restore(:ws_client_module, client) end)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    add_upstreams(chain, [{"a", rows(), :ws}, {"b", rows()}])
    assert_receive {:socket, "a"}, 5_000
    socket = Providers.Catalog.lookup_instance_id("public", chain, "a")
    await(fn -> Lasso.RPC.Transport.WebSocket.Connection.status(socket).connected end)

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :lane_websocket}, peer: nil}} = report()
    assert_released(context)
  end

  test "a peer missing the newest block's logs differs there, at the head", %{chain: chain} do
    head = @to + 0x100
    newest = rows([head - 99, head - 50, head])
    add_upstreams(chain, [{"a", newest}, {"b", Enum.drop(newest, -1)}])

    for name <- ["a", "b"],
        do:
          Registry.put_height(
            chain,
            Providers.Catalog.lookup_instance_id("public", chain, name),
            head,
            :http
          )

    get_logs(chain, %{filter() | "fromBlock" => hex(head - 99), "toBlock" => hex(head)})

    assert {_, %{verdict: :disputed, lane: %{provider: "a"}} = report} = report()
    assert [%{block: ^head, kind: {:only, :a}, behind_head: 0}] = report.differences
  end

  defp report do
    assert_receive {:quorum, measurements, metadata}, 2_000
    {measurements, metadata}
  end

  defp port(chain, name), do: :ranch.get_port({__MODULE__, chain, name})

  defp helpers do
    for pid <- Process.list(),
        {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(stack, fn {module, function, _, _} ->
          module == Lasso.RPC.LogQuorum and to_string(function) =~ "start"
        end),
        do: pid
  end

  # Every lease was released by its owner. Only an attempt cut off in flight, whose slot its
  # transport held, is reclaimed after that transport exits; `cut` counts them, or `:killed`
  # when the test killed a helper itself.
  defp assert_released(%{bytes: bytes, reclaimed: reclaimed}, cut \\ 0) do
    await(fn -> UpstreamAdmission.stats().response_bytes == bytes end)
    await(fn -> UpstreamAdmission.stats().node_inflight == 0 end)
    await(fn -> helpers() == [] end)
    if cut != :killed, do: assert(UpstreamAdmission.stats().reclaimed == reclaimed + cut)
  end

  defp await(check, attempts \\ 50) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("not released: #{inspect(UpstreamAdmission.stats())}")
      true -> Process.sleep(20) && await(check, attempts - 1)
    end
  end

  defp calls do
    Process.sleep(100)
    drain(%{})
  end

  defp drain(acc) do
    receive do
      {:upstream, name, _handler} -> drain(Map.update(acc, name, 1, &(&1 + 1)))
    after
      0 -> acc
    end
  end

  defp rows(numbers \\ [@from, @from + 4, @from + 9]) do
    for n <- numbers do
      %{
        "address" => @address,
        "topics" => [],
        "data" => "0x",
        "blockNumber" => hex(n),
        "blockHash" => "0x" <> String.duplicate(Integer.to_string(rem(n, 10)), 64),
        "transactionHash" => "0x" <> String.duplicate("bb", 32),
        "transactionIndex" => "0x0",
        "logIndex" => "0x0",
        "removed" => false
      }
    end
  end

  defp filter, do: %{"address" => @address, "fromBlock" => hex(@from), "toBlock" => hex(@to)}

  defp get_logs(chain, filter \\ filter()) do
    {:ok, response} = request(chain, filter, 5_000)
    assert response.status == 200
    response.body
  end

  defp request(chain, filter, timeout) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    Finch.build(
      :post,
      "http://127.0.0.1:#{port}/rpc/priority/#{chain}",
      [{"content-type", "application/json"}],
      Jason.encode!(request)
    )
    |> Finch.request(Lasso.Finch, receive_timeout: timeout)
  end

  defp put_chain(chain, level),
    do:
      ChainHelper.put_chain("public", chain, %{
        display_name: "Log quorum",
        providers: [],
        verify_logs: level
      })

  defp add_upstreams(chain, upstreams, host \\ fn _name -> "localhost" end) do
    for {upstream, priority} <- Enum.with_index(upstreams, 1) do
      {name, logs, config} =
        case upstream do
          {name, logs} -> {name, logs, %{}}
          upstream -> upstream
        end

      ref = {__MODULE__, chain, name}
      opts = [chain: chain, name: name, logs: logs, head: hex(@to + 0x100), observer: self()]
      config = listen(config, ref, opts, host.(name))

      assert {:ok, ^name} =
               Providers.add_provider(
                 "public",
                 chain,
                 Map.merge(config, %{
                   id: name,
                   name: name,
                   priority: priority
                 }),
                 validate: false
               )
    end
  end

  # A `:ws` upstream answers on a WebSocket only.
  defp listen(:ws, ref, opts, host) do
    dispatch = :cowboy_router.compile([{:_, [{"/", SocketUpstream, opts}]}])
    {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)
    %{ws_url: "ws://#{host}:#{:ranch.get_port(ref)}/"}
  end

  defp listen(config, ref, opts, host) do
    {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    Map.put(config, :url, "http://#{host}:#{:ranch.get_port(ref)}")
  end

  defp restore(key, nil), do: Application.delete_env(:lasso, key)
  defp restore(key, value), do: Application.put_env(:lasso, key, value)

  defp hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))
end
