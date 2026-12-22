defmodule Lasso.HungBesideHealthyMeasureTest do
  @moduledoc """
  Throwaway measurement through HTTP: provider a (priority 1) hangs for 90 s beside a healthy
  provider b, then recovers, under 50 `eth_call` requests a second with background head polls
  on. Each run prints one `MEASURE50` line: callers waiting over 1 s before and after a's
  circuit first opens, the worst wait, failures, a's transitions, which requests reached a
  while it hung, and how far the client fell behind its send schedule.
  """

  use ExUnit.Case, async: false

  alias Lasso.Providers
  alias Lasso.Testing.ChainHelper

  @moduletag timeout: 900_000

  @call_params [%{"to" => "0x0000000000000000000000000000000000000001", "data" => "0x"}, "latest"]
  @spacing_ms 20
  @warmup_ms 10_000
  @hang_ms 90_000
  @after_ms 30_000

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)
      name = opts[:name]
      arrived = System.monotonic_time(:millisecond)

      {conn, outcome} =
        case Agent.get(opts[:modes], &Map.fetch!(&1, name)) do
          :hang ->
            Process.sleep(30_000)
            {send_resp(conn, 503, "unavailable"), :hang}

          :ok ->
            {answer(conn, body, opts), :ok}
        end

      if name == "a",
        do:
          :ets.insert(
            opts[:log],
            {System.unique_integer([:monotonic]), arrived, body["method"], outcome}
          )

      conn
    end

    defp answer(conn, body, opts) do
      result =
        case body["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_blockNumber" -> "0x100"
          "eth_call" -> "0x" <> opts[:name] <> opts[:name]
          _ -> opts[:name]
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
    end
  end

  def handle_breaker_event([:lasso, :circuit_breaker, event], _measurements, metadata, config) do
    if metadata[:instance_id] == config.instance and metadata[:transport] in [:http, nil] do
      :ets.insert(
        config.table,
        {System.unique_integer([:monotonic]), System.monotonic_time(:millisecond),
         if(event == :proactive_recovery, do: :half_open, else: event)}
      )
    end
  end

  for route <- [:default, :priority], run <- 1..3 do
    @tag route: route, run: run
    test "one hung beside a healthy one, 50 rps, #{route} route, run #{run}", ctx do
      env = start_env()
      started = now()
      attach_breaker_events(env, started)

      Task.start(fn ->
        Process.sleep(@warmup_ms)
        Agent.update(env.modes, &Map.put(&1, "a", :hang))
        Process.sleep(@hang_ms)
        Agent.update(env.modes, &Map.put(&1, "a", :ok))
      end)

      count = div(@warmup_ms + @hang_ms + @after_ms, @spacing_ms)

      tasks =
        for n <- 0..(count - 1) do
          scheduled = n * @spacing_ms
          sleep_until(started + scheduled)

          Task.async(fn ->
            sent = now() - started
            response = rpc(env.chain, ctx.route, "eth_call", @call_params)
            {scheduled, sent, now() - started - sent, classify(response)}
          end)
        end

      report(ctx, env, started, Task.await_many(tasks, 60_000))
    end
  end

  defp start_env do
    previous_client = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> %{"a" => :ok, "b" => :ok} end}, id: :modes)
    log = :ets.new(:upstream_log, [:public, :ordered_set])
    events = :ets.new(:breaker_events, [:public, :ordered_set])
    profile = "public"

    :ok =
      ChainHelper.put_chain(profile, chain, %{
        providers: [],
        head_policy: "off",
        block_time_ms: 2_000,
        monitoring: %{background_observations: true}
      })

    upstreams =
      for {name, priority} <- [{"a", 1}, {"b", 2}] do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, log: log]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        url = "http://127.0.0.1:#{:ranch.get_port(ref)}"
        id = "measure-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   profile,
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: url,
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{name: name, ref: ref, id: id}
      end

    handler = "measure50-#{chain}"

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous_client)
      for u <- upstreams, do: Providers.remove_provider(profile, chain, u.id)
      Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
      ChainHelper.remove_chain(profile, chain)
      for u <- upstreams, do: Plug.Cowboy.shutdown(u.ref)
    end)

    %{
      chain: chain,
      modes: modes,
      log: log,
      events: events,
      handler: handler,
      instance_a: Lasso.Providers.Catalog.lookup_instance_id(profile, chain, "measure-#{chain}-a")
    }
  end

  defp attach_breaker_events(env, _started) do
    :ok =
      :telemetry.attach_many(
        env.handler,
        [
          [:lasso, :circuit_breaker, :open],
          [:lasso, :circuit_breaker, :half_open],
          [:lasso, :circuit_breaker, :proactive_recovery],
          [:lasso, :circuit_breaker, :close]
        ],
        &__MODULE__.handle_breaker_event/4,
        %{instance: env.instance_a, table: env.events}
      )
  end

  defp report(ctx, env, started, calls) do
    transitions =
      env.events
      |> :ets.tab2list()
      |> Enum.map(fn {_, at, event} -> {at - started, event} end)

    first_open = Enum.find_value(transitions, fn {at, event} -> event == :open and at end)
    hang_end = @warmup_ms + @hang_ms

    slow = fn from, to ->
      Enum.filter(calls, fn {_, sent, wait, _} -> wait >= 1_000 and sent >= from and sent < to end)
    end

    before_open = slow.(@warmup_ms, first_open || hang_end)
    after_open = if first_open, do: slow.(first_open, hang_end), else: []
    lags = calls |> Enum.map(fn {scheduled, sent, _, _} -> sent - scheduled end) |> Enum.sort()

    reached_a =
      for {_, arrived, method, outcome} <- :ets.tab2list(env.log),
          arrived - started >= @warmup_ms and arrived - started < hang_end,
          do: {method, outcome}

    IO.puts(
      "MEASURE50 " <>
        inspect(
          %{
            case: to_string(ctx.test),
            route: ctx.route,
            run: ctx.run,
            requests: length(calls),
            kinds: Enum.frequencies_by(calls, &elem(&1, 3)),
            failed_during_hang:
              Enum.count(calls, fn {_, sent, _, kind} ->
                kind != :ok_b and kind != :ok_a and sent >= @warmup_ms and sent < hang_end
              end),
            a_first_open_ms: first_open && first_open - @warmup_ms,
            a_opens: Enum.count(transitions, &(elem(&1, 1) == :open)),
            a_half_opens: Enum.count(transitions, &(elem(&1, 1) == :half_open)),
            a_closes_after_recovery:
              Enum.count(transitions, fn {at, event} -> event == :close and at >= hang_end end),
            waited_over_1s_before_open: length(before_open),
            waited_over_1s_after_open: length(after_open),
            after_open_send_ms:
              Enum.map(after_open, fn {_, sent, wait, _} -> {sent - @warmup_ms, wait} end),
            worst_wait_ms: calls |> Enum.map(&elem(&1, 2)) |> Enum.max(),
            reached_a_while_hung: Enum.frequencies(reached_a),
            first_a_after_recovery_ms:
              calls
              |> Enum.filter(fn {_, sent, wait, kind} ->
                kind == :ok_a and sent + wait >= hang_end
              end)
              |> Enum.map(fn {_, sent, wait, _} -> sent + wait - hang_end end)
              |> Enum.min(fn -> nil end),
            send_lag_ms: %{
              p50: Enum.at(lags, div(length(lags), 2)),
              p99: Enum.at(lags, div(length(lags) * 99, 100)),
              max: List.last(lags)
            }
          },
          limit: :infinity,
          printable_limit: :infinity
        )
    )
  end

  defp sleep_until(at) do
    remaining = at - now()
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp classify(%{"result" => "0xaa"}), do: :ok_a
  defp classify(%{"result" => "0xbb"}), do: :ok_b

  defp classify(%{"error" => %{"message" => message}}) do
    if String.contains?(message, "circuits open"), do: :refused, else: :error
  end

  defp classify(_response), do: :error

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, route, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]

    path =
      case route do
        :default -> "/rpc/profile/public/#{chain}"
        :priority -> "/rpc/profile/public/priority/#{chain}"
      end

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      })

    case Finch.build(
           :post,
           "http://127.0.0.1:#{port}#{path}",
           [{"content-type", "application/json"}],
           body
         )
         |> Finch.request(Lasso.Finch, receive_timeout: 15_000) do
      {:ok, %{body: body}} ->
        case Jason.decode(body) do
          {:ok, decoded} -> decoded
          _ -> %{"error" => %{"message" => "undecodable"}}
        end

      {:error, reason} ->
        %{"error" => %{"message" => "client " <> inspect(reason)}}
    end
  end
end
