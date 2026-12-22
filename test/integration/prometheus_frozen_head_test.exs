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
          "eth_blockNumber" -> hex(height(chain, opts[:provider]))
          _other -> opts[:provider]
        end

      send_resp(
        conn,
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      )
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

    assert Enum.any?(thawed, &match?({_second, %{"faulty" => {0, 1}}}, &1)),
           "the lag did not clear after the provider caught up: #{show(thawed)}"
  end

  test "at 0.25 s blocks a healthy pair stays quiet and a frozen provider fires the lag rule" do
    route = start_route(250)
    quiet = sample(route, 60)
    set_mode(route, "faulty", :freeze)
    frozen = sample(route, 30)

    assert_quiet(quiet)
    assert_freeze_fires(frozen, crossed_by_s: 20, min_last_lag: 80)
    assert_steady(quiet ++ frozen)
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
             &match?({_second, %{{"steady", :http} => 0, {"steady", :ws} => 0}}, &1)
           ),
           "the live provider lost a transport's sample: #{show(frozen)}"

    ws_gone_at =
      Enum.find_value(frozen, fn {second, values} ->
        if is_nil(values[{"faulty", :ws}]), do: second
      end)

    assert is_integer(ws_gone_at) and ws_gone_at in 36..48,
           "the frozen WebSocket sample outlived its observation: #{show(frozen)}"

    after_ws = Enum.drop_while(frozen, fn {second, _values} -> second < ws_gone_at end)

    assert Enum.all?(after_ws, fn {_second, values} ->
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
      Enum.find_value(hung, fn {second, %{"faulty" => {_lag, observed}}} ->
        if observed == 0, do: second
      end)

    # The observation's freshness window is 30 s by default.
    assert is_integer(dropped_at) and dropped_at <= 35,
           "head_observed did not drop: #{show(hung)}"

    assert Enum.all?(hung, &match?({_second, %{"steady" => {_lag, 1}}}, &1)),
           "the live peer lost head_observed: #{show(hung)}"

    refute Enum.any?(firing(hung, "steady", &lag_rule?/1)),
           "the lag rule fired on the live peer: #{show(hung)}"
  end

  test "the lag rule and head_observed together cover a lagging upstream that then hangs" do
    route = start_route(2_000)
    set_mode(route, "faulty", :freeze)
    frozen = sample(route, 25)
    set_mode(route, "faulty", :hang)
    hung = sample(route, 45)
    trace = frozen ++ Enum.map(hung, fn {second, values} -> {second + 25, values} end)

    covered =
      Enum.map(trace, fn {_second, values} ->
        lag_rule?(values["faulty"]) or observed_rule?(values["faulty"])
      end)

    alerted =
      Enum.zip_with(
        firing(trace, "faulty", &lag_rule?/1),
        firing(trace, "faulty", &observed_rule?/1),
        &(&1 or &2)
      )

    expression_gap = covered |> Enum.drop_while(&(not &1)) |> Enum.count(&(not &1))
    alert_gap = alerted |> Enum.drop_while(&(not &1)) |> Enum.count(&(not &1))

    assert List.last(covered) and List.last(alerted),
           "the pair did not end firing: #{show(trace)}"

    assert expression_gap <= 2, "#{expression_gap} uncovered seconds: #{show(trace)}"

    # The lag rule resolves when its sample disappears and head_observed then waits out its own
    # `for: 10s`; the margin covers the scrape step.
    assert alert_gap <= 12, "#{alert_gap} seconds with neither alert firing: #{show(trace)}"
  end

  defp assert_quiet(quiet) do
    for provider <- @providers do
      refute Enum.any?(firing(quiet, provider, &lag_rule?/1)),
             "the lag rule fired on healthy #{provider}: #{show(quiet)}"
    end

    assert Enum.all?(quiet, fn {_second, values} ->
             Enum.all?(@providers, &match?({lag, 1} when lag <= @rule_threshold, values[&1]))
           end),
           "a healthy pair left the rule's quiet range: #{show(quiet)}"
  end

  # A round that misses an answer keeps the last lag, so `crossed_by_s` allows the crossing round
  # and two missed rounds after it. Once above the threshold, the lag must stay there, so the rule
  # fires exactly `for: 10s` later.
  defp assert_freeze_fires(frozen, crossed_by_s: crossed_by_s, min_last_lag: min_last_lag) do
    crossed_at = Enum.find_index(frozen, fn {_second, values} -> lag_rule?(values["faulty"]) end)

    assert is_integer(crossed_at) and crossed_at + 1 <= crossed_by_s,
           "the lag passed #{@rule_threshold} at #{inspect(crossed_at && crossed_at + 1)}: " <>
             show(frozen)

    assert frozen |> Enum.drop(crossed_at) |> Enum.all?(fn {_s, v} -> lag_rule?(v["faulty"]) end),
           "the lag left the rule's range before the provider caught up: #{show(frozen)}"

    assert Enum.find_index(firing(frozen, "faulty", &lag_rule?/1), & &1) ==
             crossed_at + @rule_for_s

    {_second, %{"faulty" => {last_lag, _observed}}} = List.last(frozen)
    assert last_lag >= min_last_lag, "the lag did not grow with the freeze: #{show(frozen)}"
  end

  # The steady provider sets the mark, so it reads 0 throughout.
  defp assert_steady(samples) do
    assert Enum.all?(samples, &match?({_second, %{"steady" => {0, 1}}}, &1)),
           "the provider that sets the mark left 0: #{show(samples)}"
  end

  # `max by (profile, chain, provider) (lasso_provider_head_lag_blocks) > 2`
  defp lag_rule?({lag, _observed}), do: is_integer(lag) and lag > @rule_threshold

  # `lasso_provider_head_observed == 0`
  defp observed_rule?({_lag, observed}), do: observed == 0

  # Whether a rule with `for: 10s` fires at each scrape: its expression held at this scrape and
  # the ten before it, as Prometheus evaluates `for:` with a false or missing sample resetting it.
  defp firing(samples, provider, rule) do
    held = Enum.map(samples, fn {_second, values} -> rule.(values[provider]) end)

    held
    |> Enum.with_index()
    |> Enum.map(fn {_held, index} ->
      index >= @rule_for_s and
        held |> Enum.slice(index - @rule_for_s, @rule_for_s + 1) |> Enum.all?()
    end)
  end

  defp show(samples), do: inspect(samples, limit: :infinity)

  defp set_mode(route, provider, :freeze),
    do: Agent.update(route.chain, &put_in(&1.modes[provider], {:frozen, Upstream.head(&1)}))

  defp set_mode(route, provider, mode),
    do: Agent.update(route.chain, &put_in(&1.modes[provider], mode))

  # One `/metrics` scrape per second, as `{second, values}`. `values[provider]` is
  # `{max_lag | nil, head_observed}` and `values[{provider, transport}]` is that transport's lag.
  defp sample(route, seconds) do
    for second <- 1..seconds do
      Process.sleep(1_000)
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

      {second, values}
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
           %{
             started_at: System.monotonic_time(:millisecond),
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
            port: 0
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
