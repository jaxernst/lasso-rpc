defmodule Lasso.PrometheusFrozenHeadTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Registry
  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore

  @moduletag :integration
  @moduletag timeout: 300_000

  @providers ["steady", "faulty"]
  @rule_threshold 2
  @rule_for_s 10

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)
      chain = Agent.get(opts[:chain], & &1)

      if chain.modes[opts[:provider]] == :hang, do: Process.sleep(:infinity)

      result =
        case request["method"] do
          "eth_chainId" -> hex(opts[:chain_id])
          "eth_blockNumber" -> hex(round_height(opts[:chain], opts[:provider]))
          _other -> opts[:provider]
        end

      send_resp(
        conn,
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      )
    end

    # A round asks its upstreams moments apart, and a block between two answers is a real lag
    # of one. Asks within a second of the first get its head, so a healthy pair always agrees.
    defp round_height(agent, provider) do
      Agent.get_and_update(agent, fn chain ->
        now = System.monotonic_time(:millisecond)

        chain =
          if now - chain.round_at < 1_000,
            do: chain,
            else: %{chain | round_at: now, round_head: head(chain)}

        chain = put_in(chain.answered_at[provider], now)

        chain =
          if Enum.all?(chain.answered_at, fn {_provider, at} -> at >= chain.round_at end),
            do: %{chain | compared_at: chain.round_at},
            else: chain

        case chain.modes[provider] do
          {:frozen, height} -> {height, chain}
          _live_or_hung -> {chain.round_head, chain}
        end
      end)
    end

    def height(chain, provider) do
      case chain.modes[provider] do
        {:frozen, height} -> height
        _live_or_hung -> head(chain)
      end
    end

    def head(%{started_at: started_at, block_time_ms: block_time_ms}),
      do: 1_000 + div(System.monotonic_time(:millisecond) - started_at, block_time_ms)

    def hex(value), do: "0x" <> Integer.to_string(value, 16)
  end

  # Pushes a newHeads notification for each new block while the provider is live, and none
  # while it is frozen or hung.
  defmodule WSUpstream do
    alias Lasso.PrometheusFrozenHeadTest.Upstream

    def init(req, state), do: {:cowboy_websocket, req, state}

    def websocket_init(state) do
      {:ok, _timer} = :timer.send_interval(100, :tick)
      {:ok, Map.put(state, :pushed, nil)}
    end

    def websocket_handle({:text, raw}, state) do
      request = Jason.decode!(raw)
      chain = Agent.get(state.chain, & &1)

      result =
        case request["method"] do
          "eth_subscribe" -> "newHeads-#{state.provider}"
          "eth_unsubscribe" -> true
          "eth_chainId" -> Upstream.hex(state.chain_id)
          "eth_blockNumber" -> Upstream.hex(Upstream.height(chain, state.provider))
          _other -> nil
        end

      state =
        if request["method"] == "eth_subscribe", do: %{state | subscribed: true}, else: state

      response = Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      {:reply, {:text, response}, state}
    end

    def websocket_handle(_frame, state), do: {:ok, state}

    def websocket_info(:tick, %{subscribed: true} = state) do
      chain = Agent.get(state.chain, & &1)
      height = Upstream.height(chain, state.provider)

      if chain.modes[state.provider] == :live and height != state.pushed,
        do: {:reply, {:text, head(state, height)}, %{state | pushed: height}},
        else: {:ok, state}
    end

    def websocket_info(_message, state), do: {:ok, state}

    defp head(state, height) do
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "eth_subscription",
        "params" => %{
          "subscription" => "newHeads-#{state.provider}",
          "result" => %{
            "number" => Upstream.hex(height),
            "hash" => block_hash(height),
            "parentHash" => block_hash(height - 1),
            "timestamp" => Upstream.hex(System.system_time(:second))
          }
        }
      })
    end

    defp block_hash(height),
      do: "0x" <> String.pad_leading(Integer.to_string(height, 16), 64, "0")
  end

  test "at 2 s blocks a healthy pair stays quiet and a frozen provider fires the lag rule" do
    route = start_route(2_000)
    quiet = sample(route, 60)
    set_mode(route, "faulty", :freeze)
    frozen = sample(route, 60)
    set_mode(route, "faulty", :live)
    thawed = sample(route, 20)

    assert_quiet(quiet)
    assert_freeze_fires(frozen, crossed_by_s: 20, min_last_lag: 25)
    assert_steady(quiet ++ frozen ++ thawed)

    assert Enum.any?(thawed, &match?({_at, %{"faulty" => {0, 1}}}, &1)),
           "the lag did not clear after the provider caught up: #{show(thawed)}"
  end

  # After the freeze the provider hangs. Its lag lasts one freshness window from the last round
  # both upstreams answered, and head_observed one window from its own last answer, so a round
  # that only it answered opens a gap as long as the time between the two.
  test "at 0.25 s blocks a healthy pair stays quiet and the alert pair covers a freeze then a hang" do
    route = start_route(250)
    quiet = sample(route, 60)
    set_mode(route, "faulty", :freeze)
    frozen_at = now_ms()
    frozen = sample(route, 30, frozen_at)
    set_mode(route, "faulty", :hang)
    hung_at = (now_ms() - frozen_at) / 1_000
    hung = sample(route, 45, frozen_at)
    trace = frozen ++ hung

    assert_quiet(quiet)
    assert_freeze_fires(frozen, crossed_by_s: 20, min_last_lag: 80)
    assert_steady(quiet ++ frozen)

    # Both windows are 30 s. An answer in flight at the hang and a scrape step can end one a few
    # seconds late, and 40 s still catches a doubled window. A lag last measured two 5 s rounds
    # before the hang ends about 19 s after it, and 15 s still catches samples that disappear at
    # the first timeout.
    for {change, changed?} <- [
          {"the lag sample disappeared", fn {lag, _observed} -> is_nil(lag) end},
          {"head_observed dropped", &observed_rule?/1}
        ] do
      after_s =
        Enum.find_value(hung, fn {at, values} ->
          if changed?.(values["faulty"]), do: at - hung_at
        end)

      assert is_number(after_s) and after_s >= 15 and after_s <= 40,
             "#{change} #{inspect(after_s)} s after the hang: #{show(trace)}"
    end

    covered =
      Enum.map(trace, fn {_at, values} ->
        lag_rule?(values["faulty"]) or observed_rule?(values["faulty"])
      end)

    alerted =
      Enum.zip_with(
        firing(trace, "faulty", &lag_rule?/1),
        firing(trace, "faulty", &observed_rule?/1),
        &(&1 or &2)
      )

    assert List.last(covered) and List.last(alerted),
           "the pair did not end firing: #{show(trace)}"

    %{answered_at: answered_at, compared_at: compared_at} = Agent.get(route.chain, & &1)

    # The upstreams group answers by time, not by the product's rounds, so they can miss a
    # comparison it made. The cap of two 5 s rounds keeps that from excusing a longer gap.
    uncompared_s = min((answered_at["faulty"] - compared_at) / 1_000, 10)

    # Each edge of the gap can fall up to one scrape step late.
    expression_gap = uncovered_s(trace, covered)
    alert_gap = uncovered_s(trace, alerted)

    assert expression_gap <= uncompared_s + 2,
           "#{expression_gap} s with neither rule true, #{uncompared_s} s of answers no round " <>
             "compared: #{show(trace)}"

    # The lag rule resolves when its sample disappears and head_observed then waits out its own
    # `for: 10s`; the margin covers the scrape step.
    assert alert_gap <= uncompared_s + @rule_for_s + 3,
           "#{alert_gap} s with neither alert firing: #{show(trace)}"
  end

  # newHeads feeds both workers, so each polls HTTP only at the backup interval, 15 s here, and
  # rounds tick at that interval. The frozen provider's WebSocket sample lasts until the route's
  # WebSocket freshness, `new_heads_timeout_ms` (42 s), passes after its last head, while its HTTP
  # polls keep the HTTP sample.
  test "with newHeads feeding both upstreams a frozen provider fires the lag rule per transport" do
    route = start_route(2_000, ws: true)
    set_mode(route, "faulty", :freeze)
    frozen = sample(route, 60)

    assert_freeze_fires(frozen, crossed_by_s: 45, min_last_lag: 15)
    assert_steady(frozen)

    assert Enum.all?(
             frozen,
             &match?({_at, %{{"steady", :http} => 0, {"steady", :ws} => 0}}, &1)
           ),
           "the live provider lost a transport's sample: #{show(frozen)}"

    ws_gone_at =
      Enum.find_value(frozen, fn {at, values} ->
        if is_nil(values[{"faulty", :ws}]), do: at
      end)

    assert is_number(ws_gone_at) and ws_gone_at >= 36 and ws_gone_at <= 48,
           "the frozen WebSocket sample outlived its observation: #{show(frozen)}"

    after_ws = Enum.drop_while(frozen, fn {at, _values} -> at < ws_gone_at end)

    assert Enum.all?(after_ws, fn {_at, values} ->
             is_nil(values[{"faulty", :ws}]) and is_integer(values[{"faulty", :http}])
           end),
           "a transport reported without its own fresh observation: #{show(frozen)}"
  end

  # A hung upstream answers nothing, so no round measures either upstream of the pair. The live
  # peer keeps its fresh observation and loses only its lag sample.
  test "an upstream that hangs while in sync drops head_observed and its peer does not" do
    route = start_route(2_000)
    set_mode(route, "faulty", :hang)
    hung = sample(route, 45)

    dropped_at =
      Enum.find_value(hung, fn {at, %{"faulty" => {_lag, observed}}} ->
        if observed == 0, do: at
      end)

    # The observation's freshness window is 30 s by default.
    assert is_number(dropped_at) and dropped_at <= 35,
           "head_observed did not drop: #{show(hung)}"

    assert Enum.all?(hung, &match?({_at, %{"steady" => {_lag, 1}}}, &1)),
           "the live peer lost head_observed: #{show(hung)}"

    refute Enum.any?(firing(hung, "steady", &lag_rule?/1)),
           "the lag rule fired on the live peer: #{show(hung)}"
  end

  defp assert_quiet(quiet) do
    for provider <- @providers do
      refute Enum.any?(firing(quiet, provider, &lag_rule?/1)),
             "the lag rule fired on healthy #{provider}: #{show(quiet)}"

      refute Enum.any?(firing(quiet, provider, &observed_rule?/1)),
             "the head_observed rule fired on healthy #{provider}: #{show(quiet)}"
    end
  end

  # A round that misses an answer keeps the last lag, so `crossed_by_s` allows the crossing round
  # and two missed rounds after it. Once above the threshold, the lag must stay there, so the rule
  # fires exactly `for: 10s` later.
  defp assert_freeze_fires(frozen, crossed_by_s: crossed_by_s, min_last_lag: min_last_lag) do
    crossed = Enum.find_index(frozen, fn {_at, values} -> lag_rule?(values["faulty"]) end)
    assert is_integer(crossed), "the lag never passed #{@rule_threshold}: #{show(frozen)}"
    {crossed_at, _values} = Enum.at(frozen, crossed)

    assert crossed_at <= crossed_by_s,
           "the lag passed #{@rule_threshold} at #{crossed_at} s: #{show(frozen)}"

    assert frozen |> Enum.drop(crossed) |> Enum.all?(fn {_at, v} -> lag_rule?(v["faulty"]) end),
           "the lag left the rule's range before the provider caught up: #{show(frozen)}"

    fired = Enum.find_index(firing(frozen, "faulty", &lag_rule?/1), & &1)
    assert is_integer(fired), "the lag rule never fired: #{show(frozen)}"
    {fired_at, _values} = Enum.at(frozen, fired)
    assert fired_at - crossed_at <= @rule_for_s + 2, "the lag rule fired at #{fired_at} s"

    {_at, %{"faulty" => {last_lag, _observed}}} = List.last(frozen)
    assert last_lag >= min_last_lag, "the lag did not grow with the freeze: #{show(frozen)}"
  end

  # The steady provider sets the mark, so it reads 0 throughout.
  defp assert_steady(samples) do
    assert Enum.all?(samples, &match?({_at, %{"steady" => {0, 1}}}, &1)),
           "the provider that sets the mark left 0: #{show(samples)}"
  end

  # `max by (profile, chain, provider) (lasso_provider_head_lag_blocks) > 2`
  defp lag_rule?({lag, _observed}), do: is_integer(lag) and lag > @rule_threshold

  # `lasso_provider_head_observed == 0`
  defp observed_rule?({_lag, observed}), do: observed == 0

  # Whether a rule with `for: 10s` fires at each scrape: its expression has held at every scrape
  # for the last 10 s, as Prometheus evaluates `for:` with a false or missing sample resetting it.
  defp firing(samples, provider, rule) do
    {alerts, _since} =
      Enum.map_reduce(samples, nil, fn {at, values}, since ->
        since = if rule.(values[provider]), do: since || at
        {is_number(since) and at - since >= @rule_for_s, since}
      end)

    alerts
  end

  # Seconds after the first true scrape until the next scrape, summed over false scrapes.
  defp uncovered_s(samples, held) do
    samples
    |> Enum.zip(held)
    |> Enum.drop_while(fn {_sample, held?} -> not held? end)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(0.0, fn [{{at, _}, held?}, {{next_at, _}, _}], gap ->
      if held?, do: gap, else: gap + (next_at - at)
    end)
    |> Float.round(1)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp show(samples), do: inspect(samples, limit: :infinity)

  defp set_mode(route, provider, :freeze),
    do: Agent.update(route.chain, &put_in(&1.modes[provider], {:frozen, Upstream.head(&1)}))

  defp set_mode(route, provider, mode),
    do: Agent.update(route.chain, &put_in(&1.modes[provider], mode))

  # One `/metrics` scrape per second, as `{seconds_since_origin, values}`. `values[provider]` is
  # `{max_lag | nil, head_observed}` and `values[{provider, transport}]` is that transport's lag.
  defp sample(route, count, origin_ms \\ now_ms()) do
    for _scrape <- 1..count do
      Process.sleep(1_000)
      at = (now_ms() - origin_ms) / 1_000
      body = scrape()

      values =
        for provider <- @providers, reduce: %{} do
          values ->
            lags = Map.new([:http, :ws], &{&1, lag(body, route, provider, &1)})

            values
            |> Map.put(provider, {max_lag(lags), observed(body, route, provider)})
            |> Map.put({provider, :http}, lags.http)
            |> Map.put({provider, :ws}, lags.ws)
        end

      {at, values}
    end
  end

  # `max by (profile, chain, provider)` over the provider's transports.
  defp max_lag(lags) do
    case for({_transport, lag} <- lags, is_integer(lag), do: lag) do
      [] -> nil
      present -> Enum.max(present)
    end
  end

  defp lag(body, route, provider, transport) do
    series =
      ~s(lasso_provider_head_lag_blocks{profile="#{route.slug}",chain="#{route.chain_id}",provider="#{provider}",transport="#{transport}"} )

    body
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, series),
        do: line |> String.split(" ") |> List.last() |> String.to_integer()
    end)
  end

  defp observed(body, route, provider) do
    series =
      ~s(lasso_provider_head_observed{profile="#{route.slug}",chain="#{route.chain_id}",provider="#{provider}"} )

    body
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, series),
        do: line |> String.split(" ") |> List.last() |> String.to_integer()
    end)
  end

  defp scrape do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    port = LassoWeb.Endpoint.config(:http)[:port]

    assert {:ok, {{_, 200, _}, _, body}} =
             :httpc.request(:get, {~c"http://127.0.0.1:#{port}/metrics", []}, [], [])

    to_string(body)
  end

  # Two live upstreams on one chain under a file-backed profile, over HTTP and, with `ws: true`,
  # newHeads, returned once every transport's lag is exported.
  defp start_route(block_time_ms, opts \\ []) do
    chain_id = 710_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    slug = "frozen-head-#{chain_id}"
    root = Path.join(System.tmp_dir!(), slug)
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "public.yml"),
      "---\nname: Public\nslug: public\n---\nchains: {}\n"
    )

    chain =
      start_supervised!(
        {Agent,
         fn ->
           now = System.monotonic_time(:millisecond)

           %{
             started_at: now,
             round_at: now,
             round_head: 1_000,
             answered_at: Map.new(@providers, &{&1, now - 1}),
             compared_at: now,
             block_time_ms: block_time_ms,
             modes: Map.new(@providers, &{&1, :live})
           }
         end}
      )

    endpoints =
      Map.new(@providers, fn provider ->
        ref = {:frozen_head, provider, chain_id}

        {:ok, _} =
          Plug.Cowboy.http(Upstream, [chain_id: chain_id, chain: chain, provider: provider],
            ref: ref,
            port: 0,
            # Cowboy closes a connection idle for 5 s by default, just as the next round's poll
            # reuses it.
            protocol_options: [request_timeout: :infinity]
          )

        ws_port =
          if opts[:ws] do
            ws_ref = {:frozen_head_ws, provider, chain_id}
            state = %{chain: chain, chain_id: chain_id, provider: provider, subscribed: false}
            dispatch = :cowboy_router.compile([{:_, [{"/", WSUpstream, state}]}])
            {:ok, _} = :cowboy.start_clear(ws_ref, [{:port, 0}], %{env: %{dispatch: dispatch}})
            on_exit(fn -> :cowboy.stop_listener(ws_ref) end)
            :ranch.get_port(ws_ref)
          end

        {provider, {ref, :ranch.get_port(ref), ws_port}}
      end)

    %{backend_module: original_backend_module, backend_state: original_backend_state} =
      :sys.get_state(ConfigStore)

    original_client = Application.get_env(:lasso, :http_client)
    original_ws_client = Application.get_env(:lasso, :ws_client_module)

    on_exit(fn ->
      :sys.replace_state(ConfigStore, fn state ->
        %{state | backend_module: original_backend_module, backend_state: original_backend_state}
      end)

      ConfigStore.reload()
      Registry.clear_chain(chain_id)
      Application.put_env(:lasso, :http_client, original_client)
      Application.put_env(:lasso, :ws_client_module, original_ws_client)

      Enum.each(endpoints, fn {_provider, {ref, _port, _ws_port}} -> Plug.Cowboy.shutdown(ref) end)

      File.rm_rf!(root)
    end)

    {:ok, backend_state} =
      FileBackend.init(profiles_dir: root, legacy_config_path: root <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend_state}
    end)

    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    Application.put_env(:lasso, :ws_client_module, Lasso.RPC.Transport.WebSocket.Client)
    write_profile(root, slug, chain_id, block_time_ms, endpoints)
    assert :ok = ConfigStore.reload()
    route = %{slug: slug, chain_id: chain_id, chain: chain}

    transports = if opts[:ws], do: [:http, :ws], else: [:http]

    Lasso.Test.Eventually.assert_eventually(
      fn ->
        body = scrape()
        for(p <- @providers, t <- transports, do: lag(body, route, p, t)) |> Enum.all?(&(&1 == 0))
      end,
      timeout: 45_000
    )

    route
  end

  defp write_profile(root, slug, chain_id, block_time_ms, endpoints) do
    providers =
      @providers
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {provider, priority} ->
        {_ref, port, ws_port} = endpoints[provider]
        ws_url = if ws_port, do: "\n        ws_url: ws://127.0.0.1:#{ws_port}/", else: ""

        "      - id: #{provider}\n        priority: #{priority}\n        url: http://127.0.0.1:#{port}#{ws_url}"
      end)

    File.write!(Path.join(root, "#{slug}.yml"), """
    ---
    name: Frozen Head
    slug: #{slug}
    ---
    chains:
      test:
        chain_id: #{chain_id}
        block_time_ms: #{block_time_ms}
        providers:
    #{providers}
    """)
  end
end
