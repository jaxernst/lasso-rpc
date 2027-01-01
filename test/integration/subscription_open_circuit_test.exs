defmodule Lasso.SubscriptionOpenCircuitTest do
  @moduledoc """
  What an open WebSocket circuit does to subscriptions, seen by a client over its own socket.

  The circuit is opened by a real hang: a read times out over the upstream's socket, and the
  probe sent after it gets no reply within its 5 s either. The chain grows by one block at a
  time, each with one log, and every upstream that holds a subscription announces it.
  """

  use Lasso.Test.LassoIntegrationCase

  alias Lasso.Config.ConfigStore
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Providers.Catalog
  alias Lasso.Test.Harness.{Fleet, Rpc}
  alias Lasso.Testing.ChainHelper

  @read "web3_clientVersion"
  @start 100
  @address "0x00000000000000000000000000000000000000aa"

  setup do
    previous =
      for key <- [:http_client, :ws_client_module, :method_timeouts],
          do: {key, Application.fetch_env(:lasso, key)}

    timeouts = Application.get_env(:lasso, :method_timeouts, %{})
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    Application.put_env(:lasso, :method_timeouts, Map.put(timeouts, @read, 600))

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:lasso, key, value)
          :error -> Application.delete_env(:lasso, key)
        end
      end
    end)
  end

  @tag timeout: 90_000
  test "running subscriptions keep every event while their socket's circuit opens and closes",
       %{chain: chain} do
    w = open(chain, [:a, :b], 250)

    try do
      w = w |> subscribe("newHeads") |> subscribe("logs") |> run_for(1_000)

      # The socket goes on announcing blocks and answers nothing.
      set(w, :a, :mute)
      w = w |> slow_read(:a) |> await("an open circuit", &(circuit(&1, :a) == :open), 10_000)
      opened_at = w.height
      w = run_for(w, 4_000)
      refute circuit(w, :a) == :closed
      assert w.height - opened_at >= 10

      set(w, :a, :up)
      w = w |> await("a closed circuit", &(circuit(&1, :a) == :closed), 10_000) |> run_for(2_000)
      w = caught_up(w)

      for kind <- ["newHeads", "logs"] do
        assert heights(w, kind) == Enum.to_list((@start + 1)..w.height)
        assert requests(w, :a, "eth_subscribe", kind) == 1
      end

      assert requests(w, :a, "eth_unsubscribe") == 0
      assert requests(w, :b, "eth_subscribe") == 0
      assert w.closed == nil
    after
      close(w)
    end
  end

  for kind <- ["newHeads", "logs"] do
    @tag timeout: 90_000
    test "#{kind} loses nothing when its upstream drops while the only other circuit is open",
         %{chain: chain} do
      w = drop_behind_slow_read(chain, unquote(kind))
      assert w.closed == nil
      assert heights(w, unquote(kind)) == Enum.to_list((@start + 1)..w.height)
    end
  end

  @tag timeout: 90_000
  test "a subscription refused by the only upstream's open circuit succeeds on a retry",
       %{chain: chain} do
    w = open(chain, [:a], 250)

    try do
      set(w, :a, :mute)
      w = w |> slow_read(:a) |> await("an open circuit", &(circuit(&1, :a) == :open), 10_000)

      Rpc.send!(w.wire, "eth_subscribe", ["newHeads"], "refused")
      w = await(w, "a refusal", &is_map_key(&1.replies, "refused"), 30_000)
      assert %{"error" => %{"message" => _}} = w.replies["refused"]
      refute circuit(w, :a) == :closed

      # The client keeps its connection and asks again until it is served.
      set(w, :a, :up)
      w = retry_subscribe(w, "newHeads", now() + 10_000)
      w = w |> run_for(1_000) |> caught_up()

      assert [first | _] = heights(w, "newHeads")
      assert heights(w, "newHeads") == Enum.to_list(first..w.height)
      assert w.closed == nil
    after
      close(w)
    end
  end

  # The client is served by A. B answers requests in order and has one slow read, which keeps
  # the probe behind it waiting, so B's circuit opens. A then goes away, and 3 s later B answers
  # the read and everything behind it.
  defp drop_behind_slow_read(chain, kind) do
    w = open(chain, [:a, :b], 1_000)

    try do
      w = w |> subscribe(kind) |> run_for(2_000)
      Fleet.script(w.fleets.b, @read, [{:hold, :slow_read}], {:answer, "b"})
      w = w |> slow_read(:b) |> await("an open circuit", &(circuit(&1, :b) == :open), 10_000)

      dropped_at = w.height
      set(w, :a, :gone)
      :ok = Fleet.suspend_listener(w.fleets.a)
      for %{fleet: :a} = feed <- w.feeds, do: send(feed.report.connection, :fixture_disconnect)

      w = run_for(w, 3_000)
      assert List.last(heights(w, kind)) == dropped_at
      :ok = Fleet.release(w.fleets.b, :slow_read, {:answer, "b"})
      w = await(w, "event after the drop", &(List.last(heights(&1, kind)) > dropped_at), 10_000)
      w |> run_for(3_000) |> caught_up()
    after
      close(w)
    end
  end

  defp open(chain, names, block_ms) do
    {:ok, state} = Agent.start_link(fn -> %{height: @start, a: :up, b: :up} end)

    fleets =
      Map.new(names, &{&1, Fleet.start!(self(), "open-circuit-#{&1}-#{chain}")})

    for {name, fleet} <- fleets, do: script(fleet, name, chain, state)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        block_time_ms: 1_000,
        head_policy: "off",
        websocket: %{subscribe_new_heads: true},
        providers: [],
        # No head checks: one that times out would count as a read's timeout.
        monitoring: %{http_heads_interval_ms: 0, chain_identity_interval_ms: 600_000}
      })

    :ok = ChainHelper.ensure_chain_exists(chain, profile: "public")

    for {name, priority} <- Enum.with_index(names, 1) do
      fleet = fleets[name]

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
    end

    port = LassoWeb.Endpoint.config(:http)[:port]
    path = "127.0.0.1:#{port}"
    rpc_url = "http://#{path}/rpc/profile/public/priority/#{chain}"
    for name <- names, do: Rpc.await_upstream_websocket(%{rpc_url: rpc_url}, fleets[name])

    %{
      chain: chain,
      rpc_url: rpc_url,
      state: state,
      fleets: fleets,
      wire: Rpc.wire!("ws://#{path}/ws/rpc/profile/public/priority/#{chain}"),
      height: @start,
      block_ms: block_ms,
      next_block_at: now() + block_ms,
      subscriptions: %{},
      replies: %{},
      events: [],
      feeds: [],
      closed: nil
    }
  end

  defp close(w) do
    try do
      Rpc.close!(w.wire)
    catch
      :exit, _reason -> :ok
    end

    for {_name, fleet} <- w.fleets, do: Fleet.stop(fleet)
    Lasso.ProfileChainSupervisor.stop_profile_chain("public", w.chain)
    Agent.stop(w.state)
  end

  defp subscribe(w, kind) do
    Rpc.send!(w.wire, "eth_subscribe", params(kind), kind)

    w =
      run_until(
        %{w | next_block_at: :infinity},
        &(&1.subscriptions[kind] != nil and Enum.any?(&1.feeds, fn feed -> feed.kind == kind end)),
        now() + 5_000
      )

    assert w.subscriptions[kind], "no #{kind} subscription: #{inspect(w.replies)}"
    %{w | next_block_at: now() + w.block_ms}
  end

  defp retry_subscribe(w, kind, deadline) do
    w = %{w | replies: Map.delete(w.replies, kind)}
    Rpc.send!(w.wire, "eth_subscribe", params(kind), kind)
    w = run_until(w, &is_map_key(&1.replies, kind), deadline)

    cond do
      w.subscriptions[kind] -> w
      now() >= deadline -> flunk("no #{kind} subscription: #{inspect(w.replies)}")
      true -> w |> run_for(250) |> retry_subscribe(kind, deadline)
    end
  end

  defp params("newHeads"), do: ["newHeads"]
  defp params("logs"), do: ["logs", %{"address" => @address}]

  # A read over this upstream's socket alone, which the client sees time out.
  defp slow_read(w, name) do
    url = "#{w.rpc_url}?transport=ws&provider_override=#{w.fleets[name].name}"
    read = Task.async(fn -> Rpc.call(%{rpc_url: url}, @read) end)
    w = run_for(w, 900)
    assert %{body: %{"error" => _}} = Task.await(read, 100)
    w
  end

  defp await(w, name, done?, timeout) do
    w = run_until(w, done?, now() + timeout)
    assert done?.(w), "no #{name} in #{timeout} ms"
    w
  end

  defp caught_up(w) do
    w = %{w | next_block_at: :infinity}

    done? = fn w ->
      Enum.all?(w.subscriptions, &(List.last(heights(w, elem(&1, 0))) == w.height))
    end

    # Anything sent twice has time to arrive as well.
    w |> run_until(done?, now() + 2_000) |> run_for(300)
  end

  defp run_for(w, ms), do: run_until(w, fn _ -> false end, now() + ms)

  # Grows the chain on time and collects what the client and the upstreams received.
  defp run_until(w, done?, deadline) do
    cond do
      done?.(w) or now() >= deadline -> w
      now() >= w.next_block_at -> w |> grow() |> run_until(done?, deadline)
      true -> w |> receive_one() |> run_until(done?, deadline)
    end
  end

  defp grow(w) do
    height = w.height + 1
    Agent.update(w.state, &%{&1 | height: height})
    for feed <- w.feeds, do: Fleet.notify(feed.report, event(feed.kind, height))
    %{w | height: height, next_block_at: w.next_block_at + w.block_ms}
  end

  defp receive_one(%{wire: %{reference: ref}} = w) do
    receive do
      {:rpc_frame, ^ref, {:text, raw}} ->
        frame(w, Jason.decode!(raw))

      {:rpc_disconnect, ^ref, reason} ->
        %{w | closed: reason}

      {:fleet, _pid, %{transport: :ws, request: %{"method" => "eth_subscribe"}} = report} ->
        feed(w, report)
    after
      10 -> w
    end
  end

  defp frame(w, %{"id" => id} = reply) do
    w = put_in(w.replies[id], reply)
    if reply["result"], do: put_in(w.subscriptions[id], reply["result"]), else: w
  end

  defp frame(w, %{"params" => %{"subscription" => id, "result" => event}}) do
    {kind, ^id} = Enum.find(w.subscriptions, &(elem(&1, 1) == id))
    height = hex(event["number"] || event["blockNumber"])
    %{w | events: [{kind, height} | w.events]}
  end

  defp feed(w, %{action: {:answer, _}, request: %{"params" => [kind | _]}} = report) do
    {name, _} = Enum.find(w.fleets, fn {_, fleet} -> fleet.name == report.fleet end)
    %{w | feeds: [%{fleet: name, kind: kind, report: report} | w.feeds]}
  end

  defp feed(w, _unanswered), do: w

  defp heights(w, kind), do: for({^kind, height} <- Enum.reverse(w.events), do: height)

  defp requests(w, name, method, kind \\ nil) do
    Enum.count(
      Fleet.drain(w.fleets[name]),
      &(&1.request["method"] == method and (kind == nil or hd(&1.request["params"]) == kind))
    )
  end

  defp circuit(w, name) do
    instance = Catalog.lookup_instance_id("public", w.chain, w.fleets[name].name)
    {:ok, %{state: state}} = Snapshot.lookup(CircuitBreaker.owner({instance, :ws}))
    state
  end

  defp set(w, name, mode), do: Agent.update(w.state, &Map.put(&1, name, mode))

  # `:mute` answers nothing over the socket, whose subscriptions go on, and `:gone` answers
  # nothing at all.
  defp script(fleet, name, chain, state) do
    answers = %{
      "eth_chainId" => fn _params, _s -> hex(chain) end,
      "eth_blockNumber" => fn _params, s -> hex(s.height) end,
      "eth_getBlockByNumber" => fn [tag | _], s ->
        n = if tag == "latest", do: s.height, else: hex(tag)
        if n <= s.height, do: event("newHeads", n)
      end,
      "eth_getLogs" => fn [filter], s ->
        for n <- hex(filter["fromBlock"])..min(hex(filter["toBlock"]), s.height)//1,
            do: event("logs", n)
      end,
      "eth_subscribe" => fn _params, _s -> "0x#{name}#{System.unique_integer([:positive])}" end,
      @read => fn _params, _s -> to_string(name) end
    }

    for {method, answer} <- answers do
      respond = fn request, transport ->
        s = Agent.get(state, & &1)

        case {s[name], transport} do
          {:gone, _} -> {:disconnect, 1011}
          {:mute, :ws} -> :unanswered
          _ -> {:answer, answer.(request["params"] || [], s)}
        end
      end

      Fleet.script(fleet, method, [], {:respond, respond})
    end
  end

  defp event("newHeads", n) do
    %{
      "number" => hex(n),
      "hash" => hash(n),
      "parentHash" => hash(n - 1),
      "timestamp" => hex(1_700_000_000 + n)
    }
  end

  defp event("logs", n) do
    %{
      "address" => @address,
      "topics" => [hash(0)],
      "data" => "0x",
      "blockNumber" => hex(n),
      "blockHash" => hash(n),
      "transactionHash" => hash(1_000_000 + n),
      "transactionIndex" => "0x0",
      "logIndex" => "0x0",
      "removed" => false
    }
  end

  defp hash(n), do: "0x" <> String.pad_leading(Integer.to_string(n, 16), 64, "0")
  defp hex("0x" <> digits), do: String.to_integer(digits, 16)
  defp hex(n), do: "0x" <> Integer.to_string(n, 16)
  defp now, do: System.monotonic_time(:millisecond)
end
