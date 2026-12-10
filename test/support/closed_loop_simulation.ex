defmodule Lasso.Test.ClosedLoopSimulation do
  @moduledoc false

  alias Lasso.RPC.ProviderKnowledge.Evidence

  alias Lasso.RPC.ProviderKnowledge.Learners.{
    HistoricalDepth,
    MethodRefusal,
    OutcomeStatistics,
    SpanBracket
  }

  alias Lasso.Test.EngineSimulation
  alias LassoCore.{Budget, Rank}

  @learners [MethodRefusal, SpanBracket, HistoricalDepth, OutcomeStatistics]
  @measured [:method, :logs, :history]
  @policy %{settle: :first_accepted, max_sends: 3, hedge_after_us: :none}
  @deadline 100_000
  @epoch_ms 1_700_000_000_000
  @recovery_rounds 65
  @recovery_at 60_000
  @rates_weight 64

  def run(seed) do
    random = :rand.seed_s(:exsss, {seed, seed * 3, seed * 5})

    state = %{
      seed: seed,
      random: random,
      knowledge: %{},
      attempts: %{},
      historical_log_evictions: 0,
      failure_counts: Map.new(@measured, &{&1, 0}),
      last_failure: %{},
      recovered: %{},
      routes_used: MapSet.new(),
      deadline_exhaustions: 0,
      requests: 0,
      refusal_sends: 0,
      refusal_us: 0,
      trace: [],
      feature_traces: %{}
    }

    requests(seed)
    |> Enum.with_index(1)
    |> Enum.reduce(state, fn {{phase, kind, offset}, nonce}, acc ->
      request(acc, phase, kind, offset, nonce)
    end)
  end

  defp requests(seed) do
    method_warmup = for n <- 1..(1 + rem(seed, 3)), do: {:warm, :method, 2_000 + n * 500}

    warm =
      [{:warm, :wide_logs, 500}, {:warm, :wide_logs, 1_000}] ++
        method_warmup ++ [{:warm, :recent, 5_000}]

    fault =
      for round <- 1..30,
          {kind, slot} <- Enum.with_index([:method, :logs, :history, :ordinary, :recent]) do
        {:fault, kind, 6_000 + round * (350 + rem(seed, 127)) + slot * 40}
      end

    special = [
      {:fault, :spent_deadline, 40_000},
      {:fault, :late_cancel, 41_000},
      {:fault, :pinned, 42_000},
      {:fault, :head, 43_000},
      {:fault, :declared_pin, 44_000},
      {:fault, :declared_history_pin, 45_000}
    ]

    recovery =
      for round <- 0..(@recovery_rounds - 1),
          {kind, slot} <- Enum.with_index([:method, :logs, :history, :ordinary, :recent]) do
        {:recovery, kind, @recovery_at + round * 60_000 + slot * (100 + rem(seed, 31))}
      end

    backfill =
      for n <- 1..132,
          do: {:recovery, :backfill, @recovery_at + @recovery_rounds * 60_000 + n * 100}

    warm ++ fault ++ special ++ recovery ++ backfill
  end

  defp request(state, phase, kind, offset, nonce) do
    {word, random} = :rand.uniform_s(10_000, state.random)
    query = describe(phase, kind, @epoch_ms + offset, nonce, word)
    candidates = Enum.filter(fleet(query), &(is_nil(query.pin) or query.pin == &1.route))
    {order, random} = rank(candidates, state, query, random)

    run =
      EngineSimulation.run(@policy, @deadline, order,
        minimum_send_us: Budget.minimum_attempt_ms() * 1_000,
        abort_at: if(kind == :late_cancel, do: 1_000)
      )

    {before_finish, [{ended, {:finish, terminal}} | _]} =
      Enum.split_while(run.log, fn {_at, entry} -> not match?({:finish, _}, entry) end)

    reports = reports(before_finish, run.sends)
    observations = observations(reports, query)
    tried = Enum.map(run.sends, &elem(&1, 1))
    trace = {offset, phase, kind, Enum.map(order, & &1.route), tried, terminal.reply}
    state = %{state | random: random, trace: Enum.take([trace | state.trace], 10)}

    state =
      if kind in @measured do
        update_in(state.feature_traces, fn traces ->
          Map.update(traces, {phase, kind}, [trace], &Enum.take([trace | &1], 6))
        end)
      else
        state
      end

    check!(state, ended <= @deadline and length(tried) <= @policy.max_sends, "request budget")
    eligible = for route <- candidates, route.params == :ok, do: route.route
    check!(state, Enum.all?(tried, &(&1 in eligible)), "declared limit or pin")

    completed = Enum.any?(reports, &match?({:ok, _}, &1.result))
    spent_deadline = terminal.ending == :deadline and length(tried) > 0
    aborted = kind == :late_cancel
    untried_eligible = Enum.any?(eligible, &(&1 not in tried))

    check!(
      state,
      completed or aborted or spent_deadline or not untried_eligible,
      "exhausted while an eligible route still had time"
    )

    expected_ids = Enum.map(reports, & &1.id)

    check!(
      state,
      Enum.map(observations, &elem(&1, 0)) == expected_ids,
      "evidence crossed the completion boundary"
    )

    state =
      Enum.reduce(observations, state, fn {_id, evidence}, acc ->
        %{
          acc
          | knowledge: learn(acc.knowledge, evidence),
            attempts: project_attempt(acc.attempts, evidence),
            historical_log_evictions:
              acc.historical_log_evictions + log_eviction(acc.knowledge, evidence)
        }
      end)

    successful = for %{route: route, result: {:ok, _}} <- reports, do: route

    state =
      %{
        state
        | routes_used: Enum.reduce(successful, state.routes_used, &MapSet.put(&2, &1)),
          deadline_exhaustions:
            state.deadline_exhaustions + if(spent_deadline and untried_eligible, do: 1, else: 0),
          requests: state.requests + 1,
          refusal_sends: state.refusal_sends + Enum.count(reports, &refused?/1),
          refusal_us:
            state.refusal_us +
              Enum.sum(for report <- reports, refused?(report), do: report.at - report.started)
      }

    measure(state, query, tried, successful, offset)
  end

  defp measure(state, %{phase: :fault, kind: kind}, tried, _successful, offset)
       when kind in @measured do
    if "primary" in tried do
      state
      |> put_in([:last_failure, kind], offset)
      |> put_in([:feature_traces, {:last_failure, kind}], [hd(state.trace)])
      |> update_in([:failure_counts, kind], &(&1 + 1))
    else
      state
    end
  end

  defp measure(state, %{phase: :recovery, kind: kind}, _tried, successful, offset)
       when kind in @measured do
    if "primary" in successful,
      do: %{state | recovered: Map.put_new(state.recovered, kind, offset - @recovery_at)},
      else: state
  end

  defp measure(state, _query, _tried, _successful, _offset), do: state

  defp describe(phase, kind, now, nonce, word) do
    {method, partition, shape, span, age} =
      case kind do
        :method ->
          {"eth_getCode", :client_state, {:historical_age, :state, :unknown}, nil, nil}

        :wide_logs ->
          {"eth_getLogs", :client_logs, {:logs_span, :number, 8}, 500, nil}

        kind when kind in [:logs, :declared_pin] ->
          {"eth_getLogs", :client_logs, {:logs_span, :number, 7}, 160, nil}

        kind when kind in [:history, :declared_history_pin] ->
          {"eth_getBalance", :client_state, {:historical_age, :state, 10}, nil, 1_200}

        :recent ->
          {"eth_getBalance", :client_state, {:historical_age, :state, 4}, nil, 16 + rem(word, 8)}

        :backfill ->
          {"eth_getLogs", :client_logs, {:logs_span, :number, 4}, 16, 10_000}

        _ ->
          {"eth_blockNumber", :client_basic, :other, nil, nil}
      end

    head = 1_000_000 + nonce * 17

    %{
      phase: phase,
      kind: kind,
      now: now,
      nonce: nonce,
      word: word,
      method: method,
      partition: partition,
      shape: shape,
      span: span,
      age: age,
      height: if(age, do: {head - age, head - age + (span || 1) - 1}),
      resource: if(age, do: if(span, do: :logs, else: :state)),
      pin: pin(kind)
    }
  end

  defp pin(:pinned), do: "backup"
  defp pin(:backfill), do: "primary"
  defp pin(:declared_pin), do: "lagging"
  defp pin(:declared_history_pin), do: "lagging"
  defp pin(_), do: nil

  defp fleet(query) do
    for {route, priority, latency} <- [
          {"primary", 1, 7_000},
          {"backup", 2, 12_000},
          {"lagging", 3, 24_000}
        ] do
      latency = latency + rem(query.word + priority, 3_000)
      declared_span = if(route == "lagging", do: 40, else: 600)
      declared_age = if(route == "lagging", do: 800, else: 20_000)
      exceeds_span? = query.span && query.span > declared_span
      exceeds_age? = query.age && query.age > declared_age

      %{
        route: route,
        priority: priority,
        delay: latency,
        gate: :open,
        params: if(exceeds_span? || exceeds_age?, do: {:rejected, :declared}, else: :ok),
        result: result(route, query)
      }
    end
  end

  defp result("primary", %{phase: :warm, kind: :wide_logs}),
    do: failure("primary", :log_range_limit)

  defp result("primary", %{phase: :fault, kind: :logs}), do: failure("primary", :log_range_limit)

  defp result("primary", %{phase: :fault, kind: :method}),
    do: failure("primary", :method_not_found)

  defp result("primary", %{phase: :fault, kind: :history}), do: failure("primary", :archival)

  defp result("primary", %{phase: :fault, kind: :ordinary, word: word}) when rem(word, 5) < 3,
    do: failure("primary", :rate_limit)

  defp result("lagging", %{phase: :fault, kind: :ordinary, word: word}) when rem(word, 7) == 0,
    do: failure("lagging", :provider_error)

  defp result("primary", %{kind: :spent_deadline}), do: failure("primary", :rate_limit)
  defp result("backup", %{kind: :spent_deadline}), do: :hang
  defp result(route, _query), do: {:ok, route}

  defp failure(route, category), do: {:failure, route, category, :fallback, %{}}

  defp rank(candidates, state, query, random) do
    {base, random} =
      if query.kind == :ordinary do
        groups =
          Enum.map(candidates, fn route ->
            {rate, _} = Map.get(state.attempts, {route.route, query.partition}, {nil, nil})
            [{route, if(rate == nil, do: :none, else: {:some, rate})}]
          end)

        {draws, next} =
          Enum.map_reduce(1..(2 * length(groups)), random, fn _, rng -> :rand.uniform_s(rng) end)

        ordered = Rank.by_instance(groups, draws)

        tiers =
          Rank.tiers(
            Enum.map(ordered, fn route ->
              {_, until} = Map.get(state.attempts, {route.route, query.partition}, {nil, nil})
              {route, :closed, is_integer(until) and until > query.now}
            end)
          )

        {List.flatten(tiers), next}
      else
        {Rank.by_priority(Enum.map(candidates, &{&1, &1.priority, :http})), random}
      end

    {ranked, _, _} =
      base
      |> Enum.map(fn route ->
        head_class = if query.kind == :head and route.route == "lagging", do: 2, else: 0
        deferred = is_nil(query.pin) and deferred?(route.route, state.knowledge, query)
        {Map.put(route, :refused?, deferred and query.kind == :method), head_class, deferred}
      end)
      |> Rank.precedence()

    {ranked, random}
  end

  defp deferred?(route, knowledge, %{kind: :method} = query) do
    hints(
      knowledge,
      MethodRefusal,
      {route, query.partition, query.method},
      {:method_refusal, query.method},
      query.now
    ) != []
  end

  defp deferred?(route, knowledge, %{span: span} = query) when is_integer(span) do
    Enum.any?(
      hints(
        knowledge,
        SpanBracket,
        {route, query.partition, :logs},
        {:span_limit, :logs},
        query.now
      ),
      &(&1.value <= span)
    )
  end

  defp deferred?(route, knowledge, %{age: age} = query) when is_integer(age) do
    case Map.get(knowledge, {HistoricalDepth, {route, query.partition, :state}}) do
      nil ->
        false

      state ->
        case HistoricalDepth.reconcile(state, nil, :state, query.now) do
          nil -> false
          hint -> HistoricalDepth.unavailable?(hint, age, query.height)
        end
    end
  end

  defp deferred?(_, _, _), do: false

  defp hints(knowledge, learner, key, query, now) do
    case Map.get(knowledge, {learner, key}) do
      nil -> []
      state -> learner.hints(state, query, now)
    end
  end

  defp reports(log, sends) do
    starts = Map.new(for {at, {:sent, id, _}} <- log, do: {id, at})

    sent =
      Map.new(Enum.with_index(sends, 1), fn {{id, route}, ordinal} -> {id, {route, ordinal}} end)

    for {at, {:event, {:result, id, result}}} <- log,
        {route, ordinal} <- [Map.get(sent, id)],
        match?({:ok, ^route}, result) or match?({:failure, ^route, _, _, _}, result),
        do: %{
          id: id,
          route: route,
          at: at,
          started: Map.fetch!(starts, id),
          ordinal: ordinal,
          result: result
        }
  end

  defp refused?(%{result: {:failure, _, cause, _, _}}),
    do: cause in [:method_not_found, :log_range_limit, :archival]

  defp refused?(_), do: false

  defp observations(reports, query) do
    Enum.map(reports, fn report -> {report.id, evidence(report, query)} end)
  end

  defp evidence(
         %{route: route, at: at, started: started, ordinal: ordinal, result: result},
         query
       ) do
    {outcome, error_category, code, constraint} =
      case result do
        {:ok, _} ->
          {:success, nil, nil, nil}

        {:failure, _, :method_not_found, _, _} ->
          {:application_error, :capability, -32_601, nil}

        {:failure, _, :log_range_limit, _, _} ->
          {:application_error, :capability, -32_000, :block_range}

        {:failure, _, :archival, _, _} ->
          {:application_error, :capability, -32_000, :archival}

        {:failure, _, :rate_limit, _, _} ->
          {:application_error, :quota, -32_005, :quota_exhaustion}

        {:failure, _, :provider_error, _, _} ->
          {:application_error, :provider_error, -32_000, nil}
      end

    %Evidence{
      subject: route,
      instance_id: route,
      provider_family: "simulation",
      profile_class: :custom,
      profile: "simulation",
      chain_id: 1,
      transport: :http,
      partition: query.partition,
      method: query.method,
      shape: query.shape,
      shape_value: query.span,
      outcome: outcome,
      error_category: error_category,
      error_code: code,
      constraint_kind: constraint,
      qualification: :accepted,
      result_verification: :non_empty,
      historical_age: query.age,
      historical_height: query.height,
      historical_resource: query.resource,
      latency_us: at - started,
      dispatch_certainty: :dispatched,
      execution_safety: :replay_safe,
      ordinal: ordinal,
      request_nonce: Integer.to_string(query.nonce),
      observed_at_ms: query.now + div(at, 1_000),
      dispatched_at_ms: query.now + div(started, 1_000),
      epoch: 0,
      origin_node: "sim"
    }
  end

  defp learn(rows, evidence) do
    rows
    |> learn_one(MethodRefusal, MethodRefusal.quota_key(evidence), evidence)
    |> then(fn rows ->
      Enum.reduce(@learners, rows, fn learner, acc ->
        learn_one(acc, learner, learner.key(evidence), evidence)
      end)
    end)
  end

  defp learn_one(rows, _learner, :skip, _evidence), do: rows

  defp learn_one(rows, learner, key, evidence) do
    current = Map.get_lazy(rows, {learner, key}, fn -> learner.init(key) end)
    Map.put(rows, {learner, key}, learner.observe(current, evidence, evidence.observed_at_ms))
  end

  defp log_eviction(rows, %Evidence{historical_resource: :logs} = evidence) do
    key = {HistoricalDepth, HistoricalDepth.key(evidence)}

    case Map.get(rows, key) do
      %{bracket: %{observations: observations}} ->
        if MapSet.size(observations) == 128, do: 1, else: 0

      nil ->
        0
    end
  end

  defp log_eviction(_, _), do: 0

  # This is the ordered HTTP attempt projection's EWMA and rate-limit expiry.
  # A rate limit does not enter the EWMA.
  defp project_attempt(attempts, %Evidence{error_category: :quota} = evidence) do
    key = {evidence.subject, evidence.partition}
    until = evidence.observed_at_ms + 1_000
    Map.update(attempts, key, {nil, until}, fn {rate, _} -> {rate, until} end)
  end

  defp project_attempt(attempts, evidence) do
    key = {evidence.subject, evidence.partition}
    target = if evidence.outcome == :success, do: 0.0, else: 1.0

    Map.update(attempts, key, {target / @rates_weight, nil}, fn {rate, until} ->
      rate = rate || 0.0
      {rate + (target - rate) / @rates_weight, until}
    end)
  end

  defp check!(state, condition, property) do
    unless condition do
      trace = state.trace |> Enum.reverse() |> Enum.map_join("\n", &inspect/1)
      raise "seed #{state.seed}, #{property}\n#{trace}"
    end
  end
end
