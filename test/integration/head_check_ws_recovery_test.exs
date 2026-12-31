defmodule Lasso.HeadCheckWsRecoveryTest do
  @moduledoc """
  A preferred upstream whose `newHeads` feed stays live while its HTTP fails and recovers,
  seen through the HTTP endpoint and the upstreams' own traffic. A live feed slows HTTP head
  checks to the backup interval, but with a healthy upstream beside it a half-open HTTP circuit
  takes no client reads, so only a head check can bring the preferred upstream back.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @poll_ms 1_000
  @backup_ms 30_000

  defmodule HTTPUpstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      mode = Agent.get(opts[:modes], &Map.fetch!(&1, name))
      send(opts[:owner], {:upstream_http, name, body["method"], mode})

      case {mode, body["method"]} do
        {_mode, "eth_chainId"} -> reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))
        {:ok, "eth_blockNumber"} -> reply(conn, body, "0x3")
        {:ok, _method} -> reply(conn, body, name)
        {:fail, _method} -> send_resp(conn, 500, "internal error")
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  defmodule WSUpstream do
    def init(req, state), do: {:cowboy_websocket, req, state}

    def websocket_init(state) do
      send(state.owner, {:upstream_socket, self()})
      {:ok, state}
    end

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)

      result =
        case request["method"] do
          "eth_subscribe" -> "subscription-a"
          "eth_unsubscribe" -> true
          "eth_chainId" -> "0x" <> Integer.to_string(state.chain, 16)
          "eth_blockNumber" -> "0x3"
          _method -> "a-ws"
        end

      reply = Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      {:reply, {:text, reply}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info(:head, state) do
      head = %{
        "number" => "0x3",
        "hash" => "0x" <> String.duplicate("ab", 32),
        "timestamp" => "0x" <> Integer.to_string(System.system_time(:second), 16)
      }

      notification =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "method" => "eth_subscription",
          "params" => %{"subscription" => "subscription-a", "result" => head}
        })

      {:reply, {:text, notification}, state}
    end

    def websocket_info(_message, state), do: {:ok, state}
  end

  setup do
    chain = 700_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> %{"a" => :ok, "b" => :ok} end}, id: :modes)
    previous_http = Application.get_env(:lasso, :http_client)
    previous_ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: 20_000},
        monitoring: %{
          http_heads_interval_ms: @poll_ms,
          http_backup_interval_ms: @backup_ms,
          chain_identity_interval_ms: 600_000
        }
      })

    ws_ref = {__MODULE__, :ws, chain}
    dispatch = :cowboy_router.compile([{:_, [{"/", WSUpstream, %{owner: self(), chain: chain}}]}])
    {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})

    upstreams =
      for {name, priority} <- [{"a", 1}, {"b", 2}] do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, owner: self()]
        {:ok, _} = Plug.Cowboy.http(HTTPUpstream, opts, ref: ref, port: 0)
        id = "ws-recovery-#{chain}-#{name}"

        config =
          %{
            id: id,
            name: name,
            priority: priority,
            url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
            subscribe_new_heads: name == "a"
          }
          |> then(fn c ->
            if name == "a",
              do: Map.put(c, :ws_url, "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}/"),
              else: c
          end)

        assert {:ok, ^id} = Providers.add_provider(chain, config, validate: false)
        %{ref: ref, id: id}
      end

    a_id = Catalog.lookup_instance_id("public", chain, hd(upstreams).id)
    handler = "ws-recovery-#{chain}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :circuit_breaker, :open],
        fn _event, _measurements, meta, _config ->
          if meta.instance_id == a_id and meta.transport == :http,
            do: send(test_pid, :a_http_opened)
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous_http)
      Application.put_env(:lasso, :ws_client_module, previous_ws)

      for u <- upstreams do
        Providers.remove_provider(chain, u.id)
        Plug.Cowboy.shutdown(u.ref)
      end

      :cowboy.stop_listener(ws_ref)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    assert_receive {:upstream_socket, socket}, 10_000
    pusher = spawn_link(fn -> push_heads(socket) end)
    on_exit(fn -> Process.exit(pusher, :kill) end)

    %{chain: chain, modes: modes}
  end

  test "an upstream whose HTTP fails while its feed stays live is back within a head check",
       ctx do
    assert %{"result" => "a"} = rpc(ctx.chain)

    # The live feed has slowed a's head checks: none arrives for several normal intervals.
    assert quiet_head_checks?("a", 4 * @poll_ms, 20_000),
           "a's head checks never slowed under a live newHeads feed"

    Agent.update(ctx.modes, &Map.put(&1, "a", :fail))

    opened =
      Enum.find_value(1..30, fn _ ->
        assert %{"result" => "b"} = rpc(ctx.chain)

        receive do
          :a_http_opened -> true
        after
          100 -> nil
        end
      end)

    assert opened, "a's HTTP circuit never opened"

    # A live feed while HTTP is down sends no HTTP reads to a: every read is b's.
    flush_upstream()

    for _ <- 1..10 do
      assert %{"result" => "b"} = rpc(ctx.chain)
      Process.sleep(100)
    end

    refute_received {:upstream_http, "a", "web3_clientVersion", _mode}

    Agent.update(ctx.modes, &Map.put(&1, "a", :ok))
    recovered_at = now()

    served_by_a =
      Enum.find_value(1..200, fn _ ->
        Process.sleep(50)
        rpc(ctx.chain)["result"] == "a" and now()
      end)

    assert served_by_a, "a was not used again within 10 s of recovering"
    # One normal head-check interval, the breaker's 1 s cooldown and the round's settle time.
    assert served_by_a - recovered_at < 2 * @poll_ms + 1_500
  end

  defp quiet_head_checks?(name, quiet_ms, within_ms) do
    deadline = now() + within_ms

    Stream.repeatedly(fn ->
      receive do
        {:upstream_http, ^name, "eth_blockNumber", _mode} -> :checked
      after
        quiet_ms -> :quiet
      end
    end)
    |> Enum.find(fn result -> result == :quiet or now() > deadline end)
    |> Kernel.==(:quiet)
  end

  defp flush_upstream do
    receive do
      {:upstream_http, _name, _method, _mode} -> flush_upstream()
    after
      0 -> :ok
    end
  end

  defp push_heads(socket) do
    send(socket, :head)
    Process.sleep(300)
    push_heads(socket)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}?transport=http"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: "web3_clientVersion",
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end
end
