defmodule Lasso.RefusalRestTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Fleet.SystemView
  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper
  alias LassoWeb.Dashboard.ProviderConnection

  @moduletag :integration

  # One fake plan per name, shared by every chain that points at it.
  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      [name, chain] = conn.path_info

      case request["method"] do
        "eth_chainId" ->
          send(opts[:observer], {:chain_id, name, chain})

          case Agent.get(opts[:modes], &Map.get(&1, {name, :chain_id}, :chain)) do
            :chain ->
              reply(conn, 200, request, %{
                result: "0x" <> Integer.to_string(String.to_integer(chain), 16)
              })

            mode ->
              answer(conn, request, name, mode)
          end

        method when method in ["eth_getBalance", "eth_sendRawTransaction"] ->
          send(opts[:observer], {:called, name, chain, System.monotonic_time(:millisecond)})
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, name, :ok)))

        "eth_getLogs" ->
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, {name, :logs}, :head)))

        "eth_blockNumber" ->
          send(opts[:observer], {:head, name, chain})
          answer(conn, request, name, Agent.get(opts[:modes], &Map.get(&1, {name, :head}, :head)))

        _other ->
          reply(conn, 200, request, %{result: "0x100"})
      end
    end

    defp answer(conn, request, name, :ok), do: reply(conn, 200, request, %{result: answer(name)})
    defp answer(conn, request, _name, :head), do: reply(conn, 200, request, %{result: "0x100"})

    defp answer(conn, request, _name, :busy),
      do: reply(conn, 429, request, %{error: %{code: -32_005, message: "Too many requests"}})

    defp answer(conn, request, _name, :busy_in_200),
      do: reply(conn, 200, request, %{error: %{code: -32_005, message: "Too many requests"}})

    defp answer(conn, request, name, {:slow, delay_ms, mode}) do
      Process.sleep(delay_ms)
      answer(conn, request, name, mode)
    end

    defp answer(conn, request, _name, {:wait_saying, status, seconds, message}) do
      conn
      |> put_resp_header("retry-after", seconds)
      |> reply(status, request, %{error: %{code: 429, message: message}})
    end

    defp answer(conn, request, _name, {:error_in_200, code, message}),
      do: reply(conn, 200, request, %{error: %{code: code, message: message}})

    defp answer(conn, request, _name, {:header_wait, seconds}) do
      conn
      |> put_resp_header("retry-after", seconds)
      |> reply(429, request, %{error: %{code: -32_005, message: "Too many requests"}})
    end

    defp answer(conn, _request, _name, {:unavailable, :text}) do
      conn |> put_resp_header("retry-after", "2") |> send_resp(503, "Service Unavailable")
    end

    defp answer(conn, request, _name, {:unavailable, :json_rpc}) do
      conn
      |> put_resp_header("retry-after", "2")
      |> reply(503, request, %{error: %{code: -32_603, message: "Internal error"}})
    end

    defp answer(conn, request, _name, {:body_wait, seconds}) do
      reply(conn, 200, request, %{
        error: %{code: -32_005, message: "Too many requests", data: %{retry_after: seconds}}
      })
    end

    defp answer(conn, request, name, {:zero_header, status, mode}) do
      %{conn | status: status}
      |> put_resp_header("retry-after", "0")
      |> answer(request, name, mode)
    end

    defp answer(%{status: status} = conn, request, _name, {:body_wait_at_status, seconds}) do
      reply(conn, status, request, %{
        error: %{code: -32_005, message: "Too many requests", data: %{retry_after: seconds}}
      })
    end

    defp answer(%{status: status} = conn, _request, _name, {:plain_wait_at_status, seconds}),
      do: send_resp(conn, status, Jason.encode!(%{retry_after: seconds}))

    defp answer(%{status: status} = conn, _request, _name, {:text, text}),
      do: send_resp(conn, status, text)

    defp answer(conn, request, _name, {:body_wait_ms, milliseconds}) do
      reply(conn, 200, request, %{
        error: %{
          code: -32_005,
          message: "Too many requests",
          data: %{retry_after_ms: milliseconds}
        }
      })
    end

    defp answer(conn, request, _name, :spent) do
      reply(conn, 403, request, %{
        error: %{code: -32_005, message: "Monthly request quota exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, {:spent_saying, seconds}) do
      reply(conn, 200, request, %{error: Lasso.RefusalRestTest.WsUpstream.spent(seconds)})
    end

    defp answer(conn, request, _name, :spent_at_503) do
      reply(conn, 503, request, %{
        error: %{code: -32_000, message: "Monthly request quota exceeded. Upgrade your plan."}
      })
    end

    defp answer(conn, request, _name, :spent_in_200) do
      reply(conn, 200, request, %{
        error: %{
          code: 35,
          message: "You have reached the free tier monthly limit, please upgrade your plan"
        }
      })
    end

    defp answer(conn, request, _name, {:spent_402, id}) do
      body = %{
        jsonrpc: "2.0",
        id: reply_id(id, request),
        error: %{
          code: 402,
          event: -33_000,
          message: "Payment Required",
          details: "You have reached your daily credit limit."
        }
      }

      send_resp(conn, 402, Jason.encode!(body))
    end

    defp reply_id(:fixed, _request), do: 1
    defp reply_id(:null, _request), do: nil
    defp reply_id(:same, request), do: request["id"]

    defp answer(name), do: %{"first" => "0x1", "second" => "0x2", "third" => "0x3"}[name]

    defp reply(conn, status, request, payload),
      do:
        send_resp(
          conn,
          status,
          Jason.encode!(Map.merge(payload, %{jsonrpc: "2.0", id: request["id"]}))
        )
  end

  # The same plans over WebSocket: one socket per name and chain, JSON-RPC bodies only.
  defmodule WsUpstream do
    def init(req, state) do
      state =
        Map.merge(state, %{
          name: :cowboy_req.binding(:name, req),
          chain: :cowboy_req.binding(:chain, req)
        })

      {:cowboy_websocket, req, state}
    end

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)

      reply =
        case request["method"] do
          "eth_chainId" ->
            %{result: "0x" <> Integer.to_string(String.to_integer(state.chain), 16)}

          method when method in ["eth_getBalance", "eth_sendRawTransaction"] ->
            answer(state)

          _other ->
            %{result: "0x100"}
        end

      frame = Map.merge(reply, %{jsonrpc: "2.0", id: request["id"]})
      {:reply, {:text, Jason.encode!(frame)}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}
    def websocket_info(_message, state), do: {:ok, state}

    def spent(seconds),
      do: %{
        code: -32_005,
        message: "Monthly request quota exceeded",
        data: %{retry_after: seconds}
      }

    defp answer(state) do
      send(
        state.observer,
        {:called, state.name, state.chain, System.monotonic_time(:millisecond)}
      )

      case Agent.get(state.modes, &Map.get(&1, state.name, :ok)) do
        :ok ->
          %{result: %{"first" => "0x1", "second" => "0x2"}[state.name]}

        :busy ->
          %{error: %{code: -32_005, message: "Too many requests"}}

        {:body_wait, seconds} ->
          %{error: %{code: -32_005, message: "Too many requests", data: %{retry_after: seconds}}}

        :spent ->
          %{
            error: %{code: -32_005, message: "Monthly request quota exceeded. Upgrade your plan."}
          }

        {:spent_saying, seconds} ->
          %{error: spent(seconds)}
      end
    end
  end

  setup do
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)

    {:ok, modes} = Agent.start_link(fn -> %{} end)
    ref = {__MODULE__, System.unique_integer([:positive])}

    {:ok, _} =
      Plug.Cowboy.http(Upstream, [modes: modes, observer: self()], ref: ref, port: 0)

    on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

    ws_client = Application.get_env(:lasso, :ws_client_module)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    on_exit(fn -> Application.put_env(:lasso, :ws_client_module, ws_client) end)

    ws_ref = {__MODULE__, :ws, System.unique_integer([:positive])}
    routes = [{"/:name/:chain", WsUpstream, %{modes: modes, observer: self()}}]
    dispatch = :cowboy_router.compile([{:_, routes}])
    {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
    on_exit(fn -> :cowboy.stop_listener(ws_ref) end)

    %{
      modes: modes,
      base: "http://127.0.0.1:#{:ranch.get_port(ref)}",
      ws_base: "ws://127.0.0.1:#{:ranch.get_port(ws_ref)}"
    }
  end

  defp chain(base, names, settings \\ %{}) do
    chain = 720_000_000 + rem(System.unique_integer([:positive]), 100_000_000)

    on_exit(fn ->
      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
      Providers.Catalog.build_from_config()
    end)

    :ok =
      ChainHelper.put_chain(
        "public",
        chain,
        Map.merge(%{display_name: "Refusals", providers: []}, settings)
      )

    for {name, priority} <- Enum.with_index(names, 1) do
      {name, endpoint} =
        case name do
          {name, "ws" <> _ = ws_base} -> {name, %{ws_url: "#{ws_base}/#{name}/#{chain}"}}
          name -> {name, %{url: "#{base}/#{name}/#{chain}"}}
        end

      provider = Map.merge(%{id: name, name: name, priority: priority}, endpoint)
      assert {:ok, ^name} = Providers.add_provider(chain, provider, validate: false)
    end

    chain
  end

  describe "a busy second" do
    test "rests a provider about a quarter second, then asks it first again", ctx do
      for mode <- [:busy, :busy_in_200] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second"
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        Process.sleep(400)
        assert answered_by(chain) == "first"
      end
    end
  end

  describe "a busy minute" do
    test "asks a provider that keeps refusing less and less, and one answer resets it", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", :busy)
      asks = asks_while_reading(chain, 2_300)

      assert length(asks) >= 4, "asked #{length(asks)} times in 2.3 s"
      gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

      for [shorter, longer] <- Enum.chunk_every(gaps, 2, 1, :discard),
          do: assert(longer > shorter * 1.4, "gaps #{inspect(gaps)}")

      set(ctx.modes, "first", :ok)
      assert eventually_answered_by(chain, "first", 5_000)

      set(ctx.modes, "first", :busy)
      assert answered_by(chain) == "second"
      set(ctx.modes, "first", :ok)
      Process.sleep(400)
      assert answered_by(chain) == "first"
    end
  end

  describe "a provider that answers after resting" do
    test "gets all its reads back, and its next refusal rests a quarter second", ctx do
      for {transport, first} <- [http: "first", ws: {"first", ctx.ws_base}] do
        chain = chain(ctx.base, [first, "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{transport} never served"
        drain(chain, "first")
        set(ctx.modes, "first", :busy)
        asks = asks_while_reading(chain, 1_200)
        assert length(asks) >= 3, "#{transport} asked #{length(asks)} times in 1.2 s"

        set(ctx.modes, "first", :ok)
        assert eventually_answered_by(chain, "first", 5_000), "#{transport} never came back"
        reads = for _ <- 1..10, do: answered_by(chain)
        assert reads == List.duplicate("first", 10), "#{transport} #{inspect(reads)}"

        set(ctx.modes, "first", :busy)
        assert answered_by(chain) == "second", "#{transport} refused"
        set(ctx.modes, "first", :ok)
        Process.sleep(100)
        assert answered_by(chain) == "second", "#{transport} at 0.1 s"
        Process.sleep(300)
        assert answered_by(chain) == "first", "#{transport} at 0.4 s"
      end
    end
  end

  describe "a stated wait" do
    test "is honoured from a Retry-After header and from a JSON-RPC error body", ctx do
      for mode <- [{:header_wait, "1"}, {:body_wait, 1}] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second"
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        Process.sleep(500)
        assert answered_by(chain) == "second"
        assert drain(chain, "first") == []

        Process.sleep(700)
        assert answered_by(chain) == "first"
      end
    end
  end

  describe "a refusal that keeps stating a one-second wait" do
    test "for a used-up month rests 1, 1, 1, 2 and 4 seconds, and one answer resets it", ctx do
      assert_stated_wait_doubles(
        ctx,
        {:wait_saying, 429, "1", "Monthly capacity limit exceeded. Upgrade your plan."}
      )
    end

    test "for a busy second rests a bit longer each time, and one answer resets it", ctx do
      assert_stated_wait_doubles(ctx, {:header_wait, "1"})
    end
  end

  describe "a stated wait at 503" do
    test "is read from a Retry-After header", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", {:wait_saying, 503, "2", "Too many requests"})
      assert answered_by(chain) == "second"
      set(ctx.modes, "first", :ok)
      Process.sleep(1_000)
      assert answered_by(chain) == "second"
      Process.sleep(1_200)
      assert answered_by(chain) == "first"
    end
  end

  describe "a plain 503 with a Retry-After header" do
    test "counts against the circuit as a server error", ctx do
      chain = chain(ctx.base, ["first", "second"])
      instance = Providers.Catalog.lookup_instance_id("public", chain, "first")
      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler,
          [:lasso, :circuit_breaker, :failure],
          fn _event, _count, metadata, _config ->
            send(test_pid, {:circuit_failure, metadata.instance_id})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      for body <- [:text, :json_rpc] do
        set(ctx.modes, "first", {:unavailable, body})
        assert answered_by(chain) == "second"
        assert_receive {:circuit_failure, ^instance}, 1_000
      end
    end
  end

  describe "a refusal over WebSocket" do
    test "rests the provider exactly as over HTTP", ctx do
      for {transport, first} <- [http: "first", ws: {"first", ctx.ws_base}],
          {mode, at_500, at_1200} <- [
            {:busy, "first", "first"},
            {{:body_wait, 1}, "second", "first"},
            {:spent, "second", "second"},
            {{:spent_saying, 60}, "second", "second"}
          ] do
        chain = chain(ctx.base, [first, "second"])
        assert eventually_answered_by(chain, "first", 5_000), "#{transport} never served"
        drain(chain, "first")
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second", "#{transport} #{inspect(mode)}"
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        Process.sleep(500)
        assert answered_by(chain) == at_500, "#{transport} #{inspect(mode)} at 0.5 s"
        Process.sleep(700)
        assert answered_by(chain) == at_1200, "#{transport} #{inspect(mode)} at 1.2 s"
      end
    end
  end

  describe "a refused signed send" do
    for {transport, mode, at_500, at_1200} <- [
          {:http, :busy_in_200, "first", "first"},
          {:http, {:body_wait, 1}, "second", "first"},
          {:http, :spent_in_200, "second", "second"},
          {:http, :spent, "second", "second"},
          {:http, {:header_wait, "1"}, "second", "first"},
          {:http, {:spent_402, :same}, "second", "second"},
          {:ws, :busy, "first", "first"},
          {:ws, {:body_wait, 1}, "second", "first"},
          {:ws, :spent, "second", "second"}
        ] do
      test "over #{transport} rests the provider as a read's would: #{inspect(mode)}", ctx do
        first = if unquote(transport) == :ws, do: {"first", ctx.ws_base}, else: "first"
        chain = chain(ctx.base, [first, "second"])
        assert eventually_answered_by(chain, "first", 5_000)
        drain(chain, "first")
        drain(chain, "second")
        set(ctx.modes, "first", unquote(Macro.escape(mode)))
        assert %{"result" => "0x2"} = send_raw(chain)
        assert [_] = drain(chain, "first")
        assert [_] = drain(chain, "second")

        set(ctx.modes, "first", :ok)
        Process.sleep(500)
        assert answered_by(chain) == unquote(at_500)
        Process.sleep(700)
        assert answered_by(chain) == unquote(at_1200)
      end
    end
  end

  describe "a signed send refused with HTTP 402" do
    test "rests the provider for an hour", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", {:spent_402, :same})
      assert %{"result" => "0x2"} = send_raw(chain)
      assert rest_remaining_ms(chain, "first") in 3_500_000..3_600_000
    end
  end

  describe "a signed send answered with a contract's revert" do
    test "moves on and rests no provider, whatever the revert says", ctx do
      for {code, message} <- [
            {3, "daily quota exceeded"},
            {-32_000, "execution reverted: daily quota exceeded"}
          ] do
        chain = chain(ctx.base, ["first", "second"])
        assert eventually_answered_by(chain, "first", 5_000)
        drain(chain, "first")
        set(ctx.modes, "first", {:error_in_200, code, message})
        assert %{"result" => "0x2"} = send_raw(chain)
        assert [_] = drain(chain, "first")

        set(ctx.modes, "first", :ok)
        assert answered_by(chain) == "first", "#{code} #{message}"
      end
    end
  end

  describe "credits that refill every second" do
    test "rest a read's provider briefly, not for an hour", ctx do
      chain = chain(ctx.base, ["first", "second"])
      message = "API credits limit exceeded (refills every second)"
      set(ctx.modes, "first", {:error_in_200, -32_000, message})
      for _ <- 1..8, do: assert(answered_by(chain) == "second")
      assert length(drain(chain, "first")) < 8

      set(ctx.modes, "first", :ok)
      assert eventually_answered_by(chain, "first", 5_000)
    end
  end

  describe "a stated wait of zero" do
    test "is no stated wait", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", {:body_wait_ms, 0})
      for _ <- 1..20, do: assert(answered_by(chain) == "second")
      assert [_] = drain(chain, "first")
    end
  end

  describe "a Retry-After header of zero" do
    test "leaves the wait the body states to a read, a head check and a probe", ctx do
      for status <- [429, 503],
          {key, settings} <- [
            {"first", %{}},
            {{"first", :head}, %{monitoring: %{probe_interval_ms: 1_000}}},
            {{"first", :chain_id}, probing()}
          ] do
        assert zero_header_rest_ms(ctx, key, settings, status, {:body_wait_at_status, 60}) >
                 50_000,
               "#{inspect(key)} at #{status}"
      end

      mode = {:body_wait_ms, 60_000}
      assert zero_header_rest_ms(ctx, {"first", :chain_id}, probing(), 200, mode) > 50_000

      mode = {:plain_wait_at_status, 60}
      assert zero_header_rest_ms(ctx, {"first", :chain_id}, probing(), 429, mode) > 50_000
    end
  end

  describe "a Retry-After header on a JSON-RPC refusal" do
    test "sets the rest whatever the HTTP status", ctx do
      for status <- [200, 500] do
        chain = chain(ctx.base, ["first", "second"])
        mode = {:wait_saying, status, "60", "Monthly request quota exceeded"}
        set(ctx.modes, "first", mode)
        assert answered_by(chain) == "second"
        assert rest_remaining_ms(chain, "first") in 50_000..60_000, "at #{status}"
      end
    end
  end

  describe "a probe refused in plain text" do
    test "rests for the wait its text states", ctx do
      text = "Monthly quota exceeded. Rate limit reached. Try again in 60 seconds"
      ms = zero_header_rest_ms(ctx, {"first", :chain_id}, probing(), 503, {:text, text})
      assert ms in 50_000..60_000
    end
  end

  describe "a per-second limit worded as a quota" do
    test "rests for its stated wait, not an hour", ctx do
      chain = chain(ctx.base, ["first", "second"])
      message = "Rate limit exceeded: per-second request quota"
      set(ctx.modes, "first", {:wait_saying, 429, "1", message})
      assert answered_by(chain) == "second"
      set(ctx.modes, "first", :ok)
      Process.sleep(1_500)
      assert answered_by(chain) == "first"
    end
  end

  describe "a refusal about one request's size" do
    test "does not rest the provider, even when it names a quota and a plan", ctx do
      for message <- [
            "query returned too many results; exceeds quota for your current plan",
            "Request exceeds the compute credits allowed for a single request",
            "exceeded maximum block range for your monthly plan"
          ] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, {"first", :logs}, {:error_in_200, -32_000, message})
        assert %{"result" => _} = logs(chain)
        Process.sleep(1_000)
        assert answered_by(chain) == "first", message
      end
    end
  end

  describe "a refusal on a balanced route" do
    test "spreads reads evenly over the quick providers for 10 s, then favours the quickest",
         ctx do
      chain = chain(ctx.base, ["first", "second", "third"])
      set(ctx.modes, "first", {:slow, 5, :ok})
      set(ctx.modes, "second", {:slow, 15, :ok})
      set(ctx.modes, "third", {:slow, 150, :ok})
      for _ <- 1..60, do: answered_by(chain, "balanced-fast")

      before = shares(chain, 100)
      assert before["first"] > 0.6, inspect(before)

      set(ctx.modes, "first", :busy)
      refused_at = refuse_once(chain)
      set(ctx.modes, "first", {:slow, 5, :ok})
      Process.sleep(300)

      spread = shares(chain, 100)
      assert System.monotonic_time(:millisecond) - refused_at < 9_000
      assert spread["first"] > 0.3 and spread["first"] < 0.7, inspect(spread)
      assert spread["second"] > 0.3 and spread["second"] < 0.7, inspect(spread)
      assert spread["third"] < 0.05, inspect(spread)

      Process.sleep(max(0, refused_at + 10_500 - System.monotonic_time(:millisecond)))
      afterwards = shares(chain, 100)
      assert afterwards["first"] > 0.6, inspect(afterwards)
    end
  end

  describe "a refusal on a balanced route by the quickest provider" do
    test "spreads reads evenly over the quick providers that aren't resting while it rests",
         ctx do
      chain = chain(ctx.base, ["first", "second", "third"])
      set(ctx.modes, "first", {:slow, 5, :ok})
      set(ctx.modes, "second", {:slow, 15, :ok})
      set(ctx.modes, "third", {:slow, 40, :ok})

      for name <- ["first", "second", "third"],
          _ <- 1..10,
          do: answered_by(chain, "provider/" <> name)

      for _ <- 1..60, do: answered_by(chain, "balanced-fast")
      before = shares(chain, 100)
      assert before["first"] > 0.6, inspect(before)

      set(ctx.modes, "first", {:header_wait, "8"})
      refused_at = refuse_once(chain)
      set(ctx.modes, "first", {:slow, 5, :ok})

      spread = shares(chain, 60)
      assert System.monotonic_time(:millisecond) - refused_at < 7_500
      assert spread["first"] == 0.0, inspect(spread)
      assert spread["second"] > 0.25 and spread["second"] < 0.75, inspect(spread)
      assert spread["third"] > 0.25 and spread["third"] < 0.75, inspect(spread)
    end
  end

  describe "reads in flight when a refusal lands" do
    test "leave the rest as it is and double the next one only once", ctx do
      chain = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", {:slow, 200, :busy})

      answers =
        1..10
        |> Task.async_stream(fn _ -> answered_by(chain) end, max_concurrency: 10)
        |> Enum.map(fn {:ok, answer} -> answer end)

      assert answers == List.duplicate("second", 10)
      assert [_, _ | _] = drain(chain, "first")

      Process.sleep(300)
      set(ctx.modes, "first", :busy)
      assert answered_by(chain) == "second"
      assert [_] = drain(chain, "first")

      set(ctx.modes, "first", :ok)
      Process.sleep(700)
      assert answered_by(chain) == "first"
    end
  end

  describe "a head check" do
    test "waits out a stated wait before it checks again", ctx do
      set(ctx.modes, {"first", :head}, {:header_wait, "9"})
      chain = chain(ctx.base, ["first"], %{block_time_ms: 1_000})
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      set(ctx.modes, {"first", :head}, :head)

      refute_receive {:head, "first", ^chain_name}, 7_500
      assert_receive {:head, "first", ^chain_name}, 8_000
    end
  end

  describe "a head check that answers" do
    test "starts the doubling over", ctx do
      set(ctx.modes, {"first", :head}, :busy)
      chain = chain(ctx.base, ["first"], %{monitoring: %{probe_interval_ms: 1_000}})
      chain_name = Integer.to_string(chain)
      Process.sleep(7_000)

      set(ctx.modes, {"first", :head}, :head)
      flush_heads("first", chain_name)
      assert_receive {:head, "first", ^chain_name}, 10_000
      Process.sleep(200)

      set(ctx.modes, {"first", :head}, :busy)
      assert_receive {:head, "first", ^chain_name}, 3_000
      assert_receive {:head, "first", ^chain_name}, 3_000
    end
  end

  describe "a chain identity probe" do
    test "rests a provider that refuses it by the same rule as a read", ctx do
      chain = chain(ctx.base, ["first", "second"], probing())
      chain_name = Integer.to_string(chain)
      set(ctx.modes, {"first", :chain_id}, :busy)
      flush_probes("first", chain_name)
      assert_receive {:chain_id, "first", ^chain_name}, 5_000
      set(ctx.modes, {"first", :chain_id}, :chain)
      Process.sleep(1_500)
      assert answered_by(chain) == "first"
    end

    test "answered 402 rests the provider for client reads too", ctx do
      chain = chain(ctx.base, ["first", "second"], probing())
      chain_name = Integer.to_string(chain)
      set(ctx.modes, {"first", :chain_id}, {:spent_402, :fixed})
      flush_probes("first", chain_name)
      assert_receive {:chain_id, "first", ^chain_name}, 5_000
      Process.sleep(200)

      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end

    test "that reads a used-up plan in a 200 reply rests the provider for an hour", ctx do
      chain = chain(ctx.base, ["first", "second"], probing())
      chain_name = Integer.to_string(chain)
      set(ctx.modes, {"first", :chain_id}, :spent_in_200)
      flush_probes("first", chain_name)
      assert_receive {:chain_id, "first", ^chain_name}, 5_000
      Process.sleep(200)

      assert rest_remaining_ms(chain, "first") > 3_500_000
      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end
  end

  describe "a provider whose breaker stops" do
    test "rests for a probe's refusal while stopped, until its stated wait runs out", ctx do
      {chain, probed_at} = probe_refused_while_stopped(ctx, "2")

      for _ <- 1..10, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []

      Process.sleep(max(probed_at + 1_500 - now_ms(), 0))
      assert answered_by(chain) == "second"
      Process.sleep(max(probed_at + 2_400 - now_ms(), 0))
      assert answered_by(chain) == "first"
    end

    test "ends a probe's rest from while stopped when it answers a read sent after", ctx do
      {chain, _probed_at} = probe_refused_while_stopped(ctx, "5")
      assert answered_by(chain) == "second"

      set(ctx.modes, "second", :busy)
      assert answered_by(chain) == "first"
      set(ctx.modes, "second", :ok)
      Process.sleep(400)
      assert answered_by(chain) == "first"
    end

    test "keeps doubling and first rests after a probe's rest from while stopped", ctx do
      {chain, probed_at} = probe_refused_while_stopped(ctx, "2")
      set(ctx.modes, "first", :busy)
      asks = asks_while_reading(chain, 4_000)
      gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)

      assert [first_ask | _] = asks
      assert first_ask >= probed_at + 1_900, "asked #{first_ask - probed_at} ms after the probe"
      assert length(gaps) == 2, "gaps #{inspect(gaps)}"

      for {gap, rest} <- Enum.zip(gaps, [500, 1_000]),
          do: assert(gap >= rest - 20 and gap < rest + 300, "gaps #{inspect(gaps)}")

      set(ctx.modes, "first", :ok)
      assert eventually_answered_by(chain, "first", 3_000)
      set(ctx.modes, "first", :busy)
      assert answered_by(chain) == "second"
      set(ctx.modes, "first", :ok)
      Process.sleep(100)
      assert answered_by(chain) == "second"
      Process.sleep(300)
      assert answered_by(chain) == "first"
    end
  end

  describe "an only provider whose plan is topped up" do
    # The hour has no shorter setting. An app read reaches an only provider even while it rests,
    # and its answer ends the rest; the probe then returns after its own 30 s rate-limit backoff.
    test "comes back for reads, head checks and probes without a restart", ctx do
      chain =
        chain(ctx.base, ["first"], %{
          monitoring: %{probe_interval_ms: 1_000, chain_identity_interval_ms: 1_000}
        })

      chain_name = Integer.to_string(chain)

      for key <- ["first", {"first", :head}, {"first", :chain_id}],
          do: set(ctx.modes, key, {:spent_402, :same})

      flush_heads("first", chain_name)
      flush_probes("first", chain_name)
      assert_receive {:chain_id, "first", ^chain_name}, 5_000
      assert %{"error" => %{}} = answered_by(chain)

      set(ctx.modes, "first", :ok)
      set(ctx.modes, {"first", :head}, :head)
      set(ctx.modes, {"first", :chain_id}, :chain)
      flush_heads("first", chain_name)
      refute_receive {:head, "first", ^chain_name}, 2_000

      assert answered_by(chain) == "first"
      assert_receive {:head, "first", ^chain_name}, 5_000
      assert_receive {:chain_id, "first", ^chain_name}, 35_000
      Process.sleep(200)
      assert answered_by(chain) == "first"
    end
  end

  describe "a used-up month" do
    test "is asked once, not again, and an answer as a last resort brings it back", ctx do
      for mode <- [:spent, :spent_in_200, :spent_at_503] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", mode)
        set(ctx.modes, "second", :ok)

        for _ <- 1..30 do
          Process.sleep(50)
          assert answered_by(chain) == "second"
        end

        assert [_] = drain(chain, "first")
        assert rest_remaining_ms(chain, "first") > 3_500_000, inspect(mode)

        set(ctx.modes, "first", :ok)
        set(ctx.modes, "second", :busy)
        assert answered_by(chain) == "first"
        set(ctx.modes, "second", :ok)
        Process.sleep(300)
        assert answered_by(chain) == "first"
      end
    end

    test "seen by a head check rests the provider for client reads too", ctx do
      chain = chain(ctx.base, ["first", "second"])
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      assert answered_by(chain) == "first"
      assert [_] = drain(chain, "first")

      set(ctx.modes, {"first", :head}, :spent)
      flush_heads("first", chain_name)
      assert_receive {:head, "first", ^chain_name}, 15_000
      Process.sleep(200)

      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end
  end

  describe "a generic used-up 402 body" do
    test "rests the provider whatever id it carries", ctx do
      for id <- [:fixed, :null, :same] do
        chain = chain(ctx.base, ["first", "second"])
        set(ctx.modes, "first", {:spent_402, id})

        for _ <- 1..20, do: assert(answered_by(chain) == "second")
        assert [_] = drain(chain, "first")
      end
    end

    test "seen by a head check rests the provider for client reads too", ctx do
      chain = chain(ctx.base, ["first", "second"])
      chain_name = Integer.to_string(chain)
      assert_receive {:head, "first", ^chain_name}, 15_000
      assert answered_by(chain) == "first"
      assert [_] = drain(chain, "first")

      set(ctx.modes, {"first", :head}, {:spent_402, :fixed})
      flush_heads("first", chain_name)
      assert_receive {:head, "first", ^chain_name}, 15_000
      Process.sleep(200)

      for _ <- 1..5, do: assert(answered_by(chain) == "second")
      assert drain(chain, "first") == []
    end

    test "from the only provider is asked on every read and returned as an error", ctx do
      chain = chain(ctx.base, ["first"])
      set(ctx.modes, "first", {:spent_402, :fixed})

      for _ <- 1..5, do: assert(%{"error" => %{}} = answered_by(chain))
      assert length(drain(chain, "first")) == 5
    end
  end

  describe "one plan on two chains" do
    test "each chain learns from its own one refusal", ctx do
      chain_a = chain(ctx.base, ["first", "second"])
      chain_b = chain(ctx.base, ["first", "second"])
      set(ctx.modes, "first", :spent)

      for _ <- 1..10 do
        assert answered_by(chain_a) == "second"
        assert answered_by(chain_b) == "second"
      end

      assert [_] = drain(chain_a, "first")
      assert [_] = drain(chain_b, "first")
    end
  end

  describe "when nobody refuses" do
    test "every read goes to the first provider once", ctx do
      chain = chain(ctx.base, ["first", "second"])
      for _ <- 1..20, do: assert(answered_by(chain) == "first")
      assert length(drain(chain, "first")) == 20
      assert drain(chain, "second") == []
    end
  end

  defp set(modes, name, mode), do: Agent.update(modes, &Map.put(&1, name, mode))

  defp asks_while_reading(chain, duration_ms) do
    stop = System.monotonic_time(:millisecond) + duration_ms

    Stream.repeatedly(fn ->
      answered_by(chain)
      Process.sleep(40)
    end)
    |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < stop end)
    |> Stream.run()

    drain(chain, "first")
  end

  defp assert_stated_wait_doubles(ctx, mode) do
    chain = chain(ctx.base, ["first", "second"])
    set(ctx.modes, "first", mode)
    asks = asks_while_reading(chain, 11_000)
    gaps = asks |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> b - a end)
    assert length(gaps) == 5, "gaps #{inspect(gaps)}"

    for {gap, rest} <- Enum.zip(gaps, [1_000, 1_000, 1_000, 2_000, 4_000]),
        do: assert(gap >= rest - 20 and gap < rest + 600, "gaps #{inspect(gaps)}")

    set(ctx.modes, "first", :ok)
    assert eventually_answered_by(chain, "first", 9_000)

    set(ctx.modes, "first", mode)
    assert answered_by(chain) == "second"
    set(ctx.modes, "first", :ok)
    Process.sleep(1_200)
    assert answered_by(chain) == "first"
  end

  defp shares(chain, reads) do
    counts = Enum.frequencies(for _ <- 1..reads, do: answered_by(chain, "balanced-fast"))
    Map.new(["first", "second", "third"], &{&1, Map.get(counts, &1, 0) / reads})
  end

  defp refuse_once(chain) do
    drain(chain, "first")

    Enum.find_value(1..50, fn _ ->
      answered_by(chain, "balanced-fast")

      receive do
        {:called, "first", _chain, at} -> at
      after
        0 -> nil
      end
    end) || flunk("the first provider was never asked")
  after
    drain(chain, "first")
  end

  defp eventually_answered_by(chain, name, within_ms) do
    stop = System.monotonic_time(:millisecond) + within_ms

    Enum.reduce_while(Stream.repeatedly(fn -> :tick end), false, fn _, _ ->
      cond do
        answered_by(chain) == name -> {:halt, true}
        System.monotonic_time(:millisecond) > stop -> {:halt, false}
        true -> Process.sleep(40) && {:cont, false}
      end
    end)
  end

  defp drain(chain, name), do: drain(Integer.to_string(chain), name, [])

  defp drain(chain, name, acc) do
    receive do
      {:called, ^name, ^chain, at} -> drain(chain, name, [at | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp zero_header_rest_ms(ctx, key, settings, status, mode) do
    chain = chain(ctx.base, ["first", "second"], settings)
    chain_name = Integer.to_string(chain)
    set(ctx.modes, key, {:zero_header, status, mode})

    case key do
      "first" ->
        assert answered_by(chain) == "second"

      {name, :head} ->
        flush_heads(name, chain_name)
        assert_receive {:head, ^name, ^chain_name}, 15_000

      {name, :chain_id} ->
        flush_probes(name, chain_name)
        assert_receive {:chain_id, ^name, ^chain_name}, 5_000
    end

    Process.sleep(200)
    Agent.update(ctx.modes, &Map.delete(&1, key))
    rest_remaining_ms(chain, "first")
  end

  defp probing, do: %{monitoring: %{chain_identity_interval_ms: 1_000}}

  defp flush_probes(name, chain) do
    receive do
      {:chain_id, ^name, ^chain} -> flush_probes(name, chain)
    after
      0 -> :ok
    end
  end

  defp probe_refused_while_stopped(ctx, wait) do
    chain = chain(ctx.base, ["first", "second"], probing())
    chain_name = Integer.to_string(chain)
    assert eventually_answered_by(chain, "first", 5_000)
    drain(chain, "first")

    restart_breaker(chain, "first", fn ->
      set(ctx.modes, {"first", :chain_id}, {:header_wait, wait})
      flush_probes("first", chain_name)
      assert_receive {:chain_id, "first", ^chain_name}, 5_000
      probed_at = now_ms()
      set(ctx.modes, {"first", :chain_id}, :chain)
      Process.sleep(100)
      {chain, probed_at}
    end)
  end

  defp restart_breaker(chain, name, while_stopped) do
    instance_id = Providers.Catalog.lookup_instance_id("public", chain, name)
    supervisor = Lasso.Providers.InstanceSupervisor.via_name(instance_id)
    :ok = Supervisor.terminate_child(supervisor, {:circuit, :http})
    result = while_stopped.()
    {:ok, _pid} = Supervisor.restart_child(supervisor, {:circuit, :http})
    # A restarted breaker starts half-open; close it so reads see only the rest.
    breaker = CircuitBreaker.owner({instance_id, :http})
    CircuitBreaker.close(breaker)
    %{state: :closed} = CircuitBreaker.get_state(breaker)
    result
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # The rest left on a provider's HTTP transport, as the dashboard shows it.
  defp rest_remaining_ms(chain, name) do
    view = SystemView.current()

    view
    |> SystemView.entry(SystemView.resolve_slug(view, "public"))
    |> ProviderConnection.fetch_connections()
    |> Enum.find_value(fn
      %{chain: ^chain, id: ^name, rate_limit_remaining: %{http: ms}} when is_integer(ms) -> ms
      _other -> nil
    end) || flunk("the dashboard shows no rest for #{name}")
  end

  defp flush_heads(name, chain) do
    receive do
      {:head, ^name, ^chain} -> flush_heads(name, chain)
    after
      0 -> :ok
    end
  end

  defp logs(chain),
    do: call(chain, "priority", "eth_getLogs", [%{fromBlock: "0x1", toBlock: "0x2"}])

  defp send_raw(chain), do: call(chain, "priority", "eth_sendRawTransaction", ["0x02c0"])

  defp answered_by(chain, strategy \\ "priority") do
    params = ["0x0000000000000000000000000000000000000001", "latest"]

    case call(chain, strategy, "eth_getBalance", params) do
      %{"result" => "0x1"} -> "first"
      %{"result" => "0x2"} -> "second"
      %{"result" => "0x3"} -> "third"
      other -> other
    end
  end

  defp call(chain, strategy, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    request = %{jsonrpc: "2.0", id: 42, method: method, params: params}

    {:ok, response} =
      Finch.build(
        :post,
        "http://127.0.0.1:#{port}/rpc/#{strategy}/#{chain}",
        [{"content-type", "application/json"}],
        Jason.encode!(request)
      )
      |> Finch.request(Lasso.Finch)

    Jason.decode!(response.body)
  end
end
