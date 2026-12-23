defmodule Lasso.Integration.HedgedReadSearchTest do
  @moduledoc """
  A seeded random search of hedged reads against the same reads sent serially, through HTTP,
  the runner, the candidate cursor, the request budget and the dispatch capacity gate, over the
  fleets `Lasso.Test.HedgeFleet` draws for the Engine search, with each breaker cooldown.

  Each candidate becomes a mock provider that replies after the candidate's delay, with errors
  as the HTTP transport makes them of a JSON-RPC error body. Its head is planted in the block
  registry as observed 100 ms before the read and given to its head probe, or its head probe
  fails when its head is unknown. A head that moves during the read moves at one moment: the
  registry takes the new head, and from then on its probe and its calls see it. Each read starts
  with every provider's HTTP channel open, as on a running node. An open circuit becomes a
  breaker opened before the read, with the time it clears as the breaker's recovery, so it
  half-opens during the read. Breakers share one recovery, so a read opens either the first
  circuit that clears or every one that stays open, and any other refusal becomes dispatch
  capacity denied until it clears, or throughout. Shared instances become separate ones.
  The read is a client `eth_getBalance` at block 100 with a 2 s timeout under the priority
  strategy, run twice, each on a fresh chain. The hedged read meets unmeasured routes and hedges
  after 200 ms with the spare send. Before the serial read, every route records three 500 ms
  answers, which put its hedge point at 2 s, past every attempt's timeout, so it walks serially,
  and it fails if a call or a denial starts beside an attempt still live. Under the priority
  strategy that evidence reaches nothing but the hedge point, so the two reads differ only by
  the hedge. The same fleet also runs through the simulated walk with that hedge, and every
  seed where the two layers' outcomes differ is printed and counted.

  A case fails when the serial read answers and the hedged read does not. With three or more
  providers a loss must repeat to fail, and the one excuse needs a change during the read on
  the serial read's path: denials that clear or a block that arrives at a provider the serial
  read reached. Each such change is replayed removed, one at a time, both ways: the change
  never happening, or the provider fine from the start. The loss is excused, and printed with
  the replay, only when one replay leaves the serial read without an answer. A change on the
  provider the serial read answers from excuses only when the hedged read was denied by that
  provider, or called it and found the block missing, before the change; breaker refusals
  leave no record here, so they never excuse such a loss.
  `HEDGE_HTTP_SEARCH_CASES` and `HEDGE_SEARCH_SEED` set the number of cases per cooldown and
  the first seed.
  """
  use Lasso.Test.LassoIntegrationCase

  alias Lasso.BlockSync.Registry
  alias Lasso.Core.Support.CircuitBreaker
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.{AttemptIdentity, AttemptProjection, AttemptTerminal}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.Test.{EngineSimulation, HedgeFleet}
  alias Lasso.Testing.{ChainHelper, MockProviderBehavior}

  @balance ["0x0000000000000000000000000000000000000001", "0x64"]
  @deadline 2_000
  @hedge_after 200
  @hang @deadline + 200
  @measured_us 500_000
  @first_share 60
  @slack 25
  @serial %{settle: :first_accepted, max_sends: 3, hedge: :none}
  @spare Map.merge(@serial, %{hedge: :budgeted, hedge_send: :spare})
  @tally %{cases: 0, lost: [], excused: [], gained: 0, unsteady: 0, disagree: []}

  # Denies a provider's dispatches until the time `read/3` sets, noting each denial.
  defmodule DeniesUntil do
    def acquire(:dispatch, %{provider_id: provider_id}) do
      case :persistent_term.get({__MODULE__, provider_id}, nil) do
        {until, observer} ->
          now = System.monotonic_time(:millisecond)

          if now < until do
            send(observer, {:denied, provider_id, now})
            {:deny, 100, :test_capacity}
          else
            {:ok, nil}
          end

        nil ->
          {:ok, nil}
      end
    end

    def acquire(_kind, _facts), do: {:ok, nil}
    def release(_lease), do: :ok
  end

  setup do
    original = Application.get_env(:lasso, :provider_capacity)
    Application.put_env(:lasso, :provider_capacity, DeniesUntil)

    on_exit(fn ->
      if original,
        do: Application.put_env(:lasso, :provider_capacity, original),
        else: Application.delete_env(:lasso, :provider_capacity)
    end)
  end

  for cooldown <- [:short, :default] do
    @tag cooldown: cooldown
    @tag timeout: :infinity
    test "a hedged read loses no answer the serial read gets, #{cooldown} breaker cooldown",
         %{cooldown: cooldown} do
      first = env_integer("HEDGE_SEARCH_SEED", 1)
      cases = env_integer("HEDGE_HTTP_SEARCH_CASES", 12)
      assert cases > 0, "HEDGE_HTTP_SEARCH_CASES must be positive, got #{cases}"
      seeds = first..(first + cases - 1)//1

      tally =
        Enum.reduce(seeds, @tally, fn seed, tally ->
          {outcome, disagreement} = search(seed, cooldown)
          disagree = tally.disagree ++ List.wrap(disagreement)
          tally(outcome, %{tally | cases: tally.cases + 1, disagree: disagree})
        end)

      for disagreement <- tally.disagree,
          do: IO.puts("layers disagree: #{inspect(disagreement, limit: :infinity)}")

      for excuse <- tally.excused,
          do: IO.puts("excused over HTTP, #{cooldown} cooldown: #{inspect(excuse)}")

      IO.puts(
        "hedged read search over HTTP, #{cooldown} cooldown, " <>
          "seeds #{seeds.first}..#{seeds.last}: #{length(tally.lost)} lost, " <>
          "#{length(tally.excused)} excused, #{tally.gained} gained, " <>
          "#{tally.unsteady} lost once and not again, #{tally.cases} cases, " <>
          "#{length(tally.disagree)} where the simulated walk disagrees"
      )

      assert tally.cases == cases, "ran #{tally.cases} of #{cases} cases"
      assert tally.lost == [], Enum.map_join(tally.lost, "\n", &inspect(&1, limit: :infinity))
    end
  end

  # The first provider fails at 400 ms, the second answers at once but its circuit is open with
  # a 500 ms recovery, and the third fails at 700 ms. The hedge waits at the open circuit; when
  # the first attempt fails, nothing is in flight and the circuit is still open, so the walk
  # drops it and is never sent to it, as the serial read is.
  test "a hedged read gives the serial read's outcome when a circuit opens before the hedge" do
    open_until = {:blocked_until, 500, {:route, :walk_on}}

    fleet = [
      HedgeFleet.turn(0, {:failure, 0, :network_error, :fallback, %{}}, 400, :open),
      Map.put(HedgeFleet.turn(1, {:ok, 1}, 0, open_until), :circuit, true),
      HedgeFleet.turn(2, {:failure, 2, :network_error, :fallback, %{}}, 700, :open)
    ]

    serial = read(0, fleet, :serial)
    hedged = read(0, fleet, :hedged)

    assert serial.answered == nil
    assert hedged.answered == serial.answered
    assert Enum.map(serial.calls, &elem(&1, 0)) == [0, 2]
    assert Enum.map(hedged.calls, &elem(&1, 0)) == [0, 2]
  end

  test "a hedged read gives the serial read's answer when a steer reaches a refusal" do
    fleet = HedgeFleet.steer_to_refusal()
    serial = read(0, fleet, :serial)
    hedged = read(0, fleet, :hedged)
    simulated = simulate(fleet)
    runs = inspect(%{serial: serial, hedged: hedged, simulated: simulated}, limit: :infinity)

    assert serial.answered == 3, runs
    assert Enum.map(serial.calls, &elem(&1, 0)) == [0, 3], runs
    assert Enum.map(serial.denied, &elem(&1, 0)) == [2], runs
    assert [0, 1 | _later] = Enum.map(hedged.calls, &elem(&1, 0)), runs
    assert Enum.any?(hedged.denied, &match?({2, _at}, &1)), runs
    assert hedged.answered == serial.answered, runs
  end

  @agreement_cases 200
  @shown [:route, :kind, :gate, :delay, :head, :catchup, :circuit, :refusal]

  for arm <- [:serial, :hedged], cooldown <- [:short, :default] do
    @tag arm: arm, cooldown: cooldown, timeout: :infinity
    test "the simulated walk asks what the runner asks, #{arm}, #{cooldown} cooldown",
         %{arm: arm, cooldown: cooldown} do
      rows =
        Stream.iterate(1, &(&1 + 1))
        |> Stream.map(&{&1, HedgeFleet.draw(&1, cooldown).fleet})
        |> Stream.filter(fn {_seed, fleet} -> length(fleet) >= 3 end)
        |> Enum.take(@agreement_cases)
        |> Enum.map(fn {seed, fleet} ->
          agreement(seed, Enum.map(fleet, &%{&1 | instance: &1.route}), arm)
        end)

      differ = Enum.reject(rows, &(&1.asked_sim == &1.asked_http and &1.sim == &1.http))

      for row <- differ,
          do: IO.puts("AGREE #{arm} #{cooldown} differs: #{inspect(row, limit: :infinity)}")

      for row <- rows, row.refused_sim != row.refused_http do
        refusals = Map.take(row, [:seed, :refused_sim, :refused_http])
        IO.puts("AGREE #{arm} #{cooldown} refusals: #{inspect(refusals)}")
      end

      count = fn pick -> Enum.count(rows, pick) end

      IO.puts(
        "AGREE #{arm} #{cooldown}: #{length(rows)} cases " <>
          "(#{count.(&(&1.size == 3))} of 3, #{count.(&(&1.size == 4))} of 4), " <>
          "#{length(rows) - length(differ)} agree, " <>
          "#{count.(&(&1.asked_sim != &1.asked_http))} asked differently, " <>
          "#{count.(&(&1.sim != &1.http))} answered differently, " <>
          "#{count.(&(&1.refused_sim != &1.refused_http))} refused differently; " <>
          "features #{inspect(features(rows))}, among differing #{inspect(features(differ))}"
      )
    end
  end

  defp agreement(seed, fleet, arm) do
    http = read(seed, fleet, arm)

    run =
      case arm do
        :serial -> EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
        :hedged -> EngineSimulation.run(@spare, @deadline, fleet, hedged_walk())
      end

    {_recovery, circuits} = circuits(fleet)

    %{
      seed: seed,
      size: length(fleet),
      asked_sim: Enum.map(run.sends, &elem(&1, 1)),
      asked_http: Enum.map(http.calls, &elem(&1, 0)),
      sim: answer(HedgeFleet.served(fleet, run)),
      http: http.answered,
      refused_sim:
        Enum.uniq(Enum.sort(for {_at, {:refused, r}} <- run.log, r not in circuits, do: r)),
      refused_http: Enum.uniq(Enum.sort(Enum.map(http.denied, &elem(&1, 0)))),
      steered: Enum.any?(run.log, &steer?/1),
      clears: Enum.any?(fleet, &match?(%{gate: {:blocked_until, _, _}}, &1)),
      circuit: Enum.any?(fleet, &Map.get(&1, :circuit, false)),
      arrives: Enum.any?(fleet, &match?(%{catchup: {at, _, _}} when at < @deadline, &1)),
      fleet: Enum.map(fleet, &Map.take(&1, @shown))
    }
  end

  defp hedged_walk, do: HedgeFleet.walk(hedge_after: @hedge_after)

  defp steer?({_at, {:dispatch, _id, _role, {:next, {:fallback, {:steered, _, _}}}, _, _}}),
    do: true

  defp steer?(_entry), do: false

  defp features(rows) do
    for key <- [:steered, :clears, :circuit, :arrives],
        into: %{},
        do: {key, Enum.count(rows, &Map.fetch!(&1, key))}
  end

  defp search(seed, cooldown) do
    %{fleet: fleet} = HedgeFleet.draw(seed, cooldown)
    fleet = Enum.map(fleet, &%{&1 | instance: &1.route})
    {outcome, answers} = compare(seed, fleet)
    simulated = simulate(fleet)

    disagreement =
      if simulated != answers,
        do: %{seed: seed, simulated: simulated, http: answers, fleet: fleet}

    outcome =
      case outcome do
        {:lost, nil} when length(fleet) < 3 ->
          {:lost, %{seed: seed, fleet: fleet}}

        {:lost, nil} ->
          case compare(seed, fleet) do
            {{:lost, nil}, _answers} -> {:lost, %{seed: seed, fleet: fleet}}
            {{:lost, excuse}, _answers} -> excused(seed, excuse)
            _outcome -> :unsteady
          end

        {:lost, excuse} ->
          excused(seed, excuse)

        outcome ->
          outcome
      end

    {outcome, disagreement}
  end

  defp excused(seed, {route, name, why}),
    do: {:excused, %{seed: seed, route: route, replay: name, why: why}}

  defp tally({:lost, example}, tally), do: %{tally | lost: tally.lost ++ [example]}
  defp tally({:excused, excuse}, tally), do: %{tally | excused: tally.excused ++ [excuse]}
  defp tally(:unsteady, tally), do: %{tally | unsteady: tally.unsteady + 1}
  defp tally(:gained, tally), do: %{tally | gained: tally.gained + 1}
  defp tally(:same, tally), do: tally

  defp compare(seed, fleet) do
    serial = read(seed, fleet, :serial)
    hedged = read(seed, fleet, :hedged)

    outcome =
      case {serial.answered, hedged.answered} do
        {answered, nil} when answered != nil -> {:lost, excuse(seed, fleet, serial, hedged)}
        {nil, answered} when answered != nil -> :gained
        _same -> :same
      end

    {outcome, {serial.answered, hedged.answered}}
  end

  # The provider each simulated walk served its answer from, or nil.
  defp simulate(fleet) do
    serial = EngineSimulation.run(@serial, @deadline, fleet, HedgeFleet.walk())
    options = HedgeFleet.walk(hedge_after: @hedge_after)
    hedged = EngineSimulation.run(@spare, @deadline, fleet, options)
    {answer(HedgeFleet.served(fleet, serial)), answer(HedgeFleet.served(fleet, hedged))}
  end

  defp answer({:answer, route}), do: route
  defp answer(:error), do: nil

  # The first replay, as the provider, the replay's name and why it counts, of a change on the
  # serial read's path that leaves the serial read without an answer.
  defp excuse(seed, fleet, serial, hedged) when length(fleet) >= 3 do
    path = Enum.map(serial.calls ++ serial.denied, &elem(&1, 0))

    Enum.find_value(fleet, fn upstream ->
      if upstream.route in path do
        Enum.find_value(HedgeFleet.replays(upstream, @deadline), fn {name, unchanged} ->
          fleet = List.replace_at(fleet, upstream.route, unchanged)

          cond do
            read(seed, fleet, :serial).answered != nil -> nil
            upstream.route != serial.answered -> {upstream.route, name, :another_provider}
            tried_before?(hedged, upstream, name) -> {upstream.route, name, :own_tried_before}
            true -> nil
          end
        end)
      end
    end)
  end

  defp excuse(_seed, _fleet, _serial, _hedged), do: nil

  defp tried_before?(hedged, %{route: route} = upstream, name) do
    at = HedgeFleet.changed_at(upstream, name)

    Enum.any?(hedged.denied, &match?({^route, denied_at} when denied_at < at, &1)) or
      Enum.any?(hedged.calls, &match?({^route, started, _, :missing} when started < at, &1))
  end

  defp read(seed, fleet, arm) do
    chain = 1_000_000_000 + System.unique_integer([:positive, :monotonic])
    tag = "search-#{seed}-#{arm}-#{System.unique_integer([:positive])}"
    arrived = :atomics.new(length(fleet), [])
    observer = self()

    specs =
      for upstream <- fleet do
        %{
          id: "#{tag}-#{upstream.route}",
          priority: 10 * (upstream.route + 1),
          behavior: behaviour(upstream, {tag, upstream.route}, arrived, observer)
        }
      end

    {recovery, circuits} = circuits(fleet)
    with_recovery(recovery, fn -> setup_providers(specs, chain: chain) end)
    instances = for upstream <- fleet, do: instance(chain, tag, upstream)
    if arm == :serial, do: Enum.each(Enum.zip(fleet, instances), &measure(chain, tag, &1))

    for {upstream, instance} <- Enum.zip(fleet, instances) do
      if upstream.head, do: :ok = plant(chain, instance, upstream.head)

      if upstream.route in circuits do
        CircuitBreaker.open({instance, :http})
        assert CircuitBreaker.get_state({instance, :http}).state == :open
      end
    end

    for {upstream, instance} <- Enum.zip(fleet, instances),
        do: assert_warm(chain, "#{tag}-#{upstream.route}", instance)

    now = System.monotonic_time(:millisecond)

    for %{route: route} = upstream <- fleet,
        route not in circuits,
        until <- [denied_until(upstream)],
        until != nil,
        do: :persistent_term.put({DeniesUntil, "#{tag}-#{route}"}, {now + until, observer})

    arrivals =
      for {%{catchup: {at, head, _result}} = upstream, instance} <- Enum.zip(fleet, instances) do
        spawn(fn ->
          Process.sleep(at)
          Registry.put_height(chain, instance, head, :http, %{})
          :atomics.put(arrived, upstream.route + 1, 1)
        end)
      end

    options = %RequestOptions{
      profile: "public",
      strategy: :priority,
      timeout_ms: @deadline,
      request_origin: :client
    }

    result = RequestPipeline.execute_via_channels(chain, "eth_getBalance", @balance, options)
    run = observe(tag, now, %{calls: [], denied: []})

    Enum.each(arrivals, &Process.exit(&1, :kill))
    for upstream <- fleet, do: :persistent_term.erase({DeniesUntil, "#{tag}-#{upstream.route}"})
    ChainHelper.remove_chain("public", chain)

    if arm == :serial,
      do: assert(beside(run) == [], "the serial read sent beside a live attempt: #{inspect(run)}")

    %{calls: run.calls, denied: run.denied, answered: answered(result, run.calls)}
  end

  # A head observed 100 ms before the read, so the runner credits it with one block throughout.
  defp plant(chain, instance, head) do
    observed_at = System.system_time(:millisecond) - 100
    Registry.put_height_at(chain, instance, head, observed_at, :http, %{})
  end

  defp measure(chain, tag, {upstream, instance}) do
    provider_id = "#{tag}-#{upstream.route}"
    now = System.monotonic_time(:microsecond)

    for offset <- 0..2 do
      event = measured(chain, provider_id, instance, now + offset)
      assert :ok = AttemptProjection.apply_control(event)
    end
  end

  defp measured(chain, provider_id, instance, at) do
    identity =
      AttemptIdentity.new(
        request_id: "measured-#{provider_id}",
        attempt_id: "measured-#{provider_id}-#{at}",
        profile: "public",
        chain_id: chain,
        upstream_instance_id: instance,
        transport: :http,
        route_generation: Catalog.active_generation(),
        circuit_scope: :broad,
        circuit_epoch: 1,
        execution_safety: :replay_safe,
        routing_intent: "priority",
        workload_key: Workload.encode(Workload.for_request(:client, "eth_getBalance")),
        request_budget_ms: @deadline,
        candidate_admission_count: 1,
        dispatch_count: 1
      )

    fact = AttemptTerminal.Response.new(identity, :success, @measured_us)
    %{AttemptProjection.new(fact, provider_id, "eth_getBalance") | emitted_at_us: at}
  end

  # The start of each call or denial that falls while an earlier call is still live for the
  # runner: before it ends and before its cutoff. A first send that has a fallback, the only kind
  # that can hedge, is cut at a share of the time left; later sends run to the deadline.
  defp beside(run) do
    calls = Enum.sort_by(run.calls, &elem(&1, 1))

    live =
      for {{_index, started, ended, _reply}, n} <- Enum.with_index(calls),
          do: {started, min(ended || @deadline, cutoff(n, started))}

    starts = Enum.map(calls ++ run.denied, &elem(&1, 1))
    for at <- starts, {started, until} <- live, at > started + @slack, at < until - @slack, do: at
  end

  defp cutoff(0, started), do: started + div((@deadline - started) * @first_share, 100)
  defp cutoff(_n, _started), do: @deadline

  # A running node has every provider's HTTP channel open before a read, and the steer looks
  # ahead only through open channels.
  defp assert_warm(chain, provider_id, instance) do
    assert [{_key, %{instance_id: ^instance}}] =
             :ets.lookup(:transport_channel_cache, {"public", chain, provider_id, :http}),
           "#{provider_id} starts the read without an open HTTP channel"
  end

  defp instance(chain, tag, upstream),
    do: Catalog.lookup_instance_id("public", chain, "#{tag}-#{upstream.route}")

  # The circuits a read opens before it starts and the recovery they share. A circuit that
  # clears during the read sets it, and every other refusal is then by dispatch capacity.
  defp circuits(fleet) do
    case Enum.find(fleet, &match?(%{circuit: true, gate: {:blocked_until, _, _}}, &1)) do
      %{route: route, gate: {:blocked_until, at, _reason}} ->
        {at, [route]}

      nil ->
        {60_000, for(%{circuit: true, gate: {:blocked, _}, route: route} <- fleet, do: route)}
    end
  end

  defp with_recovery(recovery, fun) do
    original = Application.get_env(:lasso, :circuit_breaker)
    Application.put_env(:lasso, :circuit_breaker, recovery_timeout: recovery)

    try do
      fun.()
    after
      if original,
        do: Application.put_env(:lasso, :circuit_breaker, original),
        else: Application.delete_env(:lasso, :circuit_breaker)
    end
  end

  defp denied_until(%{gate: {:blocked_until, at, _reason}}), do: at
  defp denied_until(%{gate: {:blocked, _reason}}), do: 60_000
  defp denied_until(%{refusal: {:budget, _retry}}), do: 60_000
  defp denied_until(_upstream), do: nil

  # The provider whose reply the read returned, counting a revert as an answer.
  defp answered({:ok, _result, _ctx}, calls), do: first_ended(calls, :ok)
  defp answered({:error, %{code: 3}, _ctx}, calls), do: first_ended(calls, :revert)
  defp answered(_result, _calls), do: nil

  defp first_ended(calls, reply) do
    case Enum.sort(for {index, _started, ended, ^reply} <- calls, do: {ended, index}) do
      [{_ended, index} | _rest] -> index
      [] -> :unknown
    end
  end

  # Collects the read's calls in the order they started and its denials, waiting for calls still
  # running to end.
  defp observe(tag, now, run) do
    pending? = Enum.any?(run.calls, &match?({_index, _started, nil, nil}, &1))

    receive do
      {:call_started, ^tag, index, at} ->
        observe(tag, now, %{run | calls: run.calls ++ [{index, at - now, nil, nil}]})

      {:call_ended, ^tag, index, at, reply} ->
        open = Enum.find_index(run.calls, &match?({^index, _started, nil, nil}, &1))

        calls =
          List.update_at(run.calls, open, fn {^index, started, nil, nil} ->
            {index, started, at - now, reply}
          end)

        observe(tag, now, %{run | calls: calls})

      {:call_started, _earlier, _index, _at} ->
        observe(tag, now, run)

      {:call_ended, _earlier, _index, _at, _reply} ->
        observe(tag, now, run)

      {:denied, provider_id, at} ->
        if String.starts_with?(provider_id, tag <> "-") do
          index = provider_id |> String.split("-") |> List.last() |> String.to_integer()
          observe(tag, now, %{run | denied: run.denied ++ [{index, at - now}]})
        else
          observe(tag, now, run)
        end
    after
      if(pending?, do: @hang + 500, else: 100) -> run
    end
  end

  # A provider with no head gives no head evidence: its head probe fails.
  defp behaviour(upstream, call, arrived, observer) do
    {:conditional,
     fn
       "eth_blockNumber", _params, _state ->
         case head(upstream, arrived) do
           nil -> {:error, %{code: -32_000, message: "internal error"}}
           head -> {:ok, "0x" <> Integer.to_string(head, 16)}
         end

       "eth_chainId" = method, params, state ->
         MockProviderBehavior.execute_behavior(:healthy, method, params, state)

       _method, _params, _state ->
         call(upstream, call, arrived, observer)
     end}
  end

  defp arrived?(arrived, %{route: route}), do: :atomics.get(arrived, route + 1) == 1

  defp head(%{catchup: {_at, head, _result}} = upstream, arrived) do
    if arrived?(arrived, upstream), do: head, else: upstream.head
  end

  defp head(upstream, _arrived), do: upstream.head

  defp answer(%{catchup: {_at, _head, result}} = upstream, arrived) do
    if arrived?(arrived, upstream), do: result, else: upstream.result
  end

  defp answer(upstream, _arrived), do: upstream.result

  # Like the simulated walk, a provider the block reaches answers a call that starts after it.
  defp call(upstream, {tag, index}, arrived, observer) do
    send(observer, {:call_started, tag, index, System.monotonic_time(:millisecond)})

    {label, reply} = reply(answer(upstream, arrived))

    Process.sleep(if label == :hang, do: @hang, else: upstream.delay)
    send(observer, {:call_ended, tag, index, System.monotonic_time(:millisecond), label})
    reply
  end

  defp reply({:ok, _route}), do: {:ok, {:ok, "0x1"}}
  defp reply(:hang), do: {:hang, wire_error(-32_000, "internal error")}

  defp reply({:failure, _route, :block_not_available, _, _}),
    do: {:missing, wire_error(-32_000, "header not found")}

  defp reply({:failure, _route, :network_error, _, _}),
    do: {:fail, wire_error(-32_000, "internal error")}

  defp reply({:failure, _route, :execution_revert, _, _}),
    do: {:revert, wire_error(3, "execution reverted", "0x")}

  defp reply({:failure, _route, :invalid_params, _, _}),
    do: {:terminal, wire_error(-32_602, "invalid params")}

  # The error the HTTP transport makes of a JSON-RPC error body, which the mock passes through.
  defp wire_error(code, message, data \\ nil) do
    body = %{"error" => %{"code" => code, "message" => message, "data" => data}}
    {:error, JError.from(body, transport: :http)}
  end

  defp env_integer(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
