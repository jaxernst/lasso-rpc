defmodule Lasso.HeadFeedFailoverTest do
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.Config.ConfigStore

  alias Lasso.Core.Streaming.{
    HeadFeed,
    InstanceSubscriptionManager,
    InstanceSubscriptionRegistry,
    UpstreamSubscriptionPool
  }

  alias Lasso.Providers.{Catalog, ChainIdentity, InstanceState}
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
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    set_head([a, b], 101)
    Fleet.notify(resumed, header(101))
    assert_head(wire, subscription, 101)
    refute_upstream_subscription(b)
    Rpc.close!(wire)
  end

  test "a provider that answers but doesn't send heads is passed over", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b, c], 101)
    upstream_subscription(b)
    live = upstream_subscription(c)
    set_head([a, b, c], 102)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 101)
    assert_head(wire, subscription, 102)
    Fleet.notify(live, header(103))
    assert_head(wire, subscription, 103)
    Rpc.close!(wire)
  end

  test "a provider that never sends a first head is left for the next", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 101)
    {wire, subscription} = subscribe(chain)
    upstream_subscription(a)
    live = upstream_subscription(b)
    Fleet.notify(live, header(101))
    assert_moved(chain, b)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 102)
    Rpc.close!(wire)
  end

  test "a quiet stream survives when the other provider refuses it", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    refuse_subscriptions(b)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 101)
    upstream_subscription(b)
    resumed = upstream_subscription(a)
    assert_head(wire, subscription, 101)
    Fleet.notify(resumed, header(102))
    assert_head(wire, subscription, 102)
    Rpc.close!(wire)
  end

  test "one provider reporting an impossible height doesn't hide the others", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([b], 9_000_000)
    set_head([a, c], 101)
    Fleet.notify(upstream_subscription(c), header(101))
    assert_head(wire, subscription, 101)
    refute_upstream_subscription(b)
    Rpc.close!(wire)
  end

  test "a quiet feed is resubscribed without waiting for the check", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 1_000)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 101)
    upstream_subscription(b)
    assert feed_check(chain)
    resumed = upstream_subscription(a)
    assert_head(wire, subscription, 101)
    Fleet.notify(resumed, header(102))
    assert_head(wire, subscription, 102)
    assert feed_check(chain)
    Rpc.close!(wire)
  end

  test "a feed that recovers during its check keeps its provider", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 1_000)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 101)
    better = upstream_subscription(b)
    Fleet.notify(upstream_subscription(a), header(101))
    assert_head(wire, subscription, 101)
    Eventually.assert_eventually(fn -> pool_entry(chain).last_head == 101 end)
    Fleet.notify(better, header(102))
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    assert pool_entry(chain).primary_provider_id == a.name
    Rpc.close!(wire)
  end

  test "a move replays through the provider being left", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100, ws_only: ["b"])
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 101)
    live = upstream_subscription(b)
    Fleet.notify(live, header(101))
    assert_head(wire, subscription, 101)
    assert_moved(chain, b)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 102)
    Rpc.close!(wire)
  end

  test "a move replays through the provider that proved it can", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    hang_http(a)
    set_head([b], 101)
    live = upstream_subscription(b)
    assert_head(wire, subscription, 101)
    set_head([b], 105)
    Fleet.notify(live, header(105))
    for height <- 102..105, do: assert_head(wire, subscription, height)
    assert_moved(chain, b)
    Fleet.notify(live, header(106))
    assert_head(wire, subscription, 106)
    Rpc.close!(wire)
  end

  test "a stream replayed past its silent feed's last head can still move", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 250)
    live = upstream_subscription(b)
    for height <- 101..250, do: assert_head(wire, subscription, height)
    set_head([a, b], 380)
    Fleet.notify(live, header(380))
    for height <- 251..380, do: assert_head(wire, subscription, height)
    assert_moved(chain, b)
    Rpc.close!(wire)
  end

  test "a replayed stream keeps its provider when the other feed is behind it", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, b], 160)
    behind = upstream_subscription(b)
    for height <- 101..160, do: assert_head(wire, subscription, height)
    Fleet.notify(behind, header(110))
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    assert pool_entry(chain).primary_provider_id == a.name
    assert pool_entry(chain).last_head == 100
    Rpc.close!(wire)
  end

  test "a check that ends while its stream has no provider is still cleared", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100, ws_only: ["b"])
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    Fleet.script(b, "eth_blockNumber", [{:hold, :answer}], {:answer, hex(100)})
    b_pid = b.pid
    assert_receive {:fleet, ^b_pid, %{action: {:hold, :answer}}}, 5_000
    assert feed_check(chain)
    pool = GenServer.whereis(UpstreamSubscriptionPool.via("public", chain))
    :sys.replace_state(pool, &put_in(&1.keys[{:newHeads}].status, :failed))
    Fleet.release(b, :answer, {:answer, hex(100)})
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    :sys.replace_state(pool, &put_in(&1.keys[{:newHeads}].status, :active))
    Rpc.close!(wire)
  end

  test "a subscription left idle by a check is dropped when it goes quiet", %{chain: chain} do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 300)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    set_head([b], 101)
    Fleet.notify(upstream_subscription(b), header(100))
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)

    InstanceSubscriptionRegistry.register_consumer(
      instance(chain, b),
      {:newHeads}
    )

    Eventually.assert_eventually(fn ->
      InstanceSubscriptionManager.get_status(instance(chain, b)).active_subscriptions == %{}
    end)

    refute_received {:instance_subscription_invalidated, _, _, _}

    Rpc.close!(wire)
  end

  test "a moved stream survives losing its new provider's socket when only that one has HTTP", %{
    chain: chain
  } do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 1_000)
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(a), header(100))
    assert_head(wire, subscription, 100)

    refuse_http(a)
    set_head([b], 101)
    live = upstream_subscription(b)
    assert_head(wire, subscription, 101)
    set_head([b], 102)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 102)
    assert_moved(chain, b)

    set_head([b], 105)
    Fleet.drain(a)
    send(live.connection, {:fixture_disconnect, 1013, "going away"})
    for height <- 103..105, do: assert_head(wire, subscription, height)
    Rpc.close!(wire)
  end

  test "a stream survives losing its provider's socket when only that one has HTTP", %{
    chain: chain
  } do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 10_000)
    refuse_http(b)
    {wire, subscription} = subscribe(chain)
    source = upstream_subscription(a)
    Fleet.notify(source, header(100))
    assert_head(wire, subscription, 100)

    set_head([a], 105)
    send(source.connection, {:fixture_disconnect, 1013, "going away"})
    live = upstream_subscription(b)
    for height <- 101..105, do: assert_head(wire, subscription, height)
    Fleet.notify(live, header(106))
    assert_head(wire, subscription, 106)
    Rpc.close!(wire)
  end

  describe "when only the provider that just failed can replay" do
    test "logs close rather than replay from it", %{chain: chain} do
      {w, a, _b} = failed_source(chain, "logs")
      serve_logs(a, 105)
      set_head([a], 105)
      Fleet.drain(a)
      drop(w)

      ref = w.wire.reference
      assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1011, _}}}, 40_000
      refute_received {:rpc_frame, ^ref, _}
      refute Enum.any?(Fleet.drain(a), &(&1.request["method"] == "eth_getLogs"))
    end

    @tag timeout: 90_000
    test "heads close when it never reaches the delivered head", %{chain: chain} do
      {w, a, _b} = failed_source(chain, "newHeads")
      set_head([a], 99)
      drop(w)

      ref = w.wire.reference
      assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1011, _}}}, 40_000
      refute_received {:rpc_frame, ^ref, _}
    end

    test "heads on another branch arrive as a linked reorg", %{chain: chain} do
      {w, a, b} = failed_source(chain, "newHeads")
      serve_blocks(a, &fork/1)
      set_head([a], 103)
      drop(w)

      live = upstream_subscription(b)
      heads = for _ <- 100..103, do: head(w)
      Fleet.notify(live, fork(104))
      heads = heads ++ [head(w)]

      assert heads == Enum.map(100..104, &fork/1)
      Rpc.close!(w.wire)
    end
  end

  for {name, break} <- [{"refuses", :refuse_http}, {"hangs", :hang_http}] do
    @tag timeout: 90_000
    test "a recovery whose HTTP #{name} everywhere asks each provider few times and closes", %{
      chain: chain
    } do
      [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 10_000)
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      for fleet <- [a, b] do
        unquote(break)(fleet)
        Fleet.drain(fleet)
      end

      asked = Map.new([a, b], &{&1.name, length(http_reads(&1))})
      started = System.monotonic_time(:millisecond)
      send(source.connection, {:fixture_disconnect, 1013, "going away"})
      ref = wire.reference
      assert_receive {:rpc_disconnect, ^ref, %{reason: {:remote, 1011, _}}}, 60_000
      assert System.monotonic_time(:millisecond) - started < 33_000

      reads = for fleet <- [a, b], do: length(http_reads(fleet)) - asked[fleet.name]
      assert Enum.sum(reads) > 0
      assert Enum.max(reads) <= 4
    end
  end

  test "a stream that failed over during its check stays where it went", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100, timeout_ms: 1_000)
    {wire, subscription} = subscribe(chain)
    source = upstream_subscription(a)
    Fleet.notify(source, header(100))
    assert_head(wire, subscription, 100)

    # b is behind on its socket, so the check tries c.
    set_head([a, c], 101)

    Fleet.script(b, "eth_blockNumber", [], {
      :respond,
      fn
        _request, :http -> {:answer, hex(101)}
        _request, :ws -> {:answer, hex(100)}
      end
    })

    live = upstream_subscription(c)
    assert_head(wire, subscription, 101)

    # The check reads 102 over HTTP before it answers.
    hold = fn
      %{"params" => ["0x66" | _]} -> {:hold, :check}
      %{"params" => ["0x" <> height | _]} -> {:answer, header(String.to_integer(height, 16))}
    end

    Fleet.script(a, "eth_getBlockByNumber", [], {:respond, hold})
    set_head([a, b, c], 102)
    Fleet.notify(live, header(102))
    a_pid = a.pid
    assert_receive {:fleet, ^a_pid, %{action: {:hold, :check}}}, 5_000

    Fleet.script(b, "eth_subscribe", [{:hold, :subscribing}], {:answer, "b-later"})
    send(source.connection, {:fixture_disconnect, 1013, "going away"})
    replacement = upstream_subscription(b)
    serve_blocks(a, &header/1)
    Fleet.release(a, :check, {:answer, header(102)})
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    Fleet.release(b, :subscribing, {:answer, "b-live"})
    assert_head(wire, subscription, 102)
    on_b = %{replacement | action: {:answer, "b-live"}}

    for height <- 103..105 do
      Fleet.notify(on_b, header(height))
      assert_head(wire, subscription, height)
    end

    assert pool_entry(chain).primary_provider_id == b.name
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
    Fleet.notify(upstream_subscription(c), header(101))
    assert_head(wire, subscription, 101)
    refute Enum.any?(Fleet.drain(b), &(&1.transport == :ws))
    Rpc.close!(wire)
  end

  test "a provider found on another chain is never tried", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100)
    reject_chain(chain, b)

    {wire, _subscription} = subscribe(chain)
    upstream_subscription(a)
    upstream_subscription(c)
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    refute_upstream_subscription(b)
    Rpc.close!(wire)
  end

  test "a dropped provider gives way to a quiet one before one on another chain", %{chain: chain} do
    [a, b, c] = fleets(chain, ["a", "b", "c"], head: 100, timeout_ms: 10_000)
    reject_chain(chain, c)
    chain |> instance(a) |> Catalog.ws_socket_id() |> HeadFeed.mark_quiet()
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(b), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, c], 101)
    Fleet.stop(b)
    live = upstream_subscription(a)
    assert_head(wire, subscription, 101)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 102)
    refute_upstream_subscription(c)
    Rpc.close!(wire)
  end

  test "a refused replacement gives way to a quiet provider before one on another chain", %{
    chain: chain
  } do
    [a, b, c, d] = fleets(chain, ["a", "b", "c", "d"], head: 100, timeout_ms: 10_000)
    reject_chain(chain, c)
    refuse_subscriptions(d)
    chain |> instance(a) |> Catalog.ws_socket_id() |> HeadFeed.mark_quiet()
    {wire, subscription} = subscribe(chain)
    Fleet.notify(upstream_subscription(b), header(100))
    assert_head(wire, subscription, 100)

    set_head([a, c, d], 101)
    Fleet.stop(b)
    upstream_subscription(d)
    live = upstream_subscription(a)
    assert_head(wire, subscription, 101)
    Fleet.notify(live, header(102))
    assert_head(wire, subscription, 102)
    refute_upstream_subscription(c)
    Rpc.close!(wire)
  end

  describe "a feed that keeps sending" do
    test "moves once a head round and a live answer show it fell behind", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106))
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      put_lag(chain, a, 5)
      Fleet.notify(source, header(101))
      live = upstream_subscription(b)
      Fleet.notify(live, header(106))
      for height <- 101..106, do: assert_head(wire, subscription, height)
      Fleet.notify(live, header(107))
      assert_head(wire, subscription, 107)
      Rpc.close!(wire)
    end

    test "stays when the live answers don't confirm the round", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 102))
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

    test "keeps its provider when the other refuses it", %{chain: chain} do
      assert_kept(chain, [head: 106], &refuse_subscriptions/1)
    end

    test "keeps its provider when the blocks between can't be replayed", %{chain: chain} do
      assert_kept(chain, head: 1_100)
    end

    test "replays through the target when its own provider's HTTP hangs", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106))
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)
      hang_http(a)
      put_lag(chain, a, 6)
      Fleet.notify(source, header(101))
      Fleet.notify(upstream_subscription(b), header(106))
      for height <- 101..106, do: assert_head(wire, subscription, height)
      assert_moved(chain, b)
      Rpc.close!(wire)
    end

    test "keeps its provider when no provider has HTTP", %{chain: chain} do
      chain
      |> fleets(["a", "b"], lagging(head: 106, ws_only: ["a", "b"]))
      |> assert_unreplayable(chain)
    end

    test "keeps its provider when HTTP doesn't serve the missed blocks", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106))

      for fleet <- [a, b],
          do: Fleet.script(fleet, "eth_getBlockByNumber", [], {:error, -32_000, "not found"})

      assert_unreplayable([a, b], chain)
    end

    test "keeps its provider when HTTP doesn't reach the newer head", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106))

      for fleet <- [a, b], do: serve_blocks(fleet, &if(&1 <= 101, do: header(&1)))
      assert_unreplayable([a, b], chain)
    end

    test "keeps its provider when replay would take too long", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 150, block_time_ms: 1_000))

      for fleet <- [a, b] do
        serve_blocks(fleet, fn height ->
          Process.sleep(500)
          header(height)
        end)
      end

      assert_unreplayable([a, b], chain, lag: 50, head: 150)
    end

    test "moves when only its own provider can replay", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106))
      Fleet.script(b, "eth_getBlockByNumber", [], {:error, -32_000, "not found"})
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)
      put_lag(chain, a, 6)
      Fleet.notify(source, header(101))
      Fleet.notify(upstream_subscription(b), header(106))
      for height <- 101..106, do: assert_head(wire, subscription, height)
      assert_moved(chain, b)
      Rpc.close!(wire)
    end

    test "keeps its provider when the other's feed is no further ahead", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 100))
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      set_head([b], 140)
      put_lag(chain, a, 40)
      Fleet.notify(source, header(101))
      assert_head(wire, subscription, 101)
      Fleet.notify(upstream_subscription(b), header(101))
      Fleet.notify(source, header(102))
      assert_head(wire, subscription, 102)
      Fleet.notify(source, header(103))
      assert_head(wire, subscription, 103)
      Rpc.close!(wire)
    end

    test "moves on real head rounds", %{chain: chain} do
      [a, b] = fleets(chain, ["a", "b"], lagging(head: 106, observe: true))
      {wire, subscription} = subscribe(chain)
      source = upstream_subscription(a)
      live = upstream_subscription(b)
      for height <- 100..106, do: Fleet.notify(live, header(height))
      Fleet.notify(source, header(100))
      assert_head(wire, subscription, 100)

      Eventually.assert_eventually(
        fn ->
          Fleet.notify(source, header(100))
          Fleet.notify(live, header(106))
          pool_entry(chain).primary_provider_id == b.name
        end,
        timeout: 20_000,
        interval: 200
      )

      for height <- 101..106, do: assert_head(wire, subscription, height)
      Rpc.close!(wire)
    end
  end

  defp lagging(opts), do: Keyword.merge([timeout_ms: 10_000, block_time_ms: 2_000], opts)

  defp assert_kept(chain, opts, prepare \\ & &1) do
    [a, b] = fleets(chain, ["a", "b"], lagging(opts))
    prepare.(b)
    {wire, subscription} = subscribe(chain)
    source = upstream_subscription(a)
    Fleet.notify(source, header(100))
    assert_head(wire, subscription, 100)

    put_lag(chain, a, 6)
    Fleet.notify(source, header(101))
    assert_head(wire, subscription, 101)

    Eventually.assert_eventually(fn ->
      entry = pool_entry(chain)
      entry.lag_checked_at && is_nil(entry.feed_check)
    end)

    Fleet.notify(source, header(102))
    assert_head(wire, subscription, 102)
    Rpc.close!(wire)
  end

  defp assert_unreplayable([a, b], chain, opts \\ [lag: 6, head: 107]) do
    {wire, subscription} = subscribe(chain)
    source = upstream_subscription(a)
    Fleet.notify(source, header(100))
    assert_head(wire, subscription, 100)
    put_lag(chain, a, opts[:lag])
    Fleet.notify(source, header(101))
    assert_head(wire, subscription, 101)
    Fleet.notify(upstream_subscription(b), header(opts[:head]))
    Eventually.assert_eventually(fn -> is_nil(feed_check(chain)) end)
    Fleet.notify(source, header(102))
    assert_head(wire, subscription, 102)
    Rpc.close!(wire)
  end

  defp refuse_subscriptions(fleet),
    do: Fleet.script(fleet, "eth_subscribe", [], {:error, -32_000, "too many subscriptions"})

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

      serve_blocks(fleet, &header/1)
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
        url: unless(hd(String.split(fleet.name, "-")) in (opts[:ws_only] || []), do: fleet.url),
        ws_url: fleet.ws_url,
        priority: priority,
        subscribe_new_heads: true,
        background_observations: opts[:observe] == true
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

  defp pool_entry(chain) do
    pool = GenServer.whereis(UpstreamSubscriptionPool.via("public", chain))
    :sys.get_state(pool).keys[{:newHeads}]
  end

  defp feed_check(chain), do: pool_entry(chain).feed_check

  defp assert_moved(chain, fleet) do
    Eventually.assert_eventually(fn ->
      pool_entry(chain).primary_provider_id == fleet.name
    end)
  end

  defp reject_chain(chain, fleet) do
    Fleet.script(fleet, "eth_chainId", [], {:answer, hex(chain + 1)})
    observation = chain |> instance(fleet) |> ChainIdentity.capture(Catalog.snapshot())
    :ok = ChainIdentity.record(observation, :rejected)
  end

  defp refuse_http(fleet) do
    for method <- ["eth_getBlockByNumber", "eth_blockNumber"],
        do:
          Fleet.script(
            fleet,
            method,
            [],
            {:respond,
             fn
               _request, :http -> {:status, 503, [], "down"}
               _request, :ws -> {:error, -32_000, "unavailable"}
             end}
          )
  end

  # A stream that delivered 98 to 100 from `a`, whose socket is about to drop. `b` takes the
  # stream and reports 105 over its socket, but serves no HTTP.
  defp failed_source(chain, type) do
    [a, b] = fleets(chain, ["a", "b"], head: 100, timeout_ms: 10_000)
    refuse_http(b)

    Fleet.script(b, "eth_blockNumber", [], {
      :respond,
      fn
        _request, :http -> {:status, 503, [], "down"}
        _request, :ws -> {:answer, hex(105)}
      end
    })

    {wire, subscription} = subscribe(chain, type)
    source = upstream_subscription(a)
    w = %{wire: wire, subscription: subscription, source: source}

    for height <- 98..100 do
      Fleet.notify(source, if(type == "logs", do: log(height), else: header(height)))
      assert %{"params" => %{"subscription" => ^subscription}} = frame(wire)
    end

    {w, a, b}
  end

  defp drop(w), do: send(w.source.connection, {:fixture_disconnect, 1013, "going away"})

  defp head(%{wire: wire, subscription: subscription}) do
    assert %{"params" => %{"subscription" => ^subscription, "result" => head}} = frame(wire)
    head
  end

  defp serve_logs(fleet, top) do
    answer = fn %{"params" => [%{"fromBlock" => "0x" <> from, "toBlock" => "0x" <> to}]} ->
      {:answer,
       for(n <- String.to_integer(from, 16)..String.to_integer(to, 16)//1, n <= top, do: log(n))}
    end

    Fleet.script(fleet, "eth_getLogs", [], {:respond, answer})
  end

  defp log(height) do
    %{
      "address" => "0x" <> String.duplicate("1", 40),
      "topics" => [],
      "data" => "0x",
      "blockNumber" => hex(height),
      "blockHash" => header(height)["hash"],
      "transactionHash" => header(height)["hash"],
      "transactionIndex" => "0x0",
      "logIndex" => "0x0",
      "removed" => false
    }
  end

  # Leaves the main chain after 99.
  defp fork(99), do: header(99)

  defp fork(height) when height > 99,
    do: %{header(height) | "hash" => fork_hash(height), "parentHash" => fork(height - 1)["hash"]}

  defp fork(height), do: header(height)

  defp fork_hash(height),
    do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "f")

  defp http_reads(fleet) do
    Enum.filter(
      Fleet.drain(fleet),
      &(&1.transport == :http and
          &1.request["method"] in ["eth_blockNumber", "eth_getBlockByNumber"])
    )
  end

  defp hang_http(fleet) do
    for method <- ["eth_getBlockByNumber", "eth_blockNumber"],
        do: Fleet.script(fleet, method, [], {:hold, :hung})
  end

  defp serve_blocks(fleet, block) do
    answer = fn %{"params" => ["0x" <> height | _]} ->
      {:answer, block.(String.to_integer(height, 16))}
    end

    Fleet.script(fleet, "eth_getBlockByNumber", [], {:respond, answer})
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

  defp subscribe(chain, type \\ "newHeads") do
    port = LassoWeb.Endpoint.config(:http)[:port]
    wire = Rpc.wire!("ws://127.0.0.1:#{port}/ws/rpc/profile/public/priority/#{chain}")

    on_exit(fn ->
      monitor = Process.monitor(wire.pid)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    end)

    params = if type == "logs", do: ["logs", %{}], else: [type]
    Rpc.send!(wire, "eth_subscribe", params)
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
