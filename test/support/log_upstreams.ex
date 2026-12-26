defmodule Lasso.Test.LogUpstreams do
  @moduledoc """
  Local fake upstreams for wide `eth_getLogs` tests: each counts its logs calls to the test
  process and can answer, stall, fail, cut a reply short or serve a fixture block's header and
  receipts. Imported by the log quorum integration tests.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Lasso.BlockSync.Registry
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @address "0x" <> String.duplicate("aa", 20)
  @from 0x1000
  @to 0x1009
  @block_path Path.expand("../lasso_core/log_proof/arbitrum_535543687.json.gz", __DIR__)
  @external_resource @block_path

  defmodule Upstream do
    import Plug.Conn

    @by_hash ["eth_getBlockByHash", "eth_getBlockReceipts"]

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      if request["method"] == "eth_getLogs",
        do: send(opts[:observer], {:upstream, opts[:name], self()})

      if opts[:report_reads] && request["method"] != "eth_getLogs",
        do: send(opts[:observer], {:read, opts[:name], request["method"], request["params"]})

      case {request["method"], opts[:by_hash], opts[:by_number]} do
        {"eth_getBlockByNumber", _, by_number} when by_number != nil ->
          by_number(conn, request, opts, by_number)

        {method, by_hash, _by_number} when by_hash != nil and method in @by_hash ->
          by_hash(conn, request, opts, method)

        {method, _by_hash, _by_number} ->
          served(conn, request, opts, method, opts[:block])
      end
    end

    # A provider whose headers by number come from another node than its logs and receipts: other
    # blocks, slow, slow from a moment on, refused, or none.
    defp by_number(conn, _request, _opts, :error), do: send_resp(conn, 500, "unavailable")
    defp by_number(conn, request, _opts, :absent), do: reply(conn, request, nil)

    defp by_number(conn, request, opts, {:slow, ms}) do
      Process.sleep(ms)
      served(conn, request, opts, "eth_getBlockByNumber", opts[:block])
    end

    # Fast until the monotonic millisecond stored under `key`, then `ms` slow.
    defp by_number(conn, request, opts, {:slow_from, key, ms}) do
      if System.monotonic_time(:millisecond) >= :persistent_term.get(key, :infinity),
        do: Process.sleep(ms)

      served(conn, request, opts, "eth_getBlockByNumber", opts[:block])
    end

    defp by_number(conn, request, opts, {:blocks, blocks}),
      do: by_block(conn, request, opts, "eth_getBlockByNumber", blocks)

    # Reads by hash, of a header or of receipts, that find no block or are refused.
    defp by_hash(conn, request, opts, method) do
      case {request["params"], opts[:by_hash]} do
        {[<<"0x", _::binary-size(64)>> | _], :absent} -> reply(conn, request, nil)
        {[<<"0x", _::binary-size(64)>> | _], :error} -> send_resp(conn, 500, "unavailable")
        _by_number -> served(conn, request, opts, method, opts[:block])
      end
    end

    defp served(conn, request, opts, method, block) do
      case {method, block} do
        {"eth_chainId", _} -> reply(conn, request, "0x" <> Integer.to_string(opts[:chain], 16))
        {"eth_getLogs", _} -> logs(conn, request, opts[:logs])
        {"eth_getBlock" <> _, :absent} -> reply(conn, request, nil)
        {method, {:blocks, blocks}} -> by_block(conn, request, opts, method, blocks)
        {"eth_getBlockReceipts", %{} = block} -> evidence(conn, request, opts, block["receipts"])
        {"eth_getBlockBy" <> _, %{} = block} -> evidence(conn, request, opts, block["header"])
        _other -> reply(conn, request, opts[:head])
      end
    end

    # Blocks by height: a read by number or hash gets the block it names, or no block.
    defp by_block(conn, request, opts, method, blocks) do
      [selector | _] = request["params"]

      block =
        Enum.find(Map.values(blocks), fn %{"header" => header} ->
          selector in [header["number"], header["hash"]]
        end)

      case {method, block} do
        {"eth_getBlockReceipts", %{} = block} -> evidence(conn, request, opts, block["receipts"])
        {"eth_getBlockBy" <> _, %{} = block} -> evidence(conn, request, opts, block["header"])
        {"eth_getBlock" <> _, nil} -> reply(conn, request, nil)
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

    # Answers once the test sends `:release` to the handler it was told about.
    defp logs(conn, request, {:gated, logs}) do
      receive do
        :release -> logs(conn, request, logs)
      end
    end

    # Answers, then tells the test the answer is on its way.
    defp logs(conn, request, {:announced, observer, name, logs}) do
      conn = logs(conn, request, logs)
      send(observer, {:answered, name})
      conn
    end

    # Sends the head of the reply, then never the rest.
    defp logs(conn, request, {:cut, logs}) do
      body = Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: logs})
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, binary_part(body, 0, div(byte_size(body), 2)))
      Process.sleep(5_000)
      conn
    end

    defp logs(conn, request, {:sequence, counter, behaviours}) do
      :counters.add(counter, 1, 1)
      index = min(:counters.get(counter, 1), length(behaviours)) - 1
      logs(conn, request, Enum.at(behaviours, index))
    end

    # Sends the head of the reply, then drops the connection.
    defp logs(conn, request, {:dropped, logs}) do
      body = Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: logs})
      conn = send_chunked(conn, 200)
      {:ok, _conn} = chunk(conn, binary_part(body, 0, div(byte_size(body), 2)))
      Process.exit(self(), :kill)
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

  # Answers on a WebSocket: logs, and the fixture block's header and receipts as `Upstream` serves
  # them. Each header read is reported to the test as `{:socket_header, name}`. Logs given as
  # `{:closing, logs}` are answered, then the socket is closed.
  defmodule SocketUpstream do
    def init(req, opts), do: {:cowboy_websocket, req, opts}

    def websocket_init(opts) do
      send(opts[:observer], {:socket, opts[:name]})
      {:ok, opts}
    end

    def websocket_handle({:text, raw}, opts) do
      request = Jason.decode!(raw)
      method = request["method"]

      if method == "eth_getLogs",
        do: send(opts[:observer], {:upstream, opts[:name], self()})

      if String.starts_with?(method, "eth_getBlockBy"),
        do: send(opts[:observer], {:socket_header, opts[:name]})

      case {method, opts[:logs]} do
        {"eth_getLogs", {:closing, logs}} -> {[reply(request, logs), :close], opts}
        _other -> {[reply(request, result(request, opts))], opts}
      end
    end

    def websocket_handle(_frame, opts), do: {:ok, opts}

    defp reply(request, result),
      do: {:text, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})}

    defp result(%{"method" => method} = request, opts) do
      block =
        case {method, opts[:by_number]} do
          {"eth_getBlockByNumber", by_number} when by_number != nil -> by_number
          _other -> opts[:block]
        end

      case {method, block} do
        {"eth_chainId", _} -> "0x" <> Integer.to_string(opts[:chain], 16)
        {"eth_getLogs", _} -> opts[:logs]
        {"eth_subscribe", _} -> "0x1"
        {"eth_getBlock" <> _, :absent} -> nil
        {_method, {:blocks, blocks}} -> by_block(request, method, blocks, opts)
        {"eth_getBlockReceipts", %{} = block} -> block["receipts"]
        {"eth_getBlockBy" <> _, %{} = block} -> block["header"]
        _other -> opts[:head]
      end
    end

    defp by_block(%{"params" => [selector | _]}, method, blocks, opts) do
      block =
        Enum.find(Map.values(blocks), fn %{"header" => header} ->
          selector in [header["number"], header["hash"]]
        end)

      case {method, block} do
        {"eth_getBlockReceipts", %{} = block} -> block["receipts"]
        {"eth_getBlockBy" <> _, %{} = block} -> block["header"]
        {"eth_getBlock" <> _, nil} -> nil
        _other -> opts[:head]
      end
    end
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

  # A fresh chain under `verify_logs: full` with `:lasso, :log_quorum` at `setting` (`nil` leaves
  # it unset), and the events and baselines the assertions read.
  def setup_quorum(setting) do
    previous = Application.get_env(:lasso, :http_client)
    saved = Application.get_env(:lasso, :log_quorum)
    evidence = Application.get_env(:lasso, :log_evidence)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    restore(:log_quorum, setting)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)
      restore(:log_quorum, saved)
      restore(:log_evidence, evidence)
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
      "#{handler}-send",
      [:lasso, :rpc, :log_quorum, :send],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain, do: send(test, :peer_send)
      end,
      nil
    )

    :telemetry.attach(
      "#{handler}-ledger",
      [:lasso, :rpc, :runner_send_mismatch],
      fn _event, _measurements, metadata, _ -> send(test, {:send_mismatch, metadata}) end,
      nil
    )

    :telemetry.attach(
      "#{handler}-outcome",
      [:lasso, :rpc, :log_quorum, :outcome],
      fn _event, _measurements, metadata, _ ->
        if metadata.chain_id == chain, do: send(test, {:outcome, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      :telemetry.detach("#{handler}-outcome")
      :telemetry.detach("#{handler}-report")
      :telemetry.detach("#{handler}-send")
      :telemetry.detach("#{handler}-ledger")
    end)

    # A watcher left from an earlier test would release bytes into this test's baseline.
    await(fn -> helpers() == [] end, 150)
    admission = UpstreamAdmission.stats()
    %{chain: chain, bytes: admission.response_bytes, reclaimed: admission.reclaimed}
  end

  def sequence(behaviours), do: {:sequence, :counters.new(1, []), Enum.map(behaviours, &logs/1)}

  def put_heights(chain, heights) do
    for {name, height} <- heights,
        do:
          Registry.put_height(
            chain,
            Providers.Catalog.lookup_instance_id("public", chain, name),
            height,
            :http
          )
  end

  def put_stale_height(chain, name, height) do
    instance = Providers.Catalog.lookup_instance_id("public", chain, name)
    at = System.system_time(:millisecond) - :timer.minutes(10)
    :ok = Registry.put_height_at(chain, instance, height, at, :http, %{})
  end

  def port(chain, name), do: :ranch.get_port({__MODULE__, chain, name})

  def helpers, do: labeled(&match?({Lasso.RPC.LogQuorum, _role}, &1))

  def watchers, do: labeled(&(&1 == {Lasso.RPC.LogQuorum, :watcher}))

  def peers, do: labeled(&(&1 == {Lasso.RPC.LogQuorum, :peer}))

  def labeled(label?), do: for(pid <- Process.list(), label?.(:proc_lib.get_label(pid)), do: pid)

  # Records each process that a process started from now on spawns into `Lasso.RPC.LogQuorum`.
  def trace_spawns do
    tracer = spawn(fn -> collect([]) end)
    :erlang.trace(:new_processes, true, [:procs, {:tracer, tracer}])
    on_exit(fn -> :erlang.trace(:new_processes, false, [:procs]) end)
    tracer
  end

  def collect(spawned) do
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

  def spawned(tracer) do
    :erlang.trace(:new_processes, false, [:procs])
    send(tracer, {:spawned, self()})
    assert_receive {:spawned, spawned}, 1_000
    spawned
  end

  def await(check, attempts \\ 50) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("not released: #{inspect(UpstreamAdmission.stats())}")
      true -> Process.sleep(20) && await(check, attempts - 1)
    end
  end

  def calls do
    Process.sleep(100)
    drain(%{})
  end

  def drain(acc) do
    receive do
      {:upstream, name, _handler} -> drain(Map.update(acc, name, 1, &(&1 + 1)))
    after
      0 -> acc
    end
  end

  def logs(:rows), do: rows()

  def logs(:fewer), do: tl(rows())

  def logs(:hang), do: {:slow, 3_000, rows()}

  def logs(:empty), do: []

  def logs(:timeout), do: {:slow, 1_000, rows()}

  def logs(:late), do: {:slow, 3_000, rows()}

  def logs(:stall), do: {:slow, 4_000, rows()}

  def logs(:dropped), do: {:dropped, rows()}

  def logs(:range_refused), do: {:error, -32_005, "query returned more than 10000 results"}

  def logs(:invalid_params), do: {:error, -32_602, "invalid params"}

  def logs(:slow_invalid_params), do: {:slow, 300, logs(:invalid_params)}

  def logs(behaviour), do: behaviour

  def rows(numbers \\ [@from, @from + 4, @from + 9]) do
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

  def filter, do: %{"address" => @address, "fromBlock" => hex(@from), "toBlock" => hex(@to)}

  def block, do: @block_path |> File.read!() |> :zlib.gunzip() |> Jason.decode!()

  def block_number,
    do: String.to_integer(String.trim_leading(block()["header"]["number"], "0x"), 16)

  # `base` at another height, or at its own under another hash, as on a side branch.
  def moved(base, changes) do
    header = Map.merge(base["header"], changes)
    {:ok, encoded, _claim} = LassoCore.LogProof.header(header)
    hash = "0x" <> Base.encode16(ExKeccak.hash_256(encoded), case: :lower)
    %{base | "header" => Map.put(header, "hash", hash)}
  end

  def at(base, number), do: moved(base, %{"number" => hex(number)})

  # `base` at its height with no logs: receipts that hold none, under a root they rebuild and an
  # all-zero bloom.
  def emptied(base) do
    receipts = Enum.map(base["receipts"], &Map.put(&1, "logs", []))
    {:ok, root} = Lasso.RPC.LogProof.receipts_root(receipts)
    root = "0x" <> Base.encode16(root, case: :lower)
    bloom = "0x" <> String.duplicate("00", 256)
    block = moved(base, %{"logsBloom" => bloom, "receiptsRoot" => root})
    %{block | "receipts" => receipts, "logs" => []}
  end

  # The rows `block` holds, named by its height and hash.
  def rows_of(%{"header" => header} = block) do
    named = %{"blockNumber" => header["number"], "blockHash" => header["hash"]}
    for row <- block["logs"], do: Map.merge(row, named)
  end

  def blocks(blocks), do: {:blocks, Map.new(blocks, &{&1["header"]["number"], &1})}

  # Upstreams serving the block's header and receipts, with their head past it.
  def fixture(block), do: %{block: block, head: block_number() + 0x100}

  def block_filter,
    do: %{"fromBlock" => hex(block_number() - 2), "toBlock" => hex(block_number())}

  def get_logs(chain, filter \\ filter()) do
    {:ok, response} = request(chain, filter, 5_000)
    assert response.status == 200
    response.body
  end

  def request(chain, filter, timeout, path \\ nil) do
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

  def new_chain do
    chain = 760_000_000 + rem(System.unique_integer([:positive]), 100_000_000)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    :ok = put_chain(chain, "full")
    chain
  end

  # Ends a chain from `new_chain/0` and its upstreams before the test does.
  def drop_chain(chain, names) do
    for name <- names, do: Plug.Cowboy.shutdown({__MODULE__, chain, name})
    Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
    ChainHelper.remove_chain("public", chain)
  end

  def put_chain(chain, level),
    do:
      ChainHelper.put_chain("public", chain, %{
        display_name: "Log quorum",
        providers: [],
        verify_logs: level
      })

  def add_upstreams(chain, upstreams, host \\ &"#{&1}.localhost") do
    for {upstream, priority} <- Enum.with_index(upstreams, 1) do
      {name, logs, config} =
        case upstream do
          {name, logs} -> {name, logs, %{}}
          upstream -> upstream
        end

      ref = {__MODULE__, chain, name}

      {served, config} =
        if is_map(config),
          do:
            Map.split(config, [
              :block,
              :by_number,
              :by_hash,
              :evidence_ms,
              :head,
              :report_reads,
              :transport
            ]),
          else: {%{}, config}

      {transport, served} = Map.pop(served, :transport, if(config == :ws, do: :ws, else: :http))
      config = if is_map(config), do: config, else: %{}

      head = hex(Map.get(served, :head, @to + 0x100))
      opts = [chain: chain, name: name, logs: logs, head: head, observer: self()]
      opts = opts ++ Map.to_list(Map.delete(served, :head))
      config = Map.merge(config, listen(transport, ref, opts, host.(name)))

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

  # A `:ws` upstream answers on a WebSocket only, given as `:ws` or as `transport: :ws` in a fixture
  # map; `transport: :both` adds a WebSocket beside the HTTP listener, on the same host.
  defp listen(:ws, ref, opts, host) do
    dispatch = :cowboy_router.compile([{:_, [{"/", SocketUpstream, opts}]}])
    {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ref) end)
    %{ws_url: "ws://#{host}:#{:ranch.get_port(ref)}/"}
  end

  defp listen(:both, ref, opts, host),
    do: Map.merge(listen(:http, ref, opts, host), listen(:ws, {ref, :ws}, opts, host))

  defp listen(:http, ref, opts, host) do
    {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
    %{url: "http://#{host}:#{:ranch.get_port(ref)}"}
  end

  def restore(key, nil), do: Application.delete_env(:lasso, key)

  def restore(key, value), do: Application.put_env(:lasso, key, value)

  def hex(n), do: "0x" <> String.downcase(Integer.to_string(n, 16))

  # The next comparison's event, with the peer sends counted since the last one.
  def report do
    assert_receive {:quorum, measurements, metadata}, 2_000
    {Map.put(measurements, :sends, sends(0)), metadata}
  end

  def sends(count) do
    receive do
      :peer_send -> sends(count + 1)
    after
      0 -> count
    end
  end

  # Every lease was released by its owner. Only an attempt cut off in flight, whose slot its
  # transport held, is reclaimed after that transport exits; `cut` counts them, or is `:killed`
  # when the test killed a helper itself and `:any` when a peer may or may not be in flight.
  def assert_released(%{bytes: bytes, reclaimed: reclaimed}, cut \\ 0) do
    await(fn -> UpstreamAdmission.stats().response_bytes == bytes end)
    await(fn -> UpstreamAdmission.stats().node_inflight == 0 end)
    await(fn -> helpers() == [] end)
    refute_received {:send_mismatch, _}

    if cut not in [:killed, :any],
      do: assert(UpstreamAdmission.stats().reclaimed == reclaimed + cut)
  end
end
