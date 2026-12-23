defmodule Lasso.ProviderCredentialRedactionTest do
  use Lasso.Test.LassoIntegrationCase

  import ExUnit.CaptureLog

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.{CandidateListing, Catalog}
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
        {:upstream, :http, conn.request_path, conn.query_string,
         get_req_header(conn, "x-provider-secret"), get_req_header(conn, "authorization")}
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
        {:upstream, :ws, :cowboy_req.path(req), :cowboy_req.qs(req),
         :cowboy_req.header("x-provider-secret", req, nil),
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

    values = %{
      header: "header-value-#{unique}",
      api_key: "key-value-#{unique}",
      auth_header: "auth-header-value-#{unique}",
      credentials: "credentials-value-#{unique}",
      path: "path-value-#{unique}",
      query: "query-value-#{unique}",
      user: "user-value-#{unique}",
      password: "password-value-#{unique}"
    }

    basic = Base.encode64("#{values.user}:#{values.password}")
    provider_id = "redaction-#{chain}"
    basic_id = "redaction-basic-#{chain}"
    chain_hex = "0x" <> String.downcase(Integer.to_string(chain, 16))
    http_ref = {:redaction_http, chain}
    ws_ref = {:redaction_ws, chain}

    {:ok, _} =
      Plug.Cowboy.http(HTTP, [owner: self(), chain: chain_hex], ref: http_ref, port: 0)

    dispatch =
      :cowboy_router.compile([{:_, [{"/rpc/[...]", WS, %{owner: self(), chain: chain_hex}}]}])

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

    endpoint = "127.0.0.1:#{:ranch.get_port(http_ref)}"
    target = "/rpc/#{values.path}?key=#{values.query}"

    configs = [
      %{
        id: provider_id,
        priority: 1,
        url: "http://#{endpoint}#{target}",
        ws_url: "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}#{target}",
        api_key: values.api_key,
        headers: %{"x-provider-secret" => values.header},
        auth_headers: %{"x-provider-auth" => values.auth_header},
        credentials: values.credentials,
        background_observations: false
      },
      %{
        id: basic_id,
        priority: 2,
        url: "http://#{values.user}:#{values.password}@#{endpoint}/rpc/basic",
        background_observations: false
      }
    ]

    for config <- configs,
        do: :ok = ConfigStore.register_provider_runtime("public", chain, config)

    view = await_view(basic_id)

    port = LassoWeb.Endpoint.config(:http)[:port]

    rpc_url =
      "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}" <>
        "?transport=http&provider_override=#{provider_id}"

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
      basic_id: basic_id,
      view: view,
      values: values,
      secrets: Map.values(values) ++ [basic]
    }
  end

  test "upstreams receive the configured target, header and authorization", %{values: v} do
    path = "/rpc/#{v.path}"
    query = "key=#{v.query}"
    header = [v.header]
    bearer = ["Bearer " <> v.api_key]
    assert_receive {:upstream, :http, ^path, ^query, ^header, ^bearer}, 5_000

    ws_header = v.header
    ws_bearer = "Bearer " <> v.api_key
    assert_receive {:upstream, :ws, ^path, ^query, ^ws_header, ^ws_bearer}, 5_000
  end

  test "a crash report of a process holding the fleet view omits credential values",
       %{chain: chain} = ctx do
    {:ok, pid} = GenServer.start(Holder, ctx.view)

    log = crash_log(pid, fn -> GenServer.cast(pid, :crash) end)

    refute_secrets(log, ctx.secrets)
    assert log =~ "holder crashed"
    assert log =~ ctx.provider_id
    assert log =~ ctx.basic_id
    assert log =~ "chain_id: #{chain}"
  end

  test "a crash report naming the fleet update as the last message omits credential values",
       %{chain: chain} = ctx do
    {:ok, pid} = GenServer.start(Holder, :idle)

    log = crash_log(pid, fn -> send(pid, {:fleet_updated, ctx.view}) end)

    refute_secrets(log, ctx.secrets)
    assert log =~ "fleet_updated"
    assert log =~ ctx.provider_id
    assert log =~ "chain_id: #{chain}"
  end

  test "a crash report of a process holding HTTP channels omits credential values", ctx do
    channels = [plan_channel(ctx.chain, ctx.provider_id), plan_channel(ctx.chain, ctx.basic_id)]
    {:ok, pid} = GenServer.start(Holder, channels)

    log = crash_log(pid, fn -> GenServer.cast(pid, :crash) end)

    refute_secrets(log, ctx.secrets)
    assert log =~ "holder crashed"
    assert log =~ ctx.provider_id
    assert log =~ ctx.basic_id
  end

  test "inspecting provider carriers omits credential values", %{chain: chain} = ctx do
    for {label, carrier} <- carriers(chain, ctx) do
      printed = inspect(carrier, @full)
      refute_secrets(printed, ctx.secrets)

      assert printed =~ ctx.provider_id or printed =~ ctx.basic_id, "#{label} names no provider"
    end
  end

  test "exception messages about provider carriers omit credential values",
       %{chain: chain} = ctx do
    for {label, carrier} <- carriers(chain, ctx), is_map(carrier) do
      message =
        try do
          Map.fetch!(carrier, :absent_field)
        rescue
          error in KeyError -> Exception.message(error)
        end

      refute_secrets(message, ctx.secrets)
      assert message =~ "absent_field", "#{label} raised no KeyError"
    end
  end

  defp carriers(chain, ctx) do
    snapshot = Catalog.snapshot()
    instance_id = Catalog.lookup_instance_id("public", chain, ctx.provider_id)
    basic_instance_id = Catalog.lookup_instance_id("public", chain, ctx.basic_id)
    {:ok, instance} = Catalog.get_instance(snapshot, instance_id)
    {:ok, basic_instance} = Catalog.get_instance(snapshot, basic_instance_id)
    {:ok, socket} = Catalog.get_ws_socket(instance.ws_socket_id)
    {:ok, plan} = Catalog.get_routing_plan(snapshot, "public", chain)
    {:ok, ws} = TransportRegistry.get_channel("public", chain, ctx.provider_id, :ws)

    [
      fleet_view: ctx.view,
      catalog_snapshot: snapshot,
      instance: instance,
      basic_instance: basic_instance,
      socket: socket,
      routing_plan: plan,
      http_channel: plan_channel(chain, ctx.provider_id),
      ws_channel: ws,
      basic_http_channel: plan_channel(chain, ctx.basic_id)
    ]
  end

  defp plan_channel(chain, provider_id) do
    {:ok, plan} = Catalog.get_routing_plan(Catalog.snapshot(), "public", chain)
    candidates = CandidateListing.list_routing_candidates_from_plan(plan, %{})
    candidate = Enum.find(candidates, &(&1.id == provider_id))

    {:ok, channel} =
      TransportRegistry.get_channel_from_plan(plan, candidate, :http, "eth_getBalance")

    channel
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
    inspect_opts = Application.get_env(:logger, :translator_inspect_opts)
    Application.put_env(:logger, :translator_inspect_opts, @full)

    try do
      capture_log([truncate: :infinity], fn ->
        crash.()
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      end)
    after
      Application.put_env(:logger, :translator_inspect_opts, inspect_opts)
    end
  end

  defp refute_secrets(printed, secrets) do
    for secret <- secrets, do: refute(printed =~ secret)
  end
end
