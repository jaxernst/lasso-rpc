defmodule Lasso.SharedBudgetMeasureTest do
  @moduledoc """
  Throwaway measurement through HTTP. Each run prints one `MEASURE669` line: per traffic
  group, time to first success after recovery, answer kinds, refusals after recovery and
  waits; for provider a, its circuit transitions from breaker telemetry and every request
  its upstream received, so each half-open attempt is attributed to a head poll or a caller.
  With head polls on, short-budget callers send `eth_gasPrice` held to the same 1 s budget
  as `eth_blockNumber`, so the upstream can tell them from head polls.
  """

  use ExUnit.Case, async: false

  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Providers
  alias Lasso.Providers.Catalog
  alias Lasso.Testing.ChainHelper

  @moduletag timeout: 900_000

  @call_params [%{"to" => "0x0000000000000000000000000000000000000001", "data" => "0x"}, "latest"]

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
          :down ->
            {send_resp(conn, 503, "unavailable"), :down}

          :hang ->
            Process.sleep(30_000)
            {send_resp(conn, 503, "unavailable"), :hang}

          {:slow, latency_ms} ->
            Process.sleep(latency_ms)
            {answer(conn, body, opts), :ok}

          {:flaky, failing} ->
            if :rand.uniform() < failing,
              do: {send_resp(conn, 503, "unavailable"), :down},
              else: {answer(conn, body, opts), :ok}

          :ok ->
            {answer(conn, body, opts), :ok}
        end

      if name == "a" do
        :ets.insert(
          opts[:log],
          {System.unique_integer([:monotonic]), arrived, System.monotonic_time(:millisecond),
           body["method"], outcome}
        )
      end

      conn
    end

    defp answer(conn, body, opts) do
      tag = if opts[:name] == "a", do: "a", else: "b"

      result =
        case body["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_blockNumber" -> if(opts[:polls], do: "0x100", else: "0x1" <> tag)
          "eth_call" -> "0x" <> tag <> tag
          "eth_gasPrice" -> "0x" <> tag <> tag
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

  slow = {:slow, 1_300}

  cases =
    for(
      polls <- [false, true],
      run <- 1..10,
      do: {"slow", slow, ["a", "b"], :profiles, polls, run, %{}}
    ) ++
      for(
        {label, mode} <- [{"slow", slow}, {"hung", :hang}],
        polls <- [false, true],
        run <- 1..3,
        do: {label, mode, ["a", "b"], :methods, polls, run, %{}}
      ) ++
      for(
        polls <- [false, true],
        run <- 1..3,
        do: {"hung", :hang, ["a", "b"], :profiles, polls, run, %{}}
      ) ++
      for(
        polls <- [false, true],
        run <- 1..3,
        do: {"recovered", :ok, ["a", "b"], :block_number, polls, run, %{window_ms: 30_000}}
      ) ++
      for(
        polls <- [false, true],
        run <- 1..3,
        do:
          {"503 15 s outage", :down, ["a", "b"], :profiles, polls, run,
           %{outage_ms: 15_000, window_ms: 75_000}}
      ) ++
      for(
        run <- 1..3,
        do:
          {"503 60 s outage", :down, ["a", "b"], :profiles, true, run,
           %{outage_ms: 60_000, window_ms: 120_000}}
      ) ++
      for(
        run <- 1..3,
        do:
          {"hung 60 s outage", :hang, ["a", "b"], :profiles, false, run,
           %{outage_ms: 60_000, window_ms: 120_000}}
      ) ++
      for(
        polls <- [false, true],
        run <- 1..3,
        do:
          {"half-broken", {:flaky, 0.5}, ["a"], :methods, polls, run,
           %{window_ms: 60_000, open_first: false}}
      )

  for {label, mode, affected, mix, polls, run, extra} <- cases do
    @tag mode: mode, affected: affected, mix: mix, polls: polls, run: run, extra: extra
    test "#{label}, #{Enum.join(affected, "+")} affected, #{mix} mix, polls #{if polls, do: "on", else: "off"}, run #{run}",
         ctx do
      window_ms = Map.get(ctx.extra, :window_ms, 75_000)
      outage_ms = Map.get(ctx.extra, :outage_ms, 0)
      env = start_env(["public", "testnet"], ["a", "b"], ctx.polls)
      picker = picker(ctx.mix, ctx.polls)
      if Map.get(ctx.extra, :open_first, true), do: open_circuits(env, ctx.affected, picker)
      attach_breaker_events(env)
      set_modes(env, Map.new(ctx.affected, &{&1, ctx.mode}))

      if outage_ms > 0 do
        Task.start(fn ->
          Process.sleep(outage_ms)
          set_modes(env, Map.new(ctx.affected, &{&1, :ok}))
        end)
      end

      report(ctx.test, ctx, env, outage_ms, run(env, window_ms, 50, picker))
    end
  end

  defp short(false), do: {"public", "eth_blockNumber", []}
  defp short(true), do: {"public", "eth_gasPrice", []}
  defp long, do: {"testnet", "eth_call", @call_params}

  defp picker(:profiles, polls),
    do: fn n -> if(rem(n, 10) == 0, do: long(), else: short(polls)) end

  defp picker(:methods, polls) do
    fn n ->
      if rem(n, 2) == 0,
        do: {"public", "eth_call", @call_params},
        else: short(polls)
    end
  end

  defp picker(:block_number, _polls), do: fn _n -> {"public", "eth_blockNumber", []} end

  defp start_env(profiles, names, polls) do
    previous_client = Application.get_env(:lasso, :http_client)
    previous_timeouts = Application.get_env(:lasso, :method_timeouts)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    Application.put_env(
      :lasso,
      :method_timeouts,
      Map.put(previous_timeouts || %{}, "eth_gasPrice", 1_000)
    )

    chain = 900_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    modes = start_supervised!({Agent, fn -> Map.new(names, &{&1, :ok}) end}, id: :modes)
    log = :ets.new(:upstream_log, [:public, :ordered_set])
    events = :ets.new(:breaker_events, [:public, :ordered_set])

    monitoring =
      if polls,
        do: %{background_observations: true, http_heads_interval_ms: 1_000},
        else: %{background_observations: false}

    for profile <- profiles do
      :ok =
        ChainHelper.put_chain(profile, chain, %{
          providers: [],
          head_policy: "off",
          monitoring: monitoring
        })
    end

    upstreams =
      for {name, priority} <- Enum.with_index(names, 1) do
        ref = {__MODULE__, chain, name}
        opts = [name: name, chain: chain, modes: modes, log: log, polls: polls]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        url = "http://127.0.0.1:#{:ranch.get_port(ref)}"
        id = "measure-#{chain}-#{name}"

        for profile <- profiles do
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
        end

        %{name: name, ref: ref, id: id}
      end

    handler = "measure-#{chain}"

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:lasso, :http_client, previous_client)

      if previous_timeouts,
        do: Application.put_env(:lasso, :method_timeouts, previous_timeouts),
        else: Application.delete_env(:lasso, :method_timeouts)

      for profile <- profiles do
        for u <- upstreams, do: Providers.remove_provider(profile, chain, u.id)
        Lasso.ProfileChainSupervisor.stop_profile_chain(profile, chain)
        ChainHelper.remove_chain(profile, chain)
      end

      for u <- upstreams, do: Plug.Cowboy.shutdown(u.ref)
    end)

    instances =
      Map.new(upstreams, fn u ->
        {u.name, Enum.map(profiles, &Catalog.lookup_instance_id(&1, chain, u.id))}
      end)

    %{
      chain: chain,
      modes: modes,
      log: log,
      events: events,
      handler: handler,
      profiles: profiles,
      instance_a: instances |> Map.fetch!("a") |> hd(),
      breakers: Map.new(instances, fn {name, [id | _]} -> {name, {id, :http}} end),
      shared?: Enum.all?(instances, fn {_, ids} -> length(Enum.uniq(ids)) == 1 end)
    }
  end

  defp attach_breaker_events(env) do
    :ets.delete_all_objects(env.log)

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

  defp open_circuits(env, affected, picker) do
    for n <- 1..4 do
      {profile, method, params} = picker.(n)
      assert %{"result" => _} = rpc(env.chain, profile, method, params)
    end

    set_modes(env, Map.new(affected, &{&1, :down}))

    opened =
      Enum.find_value(1..120, fn n ->
        {profile, method, params} = picker.(n)
        rpc(env.chain, profile, method, params)
        Process.sleep(50)

        Enum.all?(
          affected,
          &(CircuitBreaker.get_state(Map.fetch!(env.breakers, &1)).state == :open)
        )
      end)

    assert opened
  end

  defp set_modes(env, modes) do
    modes = Map.new(modes, fn {name, mode} -> {to_string(name), mode} end)
    Agent.update(env.modes, &Map.merge(&1, modes))
  end

  defp run(env, window_ms, spacing_ms, picker) do
    started = now()

    tasks =
      for n <- 1..div(window_ms, spacing_ms) do
        {profile, method, params} = picker.(n)

        task =
          Task.async(fn ->
            sent = now() - started
            response = rpc(env.chain, profile, method, params)
            wait = now() - started - sent
            {"#{profile} #{method}", sent, wait, classify(response), message(response)}
          end)

        Process.sleep(spacing_ms)
        task
      end

    %{calls: Task.await_many(tasks, 60_000), started: started, ended: now()}
  end

  defp report(name, ctx, env, recovery_at, %{calls: calls, started: started, ended: ended}) do
    groups =
      calls
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {group, mine} -> {group, group_summary(mine, recovery_at)} end)

    all_waits = calls |> Enum.map(&elem(&1, 2))

    transitions =
      env.events
      |> :ets.tab2list()
      |> Enum.map(fn {_, at, event} -> {at - started, event} end)

    requests =
      env.log
      |> :ets.tab2list()
      |> Enum.map(fn {_, arrived, finished, method, outcome} ->
        {arrived - started, finished - started, method, outcome}
      end)

    attempts =
      for {arrived, _finished, method, _outcome} <- requests,
          arrived >= 0,
          state_at(transitions, arrived) == :half_open,
          do: kind(method)

    closers =
      for {at, :close} <- transitions do
        requests
        |> Enum.filter(fn {_, finished, _, outcome} -> outcome == :ok and finished <= at + 5 end)
        |> Enum.max_by(fn {_, finished, _, _} -> finished end, fn -> {nil, nil, nil, nil} end)
        |> then(fn {_, _, method, _} -> {at, kind(method)} end)
      end

    IO.puts(
      "MEASURE669 " <>
        inspect(
          %{
            case: to_string(name),
            polls: ctx.polls,
            run: ctx.run,
            shared_breaker: env.shared?,
            recovery_at_ms: recovery_at,
            window_ms: ended - started,
            a_first_closed_ms:
              Enum.find_value(transitions, fn {at, event} ->
                event == :close and at >= recovery_at and at - recovery_at
              end),
            a_closes: Enum.count(transitions, &(elem(&1, 1) == :close)),
            a_opens: Enum.count(transitions, &(elem(&1, 1) == :open)),
            a_half_opens: Enum.count(transitions, &(elem(&1, 1) == :half_open)),
            a_half_open_attempts: Enum.frequencies(attempts),
            a_closed_by: closers,
            a_requests:
              Enum.frequencies_by(requests, fn {_, _, method, outcome} ->
                "#{kind(method)} #{outcome}"
              end),
            failed: Enum.count(calls, fn {_, _, _, kind, _} -> kind == :error end),
            refused: Enum.count(calls, fn {_, _, _, kind, _} -> kind == :refused end),
            waited_over_150ms: Enum.count(all_waits, &(&1 >= 150)),
            waited_over_1s: Enum.count(all_waits, &(&1 >= 1_000)),
            groups: groups
          },
          limit: :infinity,
          printable_limit: :infinity
        )
    )
  end

  defp group_summary(mine, recovery_at) do
    waits = mine |> Enum.map(&elem(&1, 2)) |> Enum.sort()
    ok? = fn {_, _, _, kind, _} -> match?({:ok, _}, kind) end
    after_recovery = Enum.filter(mine, fn {_, sent, _, _, _} -> sent >= recovery_at end)

    first_ok =
      mine
      |> Enum.filter(ok?)
      |> Enum.map(fn {_, sent, wait, _, _} -> sent + wait end)
      |> Enum.filter(&(&1 >= recovery_at))
      |> Enum.min(fn -> nil end)

    first_from_a =
      mine
      |> Enum.filter(fn {_, _, _, kind, _} -> kind == {:ok, "a"} end)
      |> Enum.map(fn {_, sent, wait, _, _} -> sent + wait end)
      |> Enum.filter(&(&1 >= recovery_at))
      |> Enum.min(fn -> nil end)

    %{
      requests: length(mine),
      first_success_ms: first_ok && first_ok - recovery_at,
      first_success_from_a_ms: first_from_a && first_from_a - recovery_at,
      refusals_after_recovery:
        Enum.count(after_recovery, fn {_, _, _, kind, _} -> kind == :refused end),
      kinds:
        Enum.frequencies_by(mine, fn {_, _, _, kind, _} ->
          case kind do
            {:ok, served} -> "ok #{served}"
            other -> Atom.to_string(other)
          end
        end),
      waited_over_150ms: Enum.count(waits, &(&1 >= 150)),
      waited_over_1s: Enum.count(waits, &(&1 >= 1_000)),
      median_wait_ms: Enum.at(waits, div(length(waits), 2)),
      worst_wait_ms: List.last(waits),
      messages:
        mine
        |> Enum.reject(ok?)
        |> Enum.frequencies_by(&elem(&1, 4))
    }
  end

  defp state_at(transitions, at) do
    transitions
    |> Enum.filter(fn {t, _} -> t <= at end)
    |> List.last()
    |> case do
      nil -> :open
      {_, :close} -> :closed
      {_, event} -> event
    end
  end

  defp kind("eth_blockNumber"), do: "head poll or blockNumber caller"
  defp kind("eth_gasPrice"), do: "short caller"
  defp kind("eth_call"), do: "long caller"
  defp kind("eth_chainId"), do: "probe"
  defp kind(nil), do: "unknown"
  defp kind(other), do: other

  defp classify(%{"result" => "0x100"}), do: {:ok, "?"}
  defp classify(%{"result" => "0x1" <> tag}), do: {:ok, tag}
  defp classify(%{"result" => "0x" <> tag}), do: {:ok, String.first(tag)}
  defp classify(%{"result" => other}), do: {:ok, inspect(other)}

  defp classify(response) do
    if refused?(response), do: :refused, else: :error
  end

  defp message(%{"error" => %{"message" => message}}),
    do: String.replace(message, ~r/\d+/, "N")

  defp message(%{"result" => _}), do: "ok"
  defp message(other), do: inspect(other)

  defp refused?(%{"error" => %{"message" => message}}),
    do: String.contains?(message, "circuits open")

  defp refused?(_response), do: false

  defp now, do: System.monotonic_time(:millisecond)

  defp rpc(chain, profile, method, params) do
    port = LassoWeb.Endpoint.config(:http)[:port]
    url = "http://127.0.0.1:#{port}/rpc/profile/#{profile}/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: method,
        params: params
      })

    case Finch.build(:post, url, [{"content-type", "application/json"}], body)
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
