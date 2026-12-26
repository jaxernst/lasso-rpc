defmodule Lasso.Test.LearningReviewScenarios do
  @moduledoc false

  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Learners.{HistoricalDepth, SpanBracket}
  alias Lasso.Test.EngineSimulation
  alias LassoCore.Rank

  @now 1_700_000_000_000
  @policy %{settle: :first_accepted, max_sends: 3, hedge_after_us: :none}

  def span(rows, constraint \\ :block_range) do
    initial = SpanBracket.init({"primary", :client_logs, :logs})

    Enum.reduce(rows, initial, fn {offset, kind, value}, state ->
      at = @now + offset
      evidence = build(at, kind, "eth_getLogs", :client_logs, {:logs_span, :number, 0})
      evidence = %{evidence | shape_value: value, constraint_kind: constraint}
      SpanBracket.observe(state, evidence, at)
    end)
  end

  def history(rows, resource \\ :state) do
    Enum.reduce(rows, HistoricalDepth.init({"primary", partition(resource), resource}), fn
      {offset, kind, age, height}, state ->
        observe_history(state, resource, @now + offset, kind, age, height)
    end)
  end

  def span_hint(state, offset \\ 1_000),
    do: SpanBracket.hints(state, {:span_limit, :logs}, @now + offset)

  def history_hint(state, resource, offset \\ 1_000),
    do: HistoricalDepth.reconcile(state, nil, resource, @now + offset)

  def checkpoint_span(state, offset \\ 1_000) do
    {:ok, bytes} = SpanBracket.encode(state)
    {:ok, restored} = SpanBracket.decode(bytes, @now + offset)
    restored
  end

  def merge_span(a, b), do: SpanBracket.merge(a, b, @now + 1_000)
  def merge_history(a, b), do: HistoricalDepth.merge(a, b, @now + 1_000)

  # The request is replay-safe and all routes are declared eligible. The fixture
  # supplies which would answer even when the learned order skips that route.
  def probe(primary, peers, deferred?) do
    routes = [
      {"primary", primary} | Enum.with_index(peers, fn kind, n -> {"peer-#{n + 1}", kind} end)
    ]

    entries =
      Enum.with_index(routes, fn {route, kind}, priority ->
        candidate = %{
          route: route,
          delay: if(priority == 0, do: 20_000, else: 60_000),
          gate: :open,
          result: result(route, kind)
        }

        {candidate, priority, :http}
      end)

    {order, _, _} =
      entries
      |> Rank.by_priority()
      |> Enum.map(fn candidate -> {candidate, 0, candidate.route == "primary" and deferred?} end)
      |> Rank.precedence()

    trace = EngineSimulation.run(@policy, 600_000, order)
    routes = Enum.map(trace.sends, &elem(&1, 1))

    {elapsed_us, terminal} =
      Enum.find_value(trace.log, fn
        {at, {:finish, outcome}} -> {at, outcome}
        _ -> nil
      end)

    success? =
      case terminal.reply do
        {:attempt, id} ->
          Enum.any?(trace.log, fn {_, event} ->
            match?({:event, {:result, ^id, {:ok, _}}}, event)
          end)

        _ ->
          false
      end

    %{
      routes: routes,
      success?: success?,
      elapsed_us: elapsed_us,
      reply: terminal.reply,
      lost_to_deferral?: primary == :success and not success? and "primary" not in routes
    }
  end

  def bursty(probability, cadence_ms, reads_per_burst, peers \\ [:success]) do
    random = :rand.seed_s(:exsss, {111, 222, 333})
    state = history([{-1_000, :success, 1_000, {9_000, 9_000}}])

    zero = %{
      requests: 0,
      successes: 0,
      sends: 0,
      refused_sends: 0,
      refusal_us: 0,
      skipped: 0,
      lost_to_deferral: 0
    }

    for burst <- 0..119, member <- 0..(reads_per_burst - 1), reduce: {state, random, zero} do
      {state, rng, measure} ->
        offset = burst * cadence_ms + member * 1_000
        {draw, rng} = :rand.uniform_s(rng)
        primary = if(draw <= probability, do: :success, else: :archival)

        deferred? =
          case history_hint(state, :state, offset) do
            nil -> false
            hint -> HistoricalDepth.unavailable?(hint, 1_000, {9_000, 9_000})
          end

        query = probe(primary, peers, deferred?)
        sent? = "primary" in query.routes
        refused? = sent? and primary == :archival

        state =
          if sent?,
            do: observe_history(state, :state, @now + offset, primary, 1_000, {9_000, 9_000}),
            else: state

        {state, rng,
         %{
           requests: measure.requests + 1,
           successes: measure.successes + count(query.success?),
           sends: measure.sends + length(query.routes),
           refused_sends: measure.refused_sends + count(refused?),
           refusal_us: measure.refusal_us + 20_000 * count(refused?),
           skipped: measure.skipped + count(not sent?),
           lost_to_deferral: measure.lost_to_deferral + count(query.lost_to_deferral?)
         }}
    end
    |> elem(2)
  end

  defp result(route, :success), do: {:ok, route}
  defp result(route, :terminal), do: {:failure, route, :invalid_params, :terminal, %{}}
  defp result(route, kind), do: {:failure, route, kind, :fallback, %{}}

  defp observe_history(state, resource, at, kind, age, height) do
    method = if resource == :logs, do: "eth_getLogs", else: "eth_getBalance"
    evidence = build(at, kind, method, partition(resource), {:historical_age, resource, 10})

    evidence = %{
      evidence
      | historical_age: age,
        historical_height: height,
        historical_resource: resource,
        constraint_kind: if(kind == :success, do: nil, else: :archival)
    }

    HistoricalDepth.observe(state, evidence, at)
  end

  defp build(at, kind, method, partition, shape) do
    struct(Evidence, %{
      method: method,
      partition: partition,
      shape: shape,
      epoch: 0,
      observed_at_ms: at,
      request_nonce: Integer.to_string(at),
      outcome: if(kind == :success, do: :success, else: :application_error),
      qualification: :accepted,
      result_verification: :non_empty
    })
  end

  defp partition(:logs), do: :client_logs
  defp partition(:state), do: :client_state
  defp count(true), do: 1
  defp count(false), do: 0
end
