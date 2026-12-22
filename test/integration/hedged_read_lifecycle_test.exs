defmodule Lasso.Integration.HedgedReadLifecycleTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag timeout: 30_000

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.ControlRing
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.RPC.{RequestOptions, RequestPipeline}
  alias Lasso.Test.Eventually
  alias Lasso.Testing.ChainHelper

  @balance ["0x0000000000000000000000000000000000000001", "latest"]

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    # The first provider holds every balance read for 3 s; the second answers at once unless its
    # chain is marked to hang on both. A chain with an observer reports every call to it.
    def call(conn, _opts) do
      {:ok, bytes, conn} = read_body(conn)
      request = Jason.decode!(bytes)
      [chain, provider] = conn.path_info

      case :persistent_term.get({__MODULE__, :observer, chain}, nil) do
        nil -> :ok
        observer -> send(observer, {:upstream_call, provider, request["method"]})
      end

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

    assert {:error, _error, ctx} =
             RequestPipeline.execute_via_channels(
               chain,
               "eth_getBalance",
               @balance,
               opts(profile)
             )

    assert [%{channel: %{provider_id: "first"}, outcome: :superseded}] =
             ctx.request.attempted_channels

    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
    refute_receive _late_completion_or_exit, 3_500
  end

  # Background observations are off, so the provider sees an `eth_chainId` call only when a
  # request asks for its probe.
  test "an overtaken first attempt asks for one probe of its provider and no breaker count", c do
    chain = chain(c.port, "public", %{monitoring: %{background_observations: false}})
    [first | _] = Enum.map(Catalog.get_profile_providers("public", chain), & &1.instance_id)
    observe_upstream(chain)
    attach_attempt_terminals()

    overtaken_read(chain)
    assert_receive {:upstream_call, "first", "eth_chainId"}, 2_000
    refute_receive {:upstream_call, _, "eth_chainId"}, 1_500

    for _ <- 1..5, do: overtaken_read(chain)

    refute_received {:upstream_call, "second", "eth_chainId"}
    assert %{state: :closed, failure_count: 0} = applied_breaker({first, :http})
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

    assert {:error, error, ctx} =
             RequestPipeline.execute_owned(
               scope,
               chain,
               "eth_getBalance",
               @balance,
               opts("public")
             )

    assert error.category == :cancelled

    assert [
             %{channel: %{provider_id: "first"}, outcome: :caller_abandoned},
             %{channel: %{provider_id: "second"}, outcome: :caller_abandoned, role: :hedge}
           ] = ctx.request.attempted_channels

    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
    refute_receive _late_completion_or_exit, 500
  end

  defp overtaken_read(chain) do
    assert {:ok, _response, ctx} =
             RequestPipeline.execute_via_channels(
               chain,
               "eth_getBalance",
               @balance,
               opts("public")
             )

    assert [
             %{channel: %{provider_id: "first"}, outcome: :overtaken},
             %{channel: %{provider_id: "second"}, outcome: :success, role: :hedge}
           ] = ctx.request.attempted_channels

    request_id = ctx.request_id

    assert_receive {:attempt_terminal,
                    %{request_id: ^request_id, provider_id: "first", outcome: :timeout}},
                   1_000
  end

  defp observe_upstream(chain) do
    key = {Upstream, :observer, Integer.to_string(chain)}
    :persistent_term.put(key, self())
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  defp attach_attempt_terminals do
    handler = {__MODULE__, make_ref()}
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :rpc, :attempt, :terminal],
        fn _event, _measurements, metadata, _config ->
          send(test, {:attempt_terminal, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The breaker applies reported signals from its control ring after the request returns.
  defp applied_breaker(id) do
    Eventually.assert_eventually(fn -> match?(%{occupied: 0}, ControlRing.stats(id)) end)
    CircuitBreaker.get_state(id)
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
