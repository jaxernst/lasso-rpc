defmodule Lasso.ProviderLineIntegrationTest do
  @moduledoc """
  Starts Lasso on a profile directory with `LASSO_PROVIDERS` naming mock providers, and
  checks what the default routes serve and that no output carries a key: HTTP and
  WebSocket replies, include_meta, log lines at debug level, crash reports, Lasso's
  telemetry events, exported traces, metrics, the dashboard, process state, reload and
  check-config errors and `--expand`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Operator.Commands
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.Rpc

  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  @keys %{
    alpha: "plantALPHAkey0123456789abcdefXYZ",
    beta: "plant/beta+key0123456789==",
    closed: "plant gamma%41#?&key0123456789",
    delta: "plantDELTA/close+key0123456789xyz",
    letters: "abcdefghijklmno-pqrstuvwxyzabcd",
    hex: "0x5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed",
    lower: "plant/lower+key0123456789==",
    plainhex: "5eed5eed5eed5eed5eed5eed5eed5eed"
  }
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  # Answers as `:persistent_term` says for its name, echoing the request path, which holds
  # the key, in every error.
  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      send(opts[:test_pid], {:hit, opts[:name], request["method"]})

      case {request["method"], :persistent_term.get({__MODULE__, opts[:name]}, :ok)} do
        {"eth_chainId", _} ->
          reply(conn, 200, request, %{result: "0x2105"})

        {"eth_blockNumber", _} ->
          reply(conn, 200, request, %{result: "0x64"})

        {_, :ok} ->
          reply(conn, 200, request, %{result: "0x1"})

        {_, :bad_key} ->
          reply(conn, 401, request, %{error: echo(conn, -32_001)})

        {_, :slow} ->
          Process.sleep(1_000)
          reply(conn, 200, request, %{result: "0x1"})
      end
    end

    # The path as sent, its last segment alone, and with lowercase percent escapes.
    defp echo(conn, code) do
      path = conn.request_path
      lower = Regex.replace(~r/%[0-9A-F]{2}/, path, &String.downcase/1)

      text =
        "invalid key at #{path} (#{lower}) (#{Lasso.ProviderLineIntegrationTest.mixed_case(path)})"

      segment = path |> String.split("/") |> List.last()

      %{
        code: code,
        message: text,
        data: %{"path" => path, "segment" => segment, "hex" => "0x" <> segment, "detail" => text}
      }
    end

    defp reply(conn, status, request, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: request["id"]}, body)))
    end
  end

  # A WebSocket upstream that serves subscriptions, refuses the upgrade echoing its path, or
  # closes at once with a reason that echoes it.
  defmodule WSUpstream do
    def init(req, %{mode: :reject} = state) do
      body = "invalid key at " <> :cowboy_req.path(req)
      {:ok, :cowboy_req.reply(401, %{"content-type" => "text/plain"}, body, req), state}
    end

    def init(req, state),
      do: {:cowboy_websocket, req, Map.put(state, :path, :cowboy_req.path(req))}

    def websocket_init(%{mode: :close} = state),
      do: {:reply, {:close, 4001, "invalid key at " <> state.path}, state}

    def websocket_init(state), do: {:ok, state}

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)

      if request["method"] == "eth_subscribe",
        do: send(state.test_pid, {:upstream_subscribe, self()})

      answer =
        case request["method"] do
          "eth_subscribe" -> %{result: "0xs1"}
          "eth_unsubscribe" -> %{result: true}
          "eth_chainId" -> %{result: "0x2105"}
          "eth_blockNumber" -> %{result: "0x64"}
          _ -> %{error: %{code: -32_001, message: "invalid key at " <> state.path}}
        end

      reply = Map.merge(%{jsonrpc: "2.0", id: request["id"]}, answer)
      {:reply, {:text, Jason.encode!(reply)}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info({:head, number}, state) do
      head = %{
        "number" => "0x" <> Integer.to_string(number, 16),
        "hash" => "0x" <> String.duplicate("a", 63) <> Integer.to_string(rem(number, 10)),
        "parentHash" => "0x" <> String.duplicate("b", 64),
        "timestamp" => "0x" <> Integer.to_string(System.system_time(:second), 16)
      }

      notification = %{
        jsonrpc: "2.0",
        method: "eth_subscription",
        params: %{subscription: "0xs1", result: head}
      }

      {:reply, {:text, Jason.encode!(notification)}, state}
    end

    def websocket_info(_message, state), do: {:ok, state}
  end

  setup %{tmp_dir: dir} do
    ports =
      for name <- [:alpha, :beta, :free], into: %{} do
        ref = {__MODULE__, name}
        {:ok, _} = Plug.Cowboy.http(Upstream, [name: name, test_pid: self()], ref: ref, port: 0)
        {name, :ranch.get_port(ref)}
      end

    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, closed} = :inet.port(socket)
    :gen_tcp.close(socket)

    ws_ports =
      for {name, mode} <- [alpha: :serve, beta: :reject, delta: :close], into: %{} do
        ref = {__MODULE__, :ws, name}
        state = %{mode: mode, test_pid: self()}
        dispatch = :cowboy_router.compile([{:_, [{"/[...]", WSUpstream, state}]}])
        {:ok, _} = :cowboy.start_clear(ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
        on_exit(fn -> :cowboy.stop_listener(ref) end)
        {name, :ranch.get_port(ref)}
      end

    http_ports =
      ports
      |> Map.put(:closed, closed)
      |> Map.put(:delta, ports.alpha)
      |> Map.put(:letters, ports.alpha)
      |> Map.put(:hex, ports.alpha)
      |> Map.put(:lower, ports.alpha)
      |> Map.put(:plainhex, ports.alpha)

    ws_ports =
      ws_ports
      |> Map.put(:closed, closed)
      |> Map.put(:letters, ws_ports.alpha)

    rows =
      for name <- [:alpha, :beta, :closed, :delta, :letters, :hex, :lower, :plainhex] do
        id = Atom.to_string(name)

        %{
          id: id,
          name: String.capitalize(id),
          docs: ["https://example.invalid/#{id}"],
          read_on: ~D[2026-12-24],
          http: "http://127.0.0.1:#{http_ports[name]}/{network}/{key}",
          ws: if(ws_ports[name], do: "ws://127.0.0.1:#{ws_ports[name]}/{network}/{key}"),
          ws_chains: :all,
          chains: %{"base" => "base"}
        }
      end

    File.write!(Path.join(dir, "public.yml"), """
    ---
    name: Public
    slug: public
    ---
    chains:
      base:
        chain_id: 8453
        providers:
          - id: free
            url: http://127.0.0.1:#{ports.free}/free
    """)

    original_store = :sys.get_state(ConfigStore)

    saved =
      for key <- [:provider_table, :http_client, :method_timeouts, :ws_client_module],
          do: {key, Application.get_env(:lasso, key)}

    level = Logger.level()

    on_exit(fn ->
      System.delete_env("LASSO_PROVIDERS")
      Logger.configure(level: level)

      for {key, value} <- saved,
          do:
            if(value,
              do: Application.put_env(:lasso, key, value),
              else: Application.delete_env(:lasso, key)
            )

      TestHelper.restore_config_store_backend(original_store)
      ConfigStore.reload()
      TestHelper.restore_config_store_backend(original_store)

      for name <- [:alpha, :beta, :free] do
        Plug.Cowboy.shutdown({__MODULE__, name})
        :persistent_term.erase({Upstream, name})
      end

      TestHelper.forget_chain_sleep()
    end)

    Application.put_env(:lasso, :provider_table, rows)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :method_timeouts, %{"eth_getBalance" => 300})
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    {:ok, backend} = FileBackend.init(profiles_dir: dir, legacy_config_path: dir <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend}
    end)

    Logger.configure(level: :debug)
    %{dir: dir}
  end

  test "the default routes serve only the named providers, in list order", %{dir: dir} do
    System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}, beta://#{@keys.beta}")
    assert :ok = ConfigStore.reload()
    flush()

    for _ <- 1..5, do: assert(%{"result" => "0x1"} = rpc("/rpc/priority/base", "eth_getBalance"))
    assert_received {:hit, :alpha, "eth_getBalance"}
    refute_received {:hit, :beta, "eth_getBalance"}
    refute_received {:hit, :free, _}

    for _ <- 1..5, do: assert(%{"result" => "0x1"} = rpc("/rpc/base", "eth_getBalance"))
    refute_received {:hit, :free, _}

    assert {:ok, _} = Commands.check_config(dir)
  end

  test "a chain given another chain id and no providers is refused at once", %{dir: dir} do
    File.write!(Path.join(dir, "public.yml"), """
    ---
    name: Public
    slug: public
    ---
    chains:
      base:
        chain_id: 31337
    """)

    System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}")
    log = capture_log(fn -> assert :ok = ConfigStore.reload() end)
    assert log =~ "Chain base in profile public sets chain_id 31337"
    flush()

    {time, response} = :timer.tc(fn -> post("/rpc/base", "eth_getBalance") end)
    assert response.body =~ "Unknown chain 'base' in profile 'public'"
    assert time < 2_000_000
    refute_received {:hit, _, _}
  end

  test "one line gives a working newHeads subscription over the provider's WebSocket" do
    System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}")
    assert :ok = ConfigStore.reload()

    wire = Rpc.wire!(url("/ws/rpc/base", "ws"))
    on_exit(fn -> if Process.alive?(wire.pid), do: Rpc.close!(wire) end)
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    assert %{"id" => 1, "result" => subscription} = frame()
    assert is_binary(subscription)

    assert_receive {:upstream_subscribe, upstream}, 5_000

    assert Enum.find_value(1..20, fn n ->
             send(upstream, {:head, 1_000 + n})

             receive do
               {:rpc_frame, _, {:text, raw}} ->
                 case Jason.decode!(raw) do
                   %{"method" => "eth_subscription", "params" => %{"result" => head}} -> head
                   _ -> nil
                 end
             after
               300 -> nil
             end
           end),
           "no newHeads notification reached the client"
  end

  test "no output carries a key, on success or failure", %{dir: dir} do
    events = collect_telemetry()
    traced = Application.get_env(:lasso, :otel_enabled, false)
    Lasso.Observability.Tracing.configure(true)
    :ok = :otel_batch_processor.set_exporter(:otel_exporter_pid, self())

    on_exit(fn ->
      Lasso.Observability.Tracing.configure(traced)
      :otel_batch_processor.set_exporter(:none)
    end)

    log =
      capture_log([level: :debug, format: "$message $metadata\n", metadata: :all], fn ->
        System.put_env(
          "LASSO_PROVIDERS",
          "alpha://#{@keys.alpha}, beta://#{@keys.beta}, closed://#{@keys.closed}, " <>
            "delta://#{@keys.delta}, lower://#{@keys.lower}, plainhex://#{@keys.plainhex}"
        )

        assert :ok = ConfigStore.reload()

        # WebSocket failures: a refused upgrade and a close that echo the path, and a refused
        # connection, both from Lasso's own connections and from pinned client subscriptions.
        sockets =
          for id <- ["beta", "delta", "closed"] do
            wire = Rpc.wire!(url("/ws/rpc/provider/#{id}/base", "ws"))
            Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

            reply =
              receive do
                {:rpc_frame, _, frame} -> frame
              after
                5_000 -> :no_reply
              end

            Rpc.close!(wire)
            inspect(reply)
          end

        Process.sleep(1_000)

        :persistent_term.put({Upstream, :alpha}, :bad_key)
        :persistent_term.put({Upstream, :beta}, :slow)

        replies =
          for id <- ["alpha", "beta", "closed", "lower", "plainhex"],
              meta <- ["", "?include_meta=body", "?include_meta=headers"] do
            post("/rpc/provider/#{id}/base#{meta}", "eth_getBalance")
          end

        failover = post("/rpc/priority/base?include_meta=body", "eth_getBalance")
        # Each pinned provider fails its own way: a refused key echoed back, a timeout and a
        # refused connection.
        for reply <- replies, do: assert(%{"error" => _} = Jason.decode!(reply.body))
        assert Enum.any?(replies, &(&1.body =~ "invalid key at /base/<redacted>"))

        pages =
          for path <- [
                "/metrics",
                "/api/metrics/base",
                "/api/chains",
                "/dashboard",
                "/dashboard/public"
              ],
              do: get(path)

        state =
          inspect([:sys.get_state(ConfigStore), ConfigStore.get_profile("public")],
            limit: :infinity
          )

        expand = Commands.expanded_config(dir)

        # A crash report from a process holding the instance's configuration.
        instance = Catalog.lookup_instance_id("public", 8453, "alpha")
        worker = GenServer.whereis(Lasso.BlockSync.Worker.via(8453, instance))
        assert is_pid(worker)
        ref = Process.monitor(worker)
        catch_exit(GenServer.call(worker, {:crash_report_probe, self()}))
        assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000

        :otel_tracer_provider.force_flush()
        Process.sleep(500)
        spans = drain_spans([])
        assert spans != []

        System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}, alpha://#{@keys.alpha}")
        assert {:error, reload_error} = ConfigStore.reload()
        System.put_env("LASSO_PROVIDERS", "#{@keys.beta}://alpha, closed://#{@keys.closed}")
        assert {:error, check_error} = Commands.check_config(dir)
        System.put_env("LASSO_PROVIDERS", @keys.closed)
        assert {:error, bare_error} = Commands.check_config(dir)

        # A key Lasso couldn't hide is refused at load.
        System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}, letters://#{@keys.letters}")
        assert {:error, letters_error} = ConfigStore.reload()
        System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}, hex://#{@keys.hex}")
        assert {:error, hex_error} = ConfigStore.reload()

        outputs = [
          replies: Enum.map(replies ++ [failover], &[&1.body, inspect(&1.headers)]),
          sockets: sockets,
          traces: inspect(spans, limit: :infinity),
          pages: Enum.map(pages, &[&1.body, inspect(&1.headers)]),
          state: state,
          expand: expand,
          errors: inspect([reload_error, check_error, bare_error, letters_error, hex_error]),
          telemetry: inspect(Agent.get(events, & &1), limit: :infinity)
        ]

        for {name, output} <- outputs, do: refute_keys(IO.iodata_to_binary(output), name)
      end)

    assert log =~ "Forwarding RPC method"
    assert log =~ "crash_report_probe"
    refute_keys(log, :log)
  end

  @doc false
  # Every other percent escape lowercased: escapes in mixed case.
  def mixed_case(text) do
    ~r/%[0-9A-F]{2}/
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index()
    |> Enum.map_join(fn {part, i} -> if rem(i, 4) == 1, do: String.downcase(part), else: part end)
  end

  defp refute_keys(text, output) do
    for {name, key} <- @keys,
        form <- [
          key,
          URI.encode(key),
          URI.encode_www_form(key),
          URI.encode(key, &URI.char_unreserved?/1),
          Regex.replace(
            ~r/%[0-9A-F]{2}/,
            URI.encode(key, &URI.char_unreserved?/1),
            &String.downcase/1
          ),
          mixed_case(URI.encode(key, &URI.char_unreserved?/1)),
          String.replace(key, "/", "\\/")
        ] do
      if String.contains?(text, form) do
        [before, _] = String.split(text, form, parts: 2)

        flunk(
          "#{name} key appears in #{output} as #{inspect(form)} after #{inspect(String.slice(before, -300, 300))}"
        )
      end
    end
  end

  defp collect_telemetry do
    events = start_supervised!({Agent, fn -> [] end})
    # Lasso's own events, which feed metrics and traces. HTTP client events carry the
    # request itself and reach only the handler that tracks dispatch.
    names =
      for %{event_name: [:lasso | _] = name} <- :telemetry.list_handlers([]), uniq: true, do: name

    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      names,
      fn name, measurements, metadata, agent ->
        Agent.update(agent, &[{name, measurements, metadata} | &1])
      end,
      events
    )

    on_exit(fn -> :telemetry.detach(id) end)
    events
  end

  defp frame(timeout \\ 5_000) do
    receive do
      {:rpc_frame, _, {:text, raw}} -> Jason.decode!(raw)
    after
      timeout -> flunk("no WebSocket frame")
    end
  end

  defp drain_spans(spans) do
    receive do
      {:span, record} -> drain_spans([span(record) | spans])
    after
      0 -> spans
    end
  end

  defp flush do
    receive do
      {:hit, _, _} -> flush()
    after
      200 -> :ok
    end
  end

  defp rpc(path, method), do: path |> post(method) |> Map.fetch!(:body) |> Jason.decode!()

  defp post(path, method) do
    body = Jason.encode!(%{jsonrpc: "2.0", method: method, params: @balance, id: 1})

    {:ok, response} =
      Finch.build(:post, url(path), [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch)

    response
  end

  defp get(path) do
    {:ok, response} = Finch.build(:get, url(path)) |> Finch.request(Lasso.Finch)
    response
  end

  defp url(path, scheme \\ "http"),
    do: "#{scheme}://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}#{path}"
end
