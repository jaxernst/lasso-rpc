defmodule Lasso.Integration.HedgedReadLifecycleTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag timeout: 30_000

  import Phoenix.ConnTest
  import Plug.Conn

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Testing.ChainHelper

  @endpoint LassoWeb.Endpoint
  @terminal [:lasso, :rpc, :attempt, :terminal]
  @breaker_failure [:lasso, :circuit_breaker, :failure]
  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    # The first provider holds every balance read for 3 s and fails every code read; the second
    # answers at once unless its chain is marked to hang on both. A chain with an observer
    # reports every call to it.
    def call(conn, _opts) do
      {:ok, bytes, conn} = read_body(conn)
      request = Jason.decode!(bytes)
      [chain, provider] = conn.path_info

      case :persistent_term.get({__MODULE__, :observer, chain}, nil) do
        nil -> :ok
        observer -> send(observer, {:upstream_call, provider, request["method"]})
      end

      if {request["method"], provider} == {"eth_getCode", "first"},
        do: send_resp(conn, 503, ""),
        else: answer(conn, request, chain, provider)
    end

    defp answer(conn, request, chain, provider) do
      result =
        case {request["method"], provider} do
          {"eth_chainId", _} ->
            "0x" <> Integer.to_string(String.to_integer(chain), 16)

          {"eth_getBalance", "first"} ->
            Process.sleep(3_000)
            "0x1"

          {"eth_getBalance", "second"} ->
            if :persistent_term.get({__MODULE__, chain}, false), do: Process.sleep(3_000)
            "0x1"

          _ ->
            "0x1"
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result}))
    end
  end

  setup do
    ref = {__MODULE__, System.unique_integer([:positive])}

    start_supervised!(
      Plug.Cowboy.child_spec(scheme: :http, plug: Upstream, options: [port: 0, ref: ref])
    )

    old = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, old) end)
    %{port: :ranch.get_port(ref)}
  end

  test "a read whose profile is removed before its hedge point stops the attempt it started", c do
    profile = "hedge-withdrawn-#{System.unique_integer([:positive])}"

    :ok =
      ConfigStore.inject_profile(%{
        scope: :system,
        profile_id: profile,
        slug: profile,
        name: profile,
        rps_limit: 100,
        burst_limit: 100,
        unlisted: true,
        chains: %{}
      })

    on_exit(fn -> ConfigStore.remove_profile(profile) end)
    chain = chain(c.port, profile)

    spawn(fn ->
      Process.sleep(100)
      ConfigStore.remove_profile(profile)
    end)

    {elapsed_ms, result} =
      timed(fn ->
        RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, opts(profile))
      end)

    assert {:error, _error, _ctx} = result
    assert elapsed_ms < 1_000
    refute_receive _late_completion_or_exit, 3_500
  end

  # Background observations are off, so the provider sees an `eth_chainId` call only when a
  # request asks for its probe.
  test "an overtaken attempt asks for one probe of its provider and no breaker failure", c do
    chain = chain(c.port, "public", %{monitoring: %{background_observations: false}})
    [first | _] = Enum.map(Catalog.get_profile_providers("public", chain), & &1.instance_id)
    observe_upstream(chain)

    attach_telemetry([@terminal, @breaker_failure])

    overtaken_read(chain, first)
    assert_receive {:upstream_call, "first", "eth_chainId"}, 2_000
    refute_receive {:upstream_call, _, "eth_chainId"}, 1_500

    for _ <- 1..5, do: overtaken_read(chain, first)

    refute_received {:upstream_call, "second", "eth_chainId"}

    # A failure the breaker counts reaches this handler in the same window, so the overtaken
    # reads before it would have shown theirs.
    assert %{"result" => "0x1"} = rpc(chain, "eth_getCode", @balance)
    assert_receive {@breaker_failure, %{instance_id: ^first}}, 500
    refute_received {@breaker_failure, %{instance_id: ^first}}
  end

  test "a monitored caller that exits while a read races its hedge stops both attempts", c do
    chain = chain(c.port, "public")
    :persistent_term.put({Upstream, Integer.to_string(chain)}, true)
    on_exit(fn -> :persistent_term.erase({Upstream, Integer.to_string(chain)}) end)
    caller = spawn(fn -> Process.sleep(:infinity) end)

    scope =
      ExecutionScope.monitored(self(), caller, System.monotonic_time(:microsecond) + 5_000_000)

    spawn(fn ->
      Process.sleep(400)
      Process.exit(caller, :kill)
    end)

    {elapsed_ms, result} =
      timed(fn ->
        RequestPipeline.execute_owned(scope, chain, "eth_getBalance", @balance, opts("public"))
      end)

    assert {:error, %{category: :cancelled}, _ctx} = result
    assert elapsed_ms < 1_500
    refute_receive _late_completion_or_exit, 3_000
  end

  defp overtaken_read(chain, first) do
    response = rpc(chain, "eth_getBalance", @balance)
    assert %{"result" => "0x1"} = response
    assert attempts(response) == [{"first", "overtaken", nil}, {"second", "success", "hedge"}]
    assert_receive {@terminal, %{upstream_instance_id: ^first, outcome: :timeout}}, 1_000
  end

  defp rpc(chain, method, params) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      "/rpc/priority/#{chain}?include_meta=body",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> json_response(200)
  end

  defp attempts(response) do
    Enum.map(
      response["lasso_meta"]["attempted_channels"],
      &{&1["channel"]["provider_id"], &1["outcome"], &1["role"]}
    )
  end

  defp observe_upstream(chain) do
    key = {Upstream, :observer, Integer.to_string(chain)}
    :persistent_term.put(key, self())
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp attach_telemetry(events) do
    handler = {__MODULE__, make_ref()}
    test = self()

    :ok =
      :telemetry.attach_many(
        handler,
        events,
        fn event, _measurements, metadata, _config -> send(test, {event, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  defp chain(port, profile, attrs \\ %{}) do
    chain = 8_300_000 + System.unique_integer([:positive])
    url = &"http://127.0.0.1:#{port}/#{chain}/#{&1}"

    :ok =
      ChainHelper.put_chain(
        profile,
        chain,
        Map.merge(
          %{
            chain_id: chain,
            name: "Hedged read lifecycle",
            providers: [
              %{id: "first", name: "First", priority: 1, url: url.("first")},
              %{id: "second", name: "Second", priority: 2, url: url.("second")}
            ]
          },
          attrs
        )
      )

    instances = Enum.map(Catalog.get_profile_providers(profile, chain), & &1.instance_id)
    Enum.each(instances, &CircuitBreaker.close({&1, :http}))

    on_exit(fn ->
      ChainHelper.remove_chain(profile, chain)
      Catalog.build_from_config()
      Enum.each(instances, &InstanceState.clear/1)
    end)

    chain
  end

  defp opts(profile),
    do: %RequestOptions{
      profile: profile,
      strategy: :priority,
      transport: :http,
      timeout_ms: 2_000
    }
end
