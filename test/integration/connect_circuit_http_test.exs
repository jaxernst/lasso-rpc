defmodule Lasso.ConnectCircuitHTTPTest do
  use ExUnit.Case, async: false

  alias Lasso.Testing.ChainHelper
  alias Lasso.BlockSync.Strategies.HttpStrategy
  alias Lasso.BlockSync.Worker
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Core.Support.GapFiller
  alias Lasso.Core.Request.RequestOwner
  alias Lasso.Core.Transport.{OriginResolver, UpstreamAdmission}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers
  alias Lasso.Providers.{Catalog, InstanceState, ProbeCoordinator}
  alias Lasso.RPC.TransportRegistry
  alias Lasso.Test.Eventually

  # Head checks each second and no scheduled identity probes, which write health as well.
  @head_checks_only %{http_heads_interval_ms: 1_000, chain_identity_interval_ms: 0}

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = read_body(conn)
      body = Jason.decode!(bytes)

      if body["method"] == "eth_blockNumber" and
           Agent.get(opts[:hold], &(&1 in [true, opts[:name]])) do
        send(opts[:owner], {:held_head_poll, opts[:name], self()})

        receive do
          :release -> :ok
        after
          5_000 -> raise "held head poll was not released"
        end
      end

      if body["method"] == "web3_clientVersion" and Agent.get(opts[:hang], & &1) == opts[:name] do
        send(opts[:owner], {:hung_read, opts[:name]})
        Process.sleep(2_000)
      end

      if body["method"] == "web3_clientVersion" and
           Agent.get(opts[:hang], & &1) == {:refuse, opts[:name]},
         do: refuse(conn, body),
         else: answer(conn, body, opts)
    end

    defp refuse(conn, body) do
      error = %{code: -32_005, message: "Too many requests"}

      conn
      |> put_resp_header("retry-after", "60")
      |> send_resp(429, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], error: error}))
    end

    defp answer(conn, body, opts) do
      result =
        case body["method"] do
          "eth_chainId" -> "0x" <> Integer.to_string(opts[:chain], 16)
          "eth_blockNumber" -> head(opts)
          "eth_getBlockByNumber" -> %{"number" => hd(body["params"])}
          _ -> opts[:name]
        end

      send_resp(conn, 200, Jason.encode!(%{jsonrpc: "2.0", id: body["id"], result: result}))
    end

    defp head(opts) do
      if Agent.get(opts[:hang], & &1) == {:bad_head, opts[:name]}, do: "invalid", else: "0x3"
    end
  end

  setup ctx do
    if ctx[:cooldown_ms], do: Lasso.Test.CircuitBreakerHelper.put_cooldown(ctx.cooldown_ms)
    chain = 800_000_000 + rem(System.unique_integer([:positive]), 100_000_000)
    hold = start_supervised!({Agent, fn -> false end})
    hang = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :hang))
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)

    :ok =
      ChainHelper.put_chain("public", chain, %{
        providers: [],
        head_policy: "off",
        monitoring: ctx[:monitoring] || %{background_observations: false}
      })

    upstreams =
      for {name, priority} <- [{"a", 1}, {"b", 2}] do
        ref = {__MODULE__, chain, name}
        opts = [owner: self(), name: name, chain: chain, hold: hold, hang: hang]
        {:ok, _} = Plug.Cowboy.http(Upstream, opts, ref: ref, port: 0)
        port = :ranch.get_port(ref)
        id = "connect-#{chain}-#{name}"

        assert {:ok, ^id} =
                 Providers.add_provider(
                   chain,
                   %{
                     id: id,
                     name: name,
                     priority: priority,
                     url: "http://127.0.0.1:#{port}",
                     subscribe_new_heads: false
                   },
                   validate: false
                 )

        %{ref: ref, port: port, id: id, opts: opts}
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

    %{chain: chain, a: hd(upstreams), b: List.last(upstreams), hold: hold, hang: hang}
  end

  # A three-second cooldown leaves room for the open-circuit checks on a slow runner.
  @tag cooldown_ms: 3_000
  test "refused connections stop leading traffic and recover promptly after repeated probation",
       ctx do
    assert %{"result" => "a"} = rpc(ctx.chain)
    :ok = Plug.Cowboy.shutdown(ctx.a.ref)
    breaker = breaker(ctx)
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :connect, :start],
        fn _, _, metadata, _ ->
          if metadata.port == ctx.a.port, do: send(owner, :connect_a)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for _ <- 1..3, do: assert(rpc(ctx.chain)["result"] == "b")
    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end)
    # The first failed request may also discard a stale keep-alive connection.
    # All three requests must actually attempt the refused endpoint.
    for _ <- 1..3, do: assert_receive(:connect_a, 1_000)
    remaining = CircuitBreaker.get_recovery_time_remaining(breaker)
    assert remaining > 0 and remaining <= 3_150

    # A few requests well inside the cooldown show the open circuit is routed around.
    for _ <- 1..5, do: assert(rpc(ctx.chain)["result"] == "b")
    assert CircuitBreaker.get_state(breaker).state == :open
    refute_receive :connect_a, 0

    # Forced requests exercise the same half-open lease used by head polls. Every failed
    # half-open attempt reopens for the same cooldown.
    for expected <- [3_000, 3_000, 3_000] do
      Eventually.assert_eventually(
        fn -> CircuitBreaker.get_state(breaker).state == :half_open end,
        timeout: 5_000
      )

      assert rpc(ctx.chain)["result"] == "b"
      Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end)
      assert CircuitBreaker.get_recovery_time_remaining(breaker) <= div(expected * 105, 100)
      assert CircuitBreaker.get_recovery_time_remaining(breaker) > expected - 500
    end

    {:ok, _} = Plug.Cowboy.http(Upstream, ctx.a.opts, ref: ctx.a.ref, port: ctx.a.port)
    started = System.monotonic_time(:millisecond)

    Eventually.assert_eventually(fn -> rpc(ctx.chain)["result"] == "a" end,
      timeout: 6_000
    )

    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :closed end)
    assert System.monotonic_time(:millisecond) - started < 6_000
    assert %{"result" => "a"} = rpc(ctx.chain)
  end

  @tag cooldown_ms: 1_000
  test "a refused route that connects and then hangs falls behind its peer after one trial",
       ctx do
    put_method_timeout("web3_clientVersion", 300)
    assert %{"result" => "a"} = rpc(ctx.chain)
    :ok = Plug.Cowboy.shutdown(ctx.a.ref)
    breaker = breaker(ctx)
    for _ <- 1..3, do: assert(rpc(ctx.chain)["result"] == "b")
    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end)
    assert {:ok, %{opened_by_category: :connect_failure}} = Snapshot.lookup(breaker)

    Agent.update(ctx.hang, fn _ -> "a" end)
    {:ok, _} = Plug.Cowboy.http(Upstream, ctx.a.opts, ref: ctx.a.ref, port: ctx.a.port)

    Eventually.assert_eventually(
      fn -> CircuitBreaker.get_state(breaker).state == :half_open end,
      timeout: 3_000
    )

    # The free lease keeps the route's priority slot, so the next request tries it first.
    rpc(ctx.chain)
    assert_receive {:hung_read, "a"}, 1_000

    Eventually.assert_eventually(fn ->
      match?({:ok, %{state: :half_open, opened_by_category: nil}}, Snapshot.lookup(breaker))
    end)

    for _ <- 1..5, do: assert(rpc(ctx.chain)["result"] == "b")
    refute_receive {:hung_read, "a"}, 100
  end

  @tag cooldown_ms: 1_000
  test "a client's short timeout on a half-open trial leaves the circuit as it was for the next client",
       ctx do
    put_method_timeout("web3_clientVersion", 600)
    assert %{"result" => "a"} = rpc(ctx.chain)
    :ok = Plug.Cowboy.shutdown(ctx.a.ref)
    {instance, :http} = breaker = breaker(ctx)
    for _ <- 1..3, do: assert(rpc(ctx.chain)["result"] == "b")
    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end)

    Agent.update(ctx.hang, fn _ -> "a" end)
    {:ok, _} = Plug.Cowboy.http(Upstream, ctx.a.opts, ref: ctx.a.ref, port: ctx.a.port)

    Eventually.assert_eventually(
      fn -> CircuitBreaker.get_state(breaker).state == :half_open end,
      timeout: 3_000
    )

    # Each short trial frees the slot, so the next client's request reaches a as well.
    for _ <- 1..2 do
      rpc(ctx.chain, nil, "?timeout_ms=200")
      assert_receive {:hung_read, "a"}, 1_000
      assert CircuitBreaker.get_state(breaker).state == :half_open

      assert {:ok, %{state: :half_open, opened_by_category: :connect_failure}} =
               Snapshot.lookup(breaker)
    end

    refute_receive {:hung_read, "a"}, 100
    assert_never_probed(instance)

    # An ordinary client's request is still tried on a first, and its own timeout does count.
    rpc(ctx.chain)
    assert_receive {:hung_read, "a"}, 1_000

    Eventually.assert_eventually(fn ->
      match?({:ok, %{state: :half_open, opened_by_category: nil}}, Snapshot.lookup(breaker))
    end)
  end

  test "backfill retains an admission refusal when a head poll closes the circuit before reread",
       ctx do
    assert %{"result" => "a"} = rpc(ctx.chain)
    :ok = Plug.Cowboy.shutdown(ctx.a.ref)
    for _ <- 1..3, do: assert(rpc(ctx.chain)["result"] == "b")
    breaker = breaker(ctx)
    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :half_open end)
    {:ok, _} = Plug.Cowboy.http(Upstream, ctx.a.opts, ref: ctx.a.ref, port: ctx.a.port)
    Agent.update(ctx.hold, fn _ -> true end)
    instance = elem(breaker, 0)

    {:ok, poll} = HttpStrategy.start(ctx.chain, instance, poll_interval_ms: 60_000)
    {:polling, poll} = HttpStrategy.poll(poll)
    assert_receive {:held_head_poll, "a", held}, 2_000

    requester = fn scope, chain, method, params, opts ->
      result = Lasso.RPC.RequestPipeline.execute_owned(scope, chain, method, params, opts)

      if match?(
           {:error, _,
            %{request: %{terminal_reason: :circuit_open, budget: %{dispatch_count: 0}}}},
           result
         ) do
        send(held, :release)
        Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :closed end)
        assert {:ok, %{state: :closed, opened_by_category: nil}} = Snapshot.lookup(breaker)
      end

      result
    end

    plan =
      GapFiller.Plan.new(
        "public",
        ctx.chain,
        http_channel("public", ctx.chain, ctx.a.id),
        self(),
        30_000,
        requester: requester
      )

    try do
      assert {:error, {:connection_admission, _}} = GapFiller.ensure_blocks(plan, 1, 3)
      assert {:ok, blocks} = GapFiller.ensure_blocks(plan, 1, 3)
      assert Enum.map(blocks, & &1["number"]) == ["0x1", "0x2", "0x3"]
      assert System.monotonic_time(:microsecond) < plan.deadline_us
    after
      HttpStrategy.stop(poll)
    end
  end

  @tag cooldown_ms: 60_000, monitoring: @head_checks_only
  test "head checks the upstream refuses count against its health, and ones the circuit refuses don't",
       ctx do
    {instance, :http} = breaker = breaker(ctx)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    :ok = Plug.Cowboy.shutdown(ctx.a.ref)

    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end,
      timeout: 8_000
    )

    assert http_status(ctx.chain, ctx.a.id) == :degraded

    # Five counted failures would mark it unhealthy, and three opened the circuit.
    await_head_checks(ctx.chain, instance, 5)
    assert CircuitBreaker.get_state(breaker).state == :open
    assert http_status(ctx.chain, ctx.a.id) == :degraded
    assert_never_probed(instance)
  end

  @tag monitoring: @head_checks_only
  test "head checks Lasso's own request limit refuses don't count against the upstream", ctx do
    {instance, :http} = breaker = breaker(ctx)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    leases = fill_admission({:http, "127.0.0.1", ctx.a.port}, instance)

    try do
      # A check already under way when the limit filled can still be answered.
      await_head_checks(ctx.chain, instance, 1)
      Agent.update(ctx.hold, fn _ -> "a" end)
      await_head_checks(ctx.chain, instance, 5)
      refute_received {:held_head_poll, "a", _held}
      assert http_status(ctx.chain, ctx.a.id) == :healthy
      assert CircuitBreaker.get_state(breaker).state == :closed
      assert_never_probed(instance)
    after
      Enum.each(leases, &UpstreamAdmission.release/1)
    end

    # With room again the next check reaches the upstream.
    assert_receive {:held_head_poll, "a", held}, 3_000
    Agent.update(ctx.hold, fn _ -> false end)
    send(held, :release)
  end

  @tag monitoring: @head_checks_only
  test "head checks whose time runs out after Lasso's request limit refused them still count",
       ctx do
    {instance, :http} = breaker = breaker(ctx)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    leases = fill_admission({:http, "127.0.0.1", ctx.a.port}, instance)
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:lasso, :upstream_admission, :rejected],
        fn _, _, metadata, _ ->
          if metadata.upstream_instance_id == instance do
            hold_refusal(owner, self(), hd(Process.get(:"$callers")))
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    try do
      # Two counted failures in a row mark it degraded.
      for _ <- 1..2 do
        assert http_status(ctx.chain, ctx.a.id) == :healthy
        read_refusal_after_deadline(ctx.chain, instance, :upstream_capacity)
      end

      assert http_status(ctx.chain, ctx.a.id) == :degraded
      assert CircuitBreaker.get_state(breaker).state == :closed
      assert_never_probed(instance)
    after
      :telemetry.detach(handler)
      Enum.each(leases, &UpstreamAdmission.release/1)
    end
  end

  @tag monitoring: @head_checks_only
  test "head checks the origin resolver refuses count only when their time has run out", ctx do
    owner = self()
    resolver = start_supervised!(Supervisor.child_spec({Agent, fn -> :allow end}, id: :resolver))
    previous = Application.get_env(:lasso, :custom_origin_resolver)

    # Only this test's own provider uses 0.0.0.0, which also reaches a local server.
    Application.put_env(:lasso, :custom_origin_resolver, fn
      "0.0.0.0" ->
        case Agent.get(resolver, & &1) do
          :allow ->
            {:ok, [{0, 0, 0, 0}]}

          :refuse ->
            {:error, :refused}

          :hold ->
            [attempt, runner | _] = Process.get(:"$callers")
            hold_refusal(owner, attempt, runner)
            {:error, :refused}
        end

      host ->
        OriginResolver.resolve_addresses(host)
    end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:lasso, :custom_origin_resolver, previous),
        else: Application.delete_env(:lasso, :custom_origin_resolver)
    end)

    # Only a provider added with the resolver set asks it before each send to an IP address.
    id = "connect-#{ctx.chain}-dial"

    assert {:ok, ^id} =
             Providers.add_provider(
               ctx.chain,
               %{
                 id: id,
                 name: "dial",
                 priority: 3,
                 url: "http://0.0.0.0:#{ctx.a.port}",
                 subscribe_new_heads: false
               },
               validate: false
             )

    on_exit(fn -> Providers.remove_provider(ctx.chain, id) end)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, id) == :healthy end,
      timeout: 5_000
    )

    instance = Catalog.lookup_instance_id("public", ctx.chain, id)

    # A check already under way can still be answered; two counted failures would degrade it.
    Agent.update(resolver, fn _ -> :refuse end)
    await_head_checks(ctx.chain, instance, 4)

    Agent.update(resolver, fn _ -> :hold end)

    for _ <- 1..2 do
      assert http_status(ctx.chain, id) == :healthy
      read_refusal_after_deadline(ctx.chain, instance, :dial_refused)
    end

    assert http_status(ctx.chain, id) == :degraded
    assert CircuitBreaker.get_state({instance, :http}).state == :closed
    assert_never_probed(instance)
  end

  @tag monitoring: @head_checks_only
  test "an unhealthy provider recovers when a reload routes head checks away from it", ctx do
    instance = make_unhealthy(ctx)
    reload(ctx, routes: %{"eth_blockNumber" => %{"only" => [ctx.b.id]}})

    # It still answers with an invalid head, so only the refused checks can clear its health.
    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    await_head_checks(ctx.chain, instance, 2)
    assert http_status(ctx.chain, ctx.a.id) == :healthy
    assert_never_probed(instance)
  end

  @tag monitoring: @head_checks_only
  test "an unhealthy provider's health clears when a reload declares eth_blockNumber unsupported",
       ctx do
    assert_health_clears_when_checks_stop(ctx,
      capabilities: %{unsupported_methods: ["eth_blockNumber"]}
    )
  end

  @tag monitoring: @head_checks_only
  test "an unhealthy provider's health clears when a reload turns background observations off",
       ctx do
    assert_health_clears_when_checks_stop(ctx, monitoring: %{background_observations: false})
  end

  @tag monitoring: @head_checks_only
  test "a head check answered after a reload stops them is dropped, and later checks start afresh",
       ctx do
    instance = make_unhealthy(ctx)
    Agent.update(ctx.hold, fn _ -> "a" end)
    assert_receive {:held_head_poll, "a", held}, 5_000

    # The worker reads the reload first, then a good answer to the check it had under way.
    worker = GenServer.whereis(Worker.via(ctx.chain, instance))
    :ok = :sys.suspend(worker)

    try do
      reload(ctx, monitoring: %{background_observations: false})
      await_message(worker, &(&1 == :instance_config_updated))
      Agent.update(ctx.hang, fn _ -> nil end)
      send(held, :release)

      await_message(
        worker,
        &match?({:http_strategy, :poll_result, _, _, _, %{result: {:ok, 3}}}, &1)
      )
    after
      :sys.resume(worker)
    end

    assert head_checks(ctx.chain, instance) == nil
    assert http_status(ctx.chain, ctx.a.id) == nil

    reload(ctx, [])
    assert_receive {:held_head_poll, "a", held}, 5_000
    assert head_checks(ctx.chain, instance).consecutive_failures == 0
    assert http_status(ctx.chain, ctx.a.id) == nil

    Agent.update(ctx.hold, fn _ -> false end)
    send(held, :release)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    assert_never_probed(instance)
  end

  @tag cooldown_ms: 60_000, monitoring: @head_checks_only
  test "stopping head checks keeps the identity probe's health and the circuit", ctx do
    {instance, :http} = breaker = breaker(ctx)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    ProbeCoordinator.probe_identity_soon(ctx.chain, instance)

    Eventually.assert_eventually(
      fn -> InstanceState.read_probe_health(instance).http_status == :healthy end,
      timeout: 5_000
    )

    probe_health = InstanceState.read_probe_health(instance)
    :ok = Plug.Cowboy.shutdown(ctx.a.ref)

    Eventually.assert_eventually(fn -> CircuitBreaker.get_state(breaker).state == :open end,
      timeout: 8_000
    )

    assert http_status(ctx.chain, ctx.a.id) == :degraded
    circuit = Snapshot.lookup(breaker)

    reload(ctx, monitoring: %{background_observations: false})

    # Only the probe's opinion is left.
    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :healthy end,
      timeout: 5_000
    )

    assert InstanceState.read_probe_health(instance) == probe_health
    assert Snapshot.lookup(breaker) == circuit
    assert CircuitBreaker.get_state(breaker).state == :open
  end

  # The worker leaves a resting upstream alone, but a check it has already started can still
  # be refused after a client read's refusal begins the rest.
  test "a head poll Lasso's own request limit refuses leaves the upstream's rest as it was",
       ctx do
    {instance, :http} = breaker(ctx)
    Agent.update(ctx.hang, fn _ -> {:refuse, "a"} end)
    assert %{"result" => "b"} = rpc(ctx.chain)

    assert %{rate_limited: true, expiry_ms: expiry_ms} =
             InstanceState.read_rate_limit(instance, :http)

    {:ok, poll} = HttpStrategy.start(ctx.chain, instance, poll_interval_ms: 60_000)
    leases = fill_admission({:http, "127.0.0.1", ctx.a.port}, instance)

    poll =
      try do
        Enum.reduce(1..3, poll, fn _, poll -> poll!(poll, :error) end)
      after
        Enum.each(leases, &UpstreamAdmission.release/1)
      end

    assert %{rate_limited: true, expiry_ms: ^expiry_ms} =
             InstanceState.read_rate_limit(instance, :http)

    # With room again the same poll is answered, so the limit is what refused it above.
    HttpStrategy.stop(poll!(poll, :ok))
  end

  # The attempt's fact calls a failed handshake `:local`, as it does a full request limit.
  @tag monitoring: @head_checks_only
  test "head checks whose TLS handshake fails count against the upstream", ctx do
    id = "connect-#{ctx.chain}-tls"

    assert {:ok, ^id} =
             Providers.add_provider(
               ctx.chain,
               %{
                 id: id,
                 name: "tls",
                 priority: 3,
                 url: "https://127.0.0.1:#{ctx.a.port}",
                 subscribe_new_heads: false
               },
               validate: false
             )

    on_exit(fn -> Providers.remove_provider(ctx.chain, id) end)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, id) == :degraded end,
      timeout: 8_000
    )

    instance = Catalog.lookup_instance_id("public", ctx.chain, id)
    assert head_checks(ctx.chain, instance).consecutive_failures >= 2
    assert_never_probed(instance)
  end

  defp make_unhealthy(ctx) do
    {instance, :http} = breaker(ctx)
    Agent.update(ctx.hang, fn _ -> {:bad_head, "a"} end)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == :unhealthy end,
      timeout: 10_000
    )

    instance
  end

  defp reload(ctx, changes) do
    providers =
      for {upstream, name, priority, capabilities} <- [
            {ctx.a, "a", 1, changes[:capabilities] || %{}},
            {ctx.b, "b", 2, %{}}
          ] do
        %{
          id: upstream.id,
          name: name,
          priority: priority,
          url: "http://127.0.0.1:#{upstream.port}",
          subscribe_new_heads: false,
          capabilities: capabilities
        }
      end

    breaker = breaker(ctx)

    :ok =
      ChainHelper.put_chain("public", ctx.chain, %{
        providers: providers,
        routes: changes[:routes] || %{},
        head_policy: "off",
        monitoring: changes[:monitoring] || ctx.monitoring
      })

    assert breaker(ctx) == breaker
  end

  defp assert_health_clears_when_checks_stop(ctx, changes) do
    instance = make_unhealthy(ctx)
    reload(ctx, changes)

    Eventually.assert_eventually(fn -> http_status(ctx.chain, ctx.a.id) == nil end,
      timeout: 5_000
    )

    Agent.update(ctx.hold, fn _ -> "a" end)
    refute_receive {:held_head_poll, "a", _held}, 2_500
    assert http_status(ctx.chain, ctx.a.id) == nil
    assert_never_probed(instance)
  end

  defp await_message(pid, match?) do
    Eventually.assert_eventually(
      fn ->
        {:messages, messages} = Process.info(pid, :messages)
        Enum.any?(messages, match?)
      end,
      timeout: 5_000
    )
  end

  defp hold_refusal(owner, attempt, runner) do
    send(owner, {:refusing, self(), attempt, runner})

    # Longer than the test ever holds it, so a failed test can't leave it waiting.
    receive do
      :continue -> :ok
    after
      10_000 -> :ok
    end
  end

  # Lets a held refusal end the attempt in time, but keeps the request from reading it until the
  # poll's deadline is over.
  defp read_refusal_after_deadline(chain, instance, reason) do
    assert_receive {:refusing, held, attempt, runner}, 5_000
    attempt_ref = Process.monitor(attempt)

    %{owner: ^runner, attempt_ref: cutoff_ref, deadline_us: deadline_us} =
      case Process.info(attempt, {:dictionary, :lasso_attempt_dispatch_context}) do
        {_key, context} -> context
        nil -> flunk("the attempt ended while its refusal was held")
      end

    :erlang.suspend_process(runner)

    last =
      try do
        send(held, :continue)
        last = head_checks(chain, instance).last_poll_time
        assert_receive {:DOWN, ^attempt_ref, :process, ^attempt, :normal}, 5_000

        Eventually.assert_eventually(
          fn ->
            {:messages, messages} = Process.info(runner, :messages)
            Enum.any?(messages, &match?({:request_owner_cutoff, ^cutoff_ref, _token}, &1))
          end,
          timeout: 10_000
        )

        {:messages, messages} = Process.info(runner, :messages)

        # The runner reads its messages in order. The refusal comes before the attempt's own cutoff,
        # so only the request's own check can find the deadline passed.
        assert [{_task_ref, %RequestOwner.AttemptCompletion{} = ending}, {_, ^cutoff_ref, _}] =
                 Enum.filter(messages, fn
                   {_task_ref, %RequestOwner.AttemptCompletion{}} -> true
                   {:request_owner_cutoff, ^cutoff_ref, _token} -> true
                   _other -> false
                 end)

        assert %JError{category: :local_capacity_rejection, data: %{reason: ^reason}} =
                 elem(ending.result, 1)

        assert ending.completed_at_us < deadline_us
        last
      after
        :erlang.resume_process(runner)
      end

    Eventually.assert_eventually(
      fn -> head_checks(chain, instance).last_poll_time != last end,
      timeout: 5_000
    )
  end

  defp http_status(chain, provider_id) do
    {:ok, providers} = Providers.list_providers(chain)
    Enum.find(providers, &(&1.id == provider_id)).http_status
  end

  defp head_checks(chain, instance) do
    {:ok, %{http_status: status}} = Worker.get_status(chain, instance)
    status
  end

  # Waits until the background worker has finished `count` more head checks, refused or sent.
  defp await_head_checks(chain, instance, count) do
    for _ <- 1..count do
      last = head_checks(chain, instance).last_poll_time

      Eventually.assert_eventually(
        fn -> head_checks(chain, instance).last_poll_time != last end,
        timeout: 5_000
      )
    end
  end

  defp assert_never_probed(instance),
    do: assert(InstanceState.read_probe_health(instance).last_health_check == nil)

  defp fill_admission(capacity_key, instance) do
    Stream.repeatedly(fn -> UpstreamAdmission.acquire(capacity_key, instance) end)
    |> Enum.reduce_while([], fn
      {:ok, lease}, leases -> {:cont, [lease | leases]}
      {:error, :upstream_capacity}, leases -> {:halt, leases}
    end)
  end

  defp poll!(poll, expected) do
    {:polling, poll} = HttpStrategy.poll(poll)
    assert_receive {:http_strategy, :poll_result, _instance, id, pid, outcome}, 5_000
    assert %{result: {^expected, _value}} = outcome
    {:ok, poll} = HttpStrategy.handle_message({:poll_result, id, pid, outcome}, poll)
    poll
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

  defp breaker(ctx), do: {Catalog.lookup_instance_id("public", ctx.chain, ctx.a.id), :http}

  defp rpc(chain, provider \\ nil, query \\ "") do
    port = LassoWeb.Endpoint.config(:http)[:port]
    prefix = "http://127.0.0.1:#{port}/rpc/profile/public"

    url =
      if provider,
        do: "#{prefix}/provider/#{provider}/#{chain}",
        else: "#{prefix}/priority/#{chain}"

    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: System.unique_integer([:positive]),
        method: "web3_clientVersion",
        params: []
      })

    {:ok, response} =
      Finch.build(:post, url <> query, [{"content-type", "application/json"}], body)
      |> Finch.request(Lasso.Finch, receive_timeout: 5_000)

    Jason.decode!(response.body)
  end

  defp http_channel(profile, chain_id, provider_id) do
    {:ok, channel} = TransportRegistry.get_channel(profile, chain_id, provider_id, :http)
    channel
  end
end
