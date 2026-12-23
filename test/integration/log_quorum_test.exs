defmodule Lasso.Integration.LogQuorumTest do
  @moduledoc """
  Wide `eth_getLogs` ranges under `:lasso, :log_quorum` set to `:observe`, served by local fake
  upstreams that count every logs call. The caller always gets what the lane alone would have
  served, when it would have, and every lease and response byte is back after each comparison.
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
  @block_path Path.expand("../lasso_core/log_proof/arbitrum_535543687.json.gz", __DIR__)
  @external_resource @block_path

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      if request["method"] == "eth_getLogs",
        do: send(opts[:observer], {:upstream, opts[:name], self()})

      case {request["method"], opts[:block]} do
        {"eth_chainId", _} -> reply(conn, request, "0x" <> Integer.to_string(opts[:chain], 16))
        {"eth_getLogs", _} -> logs(conn, request, opts[:logs])
        {"eth_getBlockReceipts", %{} = block} -> evidence(conn, request, opts, block["receipts"])
        {"eth_getBlockBy" <> _, %{} = block} -> evidence(conn, request, opts, block["header"])
        _other -> reply(conn, request, opts[:head])
      end
    end

    defp evidence(conn, request, opts, result) do
      Process.sleep(opts[:evidence_ms] || 0)
      reply(conn, request, result)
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
    defp logs(conn, _request, :rate_limited), do: send_resp(conn, 429, "slow down")
    defp logs(conn, _request, :invalid), do: send_resp(conn, 200, "not json")

    defp logs(conn, request, {:error, code, message}),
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

  defmodule Lease do
    @moduledoc "Provider capacity that tells the test when each instance's lease is released."
    @behaviour Lasso.RPC.ProviderCapacity

    @impl true
    def acquire(_kind, %{target: target}), do: {:ok, elem(target, 1)}

    @impl true
    def release(instance) do
      send(:persistent_term.get(__MODULE__), {:lease_released, instance})
      :ok
    end
  end

  setup do
    previous = Application.get_env(:lasso, :http_client)
    setting = Application.get_env(:lasso, :log_quorum)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :log_quorum, :observe)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      restore(:log_quorum, setting)
      Providers.Catalog.build_from_config()
    end)

    chain = new_chain()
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

    :telemetry.attach(
      "#{handler}-ledger",
      [:lasso, :rpc, :runner_send_mismatch],
      fn _event, _measurements, metadata, _ -> send(test, {:send_mismatch, metadata}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      :telemetry.detach("#{handler}-report")
      :telemetry.detach("#{handler}-ledger")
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

  test "an agreed comparison reports both sides, the wait and the peer's cost in one event",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
    body = get_logs(chain)

    {measurements, report} = report()
    assert %{verdict: :agreed, reason: nil, differences: [], disproven: []} = report
    assert report.lane == %{provider: "a", operator: :unknown}

    assert %{provider: "b", operator: :unknown, result: :answered, us: us, bytes: bytes} =
             report.peer

    assert bytes == byte_size(body) and us > 0
    assert %{count: 1, sends: 1, proof_reads: 0, peer_bytes: ^bytes, peer_us: ^us} = measurements
    assert %{wait_us: wait} = measurements
    assert wait >= 0 and wait < 1_000_000

    for hidden <- [@address, "localhost", "127.0.0.1", ":#{port(chain, "a")}"],
        do: refute(inspect({measurements, report}) =~ hidden)

    assert_released(context)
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

  for {name, setup} <- [
        {"with the setting unset", :unset},
        {"on a chain without verify_logs full", :verify_off}
      ] do
    test "nothing past the lane is called #{name}", %{chain: chain} = context do
      if unquote(setup) == :unset,
        do: Application.delete_env(:lasso, :log_quorum),
        else: :ok = put_chain(chain, "off")

      add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
      tracer = trace_spawns()

      get_logs(chain)
      assert calls() == %{"a" => 1}
      refute_received {:quorum, _, _}
      assert spawned(tracer) == []
      assert_released(context)
    end
  end

  # Each row is the peer's behaviour; the lane answers rows at once in every row.
  for {name, peer} <- [
        {"agrees", :rows},
        {"differs", :fewer},
        {"errors", :server_error},
        {"hangs", :hang}
      ] do
    test "the caller's answer and its time are the lane's own when the peer #{name}",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", rows()}, {"b", logs(unquote(peer))}])

      Application.put_env(:lasso, :log_quorum, :off)
      {alone_us, alone} = :timer.tc(fn -> get_logs(chain) end)
      Application.put_env(:lasso, :log_quorum, :observe)
      {observed_us, observed} = :timer.tc(fn -> get_logs(chain) end)

      assert observed == alone
      assert observed_us < alone_us + 150_000
      assert {_, %{lane: %{provider: "a"}}} = report()
      assert_released(context, :any)
    end
  end

  test "a block one side left out is disproven for that side", %{chain: chain} = context do
    block = block()
    add_upstreams(chain, [{"a", block["logs"], fixture(block)}, {"b", [], fixture(block)}])

    body = get_logs(chain, block_filter())
    assert Jason.decode!(body)["result"] == block["logs"]

    assert {_, %{verdict: :settled, disproven: ["b"]} = report} = report()

    assert [%{block: number, kind: {:only, :a}, lane: :matched, peer: :contradicted}] =
             report.differences

    assert number == block_number()
    assert_released(context)
  end

  test "a proof that runs out of time leaves the block unproven", %{chain: chain} = context do
    block = block()
    slow = Map.put(fixture(block), :evidence_ms, 800)
    add_upstreams(chain, [{"a", block["logs"], slow}, {"b", [], slow}])

    get_logs(chain, block_filter())

    assert {%{wait_us: wait}, %{verdict: :disputed, reason: :unsettled, disproven: []} = report} =
             report()

    assert [%{lane: :unproven, peer: :unproven}] = report.differences
    assert wait < 1_200_000

    # Evidence reads still out at the deadline finish for the cache: a header, then receipts.
    Process.sleep(1_500)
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

  test "a peer helper that dies never fails the request", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 300, rows()}}, {"b", {:slow, 200, rows()}}])
    task = Task.async(fn -> get_logs(chain) end)

    assert_receive {:upstream, "b", _handler}, 1_000
    Enum.each(helpers() -- watchers(), &Process.exit(&1, :kill))

    assert Jason.decode!(Task.await(task))["result"] == rows()
    assert {_, %{peer: %{provider: "b", result: :lost}}} = report()
    assert_released(context, :killed)
  end

  test "a watcher that dies never fails the request", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 300, rows()}}, {"b", {:slow, 200, rows()}}])
    task = Task.async(fn -> get_logs(chain) end)

    assert_receive {:upstream, "b", _handler}, 1_000
    Enum.each(watchers(), &Process.exit(&1, :kill))

    assert Jason.decode!(Task.await(task))["result"] == rows()
    refute_receive {:quorum, _, _}, 200
    assert_released(context, :killed)
  end

  test "a request that ends before it serves leaves nothing held", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 1_000, rows()}}, {"b", logs(:late)}])
    opts = %Lasso.RPC.RequestOptions{profile: "public", strategy: :priority, timeout_ms: 5_000}

    request =
      spawn(fn ->
        Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter()], opts)
      end)

    assert_receive {:upstream, "b", _handler}, 1_000
    Process.exit(request, :kill)

    assert {_, %{reason: :lane_failed, peer: %{provider: "b", result: :cut}}} = report()
    assert_released(context, :any)
  end

  test "the peer's provider capacity is released when its send ends, not when the lane does",
       %{chain: chain} = context do
    capacity = Application.get_env(:lasso, :provider_capacity)
    on_exit(fn -> restore(:provider_capacity, capacity) end)
    :persistent_term.put(Lease, self())
    on_exit(fn -> :persistent_term.erase(Lease) end)
    quiet = %{background_observations: false}
    add_upstreams(chain, [{"a", {:slow, 600, rows()}, quiet}, {"b", rows(), quiet}])
    peer = Providers.Catalog.lookup_instance_id("public", chain, "b")
    Application.put_env(:lasso, :provider_capacity, Lease)

    task = Task.async(fn -> get_logs(chain) end)
    assert_receive {:lease_released, ^peer}, 400
    assert Jason.decode!(Task.await(task))["result"] == rows()
    assert_released(context)
  end

  test "a result sent after the helper is cancelled never reaches the request process" do
    test = self()

    helper =
      Lasso.RPC.LogQuorum.start(fn _guard, _note ->
        Process.flag(:trap_exit, true)
        send(test, :running)

        receive do
          {:EXIT, _from, :shutdown} -> :late
        end
      end)

    assert_receive :running
    :ok = Lasso.RPC.LogQuorum.cancel(helper)
    refute_receive {_ref, :late}, 200
    Process.exit(helper.pid, :kill)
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

  test "no peer is sent while over half the node's attempt slots are in flight",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", rows()}, {"b", rows()}])
    %{node_limit: limit} = UpstreamAdmission.stats()

    leases =
      for index <- 0..div(limit, 2) do
        {:ok, lease} = UpstreamAdmission.acquire({__MODULE__, index}, "held-#{index}")
        lease
      end

    get_logs(chain)
    Enum.each(leases, &UpstreamAdmission.release/1)
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :node_busy}}} = report()
    assert_released(context)
  end

  test "a peer the walk has learned refuses the method is never asked",
       %{chain: chain} = context do
    refusal = {:error, -32_601, "the method eth_getLogs does not exist/is not available"}
    add_upstreams(chain, [{"a", rows()}, {"b", refusal}])

    # Only a request at the head shows a refusal of the method as a whole.
    at_head = %{"address" => @address, "fromBlock" => "latest", "toBlock" => "latest"}
    for _request <- 1..3, do: request(chain, at_head, 5_000, "/rpc/provider/b/#{chain}")
    calls()

    get_logs(chain)
    assert calls() == %{"a" => 1}
    assert {%{sends: 0}, %{reason: {:peer_refused, :no_peer}}} = report()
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

  test "the lane fails over as it would alone, the peer's provider included",
       %{chain: chain} = context do
    add_upstreams(chain, [{"a", :server_error}, {"b", rows()}, {"c", rows()}])

    assert Jason.decode!(get_logs(chain))["result"] == rows()
    assert calls() == %{"a" => 1, "b" => 2}

    assert {_, %{reason: :same_operator, lane: %{provider: "b"}, peer: %{provider: "b"}}} =
             report()

    assert_released(context)
  end

  test "the peer's time is its own attempt's, not the lane's", %{chain: chain} = context do
    add_upstreams(chain, [{"a", {:slow, 400, rows()}}, {"b", rows()}])

    get_logs(chain)
    assert {%{peer_us: us}, %{verdict: :agreed, peer: %{us: us}}} = report()
    assert us < 250_000
    assert_released(context)
  end

  # Each row is the first provider's behaviour, with the second answering rows, the method
  # timeout and any tracked heights; the caller's status and bytes under observation are those
  # without it.
  for {name, first, timeout, heights} <- [
        {"rows", :rows, 5_000, []},
        {"no rows", :empty, 5_000, []},
        {"a server error", :server_error, 5_000, []},
        {"a range refusal", :range_refused, 5_000, []},
        {"a timeout", :timeout, 300, []},
        {"a rate limit", :rate_limited, 5_000, []},
        {"an invalid reply", :invalid, 5_000, []},
        {"rows from behind the head", :rows, 5_000, [{"a", @to - 1}, {"b", @to + 1}]},
        {"no rows from behind the head", :empty, 5_000, [{"a", @to - 1}, {"b", @to + 1}]}
      ] do
    test "observing leaves the reply unchanged when the first provider gives #{name}" do
      timeouts = Application.get_env(:lasso, :method_timeouts)
      on_exit(fn -> restore(:method_timeouts, timeouts) end)
      Application.put_env(:lasso, :method_timeouts, %{"eth_getLogs" => unquote(timeout)})

      replies =
        for mode <- [:off, :observe] do
          Application.put_env(:lasso, :log_quorum, mode)
          chain = new_chain()
          quiet = %{background_observations: false}
          add_upstreams(chain, [{"a", logs(unquote(first)), quiet}, {"b", rows(), quiet}])

          put_heights(chain, unquote(heights))

          {:ok, %{status: status, body: body}} = request(chain, filter(), 5_000)
          {status, body}
        end

      assert [off, off] = replies
    end
  end

  # The test process outlives each request, so anything a helper leaves behind stays visible.
  for {name, lane, peer, reason} <- [
        {"a peer that answered", :rows, :rows, nil},
        {"a peer cut off by the wait", :rows, :late, :peer_late},
        {"a peer that answered before the lane failed", :slow_invalid_params, :rows,
         :lane_failed},
        {"a peer still sending when the lane failed", :invalid_params, :late, :lane_failed}
      ] do
    test "a long-lived caller keeps no message or helper from #{name}",
         %{chain: chain} = context do
      add_upstreams(chain, [{"a", logs(unquote(lane))}, {"b", logs(unquote(peer))}])

      opts = %Lasso.RPC.RequestOptions{
        profile: "public",
        strategy: :priority,
        transport: :http,
        timeout_ms: 5_000
      }

      case Lasso.RPC.RequestPipeline.execute_via_channels(chain, "eth_getLogs", [filter()], opts) do
        {:ok, answer, _ctx} -> Lasso.RPC.Response.Capacity.release(answer, :served)
        {:error, error, _ctx} -> Lasso.RPC.Response.Capacity.release(error, :served)
      end

      await(fn -> helpers() == [] end)
      assert {_, %{reason: unquote(reason)}} = report()
      calls()
      assert {:messages, []} = Process.info(self(), :messages) |> drop_attempts()
      assert_released(context, :any)
    end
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

    put_heights(chain, [{"a", head}, {"b", head}])

    get_logs(chain, %{filter() | "fromBlock" => hex(head - 99), "toBlock" => hex(head)})

    assert {_, %{verdict: :disputed, lane: %{provider: "a"}} = report} = report()
    assert [%{block: ^head, kind: {:only, :a}, behind_head: 0}] = report.differences
  end

  defp drop_attempts({:messages, messages}),
    do: {:messages, Enum.reject(messages, &match?({:attempt, _}, &1))}

  defp put_heights(chain, heights) do
    for {name, height} <- heights,
        do:
          Registry.put_height(
            chain,
            Providers.Catalog.lookup_instance_id("public", chain, name),
            height,
            :http
          )
  end

  defp report do
    assert_receive {:quorum, measurements, metadata}, 2_000
    {measurements, metadata}
  end

  defp port(chain, name), do: :ranch.get_port({__MODULE__, chain, name})

  defp helpers, do: in_quorum(fn {module, _fun, _arity, _at} -> module == Lasso.RPC.LogQuorum end)

  defp watchers,
    do: in_quorum(fn frame -> match?({Lasso.RPC.LogQuorum, :await, _, _}, frame) end)

  defp in_quorum(frame?) do
    for pid <- Process.list(),
        {:current_stacktrace, stack} <- [Process.info(pid, :current_stacktrace)],
        Enum.any?(stack, frame?),
        do: pid
  end

  # Records each process that a process started from now on spawns into `Lasso.RPC.LogQuorum`.
  defp trace_spawns do
    tracer = spawn(fn -> collect([]) end)
    :erlang.trace(:new_processes, true, [:procs, {:tracer, tracer}])
    on_exit(fn -> :erlang.trace(:new_processes, false, [:procs]) end)
    tracer
  end

  defp collect(spawned) do
    receive do
      {:trace, _parent, :spawn, pid, {:erlang, :apply, [fun, []]}} when is_function(fun) ->
        module = Function.info(fun)[:module]
        collect(if module == Lasso.RPC.LogQuorum, do: [pid | spawned], else: spawned)

      {:trace, _parent, :spawn, pid, {Lasso.RPC.LogQuorum, _fun, _args}} ->
        collect([pid | spawned])

      {:spawned, to} ->
        send(to, {:spawned, spawned})

      _other ->
        collect(spawned)
    end
  end

  defp spawned(tracer) do
    :erlang.trace(:new_processes, false, [:procs])
    send(tracer, {:spawned, self()})
    assert_receive {:spawned, spawned}, 1_000
    spawned
  end

  # Every lease was released by its owner. Only an attempt cut off in flight, whose slot its
  # transport held, is reclaimed after that transport exits; `cut` counts them, or is `:killed`
  # when the test killed a helper itself and `:any` when a peer may or may not be in flight.
  defp assert_released(%{bytes: bytes, reclaimed: reclaimed}, cut \\ 0) do
    await(fn -> UpstreamAdmission.stats().response_bytes == bytes end)
    await(fn -> UpstreamAdmission.stats().node_inflight == 0 end)
    await(fn -> helpers() == [] end)
    refute_received {:send_mismatch, _}

    if cut not in [:killed, :any],
      do: assert(UpstreamAdmission.stats().reclaimed == reclaimed + cut)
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

  defp logs(:rows), do: rows()
  defp logs(:fewer), do: tl(rows())
  defp logs(:hang), do: {:slow, 3_000, rows()}
  defp logs(:empty), do: []
  defp logs(:timeout), do: {:slow, 1_000, rows()}
  defp logs(:late), do: {:slow, 3_000, rows()}
  defp logs(:range_refused), do: {:error, -32_005, "query returned more than 10000 results"}
  defp logs(:invalid_params), do: {:error, -32_602, "invalid params"}
  defp logs(:slow_invalid_params), do: {:slow, 300, logs(:invalid_params)}
  defp logs(behaviour), do: behaviour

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

  defp block, do: @block_path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()

  defp block_number,
    do: String.to_integer(String.trim_leading(block()["header"]["number"], "0x"), 16)

  # Upstreams serving the block's header and receipts, with their head past it.
  defp fixture(block), do: %{block: block, head: block_number() + 0x100}

  defp block_filter,
    do: %{"fromBlock" => hex(block_number() - 2), "toBlock" => hex(block_number())}

  defp get_logs(chain, filter \\ filter()) do
    {:ok, response} = request(chain, filter, 5_000)
    assert response.status == 200
    response.body
  end

  defp request(chain, filter, timeout, path \\ nil) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 1, method: "eth_getLogs", params: [filter]}

    Finch.build(
      :post,
      "http://127.0.0.1:#{port}#{path || "/rpc/priority/#{chain}"}",
      [{"content-type", "application/json"}],
      Jason.encode!(request)
    )
    |> Finch.request(Lasso.Finch, receive_timeout: timeout)
  end

  defp new_chain do
    chain = 760_000_000 + rem(System.unique_integer([:positive]), 100_000_000)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    :ok = put_chain(chain, "full")
    chain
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

      {served, config} =
        if is_map(config),
          do: Map.split(config, [:block, :evidence_ms, :head]),
          else: {%{}, config}

      head = hex(Map.get(served, :head, @to + 0x100))
      opts = [chain: chain, name: name, logs: logs, head: head, observer: self()]
      opts = opts ++ Map.to_list(Map.delete(served, :head))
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
