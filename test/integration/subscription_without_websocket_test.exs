defmodule Lasso.SubscriptionWithoutWebSocketTest do
  use Lasso.Test.LassoIntegrationCase

  @moduletag timeout: 30_000

  alias Lasso.Config.ConfigStore
  alias Lasso.Test.Harness.{Fleet, Rpc}
  alias Lasso.Testing.ChainHelper

  @refusal "No provider this chain uses for eth_subscribe has a WebSocket URL, so subscriptions aren't available."

  setup %{chain: chain} do
    original_http = Application.get_env(:lasso, :http_client)
    original_ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, original_http)
      Application.put_env(:lasso, :ws_client_module, original_ws)
    end)

    assert :ok =
             ChainHelper.put_chain("public", chain, %{
               block_time_ms: 1_000,
               websocket: %{subscribe_new_heads: true},
               providers: []
             })

    assert :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")
    :ok
  end

  test "a chain without a WebSocket provider refuses subscriptions at once and still serves reads",
       %{chain: chain} do
    http = fleet!(chain, "http-only-#{chain}")
    add_provider!(chain, http, 1, ws?: false)

    wire = wire!("/ws/rpc/profile/public/priority/#{chain}")
    started = System.monotonic_time(:millisecond)
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)
    Rpc.send!(wire, "eth_subscribe", ["logs", %{}], 2)
    Rpc.send!(wire, "eth_blockNumber", [], 3)

    replies = for _ <- 1..3, into: %{}, do: then(frame!(wire), &{&1["id"], &1})
    elapsed = System.monotonic_time(:millisecond) - started

    for id <- [1, 2], do: assert_refused(replies[id], [http])
    assert elapsed < 1_000
    assert %{"result" => "0x66"} = replies[3]
    refute Enum.any?(Fleet.drain(http), &(&1.transport == :ws))
  end

  test "a chain whose eth_subscribe route leaves out its WebSocket provider refuses at once",
       %{chain: chain} do
    http = fleet!(chain, "routed-http-#{chain}")
    ws = fleet!(chain, "left-out-ws-#{chain}")
    add_provider!(chain, http, 1, ws?: false)
    add_provider!(chain, ws, 2, ws?: true)
    route!(chain, %{"eth_subscribe" => %{"only" => [http.name]}})
    await_connected!(chain, ws)

    wire = wire!("/ws/rpc/profile/public/priority/#{chain}")
    started = System.monotonic_time(:millisecond)

    for params <- [["newHeads"], ["logs", %{}]] do
      Rpc.send!(wire, "eth_subscribe", params, 1)
      assert_refused(frame!(wire), [http, ws])
    end

    assert System.monotonic_time(:millisecond) - started < 1_000
    refute Enum.any?(Fleet.drain(ws), &(&1.request["method"] == "eth_subscribe"))
  end

  test "a subscription pinned to a provider without a WebSocket URL is refused at once",
       %{chain: chain} do
    http = fleet!(chain, "pinned-#{chain}")
    add_provider!(chain, http, 1, ws?: false)

    wire = wire!("/ws/rpc/profile/public/#{chain}/#{http.name}")
    started = System.monotonic_time(:millisecond)
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

    assert %{"id" => 1, "error" => %{"code" => -32_602, "message" => message}} = frame!(wire)
    assert message =~ "does not support WebSocket subscriptions"
    assert System.monotonic_time(:millisecond) - started < 1_000
  end

  test "a chain whose first provider is HTTP-only subscribes through its WebSocket provider",
       %{chain: chain} do
    http = fleet!(chain, "mixed-http-#{chain}")
    ws = fleet!(chain, "mixed-ws-#{chain}")
    add_provider!(chain, http, 1, ws?: false)
    add_provider!(chain, ws, 2, ws?: true)
    await_connected!(chain, ws)

    wire = wire!("/ws/rpc/profile/public/priority/#{chain}")
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

    ws_pid = ws.pid

    assert_receive {:fleet, ^ws_pid, %{transport: :ws, request: %{"method" => "eth_subscribe"}}},
                   5_000

    assert %{"id" => 1, "result" => subscription} = frame!(wire)
    assert is_binary(subscription)
    await_coordinator_exit(chain)
  end

  test "a WebSocket provider still connecting keeps the retry window and serves once connected",
       %{chain: chain} do
    ws = fleet!(chain, "connecting-#{chain}")
    Fleet.script(ws, "fixture_upgrade", [], {:hold, :upgrade})
    add_provider!(chain, ws, 1, ws?: true)

    ws_pid = ws.pid

    assert_receive {:fleet, ^ws_pid, %{request: %{"method" => "fixture_upgrade"}}}, 5_000

    wire = wire!("/ws/rpc/profile/public/priority/#{chain}")
    ref = wire.reference
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

    refute_receive {:rpc_frame, ^ref, _}, 1_000

    Fleet.script(ws, "fixture_upgrade", [], {:answer, true})
    assert :ok = Fleet.release(ws, :upgrade, {:answer, true})

    assert_receive {:fleet, ^ws_pid, %{transport: :ws, request: %{"method" => "eth_subscribe"}}},
                   5_000

    assert %{"id" => 1, "result" => subscription} = frame!(wire)
    assert is_binary(subscription)
    await_coordinator_exit(chain)
  end

  test "a WebSocket provider that closed its socket with 1008 keeps the retry window",
       %{chain: chain} do
    ws = fleet!(chain, "refused-#{chain}")
    Fleet.script(ws, "fixture_connected", [], {:answer, true})
    add_provider!(chain, ws, 1, ws?: true)
    await_connected!(chain, ws)

    ws_pid = ws.pid

    assert_receive {:fleet, ^ws_pid,
                    %{request: %{"method" => "fixture_connected"}, connection: connection}},
                   5_000

    send(connection, {:fixture_disconnect, 1008, "Policy violation"})
    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, ws.name)

    Lasso.Test.Eventually.assert_eventually(fn ->
      status = Lasso.Providers.InstanceState.read_ws_status(instance)
      match?(%{last_close: %{code: 1008}}, status) and status.status != :connected
    end)

    wire = wire!("/ws/rpc/profile/public/priority/#{chain}")
    ref = wire.reference
    Rpc.send!(wire, "eth_subscribe", ["newHeads"], 1)

    refute_receive {:rpc_frame, ^ref, _}, 1_000

    assert %{"id" => 1, "error" => %{"code" => -32_000, "data" => data}} = frame!(wire)
    assert data["reason"] == "timeout"
    await_coordinator_exit(chain)
  end

  test "one client's short timeout doesn't end a subscription another client is waiting for",
       %{chain: chain} do
    ws = fleet!(chain, "shared-#{chain}")
    Fleet.script(ws, "eth_subscribe", [], {:hold, :subscribe})
    add_provider!(chain, ws, 1, ws?: true, subscribe_new_heads: false)
    await_connected!(chain, ws)

    params = ["logs", %{"address" => "0x" <> String.duplicate("ab", 20)}]
    path = "/ws/rpc/profile/public/priority/#{chain}"
    [short, ordinary] = wires = [wire!(path <> "?timeout_ms=100"), wire!(path)]
    {short_ref, ordinary_ref, ws_pid} = {short.reference, ordinary.reference, ws.pid}

    Rpc.send!(short, "eth_subscribe", params, 1)

    assert_receive {:fleet, ^ws_pid, %{transport: :ws, request: %{"method" => "eth_subscribe"}}},
                   5_000

    Rpc.send!(ordinary, "eth_subscribe", params, 1)
    refute_receive {:rpc_frame, ^short_ref, _}, 500
    refute_received {:rpc_frame, ^ordinary_ref, _}
    assert :ok = Fleet.release(ws, :subscribe, {:answer, "harness-sub"})

    for wire <- wires do
      assert %{"id" => 1, "result" => subscription} = frame!(wire)
      assert is_binary(subscription)
    end

    # Both waited on the one upstream request.
    refute_received {:fleet, ^ws_pid, %{request: %{"method" => "eth_subscribe"}}}
    {:ok, key} = Lasso.JSONRPC.SubscriptionParams.subscribe_key(params)
    await_coordinator_exit(chain, key)
  end

  defp assert_refused(reply, fleets) do
    assert %{"error" => %{"code" => -32_000, "message" => @refusal, "data" => data}} = reply
    assert data["reason"] == "no_websocket_provider"

    for text <- ["127.0.0.1" | Enum.map(fleets, & &1.name)],
        do: refute(Jason.encode!(reply) =~ text)
  end

  defp fleet!(chain, name) do
    fleet = Fleet.start!(self(), name)

    on_exit(fn ->
      monitor = Process.monitor(fleet.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain)})
    Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(102)})
    Fleet.script(fleet, "eth_getBlockByNumber", [], {:answer, header(102)})
    fleet
  end

  defp add_provider!(chain, fleet, priority, opts) do
    config = %{
      id: fleet.name,
      url: fleet.url,
      ws_url: if(opts[:ws?], do: fleet.ws_url),
      priority: priority,
      subscribe_new_heads: Keyword.get(opts, :subscribe_new_heads, true),
      background_observations: false
    }

    assert :ok = ConfigStore.register_provider_runtime("public", chain, config)
    assert :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)
  end

  defp route!(chain, routes) do
    {:ok, config} = ConfigStore.get_chain("public", chain)
    providers = Enum.map(config.providers, &Map.from_struct/1)
    attrs = config |> Map.from_struct() |> Map.merge(%{providers: providers, routes: routes})

    assert :ok = ChainHelper.put_chain("public", chain, attrs)
    Lasso.Providers.Catalog.build_from_config()
  end

  defp await_connected!(chain, fleet) do
    instance = Lasso.Providers.Catalog.lookup_instance_id("public", chain, fleet.name)

    Lasso.Test.Eventually.assert_eventually(fn ->
      status = Lasso.Core.Streaming.InstanceSubscriptionManager.get_status(instance)
      match?(%{status: :connected}, status.connection_state)
    end)
  end

  defp wire!(path) do
    wire = Rpc.wire!("ws://127.0.0.1:#{LassoWeb.Endpoint.config(:http)[:port]}#{path}")

    on_exit(fn ->
      monitor = Process.monitor(wire.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    wire
  end

  defp await_coordinator_exit(chain, key \\ {:newHeads}) do
    coordinator =
      GenServer.whereis(Lasso.Core.Streaming.StreamCoordinator.via("public", chain, key))

    if is_pid(coordinator) do
      on_exit(fn ->
        monitor = Process.monitor(coordinator)
        assert_receive {:DOWN, ^monitor, :process, ^coordinator, _}, 5_000
      end)
    end
  end

  defp frame!(wire) do
    ref = wire.reference

    receive do
      {:rpc_frame, ^ref, {:text, raw}} -> Jason.decode!(raw)
      {:rpc_frame, ^ref, frame} -> flunk("unexpected frame: #{inspect(frame)}")
      {:rpc_disconnect, ^ref, reason} -> flunk("socket disconnected: #{inspect(reason)}")
    after
      6_000 -> flunk("no frame")
    end
  end

  defp hex(number), do: "0x" <> Integer.to_string(number, 16)

  defp header(height) do
    %{
      "number" => hex(height),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
      "parentHash" => "0x" <> String.pad_leading(Integer.to_string(height - 1, 16), 64, "0"),
      "timestamp" => hex(1_700_000_000 + height)
    }
  end
end
