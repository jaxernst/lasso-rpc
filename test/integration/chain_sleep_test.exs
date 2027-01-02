defmodule Lasso.ChainSleepIntegrationTest do
  @moduledoc """
  Runs Lasso on a profile directory with `LASSO_PROVIDERS` naming mock providers, and
  checks through HTTP and telemetry when a chain set up by the line sleeps, what wakes it,
  and what it keeps and forgets across a sleep.
  """
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Strategies.HttpStrategy
  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Operator.Commands
  alias Lasso.Core.Streaming.ClientSubscriptionRegistry
  alias Lasso.Providers.{Catalog, ChainIdentity, ChainSleep, InstanceState, ProbeCoordinator}
  alias Lasso.Testing.Headers

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  @sleep_after_ms 400
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  # Reports every call to the test and answers as `:persistent_term` says for its name.
  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      method = request["method"]
      send(opts[:test_pid], {:hit, opts[:name], method})
      state = :persistent_term.get({__MODULE__, opts[:name]}, %{})
      Process.sleep(get_in(state, [:delay, method]) || 0)

      case {method, state[:refuse] || state[:heads]} do
        {"eth_chainId", _} ->
          reply(conn, 200, request, %{result: "0x2105"})

        {"eth_blockNumber", :error} ->
          reply(conn, 200, request, %{error: %{code: -32_603, message: "internal error"}})

        {"eth_blockNumber", _} ->
          reply(conn, 200, request, %{result: hex(state[:height] || 100)})

        {"eth_getLogs", _} ->
          reply(conn, 200, request, %{result: []})

        {_, true} ->
          error = %{code: -32_000, message: "monthly capacity limit exceeded, upgrade your plan"}
          reply(conn, 429, request, %{error: error})

        _ ->
          reply(conn, 200, request, %{result: "0x1"})
      end
    end

    defp hex(n), do: "0x" <> Integer.to_string(n, 16)

    defp reply(conn, status, request, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: request["id"]}, body)))
    end
  end

  # Serves newHeads subscriptions and reports each connection, its close and each
  # subscription to the test.
  defmodule WSUpstream do
    def init(req, state) do
      send(state.test_pid, {:ws_open, :cowboy_req.path(req), System.monotonic_time(:millisecond)})
      {:cowboy_websocket, req, state}
    end

    def terminate(_reason, _req, state), do: send(state.test_pid, :ws_closed)

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)

      if request["method"] in ["eth_subscribe", "eth_unsubscribe"],
        do: send(state.test_pid, {:upstream, request["method"], self()})

      result =
        case request["method"] do
          "eth_subscribe" -> "0xs1"
          "eth_chainId" -> "0x2105"
          "eth_blockNumber" -> "0x64"
          "eth_getBalance" -> "0x1"
          _ -> true
        end

      {:reply, {:text, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})},
       state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info({:head, number}, state) when is_integer(number) do
      head = %{
        "number" => "0x" <> Integer.to_string(number, 16),
        "hash" => "0x" <> String.duplicate("c", 63) <> Integer.to_string(rem(number, 10)),
        "parentHash" => "0x" <> String.duplicate("d", 64),
        "timestamp" => "0x" <> Integer.to_string(System.system_time(:second), 16)
      }

      websocket_info({:head, head}, state)
    end

    def websocket_info({:head, head}, state) do
      params = %{subscription: "0xs1", result: head}

      {:reply,
       {:text, Jason.encode!(%{jsonrpc: "2.0", method: "eth_subscription", params: params})},
       state}
    end

    def websocket_info(_message, state), do: {:ok, state}
  end

  # Accepts a WebSocket, reports it, and closes it at once with `code`: 1008 parks the
  # socket as a rejected key, 1013 asks for a long wait before the next try.
  defmodule WSCloser do
    def init(req, state) do
      send(state.test_pid, {:ws_open, :cowboy_req.path(req), System.monotonic_time(:millisecond)})
      {:cowboy_websocket, req, state}
    end

    def websocket_init(state) do
      {[{:close, state.code, Map.get(state, :reason, "closed by the test")}], state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}
    def websocket_info(_message, state), do: {:ok, state}
  end

  # Refuses every WebSocket upgrade, and reports each attempt to the test.
  defmodule WSRefuser do
    def init(req, state) do
      send(state.test_pid, :ws_refused)
      {:ok, :cowboy_req.reply(404, req), state}
    end
  end

  setup %{tmp_dir: dir} do
    ports =
      for name <- [:alpha, :beta, :typed], into: %{} do
        ref = {__MODULE__, name}
        {:ok, _} = Plug.Cowboy.http(Upstream, [name: name, test_pid: self()], ref: ref, port: 0)
        {name, :ranch.get_port(ref)}
      end

    rows =
      for name <- [:alpha, :beta] do
        id = Atom.to_string(name)

        %{
          id: id,
          name: String.capitalize(id),
          docs: ["https://example.invalid/#{id}"],
          read_on: ~D[2026-12-25],
          http: "http://127.0.0.1:#{ports[name]}/{network}/{key}",
          ws: nil,
          ws_chains: [],
          chains: %{"base" => "base"}
        }
      end

    original_store = :sys.get_state(ConfigStore)

    saved =
      for key <- [
            :provider_table,
            :http_client,
            :ws_client_module,
            :ws_startup_jitter_ms,
            :identity_recheck_ms
          ],
          do: {key, Application.get_env(:lasso, key)}

    ChainSleep.put_sleep_after(@sleep_after_ms)
    :ets.delete_all_objects(ChainSleep)

    on_exit(fn ->
      System.delete_env("LASSO_PROVIDERS")
      :persistent_term.erase({ChainSleep, :sleep_after_ms})
      :ets.delete_all_objects(ChainSleep)

      for {key, value} <- saved,
          do:
            if(value,
              do: Application.put_env(:lasso, key, value),
              else: Application.delete_env(:lasso, key)
            )

      TestHelper.restore_config_store_backend(original_store)
      ConfigStore.reload()
      TestHelper.restore_config_store_backend(original_store)

      for name <- [:alpha, :beta, :typed] do
        Plug.Cowboy.shutdown({__MODULE__, name})
        :persistent_term.erase({Upstream, name})
      end

      TestHelper.forget_chain_sleep()
    end)

    Application.put_env(:lasso, :provider_table, rows)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    {:ok, backend} = FileBackend.init(profiles_dir: dir, legacy_config_path: dir <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend}
    end)

    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      handler,
      [[:lasso, :chain, :woke], [:lasso, :chain, :slept]],
      fn [:lasso, :chain, event], _, %{chain_id: 8453}, _ -> send(test_pid, {:chain, event}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{dir: dir, ports: ports, rows: rows}
  end

  test "asleep, a chain gets no checks, and the dashboard, metrics, readiness, check-config and eth_chainId don't wake it",
       %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    assert_quiet(:alpha, 1_000)

    for path <- ["/dashboard", "/dashboard/public", "/metrics", "/api/metrics/base", "/api/ready"],
        do: assert(get(path).status in [200, 302])

    ready = get("/api/ready?chain=base")
    assert ready.status == 200, ready.body
    assert {:ok, 1} = Commands.check_config(dir)
    assert %{"result" => "0x2105"} = rpc("/rpc/base", "eth_chainId", [])

    assert_quiet(:alpha, 1_000)
    refute_received {:chain, :woke}
  end

  test "a queued head poll on a sleeping chain does not count as a provider failure",
       %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    instance = Catalog.lookup_instance_id("public", 8453, "alpha")
    previous_health = InstanceState.read_block_sync_health(instance)
    {:ok, strategy} = HttpStrategy.start(8453, instance, [])
    round = make_ref()

    assert {:polling, _strategy} = HttpStrategy.poll(strategy, {self(), round})
    assert_receive {:round_answer, ^round, ^instance, _, :error}

    assert InstanceState.read_block_sync_health(instance) == previous_health
    assert_quiet(:alpha, 300)
  end

  test "a rejected identity is not rechecked while all its profiles sleep", %{dir: dir} do
    Application.put_env(:lasso, :identity_recheck_ms, 100)
    start!(dir, "alpha://#{key(:alpha)}, beta://#{key(:beta)}")
    instance = Catalog.lookup_instance_id("public", 8453, "alpha")
    ChainIdentity.record(ChainIdentity.capture(instance, Catalog.snapshot()), :rejected)
    assert :ok = ProbeCoordinator.probe_identity_soon(8453, instance)

    assert_quiet(:alpha, 800)
    refute_received {:chain, :woke}

    keep = keep_awake("/rpc/priority/base", 1_200)
    assert_receive {:chain, :woke}
    assert_receive {:hit, :alpha, "eth_chainId"}, 1_000
    Task.await(keep)
  end

  test "100 requests at once wake the chain once, and the checks start with them", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    assert_quiet(:alpha, 300)

    replies =
      1..100
      |> Task.async_stream(fn _ -> rpc("/rpc/base", "eth_getBalance", @balance) end,
        max_concurrency: 100,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, reply} -> reply end)

    assert Enum.all?(replies, &match?(%{"result" => "0x1"}, &1))
    assert_receive {:chain, :woke}
    refute_receive {:chain, :woke}, 200
    assert checked_while_read?(:alpha)
  end

  test "a long request keeps the chain awake; then it sleeps and the checks stop", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    :persistent_term.put({Upstream, :alpha}, %{delay: %{"eth_getBalance" => 3 * @sleep_after_ms}})

    long = Task.async(fn -> rpc("/rpc/base", "eth_getBalance", @balance) end)
    assert_receive {:chain, :woke}, 1_000
    refute_receive {:chain, :slept}, 2 * @sleep_after_ms
    assert %{"result" => "0x1"} = Task.await(long)

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    flush()
    assert_quiet(:alpha, 1_000)
  end

  test "a height from before the sleep is forgotten and never reused", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}, beta://#{key(:beta)}")
    :persistent_term.put({Upstream, :alpha}, %{height: 1_000})
    :persistent_term.put({Upstream, :beta}, %{height: 900})

    assert poll_until(fn -> newest() == {:ok, 1_000} end)
    assert poll_until(fn -> Enum.sort(lags()) == [0, 100] end)
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert newest() == {:error, :no_data}
    assert heights() == [nil, nil]
    assert lags() == []

    # Awake again, both answer a new height, slowly: until a fresh check lands, nothing
    # from before the sleep may stand in for it.
    for name <- [:alpha, :beta],
        do:
          :persistent_term.put({Upstream, name}, %{
            height: 2_000,
            delay: %{"eth_blockNumber" => 800}
          })

    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert newest() == {:error, :no_data}
    assert heights() == [nil, nil]
    assert poll_until(fn -> newest() == {:ok, 2_000} end)
  end

  test "a provider's rest and a used-up plan survive the sleep", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}, beta://#{key(:beta)}")
    :persistent_term.put({Upstream, :alpha}, %{refuse: true})

    assert %{"result" => "0x1"} = rpc("/rpc/priority/base", "eth_getBalance", @balance)
    assert_received {:hit, :alpha, "eth_getBalance"}
    assert_received {:hit, :beta, "eth_getBalance"}

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    flush()

    assert %{"result" => "0x1"} = rpc("/rpc/priority/base", "eth_getBalance", @balance)
    assert_received {:chain, :woke}
    refute_received {:hit, :alpha, "eth_getBalance"}
    assert_received {:hit, :beta, "eth_getBalance"}
  end

  test "a chain written in a profile is checked without requests and never sleeps", %{
    dir: dir,
    ports: ports
  } do
    File.write!(Path.join(dir, "public.yml"), """
    ---
    name: Public
    slug: public
    ---
    chains:
      base:
        chain_id: 8453
        providers:
          - id: typed
            url: http://127.0.0.1:#{ports.typed}/typed
        monitoring:
          probe_interval_ms: 1000
    """)

    assert :ok = ConfigStore.reload()
    assert_receive {:hit, :typed, "eth_blockNumber"}, 5_000
    Process.sleep(3 * @sleep_after_ms)
    flush()
    assert_receive {:hit, :typed, "eth_blockNumber"}, 5_000
    refute_received {:chain, _}
  end

  test "a request whose HTTP client disconnects doesn't keep the chain awake", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    :persistent_term.put({Upstream, :alpha}, %{delay: %{"eth_getBalance" => 6_000}})

    body = Jason.encode!(%{jsonrpc: "2.0", method: "eth_getBalance", params: @balance, id: 1})
    port = LassoWeb.Endpoint.config(:http)[:port]
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "POST /rpc/base HTTP/1.1\r\nhost: localhost\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    assert_receive {:chain, :woke}, 2_000
    assert_receive {:hit, :alpha, "eth_getBalance"}, 2_000
    :gen_tcp.close(socket)

    assert_receive {:chain, :slept}, 2_500
  end

  test "a request whose WebSocket client vanishes doesn't keep the chain awake", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    :persistent_term.put({Upstream, :alpha}, %{delay: %{"eth_getBalance" => 6_000}})

    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    Lasso.Test.Harness.Rpc.send!(wire, "eth_getBalance", @balance, 1)
    assert_receive {:chain, :woke}, 2_000
    assert_receive {:hit, :alpha, "eth_getBalance"}, 2_000
    Process.unlink(wire.pid)
    Process.exit(wire.pid, :kill)

    assert_receive {:chain, :slept}, 2_500
  end

  test "a request process killed outright doesn't keep the chain awake", %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")

    request =
      spawn(fn ->
        ChainSleep.begin("public", 8453)
        Process.sleep(:infinity)
      end)

    assert_receive {:chain, :woke}, 2_000
    Process.exit(request, :kill)
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
  end

  test "a woken chain's first check starts within a second while two subscription registries are suspended",
       %{dir: dir} do
    for slug <- ["first", "second"] do
      File.write!(Path.join(dir, "#{slug}.yml"), """
      ---
      name: #{slug}
      slug: #{slug}
      ---
      providers:
        - beta://#{key(:beta)}
      """)
    end

    start!(dir, "alpha://#{key(:alpha)}")

    registries =
      for slug <- ["first", "second"] do
        assert %{"result" => "0x1"} = rpc("/rpc/profile/#{slug}/base", "eth_getBalance", @balance)
        registry = GenServer.whereis(ClientSubscriptionRegistry.via(slug, 8453))
        :sys.suspend(registry)
        registry
      end

    on_exit(fn -> for r <- registries, Process.alive?(r), do: :sys.resume(r) end)
    Process.sleep(2 * @sleep_after_ms)
    flush()

    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert_receive {:hit, :alpha, "eth_blockNumber"}, 1_000
    for r <- registries, do: :sys.resume(r)
  end

  test "a wake is answered in normal time while a subscription registry is suspended", %{
    dir: dir
  } do
    File.write!(Path.join(dir, "keyed.yml"), """
    ---
    name: Keyed
    slug: keyed
    ---
    providers:
      - beta://#{key(:beta)}
    """)

    start!(dir, "alpha://#{key(:alpha)}")
    assert %{"result" => "0x1"} = rpc("/rpc/profile/keyed/base", "eth_getBalance", @balance)
    registry = GenServer.whereis(ClientSubscriptionRegistry.via("keyed", 8453))
    assert is_pid(registry)
    :sys.suspend(registry)
    on_exit(fn -> if Process.alive?(registry), do: :sys.resume(registry) end)

    # Sweeps run meanwhile; the public chain sleeps, and a request wakes it.
    Process.sleep(2 * @sleep_after_ms)
    refute ChainSleep.awake?("public", 8453)
    {ms, reply} = timed(fn -> rpc("/rpc/base", "eth_getBalance", @balance) end)
    assert %{"result" => "0x1"} = reply
    assert ms < 1_000
    :sys.resume(registry)
  end

  test "requests are answered with the sleep process gone, and its restart checks chains in use",
       %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    pid = GenServer.whereis(ChainSleep)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, ChainSleep)
    on_exit(fn -> Supervisor.restart_child(supervisor, ChainSleep) end)

    {ms, reply} = timed(fn -> rpc("/rpc/base", "eth_getBalance", @balance) end)
    assert %{"result" => "0x1"} = reply
    assert ms < 1_000

    {:ok, _} = Supervisor.restart_child(supervisor, ChainSleep)
    ChainSleep.put_sleep_after(@sleep_after_ms)
    flush()
    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert_receive {:chain, :woke}, 2_000
    assert checked_while_read?(:alpha)
  end

  test "a chain sleeps 30 quiet minutes after a subscription closes, not after it opened",
       %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")
    subscribe!()
    assert_receive {:chain, :woke}, 2_000
    refute_receive {:chain, :slept}, 4 * @sleep_after_ms

    :ok = unsubscribe!()
    refute_receive {:chain, :slept}, div(@sleep_after_ms, 2)
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
  end

  test "readiness stays ready for 15 s after a wake, then reports as before",
       %{dir: dir} do
    start!(dir, "alpha://#{key(:alpha)}")

    :persistent_term.put({Upstream, :alpha}, %{
      heads: :error,
      delay: %{"eth_blockNumber" => 1_000}
    })

    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert get("/api/ready?chain=base").status == 200

    # The first round failed: readiness says so, as it does for any chain.
    assert checked_while_read?(:alpha)
    # Reads keep the chain awake while the slow, failing check ends.
    for _ <- 1..8, do: rpc("/rpc/base", "eth_getBalance", @balance) && Process.sleep(200)
    assert get("/api/ready?chain=base").status == 503
  end

  test "a subscription held across a restart of the sleep process keeps its chain awake and its newHeads",
       %{dir: dir, rows: rows} do
    ref = {__MODULE__, :ws}
    dispatch = :cowboy_router.compile([{:_, [{"/[...]", WSUpstream, %{test_pid: self()}}]}])
    {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)
    ws = "ws://127.0.0.1:#{:ranch.get_port(ref)}/{network}/{key}"
    Application.put_env(:lasso, :provider_table, Enum.map(rows, &%{&1 | ws: ws, ws_chains: :all}))
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    start!(dir, "alpha://#{key(:alpha)}")
    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:rpc_frame, _, {:text, raw}}, 5_000
    assert %{"result" => _} = Jason.decode!(raw)
    assert_receive {:chain, :woke}, 2_000

    pid = GenServer.whereis(ChainSleep)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, ChainSleep)
    {:ok, _} = Supervisor.restart_child(supervisor, ChainSleep)
    ChainSleep.put_sleep_after(@sleep_after_ms)

    assert_receive {:chain, :woke}, 2_000
    refute_receive {:chain, :slept}, 3 * @sleep_after_ms
    assert ChainSleep.awake?("public", 8453)

    upstreams = for {:upstream, "eth_subscribe", socket} <- drain(), uniq: true, do: socket
    assert upstreams != []

    assert delivers_heads?(upstreams)
  end

  test "a reload that hands a written chain to the line keeps its subscription's socket and heads; it sleeps once the subscription ends",
       %{dir: dir, rows: rows, ports: ports} do
    ws_upstream!(rows, WSUpstream)
    instance = written!(dir, ports)

    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:rpc_frame, _, {:text, raw}}, 10_000
    assert %{"result" => _} = Jason.decode!(raw)
    assert_receive {:upstream, "eth_subscribe", socket}, 10_000

    start!(dir, "alpha://#{key(:alpha)}")
    assert Lasso.Providers.Catalog.lookup_instance_id("public", 8453, "alpha") == instance

    refute_receive :ws_closed, 3 * @sleep_after_ms
    refute_received {:chain, :slept}
    assert delivers_heads?([socket])

    Lasso.Test.Harness.Rpc.close!(wire)
    assert_receive {:chain, :slept}, 2_500
    assert_receive :ws_closed, 2_000
  end

  test "a written chain nothing uses falls asleep after a reload hands it to the line",
       %{dir: dir, rows: rows, ports: ports} do
    ws_upstream!(rows, WSUpstream)
    written!(dir, ports)
    assert_receive {:ws_open, _, _}, 10_000

    start!(dir, "alpha://#{key(:alpha)}")
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert_receive :ws_closed, 2_000
    refute_receive {:ws_open, _, _}, 1_000
  end

  test "a head still queued when its chain falls asleep doesn't bring a height back",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}")
    worker = queue_head!(7_000)

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    resume!(worker)
    assert heights() == [nil, nil]
    assert newest() == {:error, :no_data}
  end

  test "a head queued before a sleep doesn't bring a height back after the next wake; a new head counts",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}")
    worker = queue_head!(7_000)

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert_receive :ws_closed, 2_000
    drain()
    keep = keep_awake("/rpc/base", 30_000)
    assert_receive {:chain, :woke}, 1_000
    resume!(worker)
    assert heights() == [nil, nil]

    assert_receive {:upstream, "eth_subscribe", socket}, 10_000

    assert Enum.any?(1..80, fn _ ->
             send(socket, {:head, 7_001})
             Process.sleep(100)
             hd(heights()) == 7_001
           end)

    Task.shutdown(keep, :brutal_kill)
  end

  test "the log check doesn't judge by a header from before the sleep", %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}", "{base: {verify_logs: light}}")
    :persistent_term.put({Upstream, :alpha}, %{height: 7_000})
    keep = keep_awake("/rpc/base", 30_000)
    assert_receive {:upstream, "eth_subscribe", socket}, 10_000
    Task.shutdown(keep, :brutal_kill)

    header = Headers.build(7_000, timestamp: System.system_time(:second))

    assert Enum.any?(1..80, fn _ ->
             send(socket, {:head, header})
             Process.sleep(100)
             log_check(7_000)["bloom_check"] == "agreed"
           end)

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert %{"bloom_check" => "unchecked", "bloom_reason" => "no_header"} = log_check(7_000)
  end

  test "a head queued when a line chain falls asleep still counts for a written profile that shares the upstream",
       %{dir: dir, rows: rows, ports: ports} do
    ws_upstream!(rows, WSUpstream)

    File.write!(Path.join(dir, "typed.yml"), """
    ---
    name: Typed
    slug: typed
    ---
    #{written_chain(ports)}
    """)

    start!(dir, "alpha://#{key(:alpha)}")
    instance = Lasso.Providers.Catalog.lookup_instance_id("public", 8453, "alpha")
    assert instance == Lasso.Providers.Catalog.lookup_instance_id("typed", 8453, "alpha")
    worker = queue_head!(7_000)

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    resume!(worker)
    assert hd(heights()) == 7_000
  end

  test "asleep, a chain holds no WebSocket; a read wakes it over HTTP, the socket follows, and closes at sleep",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}")
    refute_receive {:ws_open, _, _}, 1_000

    {ms, reply} = timed(fn -> rpc("/rpc/base", "eth_getBalance", @balance) end)
    assert %{"result" => "0x1"} = reply
    assert ms < 1_000
    assert_receive {:ws_open, _, _}, 2_000

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert_receive :ws_closed, 2_000
    refute_receive {:ws_open, _, _}, 1_500
  end

  test "a read on a woken chain is answered when the provider refuses the WebSocket, and retries stop at sleep",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSRefuser)
    start!(dir, "alpha://#{key(:alpha)}")
    refute_receive :ws_refused, 1_000

    {ms, reply} = timed(fn -> rpc("/rpc/base", "eth_getBalance", @balance) end)
    assert %{"result" => "0x1"} = reply
    assert ms < 1_000
    assert_receive :ws_refused, 2_000

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    Process.sleep(200)
    drain()
    refute_receive :ws_refused, 3_000
  end

  test "a subscription that wakes a chain gets its feed on the first try, without the startup spread",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    Application.put_env(:lasso, :ws_startup_jitter_ms, 10_000)
    start!(dir, "alpha://#{key(:alpha)}")
    refute_receive {:ws_open, _, _}, 500

    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:rpc_frame, _, {:text, raw}}, 5_000
    assert %{"result" => id} = Jason.decode!(raw)
    assert is_binary(id)
    assert_receive {:upstream, "eth_subscribe", socket}, 1_000

    send(socket, {:head, 7_000})
    assert_receive {:rpc_frame, _, {:text, raw}}, 2_000
    assert %{"method" => "eth_subscription"} = Jason.decode!(raw)
  end

  test "a reload while asleep lets a rejected key retry on the next wake only",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSCloser, %{code: 1008, reason: "Invalid API key"})
    keyed!(dir, ["keyed1"])
    start!(dir, "alpha://#{key(:alpha)}")
    mine = "/base/" <> key(:alpha)

    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler,
        [[:lasso, :websocket, :disconnected], [:lasso, :chain, :slept], [:lasso, :chain, :woke]],
        fn
          [:lasso, :websocket, :disconnected], _, %{matched: :auth}, _ ->
            send(test_pid, :auth_close)

          [:lasso, :chain, event], _, %{profile: "public", chain_id: 8453}, _ ->
            send(test_pid, {:public_chain, event})

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    keep = keep_awake("/rpc/base", 2_000)
    assert_receive {:public_chain, :woke}, 1_000
    assert_receive {:ws_open, ^mine, _}, 2_000
    assert_receive :auth_close, 1_000
    refute_receive {:ws_open, ^mine, _}, 800

    assert %{"result" => "0x1"} = rpc("/rpc/profile/keyed1/base", "eth_getBalance", @balance)
    refute_receive {:ws_open, ^mine, _}, 1_000
    Task.await(keep, 10_000)

    assert_receive {:public_chain, :slept}, 4 * @sleep_after_ms
    keyed!(dir, ["keyed1", "keyed2"])
    assert :ok = ConfigStore.reload()
    refute_receive {:ws_open, ^mine, _}, 500

    keep = keep_awake("/rpc/base", 1_500)
    assert_receive {:public_chain, :woke}, 1_000
    assert_receive {:ws_open, ^mine, _}, 2_000
    assert_receive :auth_close, 1_000
    refute_receive {:ws_open, ^mine, _}, 500
    Task.await(keep, 10_000)

    assert_receive {:public_chain, :slept}, 4 * @sleep_after_ms
    keep = keep_awake("/rpc/base", 2_500)
    assert_receive {:public_chain, :woke}, 1_000
    refute_receive {:ws_open, ^mine, _}, 1_000

    keyed!(dir, ["keyed1", "keyed2", "keyed3"])
    assert :ok = ConfigStore.reload()
    assert_receive {:ws_open, ^mine, _}, 2_000
    Task.await(keep, 10_000)
  end

  test "a wait the provider asked for isn't cut short by a subscription's wake, on another profile's chain or its own",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSCloser, %{code: 1013})
    keyed!(dir, ["keyed1"])
    start!(dir, "alpha://#{key(:alpha)}")
    mine = "/base/" <> key(:alpha)

    keep = keep_awake("/rpc/base", 1_500)
    assert_receive {:ws_open, ^mine, _}, 2_000
    refute_receive {:ws_open, ^mine, _}, 500

    other = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/profile/keyed1/base", "ws"))
    on_exit(fn -> if Process.alive?(other.pid), do: Lasso.Test.Harness.Rpc.close!(other) end)
    Lasso.Test.Harness.Rpc.send!(other, "eth_subscribe", ["newHeads"], 1)
    refute_receive {:ws_open, ^mine, _}, 1_000
    Task.await(keep, 10_000)

    # Its own chain sleeps during the wait, and a subscription wakes it.
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:chain, :woke}, 1_000
    refute_receive {:ws_open, ^mine, _}, 1_000
  end

  test "a restart of the sleep process closes the sockets of chains it finds asleep",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    keyed!(dir, ["keyed1"])
    start!(dir, "alpha://#{key(:alpha)}")
    open = "/base/" <> key(:alpha)
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :websocket, :connected],
        fn _, _, metadata, _ -> send(test_pid, {:socket_connected, metadata.chain_id}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert_receive {:ws_open, ^open, _}, 2_000
    assert_receive {:socket_connected, 8453}, 2_000

    pid = GenServer.whereis(ChainSleep)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, ChainSleep)
    {:ok, _} = Supervisor.restart_child(supervisor, ChainSleep)
    ChainSleep.put_sleep_after(@sleep_after_ms)

    assert_receive :ws_closed, 2_000
    refute_receive {:ws_open, _, _}, 1_000
  end

  test "a restart of the sleep process doesn't redial a socket parked for a rejected key",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSCloser, %{code: 1008, reason: "Invalid API key"})
    start!(dir, "alpha://#{key(:alpha)}")
    mine = "/base/" <> key(:alpha)
    keep = keep_awake("/rpc/base", 1_500)
    assert_receive {:ws_open, ^mine, _}, 2_000
    refute_receive {:ws_open, ^mine, _}, 500

    pid = GenServer.whereis(ChainSleep)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, ChainSleep)
    {:ok, _} = Supervisor.restart_child(supervisor, ChainSleep)
    ChainSleep.put_sleep_after(@sleep_after_ms)

    refute_receive {:ws_open, ^mine, _}, 1_500
    Task.await(keep, 10_000)
  end

  test "the publisher's recovery doesn't redial a socket parked for a rejected key; a reload does",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSCloser, %{code: 1008, reason: "Invalid API key"})
    start!(dir, "alpha://#{key(:alpha)}")
    mine = "/base/" <> key(:alpha)
    keep = keep_awake("/rpc/base", 4_000)
    assert_receive {:ws_open, ^mine, _}, 2_000
    refute_receive {:ws_open, ^mine, _}, 500

    # What the publisher runs when a reload's cleanup failed, or a worker supervisor restarted.
    publisher = GenServer.whereis(Lasso.Providers.Catalog.Owner)
    send(publisher, :retry_runtime_reconcile)
    :sys.get_state(publisher)
    refute_receive {:ws_open, ^mine, _}, 1_000

    assert :ok = ConfigStore.reload()
    assert_receive {:ws_open, ^mine, _}, 2_000
    Task.await(keep, 10_000)
  end

  test "an asleep chain's provider doesn't show its WebSocket as down", %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}")
    entry = Lasso.Fleet.SystemView.entry(Lasso.Fleet.SystemView.current(), "public")
    [connection] = LassoWeb.Dashboard.ProviderConnection.fetch_connections(entry)
    assert connection.ws_url == nil

    assert LassoWeb.Dashboard.ProviderStatusProjection.explain(connection).reason !=
             :websocket_disconnected
  end

  test "a wait the provider asked for, after a connect a written profile started while the line chain slept, isn't cut short by the line chain's wake",
       %{dir: dir, rows: rows, ports: ports} do
    ws_upstream!(rows, WSCloser, %{code: 1013})
    start!(dir, "alpha://#{key(:alpha)}")
    mine = "/base/" <> key(:alpha)
    refute_receive {:ws_open, ^mine, _}, 1_000
    wsport = :ranch.get_port({__MODULE__, WSCloser})

    File.write!(Path.join(dir, "typed.yml"), """
    ---
    name: Typed
    slug: typed
    ---
    chains:
      base:
        chain_id: 8453
        providers:
          - id: mine
            url: http://127.0.0.1:#{ports.alpha}/base/#{key(:alpha)}
            ws_url: ws://127.0.0.1:#{wsport}/base/#{key(:alpha)}
    """)

    assert :ok = ConfigStore.reload()
    assert_receive {:ws_open, ^mine, _}, 5_000
    Process.sleep(1_500)
    drain()

    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert_receive {:chain, :woke}, 1_000
    refute_receive {:ws_open, ^mine, _}, 2_000
  end

  test "a restart of the sleep process keeps the socket of a subscribed chain open", %{
    dir: dir,
    rows: rows
  } do
    ws_upstream!(rows, WSUpstream)
    start!(dir, "alpha://#{key(:alpha)}")
    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:upstream, "eth_subscribe", _socket}, 15_000
    drain()

    pid = GenServer.whereis(ChainSleep)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, ChainSleep)
    {:ok, _} = Supervisor.restart_child(supervisor, ChainSleep)
    ChainSleep.put_sleep_after(@sleep_after_ms)

    refute_receive :ws_closed, 1_000
  end

  test "a subscription right after a reload connects at once, though the socket started before its first publication",
       %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    Application.put_env(:lasso, :ws_startup_jitter_ms, 10_000)
    start!(dir, "alpha://#{key(:alpha)}")

    wire = Lasso.Test.Harness.Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Lasso.Test.Harness.Rpc.close!(wire) end)
    Lasso.Test.Harness.Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert_receive {:ws_open, _, _}, 2_000
    assert_receive {:upstream, "eth_subscribe", _socket}, 3_000
  end

  test "chains waking together spread their socket connects", %{dir: dir, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    Application.put_env(:lasso, :ws_startup_jitter_ms, 1_000)
    slugs = for n <- 1..5, do: "keyed#{n}"

    for slug <- slugs do
      File.write!(Path.join(dir, "#{slug}.yml"), """
      ---
      name: #{slug}
      slug: #{slug}
      ---
      providers:
        - alpha://#{key(slug)}
      """)
    end

    start!(dir, "alpha://#{key(:alpha)}")
    refute_receive {:ws_open, _, _}, 500

    # Reads keep the chains awake through the spread.
    for _ <- 1..15 do
      slugs
      |> Task.async_stream(&rpc("/rpc/profile/#{&1}/base", "eth_getBalance", @balance))
      |> Stream.run()

      Process.sleep(100)
    end

    opened =
      for _ <- slugs do
        assert_receive {:ws_open, _, at}, 3_000
        at
      end

    assert Enum.max(opened) - Enum.min(opened) > 50
  end

  test "a line chain's sleep keeps the heights of an upstream a written profile shares", %{
    dir: dir,
    ports: ports
  } do
    File.write!(Path.join(dir, "typed.yml"), """
    ---
    name: Typed
    slug: typed
    ---
    chains:
      base:
        chain_id: 8453
        monitoring:
          probe_interval_ms: 1000
        providers:
          - id: mine
            url: http://127.0.0.1:#{ports.alpha}/base/#{key(:alpha)}
    """)

    start!(dir, "alpha://#{key(:alpha)}")
    instance = Lasso.Providers.Catalog.lookup_instance_id("public", 8453, "alpha")
    assert instance == Lasso.Providers.Catalog.lookup_instance_id("typed", 8453, "mine")

    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)
    assert poll_until(fn -> heights() |> hd() |> is_integer() end)
    worker = GenServer.whereis(Lasso.BlockSync.Worker.via(8453, instance))

    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert is_integer(hd(heights()))
    assert GenServer.whereis(Lasso.BlockSync.Worker.via(8453, instance)) == worker
  end

  test "a sleeping chain's heights are forgotten when a reload removes the written profile that kept them",
       %{dir: dir, ports: ports, rows: rows} do
    ws_upstream!(rows, WSUpstream)
    typed = Path.join(dir, "typed.yml")
    File.write!(typed, "---\nname: Typed\nslug: typed\n---\n" <> written_chain(ports))

    start!(dir, "alpha://#{key(:alpha)}")
    assert poll_until(fn -> heights() |> hd() |> is_integer() end)
    assert_receive {:chain, :slept}, 4 * @sleep_after_ms
    assert is_integer(hd(heights()))

    File.rm!(typed)
    assert :ok = ConfigStore.reload()
    :sys.get_state(ChainSleep)
    assert heights() == [nil, nil]
    assert newest() == {:error, :no_data}
    refute ChainSleep.awake?("public", 8453)
  end

  test "a reload that fails to publish doesn't mark a written chain awake as a line chain",
       %{dir: dir, rows: rows, ports: ports} do
    ws_upstream!(rows, WSUpstream)
    written!(dir, ports)
    {:ok, written} = ConfigStore.get_chain("public", 8453)
    refute written.sleeps

    pid = GenServer.whereis(Lasso.Fleet.Tables)
    [supervisor | _] = Process.info(pid, :dictionary) |> elem(1) |> Keyword.fetch!(:"$ancestors")
    :ok = Supervisor.terminate_child(supervisor, Lasso.Fleet.Tables)
    on_exit(fn -> Supervisor.restart_child(supervisor, Lasso.Fleet.Tables) end)

    File.write!(
      Path.join(dir, "public.yml"),
      "---\nname: Public\nslug: public\n---\nchains: {}\n"
    )

    System.put_env("LASSO_PROVIDERS", "alpha://#{key(:alpha)}")
    assert {:error, _} = ConfigStore.reload()
    assert {:ok, ^written} = ConfigStore.get_chain("public", 8453)
    refute ChainSleep.awake?("public", %{written | sleeps: true})

    {:ok, _} = Supervisor.restart_child(supervisor, Lasso.Fleet.Tables)
    assert :ok = ConfigStore.reload()
    assert ChainSleep.awake?("public", 8453)
  end

  test "a line chain's sleep keeps the heights of an upstream an awake line chain shares", %{
    dir: dir
  } do
    File.write!(Path.join(dir, "keyed.yml"), """
    ---
    name: Keyed
    slug: keyed
    ---
    providers:
      - alpha://#{key(:alpha)}
    """)

    start!(dir, "alpha://#{key(:alpha)}")
    assert %{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance", @balance)

    keep_awake =
      Task.async(fn ->
        Enum.each(1..40, fn _ ->
          rpc("/rpc/profile/keyed/base", "eth_getBalance", @balance)
          Process.sleep(100)
        end)
      end)

    assert poll_until(fn -> heights() |> hd() |> is_integer() end)
    assert_receive {:chain, :slept}, 4_000
    assert ChainSleep.awake?("keyed", 8453)
    assert is_integer(hd(heights()))
    Task.await(keep_awake, 10_000)
  end

  defp keyed!(dir, slugs) do
    for slug <- slugs do
      File.write!(Path.join(dir, "#{slug}.yml"), """
      ---
      name: #{slug}
      slug: #{slug}
      ---
      providers:
        - alpha://#{key(slug)}
      """)
    end
  end

  # Reads on `path` every 50 ms for `ms`, so its chain stays awake.
  defp keep_awake(path, ms) do
    Task.async(fn ->
      for _ <- 1..div(ms, 50) do
        rpc(path, "eth_getBalance", @balance)
        Process.sleep(50)
      end
    end)
  end

  # The public profile with "base" written in it, on the endpoints the line gives alpha.
  # Returns the upstream's instance ID.
  defp written!(dir, ports) do
    File.write!(
      Path.join(dir, "public.yml"),
      "---\nname: Public\nslug: public\n---\n" <> written_chain(ports)
    )

    System.delete_env("LASSO_PROVIDERS")
    assert :ok = ConfigStore.reload()
    Lasso.Providers.Catalog.lookup_instance_id("public", 8453, "alpha")
  end

  defp written_chain(ports) do
    """
    chains:
      base:
        chain_id: 8453
        providers:
          - id: alpha
            url: http://127.0.0.1:#{ports.alpha}/base/#{key(:alpha)}
            ws_url: ws://127.0.0.1:#{:ranch.get_port({__MODULE__, WSUpstream})}/base/#{key(:alpha)}
    """
  end

  # Wakes the public chain, waits for a stored head, then holds the process that stores heads
  # and has the provider send `number`. HTTP checks fail, so only WebSocket heads count.
  defp queue_head!(number) do
    :persistent_term.put({Upstream, :alpha}, %{heads: :error})

    socket =
      Enum.find_value(1..150, fn _ ->
        rpc("/rpc/base", "eth_getBalance", @balance)

        receive do
          {:upstream, "eth_subscribe", socket} -> socket
        after
          100 -> nil
        end
      end)

    assert is_pid(socket)

    assert poll_until(fn ->
             send(socket, {:head, number - 1})
             hd(heights()) == number - 1
           end)

    instance = Lasso.Providers.Catalog.lookup_instance_id("public", 8453, "alpha")
    worker = GenServer.whereis(Lasso.BlockSync.Worker.via(8453, instance))
    :ok = :sys.suspend(worker)
    on_exit(fn -> if Process.alive?(worker), do: :sys.resume(worker) end)
    send(socket, {:head, number})
    worker
  end

  # A head passes through the worker's mailbox twice, so two calls see it stored or dropped.
  defp resume!(worker) do
    :ok = :sys.resume(worker)
    for _ <- 1..2, do: :sys.get_state(worker, 10_000)
  end

  defp delivers_heads?(sockets) do
    Enum.find_value(1..20, fn n ->
      for socket <- sockets, do: send(socket, {:head, 5_000 + n})

      receive do
        {:rpc_frame, _, {:text, raw}} ->
          match?(%{"method" => "eth_subscription"}, Jason.decode!(raw))
      after
        300 -> nil
      end
    end)
  end

  defp ws_upstream!(rows, handler, extra \\ %{}) do
    ref = {__MODULE__, handler}
    state = Map.put(extra, :test_pid, self())
    dispatch = :cowboy_router.compile([{:_, [{"/[...]", handler, state}]}])
    {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)
    ws = "ws://127.0.0.1:#{:ranch.get_port(ref)}/{network}/{key}"
    Application.put_env(:lasso, :provider_table, Enum.map(rows, &%{&1 | ws: ws, ws_chains: :all}))
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
  end

  defp drain(acc \\ []) do
    receive do
      message -> drain([message | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp subscribe! do
    via = Lasso.Core.Streaming.ClientSubscriptionRegistry.via("public", 8453)
    registry = GenServer.whereis(via)
    assert is_pid(registry)

    :ok =
      Lasso.Core.Streaming.ClientSubscriptionRegistry.add_client(
        "public",
        8453,
        "sleep-test-subscription",
        self(),
        {:newHeads}
      )

    registry
  end

  defp unsubscribe! do
    {:ok, _key} =
      Lasso.Core.Streaming.ClientSubscriptionRegistry.remove_client(
        "public",
        8453,
        "sleep-test-subscription"
      )

    :ok
  end

  defp start!(dir, line, chains \\ "{}") do
    File.write!(
      Path.join(dir, "public.yml"),
      "---\nname: Public\nslug: public\n---\nchains: #{chains}\n"
    )

    System.put_env("LASSO_PROVIDERS", line)
    assert :ok = ConfigStore.reload()
    flush()
  end

  defp key(name), do: "planted#{name}KEY0123456789abcdef"

  # Keeps requests coming, so the chain stays awake, until `done?` holds.
  defp poll_until(done?) do
    Enum.find_value(1..150, fn _ ->
      rpc("/rpc/base", "eth_getBalance", @balance)
      if done?.(), do: true, else: Process.sleep(100) && nil
    end)
  end

  # Whether a head check reaches the upstream. The first one starts at least 250 ms after a
  # wake, so without more reads a slow run can fall asleep before it.
  defp checked_while_read?(name) do
    poll_until(fn ->
      receive do
        {:hit, ^name, "eth_blockNumber"} -> true
      after
        0 -> false
      end
    end)
  end

  # The chain's newest block, and each provider's last height.
  defp newest, do: Lasso.BlockSync.Registry.get_consensus_height(8453)

  defp heights do
    for id <- ["alpha", "beta"] do
      instance = Lasso.Providers.Catalog.lookup_instance_id("public", 8453, id)

      case instance && Lasso.BlockSync.Registry.get_height(8453, instance) do
        {:ok, {height, _at, _source, _meta}} -> height
        {:ok, height} -> height
        _ -> nil
      end
    end
  end

  # The round lags held for the public profile's upstreams.
  defp lags do
    alias Lasso.Providers.Catalog
    {:ok, plan} = Catalog.get_routing_plan(Catalog.snapshot(), "public", 8453)
    for {_id, %{lag: lag}} <- Lasso.BlockSync.Registry.get_head_lags(plan.head_scope), do: lag
  end

  defp assert_quiet(name, ms) do
    refute_receive {:hit, ^name, _method}, ms
  end

  defp flush do
    receive do
      {:hit, _, _} -> flush()
      {:chain, _} -> flush()
    after
      100 -> :ok
    end
  end

  defp rpc(path, method, params) do
    body = Jason.encode!(%{jsonrpc: "2.0", method: method, params: params, id: 1})

    {:ok, response} =
      Finch.build(:post, url(path), [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 10_000)

    Jason.decode!(response.body)
  end

  # What the reply to a search of one block for an address's logs says was checked.
  defp log_check(number) do
    block = "0x" <> Integer.to_string(number, 16)
    search = %{address: "0x" <> String.duplicate("a", 40), fromBlock: block, toBlock: block}
    rpc("/rpc/base?include_meta=body", "eth_getLogs", [search])["lasso_meta"]["log_check"]
  end

  defp get(path) do
    {:ok, response} = Finch.build(:get, url(path)) |> Finch.request(Lasso.Finch)
    response
  end

  defp url(path, scheme \\ "http"),
    do: "#{scheme}://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}#{path}"
end
