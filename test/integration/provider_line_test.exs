defmodule Lasso.ProviderLineIntegrationTest do
  @moduledoc """
  Starts Lasso on a profile directory with `LASSO_PROVIDERS` naming mock providers, and
  checks what the default routes serve and that no output carries a key: replies,
  include_meta, log lines at debug level, Lasso's telemetry events, metrics, the dashboard, process
  state, reload and check-config errors and `--expand`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore
  alias Lasso.Operator.Commands

  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  @keys %{
    alpha: "plantALPHAkey0123456789abcdefXYZ",
    beta: "plant/beta+key0123456789==",
    closed: "plant gamma%41#?&key0123456789"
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

    defp echo(conn, code) do
      text = "invalid key at #{conn.request_path}"
      %{code: code, message: text, data: %{"path" => conn.request_path, "detail" => text}}
    end

    defp reply(conn, status, request, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(Map.merge(%{jsonrpc: "2.0", id: request["id"]}, body)))
    end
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

    rows =
      for {name, port} <- Map.put(ports, :closed, closed), name != :free do
        id = Atom.to_string(name)

        %{
          id: id,
          name: String.capitalize(id),
          docs: ["https://example.invalid/#{id}"],
          read_on: ~D[2026-12-24],
          http: "http://127.0.0.1:#{port}/{network}/{key}",
          ws: nil,
          ws_chains: [],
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
      for key <- [:provider_table, :http_client, :method_timeouts],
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
    end)

    Application.put_env(:lasso, :provider_table, rows)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :method_timeouts, %{"eth_getBalance" => 300})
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

  test "no output carries a key, on success or failure", %{dir: dir} do
    events = collect_telemetry()

    log =
      capture_log([level: :debug, format: "$message $metadata\n", metadata: :all], fn ->
        System.put_env(
          "LASSO_PROVIDERS",
          "alpha://#{@keys.alpha}, beta://#{@keys.beta}, closed://#{@keys.closed}"
        )

        assert :ok = ConfigStore.reload()

        :persistent_term.put({Upstream, :alpha}, :bad_key)
        :persistent_term.put({Upstream, :beta}, :slow)

        replies =
          for id <- ["alpha", "beta", "closed"],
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

        System.put_env("LASSO_PROVIDERS", "alpha://#{@keys.alpha}, alpha://#{@keys.alpha}")
        assert {:error, reload_error} = ConfigStore.reload()
        System.put_env("LASSO_PROVIDERS", "#{@keys.beta}://alpha, closed://#{@keys.closed}")
        assert {:error, check_error} = Commands.check_config(dir)
        System.put_env("LASSO_PROVIDERS", @keys.closed)
        assert {:error, bare_error} = Commands.check_config(dir)

        outputs = [
          replies: Enum.map(replies ++ [failover], &[&1.body, inspect(&1.headers)]),
          pages: Enum.map(pages, &[&1.body, inspect(&1.headers)]),
          state: state,
          expand: expand,
          errors: inspect([reload_error, check_error, bare_error]),
          telemetry: inspect(Agent.get(events, & &1), limit: :infinity)
        ]

        for {name, output} <- outputs, do: refute_keys(IO.iodata_to_binary(output), name)
      end)

    assert log =~ "Forwarding RPC method"
    refute_keys(log, :log)
  end

  defp refute_keys(text, output) do
    for {name, key} <- @keys,
        form <- [
          key,
          URI.encode(key),
          URI.encode_www_form(key),
          URI.encode(key, &URI.char_unreserved?/1),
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

  defp url(path), do: "http://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}#{path}"
end
