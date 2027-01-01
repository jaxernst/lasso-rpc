defmodule Lasso.WsProbeHangTest do
  @moduledoc """
  A preferred upstream with HTTP and WebSocket routes that stops answering on both, seen through
  the HTTP endpoint and the upstreams' own traffic. Under priority its WebSocket route ranks right
  after its HTTP route, so once probes open the HTTP circuit, reads go to the socket unless the
  socket's own circuit opens too. A read that times out over the socket asks for a probe over it,
  and that probe's timeout opens the socket's circuit only if the socket replied to nothing else
  meanwhile. No head check runs over a socket, so the probes go on until one is answered, and
  that one closes the circuit.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Providers
  alias Lasso.Providers.{Catalog, InstanceState, ProbeCoordinator}
  alias Lasso.Testing.ChainHelper

  @method_timeout_ms 600

  defmodule HTTPUpstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      send(opts[:owner], {:http, name, body["method"]})

      case {Agent.get(opts[:modes], &Map.fetch!(&1, name)), body["method"]} do
        {:silent, _method} ->
          Process.sleep(30_000)
          send_resp(conn, 503, "unavailable")

        {_mode, "eth_chainId"} ->
          reply(conn, body, "0x" <> Integer.to_string(opts[:chain], 16))

        {_mode, "eth_blockNumber"} ->
          reply(conn, body, "0x3")

        {_mode, _method} ->
          reply(conn, body, name)
      end
    end

    defp reply(conn, body, result),
      do: send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
  end

  defmodule WSUpstream do
    def init(req, state), do: {:cowboy_websocket, req, state}

    def websocket_init(state), do: {:ok, Map.merge(state, %{delays: nil, free_at: nil})}

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)
      send(state.owner, {:main_ws, request["method"]})

      case Agent.get(state.modes, &Map.fetch!(&1, "main")) do
        :silent -> {:ok, state}
        :blocks_only -> {:ok, push_blocks(state)}
        :refuse_probe -> refuse_probe(request, state)
        :hold_probe -> hold_probe(request, state)
        {:in_order, delays} -> {:ok, reply_in_order(request, delays, state)}
        :ok -> {:reply, reply_frame(request, state), state}
      end
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info({:reply, frame}, state) do
      send(state.owner, :main_ws_replied)
      {:reply, frame, state}
    end

    def websocket_info(:block, state) do
      Process.send_after(self(), :block, 250)

      event = %{
        jsonrpc: "2.0",
        method: "eth_subscription",
        params: %{subscription: "subscription-main", result: %{number: "0x4"}}
      }

      {:reply, {:text, Jason.encode!(event)}, state}
    end

    def websocket_info(_message, state), do: {:ok, state}

    defp hold_probe(%{"method" => "eth_chainId"}, state), do: {:ok, state}
    defp hold_probe(read, state), do: {:reply, reply_frame(read, state), state}

    defp refuse_probe(%{"method" => "eth_chainId", "id" => id}, state) do
      error = %{code: 429, message: "rate limit exceeded", data: %{retry_after: 60}}
      {:reply, {:text, Jason.encode!(%{jsonrpc: "2.0", id: id, error: error})}, state}
    end

    defp refuse_probe(_read, state), do: {:ok, state}

    defp push_blocks(%{pushing: true} = state), do: state

    defp push_blocks(state) do
      send(self(), :block)
      Map.put(state, :pushing, true)
    end

    # Requests are worked through one at a time: the first ones take `delays`, the rest nothing.
    defp reply_in_order(request, delays, state) do
      {delay, rest} = List.pop_at(state.delays || delays, 0, 0)
      now = System.monotonic_time(:millisecond)
      free_at = max(now, state.free_at || now) + delay
      Process.send_after(self(), {:reply, reply_frame(request, state)}, free_at - now)
      %{state | delays: rest, free_at: free_at}
    end

    defp reply_frame(request, state) do
      result =
        case request["method"] do
          "eth_subscribe" -> "subscription-main"
          "eth_unsubscribe" -> true
          "eth_chainId" -> "0x" <> Integer.to_string(state.chain, 16)
          "eth_blockNumber" -> "0x3"
          _method -> "main-ws"
        end

      {:text, Jason.encode!(%{jsonrpc: "2.0", id: request["id"], result: result})}
    end
  end

  setup context do
    chain = 600_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> %{"main" => :ok, "b" => :ok} end}, id: :modes)
    previous_http = Application.get_env(:lasso, :http_client)
    previous_ws = Application.get_env(:lasso, :ws_client_module)
    previous_timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)

    Application.put_env(
      :lasso,
      :method_timeouts,
      Map.put(previous_timeouts || %{}, "web3_clientVersion", @method_timeout_ms)
    )

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        websocket: %{subscribe_new_heads: false},
        # No head checks: one that times out would count as an HTTP read's timeout.
        monitoring: %{
          http_heads_interval_ms: 0,
          chain_identity_interval_ms: 600_000,
          subscribe_new_heads: false
        }
      })

    ws_ref = {__MODULE__, :ws, chain}
    ws_state = %{owner: self(), chain: chain, modes: modes}
    dispatch = :cowboy_router.compile([{:_, [{"/", WSUpstream, ws_state}]}])
    {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})

    upstreams =
      for {name, priority} <- [{"main", 1}, {"b", 2}] do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, owner: self()]
        {:ok, _} = Plug.Cowboy.http(HTTPUpstream, opts, ref: ref, port: 0)
        id = "ws-probe-#{chain}-#{name}"

        config = %{
          id: id,
          name: name,
          priority: priority,
          url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
          subscribe_new_heads: false
        }

        config =
          if name == "main",
            do: Map.put(config, :ws_url, "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}/"),
            else: config

        config =
          if name == "main" and context[:main_ws_only], do: Map.delete(config, :url), else: config

        assert {:ok, ^id} = Providers.add_provider(chain, config, validate: false)
        %{ref: ref, id: id, url: "http://127.0.0.1:#{:ranch.get_port(ref)}"}
      end

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous_http)
      Application.put_env(:lasso, :ws_client_module, previous_ws)

      if previous_timeouts,
        do: Application.put_env(:lasso, :method_timeouts, previous_timeouts),
        else: Application.delete_env(:lasso, :method_timeouts)

      for u <- upstreams do
        Providers.remove_provider(chain, u.id)
        Plug.Cowboy.shutdown(u.ref)
      end

      :cowboy.stop_listener(ws_ref)
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    %{
      chain: chain,
      modes: modes,
      main_id: hd(upstreams).id,
      b_url: List.last(upstreams).url,
      ws_url: "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}/"
    }
  end

  test "a preferred upstream that hangs on HTTP and WebSocket stops taking reads on both", ctx do
    assert %{"result" => "main"} = rpc(ctx.chain)

    # The socket must be in use before the hang, or nothing would send to it.
    await_socket(ctx.chain)

    Agent.update(ctx.modes, &Map.put(&1, "main", :silent))
    hung_at = now()

    # Reads keep arriving while the probes decide. Each waits at most its method's time.
    Stream.repeatedly(fn -> rpc(ctx.chain) end)
    |> Stream.take_while(fn _ -> now() - hung_at < 12_000 end)
    |> Stream.run()

    flush_main_ws()

    late =
      for _ <- 1..20 do
        started = now()
        response = rpc(ctx.chain)
        Process.sleep(50)
        {response["result"], now() - started}
      end

    assert Enum.all?(late, &match?({"b", _}, &1)), "reads after 12 s: #{inspect(late)}"

    assert Enum.all?(late, fn {_, ms} -> ms < div(@method_timeout_ms, 2) end),
           "reads after 12 s still waited on the hung upstream: #{inspect(late)}"

    refute_received {:main_ws, "web3_clientVersion"}
  end

  # Two reads go out together. The first is answered after its own caller gave up but while the
  # probe waits; the second then holds the socket for 6 s, past the probe's 5 s.
  test "a slow read ahead of the probe opens nothing while other replies arrive", ctx do
    assert opened_after_timed_out_reads?(ctx, {:in_order, [2_000, 6_000]}, 2) == false
    assert_received :main_ws_replied
  end

  test "a slow read ahead of the probe opens the circuit if nothing arrives", ctx do
    assert opened_after_timed_out_reads?(ctx, {:in_order, [7_000]}, 1)
    assert_receive :main_ws_replied, 2_000
  end

  test "a full hang opens the socket's circuit", ctx do
    assert opened_after_timed_out_reads?(ctx, :silent, 1)
    refute ws_rest(ctx).rate_limited
  end

  test "a read cut short by the client's own timeout asks for no probe over the socket", ctx do
    await_socket(ctx.chain)
    flush_main_ws()
    Agent.update(ctx.modes, &Map.put(&1, "main", :silent))

    assert rpc(ctx.chain, "ws&timeout_ms=400")["error"]
    assert_receive {:main_ws, "web3_clientVersion"}, 1_000
    refute_receive {:main_ws, "eth_chainId"}, 2_000
    assert ws_circuit(ctx) == :closed

    # The same read with the method's whole timeout does ask for one.
    assert rpc(ctx.chain, "ws")["error"]
    assert_receive {:main_ws, "eth_chainId"}, 2_000
  end

  test "blocks arriving while reads hang do not keep the circuit closed", ctx do
    assert opened_after_timed_out_reads?(ctx, :blocks_only, 1)
  end

  test "a probe refused for capacity rests the route and opens nothing", ctx do
    refute opened_after_timed_out_reads?(ctx, :refuse_probe, 1)
    assert %{rate_limited: true, remaining_ms: ms} = ws_rest(ctx)
    assert ms in 45_000..60_000
  end

  # Head checks are off here, so only the socket's probes can bring the upstream back.
  for {name, only_ws?} <- [{"HTTP and WebSocket", false}, {"only a WebSocket", true}] do
    @tag main_ws_only: only_ws?
    test "a preferred upstream with #{name} returns after a hang, behind a closed peer", ctx do
      await_socket(ctx.chain)
      Agent.update(ctx.modes, &Map.put(&1, "main", :silent))

      # Reads keep timing out on it until its circuit opens.
      assert await(fn -> rpc(ctx.chain) && ws_circuit(ctx) != :closed end, 15_000)

      # The circuit is half-open a second later, and ranks behind the closed peer.
      Process.sleep(1_500)
      assert ws_circuit(ctx) == :half_open
      assert for(_ <- 1..5, do: rpc(ctx.chain)["result"]) == List.duplicate("b", 5)

      Agent.update(ctx.modes, &Map.put(&1, "main", :ok))
      assert await(fn -> ws_circuit(ctx) == :closed end, 10_000)
      assert rpc(ctx.chain)["result"] == "main-ws"
    end
  end

  test "a socket no read reaches is brought back by its probes, after any rest", ctx do
    assert opened_after_timed_out_reads?(ctx, :silent, 1)
    rested_at = now()
    :ok = InstanceState.rest(instance_id(ctx), :ws, {:refused, 6_000}, rested_at)
    flush_main_ws()
    Agent.update(ctx.modes, &Map.put(&1, "main", :ok))

    assert_receive {:main_ws, method}, 12_000
    assert method == "eth_chainId"
    assert now() - rested_at >= 5_900
    assert await(fn -> ws_circuit(ctx) == :closed end, 1_000)
  end

  test "reads that close the circuit end its recovery probes", ctx do
    assert opened_after_timed_out_reads?(ctx, :silent, 1)
    Agent.update(ctx.modes, &Map.put(&1, "main", :hold_probe))
    assert await(fn -> rpc(ctx.chain, "ws") && ws_circuit(ctx) == :closed end, 10_000)
    flush_main_ws()

    # Longer than one probe and the wait after it.
    refute_receive {:main_ws, "eth_chainId"}, 8_000
    assert ws_circuit(ctx) == :closed
  end

  test "an answer older than the circuit's last failure closes nothing", ctx do
    assert opened_after_timed_out_reads?(ctx, :silent, 1)
    flush_main_ws()
    Agent.update(ctx.modes, &Map.put(&1, "main", {:in_order, [3_000, 3_000]}))
    assert_receive {:main_ws, "eth_chainId"}, 4_000
    CircuitBreaker.open(CircuitBreaker.owner({instance_id(ctx), :ws}))
    assert_receive :main_ws_replied, 4_000

    # The next probe goes out while the circuit still isn't closed, and its answer closes it.
    assert_receive {:main_ws, "eth_chainId"}, 4_000
    refute ws_circuit(ctx) == :closed
    assert await(fn -> ws_circuit(ctx) == :closed end, 5_000)
  end

  test "a silent probe older than the read that closed the circuit does not reopen it", ctx do
    assert opened_after_timed_out_reads?(ctx, :silent, 1)
    flush_main_ws()
    assert_receive {:main_ws, "eth_chainId"}, 4_000

    # The probe's silence waits, unread, while a read closes the circuit.
    [{coordinator, _}] = Registry.lookup(Lasso.Registry, {:probe_coordinator, ctx.chain})
    :sys.suspend(coordinator)
    assert await(fn -> silence_waiting?(coordinator) end, 8_000)
    Agent.update(ctx.modes, &Map.put(&1, "main", :hold_probe))
    closed? = await(fn -> rpc(ctx.chain, "ws") && ws_circuit(ctx) == :closed end, 5_000)
    :sys.resume(coordinator)

    assert closed?
    refute await(fn -> ws_circuit(ctx) != :closed end, 3_000)
    refute_received {:main_ws, "eth_chainId"}
  end

  test "upstreams that share a socket share its probe", ctx do
    twin = %{
      id: "ws-probe-#{ctx.chain}-twin",
      name: "twin",
      priority: 3,
      url: ctx.b_url,
      ws_url: ctx.ws_url,
      subscribe_new_heads: false
    }

    assert {:ok, twin_id} = Providers.add_provider(ctx.chain, twin, validate: false)
    on_exit(fn -> Providers.remove_provider(ctx.chain, twin_id) end)
    twin_instance = Catalog.lookup_instance_id("public", ctx.chain, twin_id)
    assert twin_instance != instance_id(ctx)
    assert Catalog.ws_socket_id(twin_instance) == Catalog.ws_socket_id(instance_id(ctx))

    await_socket(ctx.chain)
    flush_main_ws()
    Agent.update(ctx.modes, &Map.put(&1, "main", :silent))
    for id <- [instance_id(ctx), twin_instance], do: ProbeCoordinator.probe_ws_soon(ctx.chain, id)

    assert_receive {:main_ws, "eth_chainId"}, 2_000
    refute_receive {:main_ws, "eth_chainId"}, 4_000
  end

  test "an HTTP read timeout and one probe timeout open the HTTP circuit", ctx do
    assert_receive {:http, "main", "eth_chainId"}, 5_000
    Agent.update(ctx.modes, &Map.put(&1, "main", :silent))
    assert rpc(ctx.chain, "http")["error"] == nil
    assert_receive {:http, "main", "eth_chainId"}, 5_000
    assert await(fn -> circuit(ctx, :http) == :open end, 6_000)
    refute_received {:http, "main", "eth_chainId"}
  end

  test "a probe asked for by a far head opens nothing by timing out once", ctx do
    assert_receive {:http, "main", "eth_chainId"}, 5_000
    Agent.update(ctx.modes, &Map.put(&1, "main", :silent))
    :ok = ProbeCoordinator.probe_identity_soon(ctx.chain, instance_id(ctx))
    assert_receive {:http, "main", "eth_chainId"}, 5_000
    refute await(fn -> circuit(ctx, :http) == :open end, 6_000)
  end

  # Whether the socket's circuit opened by the time the probe, sent after the reads timed out,
  # had its 5 s. Fails if no probe went over the socket, since that would prove nothing.
  defp opened_after_timed_out_reads?(ctx, mode, reads) do
    await_socket(ctx.chain)
    flush_main_ws()
    Agent.update(ctx.modes, &Map.put(&1, "main", mode))

    tasks = for _ <- 1..reads, do: Task.async(fn -> rpc(ctx.chain, "ws") end)
    for response <- Task.await_many(tasks, 10_000), do: assert(response["error"])
    assert_receive {:main_ws, "eth_chainId"}, 2_000

    await(fn -> ws_circuit(ctx) == :open end, 6_000)
  end

  defp await(done?, within_ms) do
    until = now() + within_ms

    Stream.repeatedly(fn ->
      Process.sleep(50)
      done?.()
    end)
    |> Enum.find(&(&1 or now() >= until))
  end

  defp silence_waiting?(coordinator) do
    {:messages, messages} = Process.info(coordinator, :messages)
    Enum.any?(messages, &match?({_ref, {:ws_probe, _socket_id, :silent}}, &1))
  end

  defp ws_circuit(ctx), do: circuit(ctx, :ws)
  defp ws_rest(ctx), do: InstanceState.read_rate_limit(instance_id(ctx), :ws)

  defp circuit(ctx, transport) do
    {:ok, %{state: state}} = Snapshot.lookup(CircuitBreaker.owner({instance_id(ctx), transport}))
    state
  end

  defp instance_id(ctx), do: Catalog.lookup_instance_id("public", ctx.chain, ctx.main_id)

  defp await_socket(chain) do
    assert Enum.any?(1..50, fn _ ->
             Process.sleep(100)
             rpc(chain, "ws")["result"] == "main-ws"
           end)
  end

  defp flush_main_ws do
    receive do
      {:main_ws, _method} -> flush_main_ws()
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, transport \\ nil) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    query = if transport, do: "?transport=#{transport}", else: ""
    url = "http://127.0.0.1:#{port}/rpc/profile/public/priority/#{chain}#{query}"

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
