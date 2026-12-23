defmodule Lasso.HeadFeedFailoverTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Streaming.{HeadFeed, InstanceSubscriptionManager}
  alias Lasso.Providers.{Catalog, InstanceState}
  alias Lasso.Test.Eventually
  alias Lasso.Test.Harness.{Fleet, Rpc}
  alias Lasso.Testing.ChainHelper

  setup do
    http = Application.get_env(:lasso, :http_client)
    ws = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, http)
      Application.put_env(:lasso, :ws_client_module, ws)
    end)
  end

  test "a paused chain keeps its provider", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    {wire, subscription} = subscribe(chain)
    source = upstream_subscription(a)
    Fleet.notify(source, header(100))
    assert_head(wire, subscription, 100)

    resumed = upstream_subscription(a)
    set_head([a, b], 101)
    Fleet.notify(resumed, header(101))
    assert_head(wire, subscription, 101)
    refute_upstream_subscription(b)
    Rpc.close!(wire)
  end

  test "a second quiet provider gives way to a healthy third", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b, c], 101)
    upstream_subscription(b)
    assert_head(wire, subscription, 101)

    set_head([a, b, c], 102)
    live = upstream_subscription(c)
    assert_head(wire, subscription, 102)
    Fleet.notify(live, header(103))
    assert_head(wire, subscription, 103)
    Rpc.close!(wire)
  end

  test "a provider that never sends a first head is left for the next", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    {wire, subscription} = subscribe(chain)
    upstream_subscription(a)
    live = upstream_subscription(b)
    Fleet.notify(live, header(101))
    assert_head(wire, subscription, 101)
    Rpc.close!(wire)
  end

  test "a new subscription starts on a provider that isn't recently quiet", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    chain |> instance(a) |> Catalog.ws_socket_id() |> HeadFeed.mark_quiet()

    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(b), header(100))
    assert_head(wire, subscription, 100)
    Rpc.close!(wire)
  end

  test "a head from a quiet provider makes it eligible again", %{chain: chain} do
    [a] = fleets(chain, ["a"], head: 100)
    socket = chain |> instance(a) |> Catalog.ws_socket_id()
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    resumed = upstream_subscription(a)
    assert HeadFeed.recently_quiet?(socket)
    Fleet.notify(resumed, header(101))
    assert_head(wire, subscription, 101)
    refute HeadFeed.recently_quiet?(socket)
    Rpc.close!(wire)
  end

  test "a provider resting for a rate limit isn't asked or chosen", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    :ok = InstanceState.record_rate_limit(instance(chain, b), :ws, 30_000)
    Fleet.drain(b)
    set_head([a, b, c], 101)
    upstream_subscription(c)
    assert_head(wire, subscription, 101)
    refute Enum.any?(Fleet.drain(b), &(&1.transport == :ws))
    Rpc.close!(wire)
  end

  describe "a feed that keeps sending" do
    test "moves once a head round and a live answer show it fell behind", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], head: 106, timeout_ms: 10_000, block_time_ms: 2_000)
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      put_lag(chain, a, 5)
      Fleet.notify(source, header(101))
      live = upstream_subscription(b)
      for height <- 101..106, do: assert_head(wire, subscription, height)
      Fleet.notify(live, header(107))
      assert_head(wire, subscription, 107)
      Rpc.close!(wire)
    end

    test "stays when the live answers don't confirm the round", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], head: 102, timeout_ms: 10_000, block_time_ms: 2_000)
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      put_lag(chain, a, 5)
      Fleet.notify(source, header(101))
      assert_head(wire, subscription, 101)
      b_pid = b.pid
      assert_receive {:fleet, ^b_pid, %{request: %{"method" => "eth_blockNumber"}}}, 5_000
      refute_upstream_subscription(b)
      Fleet.notify(source, header(102))
      assert_head(wire, subscription, 102)
      Rpc.close!(wire)
    end
  end

  defp fleets(chain, names, opts) do
    fleets = for name <- names, do: Fleet.start!(self(), "#{name}-#{chain}")

    on_exit(fn ->
      for fleet <- fleets do
        monitor = Process.monitor(fleet.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
      end
    end)

    for fleet <- fleets do
      Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain)})

      Fleet.script(
        fleet,
        "eth_getBlockByNumber",
        [],
        {:respond,
         fn %{"params" => ["0x" <> height | _]} ->
           {:answer, header(String.to_integer(height, 16))}
         end}
      )
    end

    set_head(fleets, opts[:head])

    :ok =
      ChainHelper.put_chain("public", chain, %{
        block_time_ms: opts[:block_time_ms] || 100,
        websocket: %{subscribe_new_heads: true, new_heads_timeout_ms: opts[:timeout_ms] || 500},
        providers: []
      })

    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    for {fleet, priority} <- Enum.with_index(fleets, 1) do
      config = %{
        id: fleet.name,
        url: fleet.url,
        ws_url: fleet.ws_url,
        priority: priority,
        subscribe_new_heads: true,
        background_observations: false
      }

      :ok = ConfigStore.register_provider_runtime("public", chain, config)
      :ok = Lasso.RPC.ChainSupervisor.ensure_provider("public", chain, config)

      Eventually.assert_eventually(fn ->
        status = InstanceSubscriptionManager.get_status(instance(chain, fleet))
        match?(%{connection_state: %{status: :connected}}, status)
      end)
    end

    fleets
  end

  defp set_head(fleets, height) do
    for fleet <- fleets, do: Fleet.script(fleet, "eth_blockNumber", [], {:answer, hex(height)})
  end

  defp instance(chain, fleet), do: Catalog.lookup_instance_id("public", chain, fleet.name)

  defp put_lag(chain, fleet, lag) do
    {:ok, plan} = Catalog.get_routing_plan(Catalog.snapshot(), "public", chain)

    BlockSyncRegistry.put_head_lags(plan.head_scope, %{
      instance(chain, fleet) => %{
        lag: lag,
        reach: 100 + lag,
        round: BlockSyncRegistry.next_sequence(),
        measured_at_ms: System.system_time(:millisecond)
      }
    })
  end

  defp subscribe(chain) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")

    on_exit(fn ->
      monitor = Process.monitor(wire.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    Rpc.send!(wire, "eth_subscribe", ["newHeads"])
    assert %{"result" => subscription} = frame(wire)
    {wire, subscription}
  end

  defp upstream_subscription(%{pid: pid}) do
    assert_receive {:fleet, ^pid,
                    %{transport: :ws, request: %{"method" => "eth_subscribe"}} = call},
                   5_000

    call
  end

  defp refute_upstream_subscription(%{pid: pid}),
    do: refute_receive({:fleet, ^pid, %{request: %{"method" => "eth_subscribe"}}}, 200)

  defp assert_head(wire, subscription, height) do
    assert %{"params" => %{"subscription" => ^subscription, "result" => head}} = frame(wire)
    assert head["number"] == hex(height)
  end

  defp frame(%{reference: ref}) do
    receive do
      {:rpc_frame, ^ref, {:text, raw}} -> Jason.decode!(raw)
      {:rpc_frame, ^ref, frame} -> flunk("unexpected frame: #{inspect(frame)}")
      {:rpc_disconnect, ^ref, reason} -> flunk("subscription disconnected: #{inspect(reason)}")
    after
      5_000 -> flunk("no subscription frame")
    end
  end

  defp hex(height), do: "0x" <> Integer.to_string(height, 16)

  defp header(height) do
    %{
      "number" => hex(height),
      "hash" => "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0"),
      "parentHash" => "0x" <> String.pad_leading(Integer.to_string(height - 1, 16), 64, "0"),
      "timestamp" => hex(1_700_000_000 + height)
    }
  end
end
