defmodule Lasso.AllOpenRecoveryTest do
  @moduledoc """
  Circuit recovery seen from a client: providers fail, circuits open, providers recover.
  Every check goes through the HTTP endpoint and counts what reaches each upstream.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Test.CircuitBreakerHelper
  alias Lasso.Testing.ChainHelper

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      now = System.monotonic_time(:millisecond)
      Agent.update(opts[:hits], &[{name, body["method"], now} | &1])

      case Agent.get(opts[:modes], &Map.fetch!(&1, name)) do
        :ok ->
          answer(conn, body, opts)

        {:slow, ms} ->
          Process.sleep(ms)
          answer(conn, body, opts)

        :down ->
          send_resp(conn, 503, "unavailable")

        :hang ->
          Process.sleep(2_000)
          send_resp(conn, 503, "unavailable")

        {:rate_limited, seconds} ->
          conn
          |> put_resp_header("retry-after", Integer.to_string(seconds))
          |> send_resp(429, "slow down")
      end
    end

    defp answer(conn, body, opts) do
      result =
        case body["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_blockNumber" -> "0x3"
          _ -> opts[:name]
        end

      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
    end
  end

  setup ctx do
    if ctx[:cooldown_ms], do: CircuitBreakerHelper.put_cooldown(ctx.cooldown_ms)
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> %{"a" => :ok, "b" => :ok} end}, id: :modes)
    hits = start_supervised!({Agent, fn -> [] end}, id: :hits)
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: %{background_observations: false}
      })

    upstreams =
      for {name, priority} <- [{"a", 1}, {"b", 2}] do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, hits: hits]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        id = "recovery-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: "http://127.0.0.1:#{:ranch.get_port(ref)}",
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, id: id}
      end

    on_exit(fn ->
      Application.put_env(:lasso, :http_client, previous)

      for u <- upstreams do
        Providers.remove_provider(chain, u.id)
        Plug.Cowboy.shutdown(u.ref)
      end

      Lasso.ProfileChainSupervisor.stop_profile_chain("public", chain)
      ChainHelper.remove_chain("public", chain)
    end)

    %{chain: chain, modes: modes, hits: hits}
  end

  test "serves again within three seconds of recovery after every provider failed", ctx do
    assert %{"result" => "a"} = rpc(ctx.chain)
    set_modes(ctx, a: :down, b: :down)

    # Five server errors open each circuit; the client then sees the refusal.
    refusal =
      Enum.find_value(1..30, fn _ ->
        response = rpc(ctx.chain)
        refute Map.has_key?(response, "result")
        Process.sleep(50)
        if refused?(response), do: response
      end)

    assert %{"error" => %{"message" => message, "data" => %{"retry_after_ms" => wait}}} = refusal
    assert message =~ ~r/All circuits open, retry after [12]s$/
    assert wait > 0 and wait <= 1_050

    # While both stay down, each takes at most one trial per one-second cooldown.
    outage_ms = 3_000
    open_at = now()
    responses = drive(ctx.chain, outage_ms)
    refute Enum.any?(responses, &Map.has_key?(&1, "result"))

    for name <- ["a", "b"] do
      times = hit_times(ctx, name, open_at)
      assert length(times) <= div(outage_ms, 1_000) + 2

      for [earlier, later] <- Enum.chunk_every(times, 2, 1, :discard),
          do: assert(later - earlier >= 800)
    end

    set_modes(ctx, a: :ok, b: :ok)
    recovered_at = now()

    first_result =
      Enum.find_value(1..40, fn _ ->
        response = rpc(ctx.chain)
        Process.sleep(50)
        response["result"]
      end)

    assert first_result in ["a", "b"]
    assert now() - recovered_at < 3_000
    for _ <- 1..5, do: assert(%{"result" => _} = rpc(ctx.chain))
  end

  test "with every provider hanging, about one caller per cooldown waits on each", ctx do
    put_method_timeout("web3_clientVersion", 400)
    assert %{"result" => "a"} = rpc(ctx.chain)
    set_modes(ctx, a: :down, b: :down)

    assert Enum.find_value(1..30, fn _ ->
             response = rpc(ctx.chain)
             Process.sleep(50)
             refused?(response)
           end)

    set_modes(ctx, a: :hang, b: :hang)
    window_ms = 4_000

    tasks =
      for _ <- 1..div(window_ms, 50) do
        task = Task.async(fn -> timed_rpc(ctx.chain) end)
        Process.sleep(50)
        task
      end

    calls = Task.await_many(tasks, 5_000)

    refute Enum.any?(calls, fn {_ms, response} -> Map.has_key?(response, "result") end)

    # A half-open attempt that times out reopens its circuit, so each provider holds at most
    # one caller for its 240 ms attempt per one-second cooldown and every other caller is
    # answered at once. Leaving those timeouts neutral would hold a caller on each provider
    # for nearly the whole window, one after another.
    {waited, answered} = Enum.split_with(calls, fn {ms, _response} -> ms >= 150 end)
    assert length(waited) <= 2 * (div(window_ms, 1_000) + 1)
    assert Enum.all?(answered, fn {_ms, response} -> Map.has_key?(response, "error") end)
  end

  @tag cooldown_ms: 200
  test "a failed provider beside a healthy one costs callers nothing", ctx do
    set_modes(ctx, a: :down)
    started = now()

    responses = drive(ctx.chain, 3_000)
    assert Enum.all?(responses, &(&1["result"] == "b"))

    # Five failures open the circuit. While it is half-open the closed peer ranks first, so no
    # caller takes its trial; callers taking one trial per 200 ms cooldown would add a dozen.
    assert length(hit_times(ctx, "a", started)) <= 5 + 2
  end

  test "a rate-limited provider rests for its full Retry-After window, then serves again", ctx do
    set_modes(ctx, a: {:rate_limited, 2})
    started = now()
    assert %{"result" => "b"} = rpc(ctx.chain)
    set_modes(ctx, a: :ok)

    responses = drive(ctx.chain, 1_800 - (now() - started))
    assert Enum.all?(responses, &(&1["result"] == "b"))
    assert length(hit_times(ctx, "a", started)) == 1

    served_by_a =
      Enum.find_value(1..40, fn _ ->
        Process.sleep(100)
        rpc(ctx.chain)["result"] == "a" and now()
      end)

    assert served_by_a
    assert served_by_a - started >= 2_000
    assert served_by_a - started < 3_500
  end

  test "each short-budget half-open timeout costs one cooldown, then they stay neutral", ctx do
    put_method_timeout("web3_clientVersion", 150)
    id = "recovery-#{ctx.chain}-a"
    assert %{"result" => "a"} = rpc(ctx.chain, "net_version", id)
    watch_circuit(Catalog.lookup_instance_id("public", ctx.chain, id))
    set_modes(ctx, a: :down)

    assert Enum.find_value(1..15, fn _ ->
             rpc(ctx.chain, "net_version", id)

             receive do
               {:circuit, :open, %{reason: :failure_threshold_exceeded}} -> true
             after
               50 -> nil
             end
           end)

    # The provider recovers but answers in 400 ms: too slow for a 150 ms budget, in time for
    # a 1 s one. The short budget is a per-method timeout on a provider-pinned route, standing
    # in for the leftover budget a request has after trying closed peers; both end the attempt
    # at its deadline. Two short-budget callers in a row take the half-open trial, and each
    # timeout reopens the circuit for one more flat cooldown.
    set_modes(ctx, a: {:slow, 400})
    assert_receive {:circuit, :proactive_recovery, _}, 1_500

    for _ <- 1..2 do
      assert timeout?(rpc(ctx.chain, "web3_clientVersion", id))

      assert_receive {:circuit, :open,
                      %{
                        from_state: :half_open,
                        reason: :reopen_due_to_failure,
                        error_category: :timeout
                      }},
                     1_000

      reopened_at = now()
      assert_receive {:circuit, :proactive_recovery, _}, 1_500
      assert now() - reopened_at <= 1_300
    end

    # The next success from any caller closes the circuit.
    assert %{"result" => "a"} = rpc(ctx.chain, "net_version", id)
    assert_receive {:circuit, :close, %{from_state: :half_open, reason: :recovered}}, 1_000

    # On a closed circuit the same short-budget timeouts reach the provider and stay neutral.
    drain_circuit_events()
    closed_at = now()
    for _ <- 1..3, do: assert(timeout?(rpc(ctx.chain, "web3_clientVersion", id)))
    assert length(hit_times(ctx, "a", closed_at, "web3_clientVersion")) == 3
    refute_receive {:circuit, _event, _metadata}, 500
    assert %{"result" => "a"} = rpc(ctx.chain, "net_version", id)
  end

  defp watch_circuit(instance_id) do
    handler = {__MODULE__, make_ref()}
    events = [:open, :close, :half_open, :proactive_recovery, :failure]

    :ok =
      :telemetry.attach_many(
        handler,
        Enum.map(events, &[:lasso, :circuit_breaker, &1]),
        fn [:lasso, :circuit_breaker, event], _measurements, metadata, pid ->
          if metadata.instance_id == instance_id and metadata.transport == :http,
            do: send(pid, {:circuit, event, metadata})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp drain_circuit_events do
    receive do
      {:circuit, _event, _metadata} -> drain_circuit_events()
    after
      0 -> :ok
    end
  end

  defp timeout?(response), do: match?(%{"error" => %{"code" => -32_007}}, response)

  defp refused?(%{"error" => %{"message" => message}}),
    do: String.contains?(message, "All circuits open")

  defp refused?(_response), do: false

  defp drive(chain, duration_ms) do
    deadline = now() + duration_ms

    Stream.repeatedly(fn ->
      response = rpc(chain)
      Process.sleep(100)
      response
    end)
    |> Enum.take_while(fn _ -> now() < deadline end)
  end

  defp set_modes(ctx, modes) do
    modes = Map.new(modes, fn {name, mode} -> {Atom.to_string(name), mode} end)
    Agent.update(ctx.modes, &Map.merge(&1, modes))
  end

  defp hit_times(ctx, name, since, method \\ nil) do
    ctx.hits
    |> Agent.get(& &1)
    |> Enum.filter(fn {hit, sent, at} ->
      hit == name and at >= since and method in [nil, sent]
    end)
    |> Enum.map(&elem(&1, 2))
    |> Enum.sort()
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp timed_rpc(chain) do
    started = now()
    response = rpc(chain)
    {now() - started, response}
  end

  defp put_method_timeout(method, timeout_ms) do
    previous = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :method_timeouts, Map.put(previous || %{}, method, timeout_ms))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:lasso, :method_timeouts, previous),
        else: Application.delete_env(:lasso, :method_timeouts)
    end)
  end

  defp rpc(chain, method \\ "web3_clientVersion", provider \\ nil) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    route = if provider, do: "provider/#{provider}", else: "priority"
    url = "http://127.0.0.1:#{port}/rpc/profile/public/#{route}/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end
end
