defmodule Lasso.PrometheusFrozenHeadTest do
  use ExUnit.Case, async: false

  alias Lasso.BlockSync.Registry
  alias Lasso.Config.Backend.File, as: FileBackend
  alias Lasso.Config.ConfigStore

  @moduletag :integration
  @moduletag timeout: 180_000

  @block_time_ms 2_000
  @freeze_s 60
  @rule_threshold 2
  @rule_for_s 10

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      request = Jason.decode!(body)

      result =
        case request["method"] do
          "eth_chainId" -> hex(opts[:chain_id])
          "eth_blockNumber" -> hex(Agent.get(opts[:chain], &height(&1, opts[:provider])))
          _other -> opts[:provider]
        end

      send_resp(
        conn,
        200,
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
      )
    end

    def height(%{frozen: frozen}, "frozen") when is_integer(frozen), do: frozen
    def height(chain, _provider), do: head(chain)

    def head(%{started_at: started_at, block_time_ms: block_time_ms}),
      do: 1_000 + div(System.monotonic_time(:millisecond) - started_at, block_time_ms)

    defp hex(value), do: "0x" <> Integer.to_string(value, 16)
  end

  test "a provider whose head freezes shows a growing lag that a documented rule alerts on" do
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
             block_time_ms: @block_time_ms,
             frozen: nil
           }
         end}
      )

    endpoints =
      Map.new(["steady", "frozen"], fn provider ->
        ref = {:frozen_head, provider, chain_id}

        {:ok, _} =
          Plug.Cowboy.http(Upstream, [chain_id: chain_id, chain: chain, provider: provider],
            ref: ref,
            port: 0
          )

        {provider, {ref, :ranch.get_port(ref)}}
      end)

    %{backend_module: original_backend_module, backend_state: original_backend_state} =
      :sys.get_state(ConfigStore)

    original_client = Application.get_env(:lasso, :http_client)

    on_exit(fn ->
      :sys.replace_state(ConfigStore, fn state ->
        %{state | backend_module: original_backend_module, backend_state: original_backend_state}
      end)

      ConfigStore.reload()
      Registry.clear_chain(chain_id)
      Application.put_env(:lasso, :http_client, original_client)
      Enum.each(endpoints, fn {_provider, {ref, _port}} -> Plug.Cowboy.shutdown(ref) end)
      File.rm_rf!(root)
    end)

    {:ok, backend_state} =
      FileBackend.init(profiles_dir: root, legacy_config_path: root <> "/absent")

    :sys.replace_state(ConfigStore, fn state ->
      %{state | backend_module: FileBackend, backend_state: backend_state}
    end)

    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    write_profile(root, slug, chain_id, endpoints)
    assert :ok = ConfigStore.reload()

    Lasso.Test.Eventually.assert_eventually(
      fn -> Enum.all?(["steady", "frozen"], &is_integer(lag(scrape(), slug, chain_id, &1))) end,
      timeout: 30_000
    )

    Agent.update(chain, &%{&1 | frozen: Upstream.head(&1)})
    during = sample(slug, chain_id, @freeze_s)
    Agent.update(chain, &%{&1 | frozen: nil})
    after_thaw = sample(slug, chain_id, 30)
    frozen = for {second, lag, _steady} <- during, do: {second, lag}
    thawed = for {second, lag, _steady} <- after_thaw, do: {second, lag}

    trace =
      "frozen provider lag per second since the freeze: #{inspect(frozen, limit: :infinity)}"

    fired_at = fired_at(frozen)

    # Rounds run every 5 s on a 2 s chain, so the lag passes the threshold within two rounds and
    # the rule fires 10 s later. A round that misses an answer keeps the last lag, which can delay
    # the crossing by one round.
    assert is_integer(fired_at) and fired_at <= 26,
           "`max by (profile, chain, provider) (lasso_provider_head_lag_blocks) > 2` " <>
             "for 10s fired at #{inspect(fired_at)}; #{trace}"

    held = Enum.drop_while(frozen, fn {second, _lag} -> second < fired_at end)

    assert Enum.all?(held, fn {_second, lag} -> is_integer(lag) and lag > @rule_threshold end),
           "the lag left the rule's range before the provider caught up; #{trace}"

    {_last_second, last_lag} = List.last(frozen)

    assert last_lag >= div(@freeze_s * 1_000, @block_time_ms) - 5,
           "the lag did not grow with the freeze; #{trace}"

    assert Enum.any?(thawed, &match?({_second, 0}, &1)),
           "the lag did not clear after the provider caught up: #{inspect(thawed, limit: :infinity)}"

    assert Enum.all?(during ++ after_thaw, &match?({_second, _lag, 0}, &1)),
           "the provider that sets the mark left 0: #{inspect(during ++ after_thaw, limit: :infinity)}"
  end

  # One `/metrics` scrape per second, as `{seconds_since_start, frozen_lag, steady_lag}`, where a
  # missing sample is nil.
  defp sample(slug, chain_id, seconds) do
    for second <- 1..seconds do
      Process.sleep(1_000)
      body = scrape()
      {second, lag(body, slug, chain_id, "frozen"), lag(body, slug, chain_id, "steady")}
    end
  end

  # The first second at which every scrape of the last `@rule_for_s` seconds held a sample above
  # the threshold, as Prometheus evaluates `for:` with a missing sample resetting the timer.
  defp fired_at(samples) do
    samples
    |> Enum.chunk_every(@rule_for_s + 1, 1, :discard)
    |> Enum.find_value(fn window ->
      if Enum.all?(window, fn {_second, lag} -> is_integer(lag) and lag > @rule_threshold end),
        do: window |> List.last() |> elem(0)
    end)
  end

  # `max by (profile, chain, provider)` over the provider's transports.
  defp lag(body, slug, chain_id, provider) do
    prefix =
      ~s(lasso_provider_head_lag_blocks{profile="#{slug}",chain="#{chain_id}",provider="#{provider}",)

    body
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      if String.starts_with?(line, prefix),
        do: [line |> String.split(" ") |> List.last() |> String.to_integer()],
        else: []
    end)
    |> Enum.max(fn -> nil end)
  end

  defp scrape do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    port = LassoWeb.Endpoint.config(:http)[:port]

    assert {:ok, {{_, 200, _}, _, body}} =
             :httpc.request(:get, {~c"http://127.0.0.1:#{port}/metrics", []}, [], [])

    to_string(body)
  end

  defp write_profile(root, slug, chain_id, endpoints) do
    providers =
      ["steady", "frozen"]
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {provider, priority} ->
        {_ref, port} = endpoints[provider]

        "      - id: #{provider}\n        priority: #{priority}\n        url: http://127.0.0.1:#{port}"
      end)

    File.write!(Path.join(root, "#{slug}.yml"), """
    ---
    name: Frozen Head
    slug: #{slug}
    ---
    chains:
      test:
        chain_id: #{chain_id}
        block_time_ms: #{@block_time_ms}
        providers:
    #{providers}
    """)
  end
end
