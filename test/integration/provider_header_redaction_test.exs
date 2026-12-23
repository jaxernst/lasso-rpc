defmodule Lasso.ProviderHeaderRedactionTest do
  use Lasso.Test.LassoIntegrationCase

  import ExUnit.CaptureLog

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.TransportRegistry
  alias Lasso.Test.Harness.Rpc
  alias Lasso.Testing.ChainHelper

  @full [limit: :infinity, printable_limit: :infinity]

  defmodule HTTP do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      send(
        opts[:owner],
        {:upstream, :http, get_req_header(conn, "x-provider-secret"),
         get_req_header(conn, "authorization")}
      )

      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      result = if request["method"] == "eth_chainId", do: opts[:chain], else: "0x64"

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  defmodule WS do
    def init(req, state) do
      send(
        state.owner,
        {:upstream, :ws, :cowboy_req.header("x-provider-secret", req, nil),
         :cowboy_req.header("authorization", req, nil)}
      )

      {:cowboy_websocket, req, state}
    end

    def websocket_init(state), do: {:ok, state}

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)

      result =
        case request["method"] do
          "eth_subscribe" -> "redaction-subscription"
          "eth_chainId" -> state.chain
          "eth_unsubscribe" -> true
          _ -> "0x64"
        end

      {:reply, {:text, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})},
       state}
    end

    def websocket_handle(_, state), do: {:ok, state}
    def websocket_info(_, state), do: {:ok, state}
  end

  defmodule Holder do
    use GenServer

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_cast(:crash, _state), do: raise("holder crashed")

    @impl true
    def handle_info(:expected, state), do: {:noreply, state}
  end

  setup %{chain: chain} do
    original_http = Application.get_env(:lasso, :http_client)
    original_ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    unique = System.unique_integer([:positive])
    header_secret = "header-secret-#{unique}"
    api_key = "key-secret-#{unique}"
    provider_id = "redaction-#{chain}"
    chain_hex = "0x" <> String.downcase(Integer.to_string(chain, 16))
    http_ref = {:redaction_http, chain}
    ws_ref = {:redaction_ws, chain}

    {:ok, _} =
      Plug.Cowboy.http(HTTP, [owner: self(), chain: chain_hex], ref: http_ref, port: 0)

    dispatch =
      :cowboy_router.compile([{:_, [{"/rpc", WS, %{owner: self(), chain: chain_hex}}]}])

    {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, original_http)
      Application.put_env(:lasso, :ws_client_module, original_ws)
      Plug.Cowboy.shutdown(http_ref)
      :cowboy.stop_listener(ws_ref)
    end)

    Phoenix.PubSub.subscribe(Lasso.PubSub, Lasso.Topics.config_profile_changes())

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        websocket: %{subscribe_new_heads: true}
      })

    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    config = %{
      id: provider_id,
      url: "http://127.0.0.1:#{:ranch.get_port(http_ref)}/rpc",
      ws_url: "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}/rpc",
      api_key: api_key,
      headers: %{"x-provider-secret" => header_secret},
      background_observations: false
    }

    :ok = ConfigStore.register_provider_runtime("public", chain, config)
    :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)
    view = await_view(provider_id)

    port = LassoWeb.Endpoint.config(:http)[:port]
    rpc_url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}?transport=http"
    balance_params = ["0x0000000000000000000000000000000000000001", "latest"]

    assert Rpc.call(%{rpc_url: rpc_url}, "eth_getBalance", balance_params).body["result"] ==
             "0x64"

    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")
    Rpc.send!(wire, "eth_subscribe", ["newHeads"])
    assert_receive {:rpc_frame, _, {:text, raw}}, 5_000
    assert Jason.decode!(raw)["result"]
    Rpc.close!(wire)

    %{
      provider_id: provider_id,
      view: view,
      secrets: [header_secret, api_key],
      header_secret: header_secret,
      api_key: api_key
    }
  end

  test "HTTP and WebSocket upstreams receive the configured header values", ctx do
    header = [ctx.header_secret]
    bearer = ["Bearer " <> ctx.api_key]
    assert_receive {:upstream, :http, ^header, ^bearer}, 5_000

    ws_header = ctx.header_secret
    ws_bearer = "Bearer " <> ctx.api_key
    assert_receive {:upstream, :ws, ^ws_header, ^ws_bearer}, 5_000
  end

  test "a crash report of a process holding the fleet view omits header values", ctx do
    {:ok, pid} = GenServer.start(Holder, ctx.view)

    log = crash_log(pid, fn -> GenServer.cast(pid, :crash) end)

    assert log =~ "holder crashed"
    assert log =~ ctx.provider_id
    assert log =~ "x-provider-secret"
    refute_secrets(log, ctx.secrets)
  end

  test "a crash report naming the fleet update as the last message omits header values", ctx do
    {:ok, pid} = GenServer.start(Holder, :idle)

    log = crash_log(pid, fn -> send(pid, {:fleet_updated, ctx.view}) end)

    assert log =~ "fleet_updated"
    assert log =~ ctx.provider_id
    assert log =~ "x-provider-secret"
    refute_secrets(log, ctx.secrets)
  end

  test "inspecting provider carriers omits header values", %{chain: chain} = ctx do
    snapshot = Catalog.snapshot()
    instance_id = Catalog.lookup_instance_id("public", chain, ctx.provider_id)
    {:ok, instance} = Catalog.get_instance(snapshot, instance_id)
    {:ok, plan} = Catalog.get_routing_plan(snapshot, "public", chain)
    {:ok, http} = TransportRegistry.get_channel("public", chain, ctx.provider_id, :http)
    {:ok, ws} = TransportRegistry.get_channel("public", chain, ctx.provider_id, :ws)

    for {label, carrier} <- [
          fleet_view: ctx.view,
          catalog_snapshot: snapshot,
          instance: instance,
          routing_plan: plan,
          http_channel: http,
          ws_channel: ws
        ] do
      printed = inspect(carrier, @full)
      assert printed =~ ctx.provider_id or printed =~ instance_id, "#{label} names no provider"
      refute_secrets(printed, ctx.secrets)
    end
  end

  defp await_view(provider_id) do
    receive do
      {:fleet_updated, view} ->
        if inspect(view, @full) =~ provider_id, do: view, else: await_view(provider_id)
    after
      5_000 -> flunk("no fleet update named #{provider_id}")
    end
  end

  defp crash_log(pid, crash) do
    ref = Process.monitor(pid)

    capture_log([truncate: :infinity], fn ->
      crash.()
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end)
  end

  defp refute_secrets(printed, secrets) do
    for secret <- secrets, do: refute(printed =~ secret)
  end
end
