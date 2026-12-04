defmodule LeafParity.Cases do
  @moduledoc """
  Every exported function of the shell modules whose rules moved into the pure core, and the
  pipeline's private choices, each called on the inputs from `LeafParity.Inputs`.
  """

  import LeafParity.Inputs

  alias Lasso.Core.Support.{
    CircuitBreaker,
    ClaimAudit,
    ErrorClassification,
    ErrorClassifier,
    ErrorNormalizer,
    ErrorResolution,
    TransactionOutcome
  }

  alias Lasso.BlockPublication.Admission
  alias Lasso.Core.Request.{RequestOwner, TransactionConfirmation}
  alias Lasso.Core.Request.RequestOwner.AttemptCompletion
  alias Lasso.Core.Transport.{AttemptProtocol, UpstreamResponse}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.Transport.HTTP.Client.Finch, as: FinchAdapter
  alias Lasso.RPC.Transports.HTTP, as: HttpTransport
  alias Lasso.RPC.Transports.WebSocket, as: WsTransport
  alias Lasso.RPC.{ExecutionEnvelope, ExecutionFact, ExecutionProjector, ExecutionReducer}
  alias Lasso.RPC.MethodRegistry
  alias Lasso.RPC.ProviderKnowledge.Effects
  alias Lasso.RPC.Selection.SiblingLast
  alias Lasso.RPC.RequestAnalysis
  alias Lasso.Providers.CandidateListing
  alias Lasso.RPC.RoutingEvidence.Summary
  alias Lasso.RPC.{RoutingPlan, Selection}
  alias Lasso.RPC.Strategies.{BalancedFast, LoadBalanced, Priority}
  alias Lasso.RPC.RequestContext
  alias Lasso.RPC.{HeadPolicy, MissingBlock, NullRecovery, RequestPipeline}

  @modules [
    ExecutionEnvelope,
    MethodRegistry,
    ExecutionProjector,
    MissingBlock,
    NullRecovery,
    ClaimAudit,
    ErrorClassification,
    ErrorClassifier,
    ErrorNormalizer,
    ErrorResolution,
    TransactionOutcome,
    ExecutionFact,
    ExecutionReducer,
    AttemptProtocol,
    RequestAnalysis
  ]

  @events [
    [:lasso, :rpc, :missing_block, :final],
    [:lasso, :rpc, :missing_block, :original],
    [:lasso, :rpc, :missing_block, :missing],
    [:lasso, :rpc, :null_recovery, :decision],
    [:lasso, :rpc, :claim_audit, :decision],
    [:lasso, :rpc, :claim_audit, :census],
    [:lasso, :error_classification, :classified],
    [:lasso, :routing, :selection_exhausted],
    [:lasso, :rpc, :transaction_lookup]
  ]

  # Shell functions whose rules now sit in the core under the same name: a build without the
  # shell function calls the core's, and counts it among the shell module's exports.
  @moved %{
    MethodRegistry => {LassoCore.MethodKind, :all},
    RequestAnalysis =>
      {LassoCore.Analysis,
       [resources: 0, block_facts: 2, historical_height: 2, selector_class: 2]}
  }

  def record do
    exports =
      Map.new(@modules ++ [RequestPipeline], fn module ->
        functions =
          for {name, arity} <- own_functions(module) ++ moved_functions(module),
              not String.starts_with?(Atom.to_string(name), ["__", "leaf_"]),
              do: {name, arity}

        {module, Enum.uniq(functions)}
      end)

    cases = cases()
    covered = MapSet.new(cases, &elem(&1, 0))

    uncovered =
      for module <- @modules,
          {name, arity} <- exports[module],
          not MapSet.member?(covered, {module, name, arity}),
          do: {module, name, arity}

    %{
      exports: exports,
      uncovered: uncovered,
      cases:
        Map.new(cases, fn {key, inputs, fun} ->
          {key,
           inputs
           |> Enum.with_index()
           |> Enum.map(fn {input, position} ->
             mark({key, position})
             {position, input, observe(fn -> fun.(input) end)}
           end)}
        end)
    }
  end

  defp mark(position) do
    case Process.get(:leaf_capture) do
      nil -> :ok
      tracer -> send(tracer, {:case, position})
    end
  end

  defp own_functions(module) do
    if Code.ensure_loaded?(module), do: module.__info__(:functions), else: []
  end

  defp moved_functions(module) do
    case Map.fetch(@moved, module) do
      {:ok, {core, :all}} ->
        if own_functions(module) == [], do: core.__info__(:functions), else: []

      {:ok, {_core, functions}} ->
        functions -- own_functions(module)

      :error ->
        []
    end
  end

  defp call(module, name, args) do
    if Code.ensure_loaded?(module) and function_exported?(module, name, length(args)),
      do: apply(module, name, args),
      else: apply(elem(Map.fetch!(@moved, module), 0), name, args)
  end

  # The result, or the exception by type and message, with the telemetry the call emitted.
  defp observe(fun) do
    id = make_ref()
    Process.put(:leaf_events, [])
    :telemetry.attach_many(id, @events, &__MODULE__.event/4, nil)

    result =
      try do
        {:ok, normalize(fun.())}
      rescue
        error -> exception(error)
      catch
        kind, value -> {kind, normalize(value)}
      after
        :telemetry.detach(id)
      end

    {result, Process.get(:leaf_events) |> Enum.reverse() |> normalize()}
  end

  # Where a lookup or clause lives may move with a rule, so a missing clause compares by type
  # and a missing key by the key; a protocol's message lists the build's implementations.
  defp exception(%FunctionClauseError{}), do: {:raise, FunctionClauseError}
  defp exception(%KeyError{key: key}), do: {:raise, KeyError, normalize(key)}

  defp exception(%Protocol.UndefinedError{protocol: protocol, value: value}),
    do: {:raise, Protocol.UndefinedError, protocol, normalize(value)}

  defp exception(error), do: {:raise, error.__struct__, sorted_maps(Exception.message(error))}

  # An inspected map prints its atom keys in atom-table order, which follows what each build
  # happened to load first, so a message's flat maps compare with their entries sorted.
  defp sorted_maps(message) do
    Regex.replace(~r/%\{([^{}]*)\}/, message, fn _map, entries ->
      "%{" <> (entries |> String.split(", ") |> Enum.sort() |> Enum.join(", ")) <> "}"
    end)
  end

  @doc false
  def event(event, measurements, metadata, _config),
    do: Process.put(:leaf_events, [{event, measurements, metadata} | Process.get(:leaf_events)])

  # The branch keeps the budget and decision fields in the context's decision state; they are
  # compared where the leaf base keeps them. The machine's control state is left out by name,
  # and any other field fails the recording. The branch's lease ledger is left out: the leaf
  # base has none, and the differential records every release it performs.
  defp normalize(%{__struct__: RequestContext, request: request, started_at_us: start} = ctx) do
    {budget, decisions} =
      case request do
        %{budget: budget} -> {budget, decisions(request)}
        nil -> {nil, decisions(LassoCore.Request.new(nil))}
      end

    decisions =
      case decisions do
        %{budget_retry_at_ms: at_ms} when is_integer(at_ms) ->
          %{decisions | budget_retry_at_ms: at_ms + Integer.floor_div(start, 1_000)}

        decisions ->
          decisions
      end

    envelope =
      if is_map(budget) and is_integer(start),
        do: Lasso.RPC.BudgetView.envelope(ctx.request_id, start, budget),
        else: budget

    ctx
    |> Map.drop([:request, :started_at_us, :leases])
    |> Map.merge(decisions)
    |> Map.put(:execution_envelope, envelope)
    |> normalize()
  end

  defp decisions(request) do
    compared = Lasso.Test.Differential.Encode.decision_fields()
    machine = Lasso.Test.Differential.Encode.machine_fields()

    case Map.keys(request) -- [:budget | compared ++ machine] do
      [] ->
        Map.take(request, compared)

      unlisted ->
        raise "request fields #{inspect(unlisted)} are neither compared nor machine-only"
    end
  end

  # An envelope's nonce is drawn per build; references and processes differ per VM.
  defp normalize(%{execution_nonce: _} = map),
    do: map |> Map.put(:execution_nonce, :nonce) |> normalize_map()

  # The reducer's observation keys index its observations by their encoding; base had no index.
  defp normalize(%{__struct__: ExecutionReducer} = reducer),
    do: reducer |> Map.delete(:observation_keys) |> normalize_map()

  defp normalize(%_{} = struct), do: normalize_map(struct)
  defp normalize(map) when is_map(map), do: normalize_map(map)
  defp normalize(list) when is_list(list), do: normalize_list(list)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&normalize/1) |> List.to_tuple()

  defp normalize(ref) when is_reference(ref), do: :reference
  defp normalize(pid) when is_pid(pid), do: :pid
  defp normalize(fun) when is_function(fun), do: :function
  defp normalize(value), do: value

  defp normalize_list([head | tail]), do: [normalize(head) | normalize_list(tail)]
  defp normalize_list([]), do: []
  defp normalize_list(improper), do: normalize(improper)

  defp normalize_map(%{__struct__: module} = struct) when module in [MapSet],
    do: struct |> MapSet.to_list() |> normalize() |> then(&{MapSet, &1})

  defp normalize_map(map), do: :maps.map(fn _key, value -> normalize(value) end, map)

  def cases do
    envelope_cases() ++
      method_cases() ++
      projector_cases() ++
      recovery_cases() ++
      claim_cases() ++
      classification_cases() ++
      fact_cases() ++
      reducer_cases() ++
      owner_cases() ++
      protocol_cases() ++
      finch_cases() ++
      http_cases() ++
      ws_cases() ++
      head_cases() ++
      rank_cases() ++
      analysis_cases() ++
      confirmation_cases() ++
      strategy_cases() ++
      eligibility_cases() ++
      pipeline_cases() ++
      boundary_cases()
  end

  defp envelope_cases do
    starts = [past(), 0, future()]
    timeouts = [0, 24, 25, 26, 41, 42, 50, 100, 1_200]
    caps = [nil, past(), future(), :bad]

    constructed =
      for method <- methods(),
          timeout <- timeouts,
          cap <- caps,
          start <- starts,
          do: {method, timeout, start, cap}

    construct = fn {method, timeout, start, cap} ->
      opts = if cap, do: [started_at_us: start, deadline_us: cap], else: [started_at_us: start]
      ExecutionEnvelope.new("leaf", method, timeout, opts)
    end

    # Reservations walk one budget through repeats, releases and transports, from fresh and
    # from a carried envelope that already holds a dispatched channel.
    steps = [
      reserve: {"a", :http},
      reserve: {"a", :http},
      reserve: {"a", :ws},
      reserve: {"b", :http},
      release: {"a", :http},
      reserve: {"a", :http},
      release: {"c", :ws},
      fallback: nil,
      reserve: {"c", :http},
      exclude: nil,
      reserve: {"d", :ws},
      spend: nil,
      spend: nil,
      admit: nil
    ]

    walk = fn envelope, now, fallback? ->
      Enum.map_reduce(steps, envelope, fn
        {:reserve, {id, transport}}, envelope ->
          case ExecutionEnvelope.reserve_dispatch(envelope, id, transport, now, fallback?) do
            {:ok, next, ms} -> {{:ok, ms}, next}
            other -> {other, envelope}
          end

        {:release, {id, transport}}, envelope ->
          next = ExecutionEnvelope.release_dispatch(envelope, id, transport)
          {next, next}

        {:fallback, _}, envelope ->
          next = ExecutionEnvelope.enter_fallback_phase(envelope)
          {next, next}

        {:exclude, _}, envelope ->
          next = ExecutionEnvelope.exclude_refused_dispatch(envelope)
          {next, next}

        {:spend, _}, envelope ->
          case ExecutionEnvelope.spend_extra_send(envelope) do
            {:ok, next} -> {{:ok, next}, next}
            other -> {other, envelope}
          end

        {:admit, _}, envelope ->
          case ExecutionEnvelope.admit_candidate(envelope, now) do
            {:ok, next} -> {{:ok, next}, next}
            other -> {other, envelope}
          end
      end)
    end

    walks =
      for method <- Enum.take(methods(), 9),
          timeout <- [24, 25, 26, 42, 100, 1_200],
          elapsed_us <- [0, 999, 17_001, 41_999, 75_000],
          fallback? <- [true, false],
          carried? <- [false, true],
          do: {method, timeout, elapsed_us, fallback?, carried?}

    run_walk = fn {method, timeout, elapsed_us, fallback?, carried?} ->
      envelope = ExecutionEnvelope.new("leaf", method, timeout, started_at_us: 0)

      envelope =
        if carried?,
          do: %{envelope | dispatched_channels: MapSet.new([{"z", :http}]), dispatch_count: 1},
          else: envelope

      walk.(envelope, elapsed_us, fallback?)
    end

    single =
      for method <- Enum.take(methods(), 4), timeout <- [0, 30, 1_000], do: {method, timeout}

    fresh = fn {method, timeout} ->
      ExecutionEnvelope.new("leaf", method, timeout, started_at_us: 0)
    end

    odd = [nil, %{}, %{deadline_us: 5}, :envelope]

    # An attempt's cutoff from its reservation, at the allotted time and around it. Base
    # computed it in the pipeline, reached through a bridge.
    deadlines =
      for {method, timeout, elapsed_us, fallback?, _carried?} <- walks,
          shift <- [-1, 0, 1],
          do: {method, timeout, elapsed_us, fallback?, shift}

    run_deadline = fn {method, timeout, elapsed_us, fallback?, shift} ->
      envelope = ExecutionEnvelope.new("leaf", method, timeout, started_at_us: 0)

      case ExecutionEnvelope.reserve_dispatch(envelope, "a", :http, elapsed_us, fallback?) do
        {:ok, envelope, ms} when ms + shift > 0 ->
          RequestPipeline.leaf_attempt_deadline_us(envelope, elapsed_us, ms + shift)

        other ->
          other
      end
    end

    [
      {{ExecutionEnvelope, :new, 4}, constructed, construct},
      {{ExecutionEnvelope, :new, 3}, single,
       fn {m, t} ->
         ExecutionEnvelope.new("leaf", m, t)
         |> Map.take([
           :dispatch_limit,
           :execution_safety,
           :classified_by,
           :original_timeout_ms,
           :dispatched_channels
         ])
       end},
      {{ExecutionEnvelope, :reserve_dispatch, 5}, walks, run_walk},
      {{ExecutionEnvelope, :attempt_deadline_us, 3}, deadlines, run_deadline},
      {{ExecutionEnvelope, :reserve_dispatch, 4},
       for(i <- single, now <- [0, 975_001, 999_999], do: {i, now}),
       fn {i, now} -> ExecutionEnvelope.reserve_dispatch(fresh.(i), "a", :http, now) end},
      {{ExecutionEnvelope, :reserve_dispatch, 3}, odd ++ [{"eth_getBalance", 1_000}],
       fn
         {_, _} = i ->
           fresh.(i)
           |> Map.put(:deadline_us, past())
           |> ExecutionEnvelope.reserve_dispatch("a", :http)

         odd ->
           ExecutionEnvelope.reserve_dispatch(odd, "a", :http)
       end},
      {{ExecutionEnvelope, :release_dispatch, 3},
       for(i <- single, set <- [MapSet.new(), MapSet.new([{"a", :http}])], do: {i, set}) ++ odd,
       fn
         {i, set} ->
           ExecutionEnvelope.release_dispatch(
             %{fresh.(i) | dispatched_channels: set, dispatch_count: MapSet.size(set)},
             "a",
             :http
           )

         odd ->
           ExecutionEnvelope.release_dispatch(odd, "a", :http)
       end},
      {{ExecutionEnvelope, :remaining_ms, 2},
       for(i <- single, now <- [-5_000, 0, 29_999, 30_001, 2_000_000], do: {i, now}),
       fn {i, now} -> ExecutionEnvelope.remaining_ms(fresh.(i), now) end},
      {{ExecutionEnvelope, :remaining_ms, 1}, [past(), future()] ++ odd,
       fn
         # An open deadline's remainder depends on when each build reads the clock.
         start when is_integer(start) and start > 0 ->
           ExecutionEnvelope.remaining_ms(
             ExecutionEnvelope.new("leaf", "eth_call", 10, started_at_us: start)
           ) > 0

         start when is_integer(start) ->
           ExecutionEnvelope.remaining_ms(
             ExecutionEnvelope.new("leaf", "eth_call", 10, started_at_us: start)
           )

         odd ->
           ExecutionEnvelope.remaining_ms(odd)
       end},
      {{ExecutionEnvelope, :cap_deadline, 2},
       for(i <- single, cap <- [nil, -1, 0, 10_000, 5_000_000, :bad], do: {i, cap}) ++ odd,
       fn
         {i, cap} -> ExecutionEnvelope.cap_deadline(fresh.(i), cap)
         odd -> ExecutionEnvelope.cap_deadline(odd, 5)
       end},
      {{ExecutionEnvelope, :spend_extra_send, 1}, single ++ odd,
       fn
         {_, _} = i -> fresh.(i) |> ExecutionEnvelope.spend_extra_send()
         odd -> ExecutionEnvelope.spend_extra_send(odd)
       end},
      {{ExecutionEnvelope, :enter_fallback_phase, 1},
       for(i <- single, count <- [0, 3, 14, 16], do: {i, count}) ++ odd,
       fn
         {i, count} ->
           ExecutionEnvelope.enter_fallback_phase(%{fresh.(i) | dispatch_count: count})

         odd ->
           ExecutionEnvelope.enter_fallback_phase(odd)
       end},
      {{ExecutionEnvelope, :exclude_refused_dispatch, 1},
       for(i <- single, limit <- [1, 3, 15, 16], do: {i, limit}) ++ odd,
       fn
         {i, limit} ->
           ExecutionEnvelope.exclude_refused_dispatch(%{fresh.(i) | dispatch_limit: limit})

         odd ->
           ExecutionEnvelope.exclude_refused_dispatch(odd)
       end},
      {{ExecutionEnvelope, :admit_candidate, 2},
       for(i <- single, now <- [0, 1_000_000], count <- [0, 15, 16], do: {i, now, count}),
       fn {i, now, count} ->
         ExecutionEnvelope.admit_candidate(%{fresh.(i) | candidate_admission_count: count}, now)
       end},
      {{ExecutionEnvelope, :admit_candidate, 1}, [past(), future()] ++ odd,
       fn
         start when is_integer(start) ->
           ExecutionEnvelope.admit_candidate(
             ExecutionEnvelope.new("leaf", "eth_call", 10, started_at_us: start)
           )

         odd ->
           ExecutionEnvelope.admit_candidate(odd)
       end},
      {{ExecutionEnvelope, :classify, 1}, methods() ++ [nil], &ExecutionEnvelope.classify/1},
      {{ExecutionEnvelope, :minimum_attempt_ms, 0}, [nil],
       fn _ -> ExecutionEnvelope.minimum_attempt_ms() end},
      {{ExecutionEnvelope, :max_candidate_admissions, 0}, [nil],
       fn _ -> ExecutionEnvelope.max_candidate_admissions() end}
    ]
  end

  defp method_cases do
    pairs =
      for method <- methods() ++ [nil, 5, "", "lasso_fixtureSubmit"],
          param <- params(),
          do: {method, param}

    [
      {{MethodRegistry, :classify, 2}, pairs,
       fn {method, param} -> call(MethodRegistry, :classify, [method, param]) end},
      {{MethodRegistry, :classify, 1}, methods() ++ [nil, 5],
       &call(MethodRegistry, :classify, [&1])},
      {{MethodRegistry, :method_category, 1}, methods() ++ [nil, 5],
       &call(MethodRegistry, :method_category, [&1])},
      {{MethodRegistry, :unverifiable?, 1}, methods() ++ [nil, 5],
       &call(MethodRegistry, :unverifiable?, [&1])},
      {{MethodRegistry, :category_methods, 1},
       [:core, :filters, :subscriptions, :debug, :trace, :txpool, :send, :unknown, nil],
       &call(MethodRegistry, :category_methods, [&1])},
      {{MethodRegistry, :categories, 0}, [nil],
       fn _ -> call(MethodRegistry, :categories, []) end},
      # Its order follows an atom-keyed map's iteration, which each VM orders by atom index.
      {{MethodRegistry, :all_methods, 0}, [nil],
       fn _ -> Enum.sort(call(MethodRegistry, :all_methods, [])) end},
      {{MethodRegistry, :send_methods, 0}, [nil],
       fn _ -> call(MethodRegistry, :send_methods, []) end},
      {{MethodRegistry, :unverifiable_methods, 0}, [nil],
       fn _ -> call(MethodRegistry, :unverifiable_methods, []) end}
    ]
  end

  defp projector_cases do
    versions = [1, 1.0, 2, nil, "1", %{version: 1}]
    project = for fact <- facts(), version <- versions, do: {fact, version}

    [
      {{ExecutionProjector, :project, 2}, project,
       fn {fact, version} -> ExecutionProjector.project(fact, version) end},
      {{ExecutionProjector, :project, 1}, facts(), &ExecutionProjector.project/1},
      {{ExecutionProjector, :qualify, 2},
       for(
         fact <- Enum.take(facts(), 60),
         qualifier <- [:accepted, :policy_rejected, :other],
         do: {fact, qualifier}
       ) ++
         [{nil, :accepted}, {%{}, :policy_rejected}],
       fn
         {nil, qualifier} ->
           ExecutionProjector.qualify(nil, qualifier)

         {%{} = map, qualifier} when map_size(map) == 0 ->
           ExecutionProjector.qualify(map, qualifier)

         {fact, qualifier} ->
           fact |> ExecutionProjector.project() |> ExecutionProjector.qualify(qualifier)
       end}
    ]
  end

  defp recovery_cases do
    numeric = [
      %{block: {:number, 10}},
      %{range: {{:number, 2}, {:number, 10}}},
      %{range: {{:number, 9}, {:number, 3}}},
      %{block: {:number, -1}},
      %{block: :latest},
      nil
    ]

    answers = [
      {:ok, success(:null)},
      {:ok, success(:empty_array)},
      {:ok, success(:value)},
      {:error, JError.new(-32_000, "missing", category: :block_not_available)},
      {:error, JError.new(-32_000, "other", category: :provider_error)},
      :none,
      nil
    ]

    heads = Enum.map(evidences(), &head/1) ++ [nil, %{evidence: %{}}]
    channels = [channel(), channel("leaf-route", :ws), nil]
    four_methods = ~w(eth_getLogs eth_getBlockByNumber eth_getBalance)

    missing4 =
      for method <- four_methods,
          facts <- numeric,
          answer <- answers,
          head <- heads,
          channel <- channels,
          do: {method, facts, answer, head, channel}

    run_missing4 = fn {method, facts, answer, head, channel} ->
      MissingBlock.missing?(%{method: method, block_facts: facts}, answer, head, channel)
    end

    contexts =
      for origin <- [:client, :system],
          policy <- [nil, %{mode: "local"}],
          recovering <- [nil, :state],
          facts <- Enum.take(numeric, 3),
          do: {origin, policy, recovering, facts}

    assess =
      for {origin, policy, recovering, facts} <- contexts,
          method <- four_methods,
          result <- [
            success(:null),
            success(:empty_array),
            JError.new(-32_000, "missing", category: :block_not_available)
          ],
          head <- Enum.take(heads, 7),
          do: {origin, policy, recovering, facts, method, result, head}

    # Requests missing the fields a decision never reaches, so a read base skipped raises.
    partial =
      for ctx <- [
            %{opts: %{request_origin: :internal}},
            %{opts: %{request_origin: :client}, head_policy: :fixture},
            %{opts: %{request_origin: :client}, head_policy: nil, null_recovery: nil},
            %{
              opts: %{request_origin: :client},
              head_policy: nil,
              null_recovery: nil,
              block_facts: %{block: {:number, 10}}
            }
          ],
          result <- [
            success(:null),
            JError.new(-32_000, "missing", category: :block_not_available),
            JError.new(-32_602, "invalid params")
          ],
          head <- [nil | Enum.take(heads, 7)],
          do: {:partial, ctx, result, head}

    assess_input = fn
      {:partial, ctx, result, head} ->
        {ctx, result, head}

      {origin, policy, recovering, facts, method, result, head} ->
        ctx =
          context(method,
            opts: options(request_origin: origin),
            head_policy: policy,
            null_recovery: recovering,
            block_facts: facts
          )

        {ctx, result, head}
    end

    run_assess = fn input ->
      {ctx, result, head} = assess_input.(input)
      NullRecovery.assess(ctx, channel(), result, head)
    end

    # The adapter a recovery rule asks its questions through has no base counterpart. Base
    # held the assessment in `NullRecovery.assess/4`, so the head's adapter, given that rule,
    # answers the same inputs.
    run_recovery = fn input ->
      if function_exported?(Code.ensure_loaded!(MissingBlock), :recovery, 6) do
        {ctx, result, head} = assess_input.(input)

        answer =
          if match?(%Lasso.RPC.Response.Success{}, result),
            do: {:ok, result},
            else: {:error, result}

        case MissingBlock.recovery(
               &LassoCore.Recovery.assess/1,
               %{},
               ctx,
               answer,
               head,
               channel()
             ) do
          {:recover, height, routes} -> {:recover, height, MapSet.new(routes)}
          other -> other
        end
      else
        run_assess.(input)
      end
    end

    envelopes =
      for method <- ~w(eth_getBlockByNumber eth_getLogs),
          count <- [0, 2, 3],
          spent <- [:available, :spent],
          deadline <- [past(), future()],
          do: {method, count, spent, deadline}

    make_envelope = fn {method, count, spent, deadline} ->
      %{envelope(method) | dispatch_count: count, extra_send: spent, deadline_us: deadline}
    end

    census_ctx = fn facts ->
      context("eth_getBlockByNumber",
        block_facts: facts,
        missing_block: %{original?: false, missing: nil}
      )
    end

    [
      {{MissingBlock, :missing?, 4}, missing4, run_missing4},
      {{MissingBlock, :missing?, 2},
       for(method <- four_methods ++ [nil], answer <- answers, do: {method, answer}),
       fn {method, answer} -> MissingBlock.missing?(method, answer) end},
      {{MissingBlock, :gap_routes, 3},
       for(
         head <- heads,
         channel <- channels,
         height <- [8, 10, 11, 31],
         do: {head, channel, height}
       ), fn {head, channel, height} -> MissingBlock.gap_routes(head, channel, height) end},
      {{MissingBlock, :height, 1}, Enum.map(numeric, &%{block_facts: &1}) ++ [nil, %{}],
       &MissingBlock.height/1},
      {{MissingBlock, :candidate?, 2},
       for(
         method <- four_methods,
         facts <- numeric,
         answer <- answers,
         do: {method, facts, answer}
       ) ++ [nil],
       fn
         {method, facts, answer} ->
           MissingBlock.candidate?(%{method: method, block_facts: facts}, %{result: answer})

         nil ->
           MissingBlock.candidate?(nil, nil)
       end},
      {{MissingBlock, :observe, 4},
       for(
         facts <- numeric,
         answer <- answers,
         head <- Enum.take(heads, 7),
         do: {facts, answer, head}
       ),
       fn {facts, answer, head} ->
         MissingBlock.observe(census_ctx.(facts), channel(), %{result: answer}, head)
       end},
      {{MissingBlock, :capture, 3}, [nil], fn _ -> :not_compared_reads_catalogue end},
      {{MissingBlock, :finish, 3},
       for(
         status <- [:ok, :error],
         value <- [success(:null), nil],
         missing <- [nil, %{reason: :x}],
         facts <- Enum.take(numeric, 2),
         do: {status, value, missing, facts}
       ),
       fn {status, value, missing, facts} ->
         ctx = %{
           census_ctx.(facts)
           | missing_block: %{original?: true, missing: missing},
             executed_channel: nil
         }

         MissingBlock.finish(status, value, ctx)
       end},
      {{MissingBlock, :decision, 2}, [nil, %{reason: :x}],
       fn missing ->
         MissingBlock.decision(
           %{census_ctx.(nil) | missing_block: %{original?: true, missing: missing}},
           :recovered
         )
       end},
      {{NullRecovery, :assess, 4}, assess ++ partial, run_assess},
      {{MissingBlock, :recovery, 6}, assess ++ partial, run_recovery},
      {{NullRecovery, :missing?, 4},
       for(
         method <- four_methods,
         facts <- numeric,
         {_, result} <- Enum.take(answers, 5),
         head <- heads,
         channel <- channels,
         do: {method, facts, result, head, channel}
       ),
       fn {method, facts, result, head, channel} ->
         NullRecovery.missing?(%{method: method, block_facts: facts}, result, head, channel)
       end},
      {{NullRecovery, :denial, 1}, envelopes ++ [nil],
       fn
         nil -> NullRecovery.denial(nil)
         e -> NullRecovery.denial(make_envelope.(e))
       end},
      {{NullRecovery, :reserve, 1}, envelopes ++ [nil],
       fn
         nil -> NullRecovery.reserve(nil)
         e -> NullRecovery.reserve(make_envelope.(e))
       end},
      {{NullRecovery, :holds_original?, 2}, Enum.take(errors(), 8),
       fn error ->
         NullRecovery.holds_original?(
           %{null_recovery: struct(NullRecovery.State, original: error)},
           error
         )
       end},
      {{NullRecovery, :decision, 2}, [nil, %{reason: :x}],
       fn missing ->
         NullRecovery.decision(
           %{census_ctx.(nil) | missing_block: %{original?: true, missing: missing}},
           :declined
         )
       end}
    ]
  end

  defp claim_cases do
    application = Enum.filter(facts(), &match?(%{kind: :application_error}, &1))

    outcomes =
      for fact <- Enum.take(facts(), 80) ++ Enum.take(Enum.reverse(facts()), 19),
          error <- [nil | Enum.drop(errors(), 21)],
          do: {fact, error}

    ctxs = [
      context("eth_getBalance", prepared_request: :prepared),
      context("eth_getBalance", prepared_request: nil),
      context("eth_getBalance",
        prepared_request: :prepared,
        opts: options(provider_override: "p", failover_on_override: false)
      ),
      context("eth_getBalance",
        prepared_request: :prepared,
        opts: options(provider_override: "p", failover_on_override: true)
      )
    ]

    state = fn error, deadline ->
      context("eth_getBalance",
        claim_audit:
          struct(ClaimAudit.State,
            original_error: error,
            original_channel: channel(),
            original_fact: hd(application),
            dispatch_limit: 3
          ),
        execution_envelope: %{envelope("eth_getBalance") | deadline_us: deadline}
      )
    end

    settle =
      for error <- [JError.new(-32_602, "invalid", category: :invalid_params), nil],
          deadline <- [past(), future()],
          reason <- [nil, :caller_abandoned, :deadline_exhausted],
          given <- Enum.take(errors(), 12),
          do: {error, deadline, reason, given}

    [
      {{ClaimAudit, :assess, 2},
       for(
         {fact, error} <- outcomes,
         ctx <- ctxs,
         do: {%{fact: fact, result: {:error, error}}, ctx}
       ) ++
         [
           {%{fact: nil}, %{}},
           {%{}, %{}},
           {%{fact: hd(application)}, %{}},
           {%{fact: hd(application), result: {:error, Enum.at(errors(), 21)}}, %{}}
         ], fn {outcome, ctx} -> ClaimAudit.assess(outcome, ctx) end},
      {{ClaimAudit, :mode, 1}, ["leaf", nil], &ClaimAudit.mode/1},
      {{ClaimAudit, :census, 3},
       for(
         fact <- Enum.take(application, 14),
         error <- Enum.drop(errors(), 21),
         do: {fact, error}
       ),
       fn {fact, error} ->
         ClaimAudit.census(%{fact: fact, result: {:error, error}}, hd(ctxs), channel())
       end},
      {{ClaimAudit, :start, 4}, [nil], fn _ -> :not_compared_spends_budget_through_envelope end},
      {{ClaimAudit, :preserve_budget, 1}, [hd(ctxs), %{}, state.(nil, future())],
       &ClaimAudit.preserve_budget/1},
      {{ClaimAudit, :vendor_group, 1},
       [channel(), nil, %{template_provider_config: nil, transport: :http}],
       &ClaimAudit.vendor_group/1},
      {{ClaimAudit, :record_peer, 2},
       for(vendor <- [nil, :alpha], status <- [:pending, :peer], do: {vendor, status}),
       fn {vendor, status} ->
         ctx = state.(nil, future())

         ClaimAudit.record_peer(
           %{ctx | claim_audit: %{ctx.claim_audit | original_vendor: vendor, status: status}},
           channel()
         )
       end},
      {{ClaimAudit, :holds_original?, 2}, Enum.take(errors(), 12),
       fn error -> ClaimAudit.holds_original?(state.(error, future()), error) end},
      {{ClaimAudit, :finish_success, 1}, Enum.take(errors(), 6),
       fn error -> ClaimAudit.finish_success(state.(error, future())) end},
      {{ClaimAudit, :finish_failure, 2}, settle,
       fn {error, deadline, reason, given} ->
         ClaimAudit.finish_failure(
           LeafParity.Inputs.put(state.(error, deadline), terminal_reason: reason),
           given || JError.new(-32_000, "x")
         )
       end},
      {{ClaimAudit, :decision, 2}, [:applied, :peer_not_dispatched],
       fn result -> ClaimAudit.decision(hd(ctxs), result) end}
    ]
  end

  defp classification_cases do
    messages = [
      nil,
      "",
      "execution reverted",
      "invalid params",
      "too many requests",
      "Too Many Requests",
      "the plan does not support this",
      "payment required",
      "missing trie node",
      "header not found",
      "retry in 1.237s",
      "try again in 2 seconds",
      "nonce too low",
      "already known",
      "invalid nonce",
      <<255>>,
      "quota exhausted\n",
      "query returned more than 10000 results",
      "block range is too large",
      String.duplicate("é", 600) <> " unauthorized",
      false,
      12
    ]

    codes = [
      -32_700,
      -32_603,
      -32_602,
      -32_601,
      -32_600,
      -32_000,
      -32_001,
      -32_005,
      -32_007,
      3,
      3.0,
      nil,
      402,
      429,
      503,
      -32_099
    ]

    datas = [
      nil,
      false,
      %{},
      "0x08c379a0",
      %{"data" => "0x4e487b71"},
      %{"status" => 402},
      %{"retry_after" => "3"}
    ]

    triples = for code <- codes, message <- messages, data <- datas, do: {code, message, data}
    pairs = for code <- codes, message <- messages, do: {code, message}

    statuses = [nil, 200, 401, 402, 403, 408, 429, 500, 503]

    reasons = [
      :timeout,
      :not_connected,
      :connection_closed,
      :connection_failed,
      :no_channels_available,
      {:rate_limit, %{status: 429, headers: [{"retry-after", "2"}]}},
      {:rate_limit, %{status: 402}},
      {:rate_limit, "slow down"},
      {:network_error, :econnrefused},
      {:upstream_request_budget_exhausted, 1_500},
      {:local_capacity_rejection, :upstream_capacity},
      {:response_limit, :response_bytes},
      {:encode_error, :bad},
      {:request_build_error, :bad},
      {:server_error, %{status: 503, body: "x"}},
      {:client_error, %{status: 400, body: "{\"error\":{\"code\":-32602,\"message\":\"bad\"}}"}},
      {:client_error, %{status: 429, body: "x"}},
      {:ws_upgrade_error, 429, [{"retry-after", "4"}]},
      {:ws_upgrade_error, 408, []},
      {:ws_upgrade_error, 503, []},
      {:ws_upgrade_error, 401, []},
      {:ws_close, 1011, "boom"},
      {:ws_disconnect, {:remote, 1006, "gone"}},
      {:ws_disconnect, :closed},
      {:ws_exit, :killed},
      {:health_check, :timeout},
      %{"error" => %{"code" => -32_005, "message" => "limit"}},
      %{"error" => %{"code" => 3, "message" => "execution reverted", "data" => "0x08c379a0"}},
      :other,
      nil
    ]

    headers = [
      [],
      [{"retry-after", "3"}],
      [{"retry-after", "1.5"}],
      [{"Retry-After", "-2"}],
      [{"x-ratelimit-reset", "9"}],
      nil
    ]

    [
      {{ErrorClassification, :categorize, 2}, pairs,
       fn {c, m} -> ErrorClassification.categorize(c, m) end},
      {{ErrorClassification, :categorize, 3}, triples,
       fn {c, m, d} -> ErrorClassification.categorize(c, m, d) end},
      {{ErrorClassification, :categorize_with_claim, 2}, pairs,
       fn {c, m} -> ErrorClassification.categorize_with_claim(c, m) end},
      {{ErrorClassification, :categorize_with_claim, 3}, triples,
       fn {c, m, d} -> ErrorClassification.categorize_with_claim(c, m, d) end},
      {{ErrorClassification, :categorize_with_path, 2}, pairs,
       fn {c, m} -> ErrorClassification.categorize_with_path(c, m) end},
      {{ErrorClassification, :categorize_with_path, 3}, triples,
       fn {c, m, d} -> ErrorClassification.categorize_with_path(c, m, d) end},
      {{ErrorClassification, :retriable?, 2}, pairs,
       fn {c, m} -> ErrorClassification.retriable?(c, m) end},
      {{ErrorClassification, :retriable?, 3}, triples,
       fn {c, m, d} -> ErrorClassification.retriable?(c, m, d) end},
      {{ErrorClassification, :invalid_request_plan_restriction?, 3}, triples,
       fn {c, m, d} -> ErrorClassification.invalid_request_plan_restriction?(c, m, d) end},
      {{ErrorClassification, :breaker_penalty?, 1},
       [
         :rate_limit,
         :provider_error,
         :invalid_params,
         :timeout,
         :local_capacity_rejection,
         nil,
         false
       ], &ErrorClassification.breaker_penalty?/1},
      {{ErrorClassification, :retriable_for_category?, 1},
       [:rate_limit, :provider_error, :invalid_params, :timeout, :cancelled, nil, false],
       &ErrorClassification.retriable_for_category?/1},
      {{ErrorClassification, :provider_billing?, 1}, messages ++ statuses,
       &ErrorClassification.provider_billing?/1},
      {{ErrorClassification, :provider_health_failure?, 1},
       [:rate_limit, :provider_error, :timeout, :network_error, nil],
       &ErrorClassification.provider_health_failure?/1},
      {{ErrorClassification, :quota_exhausted?, 1}, messages ++ statuses,
       &ErrorClassification.quota_exhausted?/1},
      {{ErrorClassifier, :classify, 2}, pairs, fn {c, m} -> ErrorClassifier.classify(c, m) end},
      {{ErrorClassifier, :classify, 3},
       for({c, m, d} <- triples, s <- [nil, 429], do: {c, m, d, s}),
       fn {c, m, d, s} -> ErrorClassifier.classify(c, m, data: d, http_status: s) end},
      {{ErrorClassifier, :resolve, 2}, pairs, fn {c, m} -> ErrorClassifier.resolve(c, m) end},
      {{ErrorClassifier, :resolve, 3},
       for({c, m, d} <- triples, s <- [nil, 401, 429], do: {c, m, d, s}),
       fn {c, m, d, s} ->
         ErrorClassifier.resolve(c, m,
           data: d,
           http_status: s,
           provider_id: "leaf-provider",
           profile: "leaf",
           chain_id: 1
         )
       end},
      {{ErrorClassifier, :observe, 3}, Enum.take(pairs, 40),
       fn {c, m} -> ErrorClassifier.observe(ErrorClassifier.resolve(c, m), :leaf, %{}) end},
      {{ErrorNormalizer, :normalize, 1}, reasons ++ Enum.drop(errors(), 1),
       &ErrorNormalizer.normalize/1},
      {{ErrorNormalizer, :normalize, 2},
       for(
         r <-
           reasons ++
             [
               {:rate_limit, %{status: 429, retry_after: "7"}},
               {:rate_limit, %{status: 429, retry_after_ms: 1_200}},
               {:rate_limit, %{status: 429, body: "Try again in 60 seconds"}},
               {:rate_limit, %{"retry_after" => "9"}},
               {:rate_limit, URI.parse("http://leaf")}
             ],
         t <- [:http, :ws],
         do: {r, t}
       ),
       fn {r, t} -> ErrorNormalizer.normalize(r, provider_id: "leaf-provider", transport: t) end},
      {{ErrorNormalizer, :retry_after_ms, 2},
       for(
         h <- headers,
         e <- [
           nil,
           %{"retry_after" => 5},
           "retry in 1.2s",
           %{error_data: %{"retry_after_ms" => 1_500}, error_message: nil},
           %{error_data: %{"retry_after" => "30"}, error_message: "retry in 2s"},
           %{error_data: nil, error_message: "Try again in 60 seconds"},
           %{error_data: URI.parse("http://leaf"), error_message: "retry in 2s"}
         ],
         do: {h, e}
       ), fn {h, e} -> ErrorNormalizer.retry_after_ms(h, e) end},
      {{ErrorResolution, :application_category, 1},
       [
         :rate_limit,
         :local_capacity_rejection,
         :invalid_params,
         :client_error,
         :execution_revert,
         :provider_error,
         :timeout,
         :method_not_found,
         :capability_violation,
         :block_not_available,
         nil,
         false
       ], &ErrorResolution.application_category/1},
      {{ErrorResolution, :classification, 1}, [resolution(:invalid_params), nil, %{}],
       &ErrorResolution.classification/1},
      {{TransactionOutcome, :classify, 2}, pairs,
       fn {c, m} -> TransactionOutcome.classify(c, m) end},
      {{TransactionOutcome, :reason, 1},
       Enum.map(pairs, fn {c, m} -> %JError{code: c, message: m} end) ++ Enum.drop(errors(), 1),
       &TransactionOutcome.reason/1},
      {{TransactionOutcome, :error_options, 2}, pairs,
       fn {c, m} -> TransactionOutcome.error_options(c, m) end},
      {{TransactionOutcome, :resolve, 3},
       for({c, m} <- pairs, d <- Enum.take(datas, 4), do: {c, m, d}),
       fn {c, m, d} -> TransactionOutcome.resolve(c, m, data: d, provider_id: "leaf-provider") end},
      {{TransactionOutcome, :transport_error, 2}, reasons ++ Enum.drop(errors(), 1),
       fn r ->
         TransactionOutcome.transport_error(r, provider_id: "leaf-provider", transport: :http)
       end},
      {{TransactionOutcome, :retry_after, 1},
       [
         nil,
         %{data: nil},
         %{data: %{retry_after_ms: 5}},
         %{data: %{"retry_after_ms" => 7}},
         %{data: "x"}
       ], &TransactionOutcome.retry_after/1},
      {{TransactionOutcome, :data_map, 1}, [nil, %{a: 1}, "x", 5],
       &TransactionOutcome.data_map/1},
      {{TransactionOutcome, :hash, 1}, [[signed()], ["0x"], ["0xzz"], [signed(), 1], nil, [5]],
       &TransactionOutcome.hash/1}
    ]
  end

  defp fact_cases do
    [
      {{ExecutionFact, :candidate_count!, 1}, [0, 1, 16, 17, -1, nil],
       &ExecutionFact.candidate_count!/1},
      {{ExecutionFact, :dispatch_count!, 1}, [0, 1, 16, 17, nil],
       &ExecutionFact.dispatch_count!/1},
      {{ExecutionFact, :certainty!, 1}, certainties() ++ [nil, :x], &ExecutionFact.certainty!/1},
      {{ExecutionFact, :execution_safety!, 1}, safeties() ++ [nil],
       &ExecutionFact.execution_safety!/1},
      {{ExecutionFact, :transport!, 1}, [:http, :ws, nil], &ExecutionFact.transport!/1},
      {{ExecutionFact, :member!, 3}, [:a, :b, nil], &ExecutionFact.member!(&1, :field, [:a])},
      {{ExecutionFact, :bounded!, 2}, ["x", String.duplicate("x", 300), nil, 5],
       &ExecutionFact.bounded!(&1, :field)},
      {{ExecutionFact, :optional_bounded!, 2}, ["x", nil, 5],
       &ExecutionFact.optional_bounded!(&1, :field)},
      {{ExecutionFact, :optional_duration!, 2}, [0, 5, -1, nil, 1.5],
       &ExecutionFact.optional_duration!(&1, :field)},
      {{ExecutionFact, :non_negative!, 2}, [0, 5, -1, nil],
       &ExecutionFact.non_negative!(&1, :field)},
      {{ExecutionFact, :positive!, 2}, [0, 5, -1, nil], &ExecutionFact.positive!(&1, :field)}
    ]
  end

  # Each input is a run of steps from a fresh attempt: an observation, a batch, a commit or a
  # deadline close.
  defp reducer_cases do
    all = observations()
    valid = valid_observations()
    pairs = for a <- all, b <- all, do: [a, b]
    triples = for a <- valid, b <- valid, c <- valid, do: [a, b, c]
    late = for id <- 100..117, do: %{id: id, kind: :send_started, event_us: 100}
    reused = for id <- 1..18, do: %{id: rem(id, 2), kind: :send_started, event_us: id}

    runs =
      [[], late, reused, [:commit], [:close, hd(valid)], [{:close, :dispatched}, hd(all)]] ++
        Enum.map(pairs, &[{:batch, &1}]) ++
        Enum.map(pairs, &[:close | &1]) ++
        Enum.map(Enum.take_every(triples, 3), &(&1 ++ [:commit, hd(valid)])) ++
        pairs ++ triples

    certainties = certainties() ++ [:bad]
    closings = for run <- pairs, certainty <- certainties, do: {run, certainty}

    [
      {{ExecutionReducer, :new, 3},
       [
         {identity(), 0, 100},
         {identity(), 100, 0},
         {%{}, 0, 1},
         {identity(), 0.0, 1},
         {identity(), 5, 5}
       ],
       fn {identity, start, deadline} ->
         ExecutionReducer.new(identity, start, deadline)
       end},
      {{ExecutionReducer, :observe, 2}, runs, &reduce/1},
      {{ExecutionReducer, :observe_many, 2}, Enum.map(triples ++ pairs, &[{:batch, &1}]),
       &reduce/1},
      {{ExecutionReducer, :terminal_fact, 1}, runs,
       &(&1 |> reduce() |> ExecutionReducer.terminal_fact())},
      {{ExecutionReducer, :close_deadline, 1}, pairs ++ [late],
       &(&1 |> reduce() |> ExecutionReducer.close_deadline())},
      {{ExecutionReducer, :close_deadline, 2}, closings,
       fn {run, certainty} -> run |> reduce() |> ExecutionReducer.close_deadline(certainty) end},
      {{ExecutionReducer, :commit, 1}, pairs, &(&1 |> reduce() |> ExecutionReducer.commit())},
      {{ExecutionReducer, :eligible?, 2}, [-1, 0, 99, 100, 101, 1.5],
       &ExecutionReducer.eligible?(reduce([]), &1)}
    ]
  end

  # The owner's choices at a completion and a close: every candidate shape against results of
  # each shape and terminals before and after the completion, and every gate a close reports.
  defp owner_cases do
    terminals = valid_observations()
    candidates = [:missing | for(t <- terminals, tag <- [:ok, :conflict], do: {tag, t})]
    results = [{:ok, 1}, {:ok, 1, 2}, {:error, :x}, {:error, :x, 2}, :other]

    completions =
      for candidate <- candidates,
          result <- results,
          completed_at_us <- [10, 50],
          do:
            struct(AttemptCompletion,
              result: result,
              terminal_candidate: candidate,
              completed_at_us: completed_at_us
            )

    gates = [
      %{certainty: :not_dispatched, started_at_us: nil, confirmed_at_us: nil},
      %{certainty: :indeterminate, started_at_us: 3, confirmed_at_us: nil},
      %{certainty: :dispatched, started_at_us: 3, confirmed_at_us: 4},
      %{certainty: :dispatched, started_at_us: nil, confirmed_at_us: 4},
      %{certainty: :indeterminate, started_at_us: :unset, confirmed_at_us: nil}
    ]

    started = %{id: 1, kind: :send_started, event_us: 10}
    confirmed = %{id: 2, kind: :send_confirmed, event_us: 20}

    events =
      [[], [started], [confirmed], [started, confirmed]] ++
        for terminal <- terminals,
            prefix <- [[], [started], [confirmed]],
            do: prefix ++ [terminal]

    gated = for event_list <- events, gate <- gates, do: {event_list, gate}
    late = [nil | terminals]

    [
      {{RequestOwner, :leaf_validate_completion, 1}, completions,
       &RequestOwner.leaf_validate_completion/1},
      {{RequestOwner, :leaf_deadline_certainty, 2},
       for(gate <- certainties(), terminal <- late, do: {gate, terminal}),
       fn {gate, terminal} -> RequestOwner.leaf_deadline_certainty(gate, terminal) end},
      {{RequestOwner, :leaf_terminal_observations, 2}, gated,
       fn {event_list, gate} -> RequestOwner.leaf_terminal_observations(event_list, gate) end},
      {{AttemptProtocol, :gate_observations, 2}, gated,
       fn {event_list, gate} -> AttemptProtocol.gate_observations(event_list, gate) end},
      {{RequestOwner, :leaf_protocol_reason, 1},
       [
         :conflicting_terminal,
         :missing_completion,
         :missing_terminal,
         :invalid_terminal,
         :terminal_after_completion,
         :terminal_result_mismatch,
         :other,
         nil
       ], &RequestOwner.leaf_protocol_reason/1},
      {{RequestOwner, :leaf_exit_reason, 1},
       [:killed, :normal, :noproc, :shutdown, {:shutdown, :x}, {:shutdown, 1, 2}, :other, nil],
       &RequestOwner.leaf_exit_reason/1}
    ]
  end

  # Each input is a run of protocol calls in one attempt context, whose owner is alive or gone
  # and whose cutoff is open or passed. A run answers each call, then the terminal candidate,
  # the closed gate and the dispatch state; stamps the clock gave are masked.
  defp protocol_cases do
    calls = [
      {:send_started_at, 5},
      {:send_started},
      {:send_confirmed},
      {:observe_at, :send_started, 6, %{}},
      {:observe_at, :send_confirmed, 8, %{}},
      {:observe_at, :transport_failure, 7, %{certainty: :indeterminate, reason: :x}},
      {:observe_at, :response, 7, %{response_kind: :success}},
      {:observe, :send_confirmed, %{}},
      {:predispatch_failure, :encode_error},
      {:predispatch_failure, :stale_connection},
      {:predispatch_failure, :registration_exit},
      {:terminal_at, :response, %{response_kind: :success, io_duration_us: 3}, 9},
      {:terminal_at, :response,
       %{
         response_kind: :error,
         error_code: -32_000,
         error_category: :rate_limit,
         io_duration_us: 3
       }, 9},
      {:terminal_at, :response, %{response_kind: :error, io_duration_us: 3}, 9},
      {:terminal_at, :transport_failure, %{reason: :network_error, certainty: :indeterminate}, 9},
      {:terminal_at, :transport_failure,
       %{reason: :closed, certainty: :not_dispatched, elapsed_us: 4}, 9},
      {:terminal_at, :transport_failure, %{reason: :local_capacity, certainty: :not_dispatched},
       9},
      {:terminal_at, :transport_failure, %{reason: :rate_limited, certainty: :dispatched}, 9},
      {:terminal_at, :invalid_response, %{reason: :invalid_json, io_duration_us: 1, extra: 1}, 9},
      {:terminal_at, :predispatch_failure, %{reason: :local, elapsed_us: 0}, 9},
      {:terminal, :response, %{response_kind: :success, io_duration_us: 1}},
      {:close},
      {:dispatch_state},
      {:authorized?},
      {:authorized?, :without_context},
      {:context},
      {:deadline_us},
      {:take_terminal_candidate}
    ]

    runs =
      for owner <- [:alive, :gone],
          cutoff <- [:open, :passed],
          first <- calls,
          second <- calls,
          not (clocked_terminal?(first) and clocked_terminal?(second)),
          do: {owner, cutoff, [first, second]}

    named = fn name ->
      Enum.filter(runs, fn {_, _, steps} -> Enum.any?(steps, &(elem(&1, 0) == name)) end)
    end

    keyed =
      for {name, arity} <- [
            send_started_at: 2,
            send_started: 1,
            send_confirmed: 1,
            observe_at: 4,
            observe: 3,
            predispatch_failure: 2,
            terminal_at: 4,
            terminal: 3,
            close: 1,
            dispatch_state: 1,
            authorized?: 2,
            context: 0,
            deadline_us: 0,
            take_terminal_candidate: 1
          ],
          do: {{AttemptProtocol, name, arity}, named.(name), &protocol_run/1}

    keyed ++
      [
        {{AttemptProtocol, :new_context, 3},
         [{self(), make_ref(), 5}, {self(), make_ref(), 5.0}, {:owner, make_ref(), 5}],
         fn {owner, ref, deadline} -> AttemptProtocol.new_context(owner, ref, deadline) end},
        {{AttemptProtocol, :install_context, 1}, Enum.take(runs, 50), &protocol_run/1},
        {{AttemptProtocol, :clear_context, 0}, Enum.take(runs, 50), &protocol_run/1}
      ]
  end

  defp protocol_run({owner, cutoff, steps}) do
    deadline =
      case cutoff do
        :open -> 1_000_000_000_000_000_000
        :passed -> -1_000_000_000_000_000_000
      end

    context = AttemptProtocol.new_context(owner_pid(owner), make_ref(), deadline)
    :ok = AttemptProtocol.install_context(context)

    try do
      answers = Enum.map(steps, &protocol_call(&1, context))
      candidate = AttemptProtocol.take_terminal_candidate(context)
      closed = AttemptProtocol.close(context)
      mask({answers, candidate, closed, AttemptProtocol.dispatch_state(context)})
    after
      AttemptProtocol.clear_context()
    end
  end

  # Whether two terminals stamped by the clock pair as one or conflict depends on whether they
  # fell in the same microsecond, so a run holds at most one.
  defp clocked_terminal?(call), do: elem(call, 0) in [:predispatch_failure, :terminal]

  defp owner_pid(:alive), do: self()

  defp owner_pid(:gone) do
    {pid, ref} = spawn_monitor(fn -> :ok end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> pid
    end
  end

  defp protocol_call({:send_started_at, at}, c), do: AttemptProtocol.send_started_at(c, at)
  defp protocol_call({:send_started}, c), do: AttemptProtocol.send_started(c)
  defp protocol_call({:send_confirmed}, c), do: AttemptProtocol.send_confirmed(c)

  defp protocol_call({:observe_at, kind, at, fields}, c),
    do: AttemptProtocol.observe_at(c, kind, at, fields)

  defp protocol_call({:observe, kind, fields}, c), do: AttemptProtocol.observe(c, kind, fields)

  defp protocol_call({:predispatch_failure, reason}, c),
    do: AttemptProtocol.predispatch_failure(c, reason)

  defp protocol_call({:terminal_at, kind, fields, at}, c),
    do: AttemptProtocol.terminal_at(c, kind, fields, at)

  defp protocol_call({:terminal, kind, fields}, c), do: AttemptProtocol.terminal(c, kind, fields)
  defp protocol_call({:close}, c), do: AttemptProtocol.close(c)
  defp protocol_call({:dispatch_state}, c), do: AttemptProtocol.dispatch_state(c)

  defp protocol_call({:authorized?}, c),
    do: AttemptProtocol.authorized?(c, AttemptProtocol.deadline_us())

  defp protocol_call({:authorized?, :without_context}, _c),
    do: AttemptProtocol.authorized?(nil, AttemptProtocol.deadline_us())

  defp protocol_call({:context}, c), do: AttemptProtocol.context() == c
  defp protocol_call({:deadline_us}, _c), do: AttemptProtocol.deadline_us()

  defp protocol_call({:take_terminal_candidate}, c),
    do: AttemptProtocol.take_terminal_candidate(c)

  # Stamps the clock gave differ per run; the scripted ones are small.
  defp mask(%{event_us: at} = map) when abs(at) > 1_000_000, do: mask(%{map | event_us: :clock})

  defp mask(%{started_at_us: at} = map) when is_integer(at) and abs(at) > 1_000_000,
    do: mask(%{map | started_at_us: :clock})

  defp mask(%{confirmed_at_us: at} = map) when is_integer(at) and abs(at) > 1_000_000,
    do: mask(%{map | confirmed_at_us: :clock})

  defp mask(%_{} = struct), do: struct
  defp mask(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, mask(value)} end)
  defp mask(list) when is_list(list), do: Enum.map(list, &mask/1)

  defp mask(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&mask/1) |> List.to_tuple()

  defp mask(value), do: value

  # The breaker's reopen delays, seeded jitter and shared counting, the WebSocket send's wait,
  # an accepted head's age, a transaction provider's retry advice and where a protocol ending
  # meets the attempt deadline, each at and around its boundaries.
  defp boundary_cases do
    # An operator's breaker settings reach both transports, so a connect failure's recovery
    # timeout may sit above the default.
    timeouts = [%{connect_failure: 1_000, auth_error: 10_000}, %{connect_failure: 2_000}]

    categories = [
      :connect_failure,
      :rate_limit,
      :server_error,
      :network_error,
      :timeout,
      :auth_error
    ]

    errors =
      for category <- categories,
          data <- [
            nil,
            %{retry_after_ms: 0},
            %{retry_after_ms: 2_500},
            %{"retry_after_ms" => 90_000}
          ],
          penalty <- [nil, false, true],
          do:
            JError.new(-32_000, "leaf", category: category, data: data, breaker_penalty?: penalty)

    reopenings =
      for error <- errors,
          opens <- [1, 2, 3, 4, 5, 6],
          max <- [30_000, 60_000],
          timeouts <- timeouts,
          do: {error, error.category, opens, max, timeouts}

    seconds = [0, 1, 999, 1_000, 1_001, 1_999, 2_000, 59_999, 60_000, 60_001]
    now = 1_700_000_000_000

    [
      {{CircuitBreaker, :leaf_reopen_delay, 6}, reopenings,
       fn {e, c, o, m, t} -> CircuitBreaker.leaf_reopen_delay(e, c, o, t, 1_000, m) end},
      {{CircuitBreaker, :leaf_add_jitter, 2},
       for(
         delay <- [0, 1, 19, 20, 21, 39, 40, 1_000, 4_000, 60_000],
         seed <- 1..8,
         do: {delay, seed}
       ), fn {d, seed} -> CircuitBreaker.leaf_add_jitter(d, {seed, 7, 11}) end},
      {{CircuitBreaker, :leaf_counts?, 2},
       for(e <- errors, shared <- [true, false, nil], do: {e, shared}),
       fn {e, shared} -> CircuitBreaker.leaf_counts?(e, shared) == true end},
      {{WsTransport, :leaf_call_timeout_ms, 1}, [0, 1, 999, 1_000, 1_001, 1_999, 2_000, 2_001],
       &WsTransport.leaf_call_timeout_ms/1},
      {{HeadPolicy, :leaf_block_age_ms, 2},
       for(stamp <- [-1, 0, 1, 2, 999, 1_000, 1_001, 1_002], do: {1_000_000 + stamp, 1_000}) ++
         [{now, div(now, 1_000) + 1}, {now, div(now, 1_000)}, {now, div(now, 1_000) - 61}],
       fn {n, t} -> HeadPolicy.leaf_block_age_ms(n, t) end},
      {{TransactionConfirmation, :leaf_retry_text, 1}, [nil | seconds],
       &TransactionConfirmation.leaf_retry_text/1},
      {{RequestOwner, :leaf_protocol_past_deadline?, 2},
       for(event <- [-1, 0, 1, 99, 100, 101], do: {100, event}),
       fn {d, e} -> RequestOwner.leaf_protocol_past_deadline?(d, e) end}
    ]
  end

  # Every reply a WebSocket send settles, each send refusal, each request deadline, and each
  # run of messages a send awaits, all inside an attempt context.
  # The local head checks in order at each boundary, the preferred height, the retry target,
  # the refusal text, the recovery gap and the age limit.
  defp head_cases do
    now = 1_700_000_000_000
    second = div(now, 1_000)

    checks =
      for height <- [99, 100, 101],
          target <- [nil, 100],
          minimum <- [nil, 100],
          stamp <- [second - 61, second - 60, second - 30, second, second + 15, second + 16],
          max_age <- [48_000, 60_000],
          do: {height, stamp, now, target, minimum, max_age}

    policies =
      for recovery <- [nil, %{height: 99}, %{height: 100}, %{height: 101}],
          minimum <- [nil, 100],
          do: %{head_policy: %{mode: "local", recovery: recovery, minimum_height: minimum}}

    acquisitions = [
      {"eth_blockNumber", []},
      {"eth_blockNumber", [1]},
      {"eth_getBlockByNumber", ["latest", true]},
      {"eth_getBlockByNumber", ["latest", false]},
      {"eth_getBlockByNumber", ["latest", "x"]},
      {"eth_getBlockByNumber", ["0x1", false]},
      {"eth_getBlockByNumber", ["latest"]},
      {"eth_call", []},
      {nil, nil}
    ]

    reasons = [
      :invalid_head_response,
      :target_mismatch,
      :head_too_old,
      :head_in_future,
      :head_regression,
      :block_hash_changed,
      :floor_unavailable,
      :invalid_quantity,
      "head_too_old",
      nil
    ]

    [
      {{HeadPolicy, :leaf_check, 6}, checks,
       fn {h, s, n, t, m, a} -> HeadPolicy.leaf_check(h, s, n, t, m, a) end},
      {{HeadPolicy, :selection_options, 1},
       policies ++ [%{head_policy: nil}, %{head_policy: %{mode: "global"}}],
       &HeadPolicy.selection_options/1},
      {{HeadPolicy, :acquisition?, 2}, acquisitions,
       fn {m, p} -> HeadPolicy.acquisition?(m, p) end},
      {{HeadPolicy, :leaf_target, 2}, for(e <- [nil, :error], m <- [nil, 100], do: {e, m}),
       fn {e, m} -> HeadPolicy.leaf_target(e, m) end},
      {{HeadPolicy, :leaf_reason, 1}, reasons, &HeadPolicy.leaf_reason/1},
      {{HeadPolicy, :leaf_recovery_gap, 2},
       for(r <- [nil, %{height: 99}, %{height: 100}, %{height: 105}], do: {r, 100}),
       fn {r, h} -> HeadPolicy.leaf_recovery_gap(r, h) end},
      {{HeadPolicy, :leaf_max_age, 1}, [nil, 0, -1, 1, 2_000, 12_000, 15_000, 20_000, 1.5, "x"],
       &HeadPolicy.leaf_max_age/1},
      {{Admission, :accept, 2}, published_blocks(),
       fn {raw, block} -> leaf_accept(raw, block) end},
      {{HeadPolicy, :selection_request, 1},
       for(
         {method, params} <- acquisitions,
         policy <- [
           nil,
           %{mode: "local"},
           %{mode: "global", grant: %{block: %{"hash" => "0xab"}}}
         ],
         policy == nil or HeadPolicy.acquisition?(method, params),
         do: %{method: method, params: params, head_policy: policy}
       ), &HeadPolicy.selection_request/1}
    ]
  end

  # Fetched blocks at, above and below the published height, with the published hash in either
  # case, another hash and none, full and hashed transactions, and malformed results, against
  # published blocks with an integer, float or missing height and a missing hash.
  defp published_blocks do
    hash = "0x" <> String.duplicate("ab", 32)
    txs = [[], [%{"hash" => "0x1"}], [%{}, %{}], ["0x1"], [%{}, "0x1"], nil, %{}]

    results =
      for(
        number <- ["0x64", "0x65", "0x63", "0x064", 100, nil],
        h <- [hash, String.upcase(hash), "0x" <> String.duplicate("cd", 32), nil, 5],
        t <- txs,
        do: %{"number" => number, "hash" => h, "transactions" => t}
      ) ++
        [%{"number" => "0x64", "hash" => hash}, nil, [], "0x64"]

    raws =
      Enum.map(results, &Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => &1})) ++
        [~s({"jsonrpc":"2.0","id":1}), "{", ""]

    blocks = [
      %{"height" => 100, "hash" => hash},
      %{"height" => 100.0, "hash" => hash},
      %{"height" => 100},
      %{"hash" => hash}
    ]

    for raw <- raws, block <- blocks, do: {raw, block}
  end

  defp leaf_accept(raw, block) do
    Admission.accept(
      %Lasso.RPC.Response.Success{id: 1, jsonrpc: "2.0", raw_bytes: raw},
      %{head_policy: %{grant: %{block: block}, last_error: nil}}
    )
  end

  # Every batch of up to four routes, each a head class with or without a learned deferral, and
  # every run of up to four channels from known and unknown vendors in two bands, against no
  # sibling group, one and two.
  defp rank_cases do
    effects = [{:a, 0, nil}, {:b, 1, nil}, {:c, 2, nil}, {:d, 0, %{}}, {:e, 1, %{}}, {:f, 2, %{}}]

    channels =
      for url <- [
            "https://eth.alchemy.com/v2/k",
            "https://eth.drpc.org",
            "https://mainnet.infura.io/v3/k",
            "https://node.example.org",
            nil
          ],
          band <- [0, 1],
          do: %{template_provider_config: %{url: url}, transport: :http, band: band}

    runs = fn pool -> Enum.flat_map(0..4, &sequences(pool, &1)) end

    [
      {{Effects, :leaf_precedence, 1}, runs.(effects), &Effects.leaf_precedence/1},
      {{SiblingLast, :order, 4},
       for(
         run <- runs.(channels),
         groups <- [[], [:alchemy], [:alchemy, :drpc]],
         do: {run, groups}
       ), fn {run, groups} -> SiblingLast.order(run, groups, & &1, & &1.band) end}
    ]
  end

  defp sequences(_pool, 0), do: [[]]

  defp sequences(pool, length),
    do: for(item <- pool, rest <- sequences(pool, length - 1), do: [item | rest])

  # The strategy orders over every run of up to four routes from a pool with a repeated instance,
  # an alternate transport and an unidentified route, under evidence that mixes measured, stale,
  # unreliable and missing summaries, priorities with ties and gaps, and failure rates around
  # the floor; random orders run from fixed seeds and from constant draws at both ends.
  defp strategy_cases do
    pool = [
      %{provider_id: "a", instance_id: "a", transport: :http, profile: "p", chain_id: 1},
      %{provider_id: "a", instance_id: "a", transport: :ws, profile: "p", chain_id: 1},
      %{provider_id: "b", instance_id: "b", transport: :http, profile: "p", chain_id: 1},
      %{provider_id: "c", instance_id: "c", transport: :http, profile: "p", chain_id: 1},
      %{provider_id: "d", instance_id: nil, transport: :http, profile: "p", chain_id: 1}
    ]

    runs = Enum.flat_map(0..4, &sequences(pool, &1))
    keys = [{"a", :http}, {"a", :ws}, {"b", :http}, {"c", :http}]
    provider_routes = [{"a", :http}, {"a", :ws}, {"b", :http}, {"c", :http}, {"d", :http}]

    evidence = [
      nil,
      {:qualified, 10},
      {:qualified, 40.0},
      {:qualified, 10.0},
      {:stale, 5},
      {:unreliable, 20},
      {:unreliable, nil},
      {:qualified, 0}
    ]

    summaries =
      for i <- 0..11 do
        for {key, j} <- Enum.with_index(keys),
            entry = Enum.at(evidence, rem(i * (j + 3) + j * j, length(evidence))),
            entry != nil,
            into: %{},
            do: {key, summary(key, entry)}
      end

    priorities = [nil, %{}, %{"a" => 1, "b" => 1, "c" => 0}, %{"b" => 2, "d" => 2}]

    rates = [nil, 0, 0.0, 0.01, 0.03125, 0.05, 0.0625, 0.2, 0.5, 1.0]

    rate_maps =
      for i <- 0..11,
          do:
            Map.new(Enum.with_index(keys), fn {key, j} ->
              {key, Enum.at(rates, rem(i * (j + 2) + j, 10))}
            end)

    seeded = fn seed, call ->
      :rand.seed(:exsss, {7, 11, seed})
      call.()
    end

    uniform_fns = [:seeded, 0.0, 0.5, 1.0]

    draw = fn
      :seeded -> &:rand.uniform/0
      constant -> fn -> constant end
    end

    weighted =
      Enum.flat_map(0..4, &sequences([{:x, 1}, {:y, 1.0}, {:z, 0.5}, {:w, 2}, {:v, 1.0e-3}], &1))

    seen_sets = [nil, MapSet.new(), MapSet.new(["a"]), MapSet.new([{"p", 1, "d"}, "c"])]

    [
      {{Priority, :rank_channels, 5}, for(run <- runs, p <- priorities, do: {run, p}),
       fn {run, p} ->
         Priority.rank_channels(run, "eth_call", %{provider_priorities: p}, "p", 1)
       end},
      {{BalancedFast, :rank, 6},
       for(
         run <- runs,
         map <- summaries,
         beta <- [3.0, 8.0],
         seed <- [1, 2],
         do: {run, map, beta, seed}
       ),
       fn {run, map, beta, seed} ->
         ctx = %{routing_summaries: map, workload_key: :default}

         seeded.(seed, fn ->
           {BalancedFast.rank(run, ctx, "p", 1, :fastest, beta), :rand.uniform()}
         end)
       end},
      {{BalancedFast, :hedge_target, 2},
       for(run <- runs, map <- [nil | summaries], seed <- [1, 2], do: {run, map, seed}),
       fn {run, map, seed} ->
         seeded.(seed, fn ->
           {BalancedFast.hedge_target(run, %{routing_summaries: map}), :rand.uniform()}
         end)
       end},
      {{BalancedFast, :relative_weights, 2},
       for(
         latencies <- [[], [10], [10, 20.0, 40], [5.0, 5, 1.0e-3], [300, 7, 7.0]],
         beta <- [1, 2.0, 3.0, 8.0],
         do: {latencies, beta}
       ), fn {latencies, beta} -> BalancedFast.relative_weights(latencies, beta) end},
      {{BalancedFast, :weighted_permutation, 2},
       for(items <- weighted, fun <- uniform_fns, seed <- [1, 2], do: {items, fun, seed}),
       fn {items, fun, seed} ->
         seeded.(seed, fn ->
           {BalancedFast.weighted_permutation(items, draw.(fun)), :rand.uniform()}
         end)
       end},
      {{LoadBalanced, :order, 3},
       for(run <- runs, rates <- rate_maps, seed <- [1, 2], do: {run, rates, seed}),
       fn {run, rates, seed} ->
         seeded.(seed, fn ->
           ordered =
             LoadBalanced.order(
               run,
               &(&1.instance_id || {&1.profile, &1.chain_id, &1.provider_id}),
               &Map.get(rates, {&1.instance_id, &1.transport})
             )

           {ordered, :rand.uniform()}
         end)
       end},
      {{LoadBalanced, :distinct_instances_first, 2},
       for(run <- runs, seen <- seen_sets, do: {run, seen}),
       fn {run, seen} -> LoadBalanced.distinct_instances_first(run, seen) end},
      {{Selection, :tier_channels, 3}, for(run <- runs, i <- 0..11, do: {run, i}),
       fn {run, i} ->
         states = [:closed, :half_open, :open, nil]
         limits = [false, true, nil]

         circuits =
           for {{provider, transport}, j} <- Enum.with_index(provider_routes),
               rem(i + j, 5) != 4,
               into: %{},
               do: {{provider, transport}, Enum.at(states, rem(i * (j + 1) + j, 4))}

         limited =
           for {provider, j} <- Enum.with_index(["a", "b", "c"]),
               rem(i + j, 4) != 3,
               into: %{},
               do:
                 {provider,
                  %{
                    http: Enum.at(limits, rem(i + j, 3)),
                    ws: Enum.at(limits, rem(i * 2 + j, 3))
                  }}

         Selection.tier_channels(run, circuits, limited)
       end},
      {{RoutingPlan, :route_first, 3},
       for(
         run <- runs,
         route <- [nil, %{providers: []}, %{providers: ["c", "a"]}, %{providers: ["b", "d", "b"]}],
         do: {run, route}
       ),
       fn {run, route} ->
         RoutingPlan.route_first(struct(RoutingPlan, route: route), run, & &1.provider_id)
       end},
      {{LoadBalanced, :order_fallbacks, 3},
       for(
         run <- runs,
         method <- ["eth_getBalance", "eth_sendRawTransaction"],
         seen <- seen_sets,
         do: {run, method, seen}
       ), fn {run, method, seen} -> LoadBalanced.order_fallbacks(run, method, seen) end}
    ]
  end

  # Candidate gating over candidates with each transport set, circuit state and rate limit per
  # transport, archival and newHeads configuration, under every protocol, both gate switches,
  # each requirement and exclusions, in each listing mode; the capability fallback and the
  # ranked re-gate decision over the gated sets.
  defp eligibility_cases do
    transport_sets = [[], [:http], [:ws], [:http, :ws]]
    states = [:closed, :half_open, :open, :deferred]

    candidates =
      for {transports, t} <- Enum.with_index(transport_sets),
          i <- 0..5,
          do: %{
            id: "p#{t}#{i}",
            instance_id: "i#{t}",
            transports: transports,
            circuit_state: %{http: Enum.at(states, rem(i, 4)), ws: Enum.at(states, rem(i + t, 4))},
            rate_limited: %{http: rem(i, 3) == 1, ws: rem(i + t, 2) == 1},
            config: %{
              archival: Enum.at([true, false, nil], rem(i + t, 3)),
              subscribe_new_heads: rem(i, 2) == 0
            }
          }

    sets = for start <- 0..23//4, do: Enum.slice(candidates, start, 7)

    filter_sets =
      for protocol <- [:http, :ws, :both, nil],
          half_open <- [false, true],
          limited <- [false, true],
          {archival, subscribe} <- [{false, false}, {true, false}, {nil, true}],
          exclude <- [nil, [], ["p10", "p32"]],
          do: %{
            protocol: protocol,
            include_half_open: half_open,
            exclude_rate_limited: limited,
            requires_archival: archival,
            requires_subscribe_new_heads: subscribe,
            exclude: exclude
          }

    pairs =
      for set <- sets,
          k <- 0..2,
          do: for({c, j} <- Enum.with_index(set), do: {c, Enum.take(c.transports, rem(j + k, 3))})

    [
      {{CandidateListing, :leaf_gate, 3},
       for(
         set <- sets,
         filters <- filter_sets,
         mode <- [:full, :routing, :ranked],
         do: {set, filters, mode}
       ), fn {set, filters, mode} -> CandidateListing.leaf_gate(set, filters, mode) end},
      {{CandidateListing, :leaf_capable, 1}, pairs, &CandidateListing.leaf_capable/1},
      {{CandidateListing, :leaf_resolve_gates?, 3},
       for(
         set <- sets,
         other <- [[], Enum.take(set, 3)],
         mode <- [:full, :routing, :ranked],
         do: {set, other, mode}
       ), fn {set, other, mode} -> CandidateListing.leaf_resolve_gates?(mode, other, set) end}
    ]
  end

  defp summary({instance, transport}, {state, mean}) do
    %Summary{
      upstream_instance_id: instance,
      chain_id: 1,
      transport: transport,
      workload_key: :default,
      state: state,
      support_source: :client,
      generation: 1,
      mean_latency_ms: mean
    }
  end

  # Every analysis entry point over methods with a block parameter at each position, block-hash
  # methods and methods with none; each selector at its boundaries, EIP-1898 objects, log filters
  # and the trace range method; with no head, a head and a head with each threshold.
  defp analysis_cases do
    hash = "0x" <> String.duplicate("ab", 32)

    values = [
      "earliest",
      "latest",
      "pending",
      "safe",
      "finalized",
      "Latest",
      "0x0",
      "0x00",
      "0x1",
      "0xA",
      "0xa",
      "0x3e8",
      "0x10",
      "0x-1",
      "0x+1",
      "0x",
      "0x1\n",
      "0xg",
      "0X1",
      "0x7fffffffffffffff",
      "0x8000000000000000",
      "0xffffffffffffffff",
      "0x1" <> String.duplicate("0", 16),
      hash,
      "0x" <> String.duplicate("AB", 32),
      "0x" <> String.duplicate("a", 63) <> "\n",
      hash <> "\n",
      "0x" <> String.duplicate("g", 64),
      1,
      -1,
      0,
      nil,
      true,
      %{},
      %{"blockNumber" => "0x1"},
      %{"blockNumber" => "0x01"},
      %{"blockNumber" => "0x1\n"},
      %{"blockNumber" => 1},
      %{"blockNumber" => "0x1", "requireCanonical" => true},
      %{"blockHash" => hash},
      %{"blockHash" => hash <> "\n"},
      %{"blockHash" => hash, "requireCanonical" => true},
      %{"blockHash" => hash, "requireCanonical" => false},
      %{"blockHash" => hash, "requireCanonical" => "x"},
      %{"blockHash" => "0x1"},
      %{"blockNumber" => "0x1", "blockHash" => hash}
    ]

    methods = ~w(eth_getBlockByNumber eth_getBlockReceipts eth_call eth_getBalance eth_getProof
                 eth_getStorageAt eth_feeHistory eth_getCode eth_getBlockByHash
                 debug_traceBlockByHash debug_traceCall trace_call trace_callMany
                 debug_storageRangeAt debug_traceBlockByNumber trace_block eth_blockNumber
                 eth_getTransactionByHash) ++ [nil]

    positional =
      for value <- values,
          params <- [[value], ["0xabc", value], ["0xabc", "0xdef", value]],
          do: params

    plain =
      for method <- methods,
          params <- positional ++ [[], %{"a" => 1}, "0x1"],
          do: {method, params}

    bounds = [:absent, "earliest", "latest", "0x1", "0x10", "0x-1", "0x01", nil, false, hash, 5]

    filters =
      for(
        from <- bounds,
        to <- bounds,
        do:
          [{"fromBlock", from}, {"toBlock", to}]
          |> Enum.reject(&(elem(&1, 1) == :absent))
          |> Map.new()
      ) ++
        [
          %{"blockHash" => hash},
          %{"blockHash" => hash <> "\n"},
          %{"blockHash" => 5},
          %{"blockHash" => hash, "fromBlock" => "0x1"},
          %{"blockHash" => hash, "toBlock" => nil},
          %{"address" => ["0x1", "0x2", "0x3"]},
          %{"address" => "0x1"},
          %{"address" => 5, "fromBlock" => "0x1", "toBlock" => "0x10"}
        ]

    logs =
      for method <- ["eth_getLogs", "trace_filter"],
          params <- Enum.map(filters, &[&1]) ++ [[], [%{}, 1], ["x"], %{}],
          do: {method, params}

    traces =
      for params <- [
            [1],
            [0],
            [-1],
            [9_223_372_036_854_775_808],
            [1, 2],
            [1, "x"],
            [],
            ["0x1"],
            %{}
          ],
          do: {"debug_getModifiedAccountsByNumber", params}

    requests = plain ++ logs ++ traces

    options = [
      [],
      [consensus_height: 1_000],
      [consensus_height: 1_000, archival_threshold: 10],
      [consensus_height: 1_000, archival_threshold: nil]
    ]

    facts =
      Enum.map(requests, fn {method, params} ->
        call(RequestAnalysis, :block_facts, [method, params])
      end)

    [
      {{RequestAnalysis, :resources, 0}, [nil],
       fn nil -> call(RequestAnalysis, :resources, []) end},
      {{RequestAnalysis, :block_facts, 2}, requests,
       fn {method, params} -> call(RequestAnalysis, :block_facts, [method, params]) end},
      {{RequestAnalysis, :historical_height, 2}, requests,
       fn {method, params} -> call(RequestAnalysis, :historical_height, [method, params]) end},
      {{RequestAnalysis, :analyze, 2}, requests,
       fn {method, params} -> RequestAnalysis.analyze(method, params) end},
      {{RequestAnalysis, :analyze, 3},
       for({method, params} <- requests, opts <- options, do: {method, params, opts}),
       fn {method, params, opts} -> RequestAnalysis.analyze(method, params, opts) end},
      {{RequestAnalysis, :selector_class, 2},
       for(
         method <- ["eth_blockNumber", "eth_call"],
         fact <- Enum.uniq([nil | facts]),
         do: {method, fact}
       ), fn {method, fact} -> call(RequestAnalysis, :selector_class, [method, fact]) end}
    ]
  end

  # Every path a finished send takes: each method, error category and dispatch count, with no
  # captured route, an only route and a preferred one, possible broadcasts that match the last
  # send or differ from it, the route that answered or none, and lookups that find the
  # transaction, find none, answer otherwise, fail or have no route. Records which routes each
  # confirmation asked and in what order.
  defp confirmation_cases do
    route = fn provider, instance ->
      %{
        profile: "leaf",
        provider_id: provider,
        instance_id: instance,
        transport: :http,
        route_generation: 1
      }
    end

    a = route.("a", "a1")
    b = route.("b", "b1")
    gone = route.("gone", "g1")

    captures = [
      nil,
      {:ok, 1,
       struct(RoutingPlan,
         route: %{key: "send", mode: :only, providers: ["a", "b"]},
         providers: [%{id: "a"}]
       )},
      {:ok, 1,
       struct(RoutingPlan,
         route: %{key: "send", mode: :prefer, providers: ["a"]},
         providers: [%{id: "a"}, %{id: "b"}]
       )}
    ]

    errors = [
      JError.new(-32_000, "nonce too low", category: :provider_error),
      JError.new(-32_000, "busy", category: :provider_error, data: %{retry_after_ms: 1_500}),
      JError.new(-32_602, "invalid", category: :invalid_params),
      JError.new(-32_005, "limited", category: :rate_limit, retriable?: true)
    ]

    broadcasts = [
      {[], nil},
      {[a], a},
      {[a, b], a},
      {[a, route.("a", "a2"), gone], b}
    ]

    answers = [
      %{},
      %{"a" => :found, "b" => :found},
      %{"a" => :null, "b" => :found},
      %{"a" => :null, "b" => :null},
      %{"a" => :other, "b" => :null},
      %{"a" => :failed, "b" => :upper}
    ]

    inputs =
      for method <- ["eth_sendRawTransaction", "eth_sendRawTransactionSync", "eth_call"],
          result <- Enum.map(errors, &{:error, &1}) ++ [:ok],
          count <- [0, 1],
          capture <- captures,
          {possible, terminal} <- broadcasts,
          answered <- [nil, {:response, b}, {:none, b}],
          script <- answers,
          not (answered in [nil, {:none, b}] and possible == []),
          do: {method, result, count, capture, possible, terminal, answered, script}

    [
      {{TransactionConfirmation, :confirm, 6}, inputs, &leaf_confirm/1}
    ]
  end

  defp leaf_confirm({method, result, count, capture, possible, terminal, answered, script}) do
    hash = Lasso.Core.Support.TransactionOutcome.hash(["0x01"])

    fact =
      case answered do
        {:response, _route} ->
          struct(Lasso.RPC.AttemptTerminal.Response,
            kind: :application_error,
            identity: identity()
          )

        _ ->
          nil
      end

    ctx =
      context(method,
        params: ["0x01"],
        start_time: 0,
        execution_envelope: %{envelope(method) | dispatch_count: count},
        routing_capture: capture,
        possible_broadcasts: possible,
        terminal_attempt_channel: terminal,
        terminal_attempt_fact: fact
      )

    execute = fn _scope, _chain, "eth_getTransactionByHash", [^hash], opts ->
      provider = opts.captured_channel.provider_id

      Process.put(:leaf_lookups, [
        {provider, opts.timeout_ms > 0} | Process.get(:leaf_lookups, [])
      ])

      case Map.get(script, provider, :null) do
        :found -> leaf_lookup_reply(%{"hash" => hash})
        :upper -> leaf_lookup_reply(%{"hash" => String.upcase(hash)})
        :null -> leaf_lookup_reply(nil)
        :other -> leaf_lookup_reply(%{"hash" => 5})
        :failed -> {:error, JError.new(-32_000, "down", category: :network_error), nil}
      end
    end

    answered_route = fn _ctx ->
      case answered do
        {_kind, route} -> route
        nil -> nil
      end
    end

    route_channel = fn _ctx, route ->
      if route.provider_id == "gone", do: nil, else: Map.put(route, :chain_id, 1)
    end

    Process.put(:leaf_lookups, [])

    outcome =
      case result do
        {:error, error} ->
          TransactionConfirmation.confirm(
            {:error, error, ctx},
            nil,
            nil,
            execute,
            answered_route,
            route_channel
          )

        :ok ->
          TransactionConfirmation.confirm(
            {:ok, :value, ctx},
            nil,
            nil,
            execute,
            answered_route,
            route_channel
          )
      end

    {untimed(outcome), Enum.reverse(Process.get(:leaf_lookups))}
  end

  # A confirmed send records its latency since the request started, which differs per run.
  defp untimed({kind, value, ctx}),
    do: {kind, value, Map.drop(ctx, [:end_to_end_latency_ms, :lasso_overhead_ms])}

  defp leaf_lookup_reply(result) do
    {:ok,
     %Lasso.RPC.Response.Success{
       id: 1,
       jsonrpc: "2.0",
       raw_bytes: Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "result" => result})
     }, nil}
  end

  # The last attempt's error as each retirement finds it: a typed error, an untyped one or none,
  # through a captured route or none, as a broadcast or a replay-safe read, held as the
  # original by the claim audit, by null recovery, by neither, or by an audit holding another.
  defp retirements do
    for capture <- [nil, {:ok, 1, %{route: %{}}}],
        safety <- [:replay_safe, :raw_transaction_broadcast],
        last <- [:typed, :untyped, :none],
        holder <- [:none, :claim, :recovery, :other_claim],
        reason <- [:retry_started, :retry_dispatched, :null_recovery_discarded],
        do: {{capture, safety, last, holder}, reason}
  end

  defp retiring({capture, safety, last, holder}) do
    error = JError.new(-32_000, "last", category: :provider_error)
    other = JError.new(-32_000, "other", category: :provider_error)

    last_error =
      case last do
        :typed -> error
        :untyped -> :timeout
        :none -> nil
      end

    held =
      case holder do
        :none -> []
        :claim -> [claim_audit: struct(ClaimAudit.State, original_error: error)]
        :other_claim -> [claim_audit: struct(ClaimAudit.State, original_error: other)]
        :recovery -> [null_recovery: struct(NullRecovery.State, original: error)]
      end

    context(
      "eth_sendRawTransaction",
      [
        execution_envelope: %{envelope("eth_sendRawTransaction") | execution_safety: safety},
        routing_capture: capture,
        last_attempt_error: last_error
      ] ++ held
    )
  end

  defp ws_cases do
    bodies = [
      ~s({"jsonrpc":"2.0","id":1,"result":"0x1"}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"execution reverted"}}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":3,"message":"execution reverted","data":"0x08c379a0"}}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32005,"message":"rate limited"}}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"the method eth_foo does not exist"}}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"nonce too low"}}),
      ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"already known"}})
    ]

    settles =
      for body <- bodies, method <- ["eth_call", "eth_sendRawTransaction"] do
        {:ok, validated} = UpstreamResponse.parse_unary(body)
        {{:ok, validated}, body, method}
      end ++
        for reason <- [:invalid_json, :missing_result],
            method <- ["eth_call"],
            do: {{:invalid, reason}, "x", method}

    refusals = [
      {:upstream_request_budget_exhausted, :ws},
      :deadline,
      :owner_down,
      :cancelled,
      :stale_generation,
      :stale_connection,
      :invalid_latch,
      :capacity,
      :not_connected,
      :duplicate_transport_id,
      :invalid_transport_id,
      :closed,
      {:send_failed, :einval}
    ]

    deadlines =
      for started <- [-50, 0, 100],
          timeout <- [0, 1, 30_000],
          attempt_deadline <- [nil, 50, 5_000_000, 100_000_000],
          do: {started, timeout, attempt_deadline}

    finals = [
      :timeout,
      {:disconnected, :closed},
      {:rejected, :stale_generation},
      {:rejected, :closed},
      {:response, 10},
      {:response, 11}
    ]

    # The trace differential's base build holds a tracked attempt to its owner's cutoff, so a
    # transport timeout runs only untracked.
    awaits =
      for lead <- [[], [{:accepted, 4}], [{:confirmed, 6}], [{:stale, {:disconnected, :closed}}]],
          final <- finals,
          certainty <- [:indeterminate, :dispatched],
          tracking <- [:tracked, :untracked],
          final != :timeout or tracking == :untracked,
          do: {lead ++ [final], certainty, tracking}

    [
      {{WsTransport, :leaf_settle, 3}, settles,
       fn {validation, raw_bytes, method} ->
         WsTransport.leaf_settle(validation, raw_bytes, method)
       end},
      {{WsTransport, :leaf_send_failure, 1}, refusals,
       &(&1 |> WsTransport.leaf_send_failure() |> mask())},
      {{WsTransport, :leaf_request_deadline, 3}, deadlines,
       fn {started, timeout, attempt_deadline} ->
         WsTransport.leaf_request_deadline(started, timeout, attempt_deadline)
       end},
      {{WsTransport, :leaf_await, 3}, awaits,
       fn {messages, certainty, tracking} ->
         messages |> WsTransport.leaf_await(certainty, tracking) |> mask()
       end}
    ]
  end

  # Every validated answer in time, at its cutoff and past it, for an ordinary read and a raw
  # transaction broadcast; each request deadline; each rejection a send returned.
  defp http_cases do
    validations = [
      {:ok, %{"jsonrpc" => "2.0", "id" => 1, "result" => "0x1"}},
      {:error, JError.new(-32_000, "execution reverted")},
      {:error, JError.new(3, "execution reverted", data: "0x08c379a0")},
      {:error, JError.new(-32_005, "rate limited", data: %{retry_after_ms: 5})},
      {:error, JError.new(-32_601, "the method eth_foo does not exist")},
      {:error, JError.new(-32_000, "nonce too low")},
      {:error, JError.new(-32_000, "already known")},
      {:invalid, :invalid_json},
      {:invalid, :missing_result}
    ]

    settles =
      for validation <- validations,
          method <- ["eth_call", "eth_sendRawTransaction"],
          status <- [nil, 200, 429, 500],
          {validated_at_us, deadline_us} <- [{5, 10}, {10, 10}, {11, 10}],
          do: %{
            validation: validation,
            http_status: status,
            raw_bytes: "{}",
            response_lease: nil,
            method: method,
            provider_id: "leaf",
            profile: "default",
            chain_id: 1,
            provider_capabilities: nil,
            deadline_us: deadline_us,
            io_duration_us: 3,
            validated_at_us: validated_at_us
          }

    deadlines =
      for started <- [-50, 0, 100],
          timeout <- [0, 1, 30_000, -1, 1.5],
          attempt_deadline <- [nil, 50, 5_000_000, 100_000_000, :never],
          do: {started, timeout, attempt_deadline}

    rejections =
      for reason <- [
            {:rate_limit, %{status: 429, retry_after_ms: 2_000}},
            {:rate_limit, %{status: 429, retry_after_ms: 900_000}},
            {:rate_limit, %{status: 402}},
            {:server_error, %{status: 500, body: ""}},
            {:client_error, %{status: 400, body: "bad"}},
            {:network_error, "Connection closed"},
            {:response_limit, :response_too_large},
            :timeout
          ],
          error <- [:normalized, %{code: -32_000, category: :server_error}],
          method <- ["eth_sendRawTransaction", "eth_call"],
          do: {reason, error, method}

    [
      {{HttpTransport, :leaf_settle, 1}, settles, &HttpTransport.leaf_settle/1},
      {{HttpTransport, :leaf_request_deadline, 3}, deadlines,
       fn {started, timeout, attempt_deadline} ->
         HttpTransport.leaf_request_deadline(started, timeout, attempt_deadline)
       end},
      {{HttpTransport, :leaf_commit_rejection, 3}, rejections,
       fn {reason, error, method} ->
         reason |> HttpTransport.leaf_commit_rejection(error, method) |> mask()
       end}
    ]
  end

  # Every outcome a send returns, raises or throws, at each dispatch state and tracker health,
  # tracked or not, for an ordinary read and a raw transaction broadcast.
  defp finch_cases do
    error_body = ~s({"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"slow down"}})
    success_body = ~s({"jsonrpc":"2.0","id":1,"result":"0x1"})

    responses =
      for status <- [200, 204, 299, 302, 401, 402, 403, 404, 406, 408, 429, 500, 503],
          body <- [error_body, success_body, "not json", ""],
          headers <- [[], [{"retry-after", "3"}]],
          do: {:returned, {:ok, %Finch.Response{status: status, body: body, headers: headers}}}

    failures =
      [
        {:returned, {:error, {:response_limit, :response_too_large}}},
        {:returned, {:error, %Finch.Error{reason: :pool_timeout}}},
        {:returned, {:error, %Finch.HTTPError{reason: :invalid}}},
        {:returned, {:error, :unexpected}},
        {:raised, %RuntimeError{message: "boom"}},
        {:raised, %Finch.TransportError{reason: :closed}},
        {:caught, :exit, :shutdown},
        {:caught, :throw, %Finch.HTTPError{reason: :invalid}}
      ] ++
        for reason <- [:timeout, :econnrefused, :econnreset, :closed, :nxdomain, :ehostunreach],
            do: {:returned, {:error, %Finch.TransportError{reason: reason}}}

    outcomes =
      for outcome <- responses ++ failures,
          state <- [:not_started, :started, :confirmed],
          healthy <- [true, false],
          tracked <- [true, false],
          class <- [:replay_safe, :raw_transaction_broadcast],
          do: {{outcome, state, healthy}, tracked, class}

    [
      {{FinchAdapter, :leaf_request_outcome, 4}, outcomes,
       fn {input, tracked, class} ->
         input |> FinchAdapter.leaf_request_outcome(tracked, 7, class) |> mask()
       end},
      {{FinchAdapter, :leaf_handle_response, 3}, Enum.map(responses, &elem(elem(&1, 1), 1)),
       fn %Finch.Response{status: status, body: body, headers: headers} ->
         FinchAdapter.leaf_handle_response(status, body, headers)
       end},
      {{FinchAdapter, :leaf_send_start_error, 1},
       [{:upstream_request_budget_exhausted, :http}, :deadline_expired, :owner_down],
       &(&1 |> FinchAdapter.leaf_send_start_error() |> mask())}
    ]
  end

  defp reduce(steps),
    do: Enum.reduce(steps, ExecutionReducer.new(identity(), 0, 100), &reducer_step/2)

  defp reducer_step(:commit, state), do: ExecutionReducer.commit(state)
  defp reducer_step(:close, state), do: ExecutionReducer.close_deadline(state)

  defp reducer_step({:close, certainty}, state),
    do: ExecutionReducer.close_deadline(state, certainty)

  defp reducer_step({:batch, batch}, state), do: ExecutionReducer.observe_many(state, batch)
  defp reducer_step(observation, state), do: ExecutionReducer.observe(state, observation)

  defp pipeline_cases do
    channel = channel()
    sends = ~w(eth_getLogs eth_getBalance eth_sendRawTransaction)

    choice_contexts =
      for method <- sends,
          safety <- [:replay_safe, :raw_transaction_broadcast],
          count <- [0, 3],
          head <- [nil, %{last_error: JError.new(-32_000, "head", category: :provider_error)}],
          last <- [
            nil,
            JError.new(-32_601, "unsupported", category: :method_not_found),
            JError.new(-32_000, "last", category: :provider_error)
          ],
          range <- [
            nil,
            JError.new(-32_005, "range",
              category: :capability_violation,
              data: %{max_range: 1_000}
            )
          ],
          attempts <- [
            [],
            [attempt(:method_not_found)],
            [attempt(:method_not_found), attempt(:provider_error)],
            [attempt(false, false)]
          ],
          budget <- [
            {[], 0, nil},
            {[
               %{
                 provider_id: "p",
                 transport: :http,
                 reason: :upstream_request_budget_exhausted,
                 retry_after_ms: 1_500
               }
             ], 0, past()}
          ],
          capture <- [nil, {:ok, 1, %{route: %{}}}],
          do: {method, safety, count, head, last, range, attempts, budget, capture}

    build = fn {method, safety, count, head, last, range, attempts, {refusals, others, retry_at},
                capture} ->
      context(method,
        execution_envelope: %{
          envelope(method)
          | execution_safety: safety,
            dispatch_count: count,
            dispatch_limit: 3
        },
        head_policy: head,
        last_attempt_error: last,
        log_range_error: range,
        attempted_channels: attempts,
        budget_refusals: refusals,
        non_budget_attempts: others,
        budget_retry_at_ms: retry_at,
        routing_capture: capture,
        terminal_attempt_fact:
          struct(Lasso.RPC.AttemptTerminal.Response,
            kind: :application_error,
            identity: identity()
          )
      )
    end

    outcomes =
      for fact <- facts(),
          result <- [
            {:error, JError.new(-32_000, "x", category: :provider_error)},
            {:error, :timeout, 12},
            {:ok, :value, 3},
            :weird
          ],
          do: %{fact: fact, result: result}

    broadcast_errors = [
      JError.new(-32_000, "nonce too low", category: :client_error),
      JError.new(-32_004, "Upstream transport failed", category: :network_error),
      JError.new(-32_005, "response too large", category: :local_capacity_rejection),
      %JError{code: -32_601, message: 123, category: :method_not_found},
      %JError{code: -32_000, message: 123, category: :provider_error}
    ]

    broadcast =
      for method <- ["eth_sendRawTransaction", "eth_getBalance"],
          fact <- facts(),
          error <- broadcast_errors,
          do: {%{method: method}, %{fact: fact, result: {:error, error}}}

    pruned =
      for safety <- [:replay_safe, :unknown],
          facts <- [%{resource: :state, block: {:number, 1}}, %{resource: :logs}, nil],
          fact <- Enum.take(facts(), 50),
          do: {safety, facts, fact}

    terminal_contexts =
      [
        context("eth_getBalance"),
        context("eth_getBalance", terminal_reason: :caller_abandoned),
        context("eth_getBalance",
          terminal_reason: :deadline_exhausted,
          request_dispatch_certainty: :dispatched
        ),
        context("eth_getBalance", head_policy: %{mode: "global"}),
        context("eth_sendRawTransaction", terminal_reason: :dispatch_budget_exhausted)
      ]

    terminal_contexts = terminal_contexts ++ Enum.map(terminal_contexts, &Map.from_struct/1)

    [
      {{RequestPipeline, :leaf_exhaustion_error, 1}, choice_contexts,
       &RequestPipeline.leaf_exhaustion_error(build.(&1))},
      {{RequestPipeline, :leaf_dispatch_exhaustion_error, 1}, choice_contexts,
       &RequestPipeline.leaf_dispatch_exhaustion_error(build.(&1))},
      {{RequestPipeline, :leaf_profile_exhaustion, 2},
       for(
         i <- Enum.take_every(choice_contexts, 3),
         error <- [
           JError.new(-32_000, "generic", category: :provider_error),
           JError.new(-32_601, "unsupported", category: :method_not_found)
         ],
         do: {i, error}
       ), fn {i, error} -> RequestPipeline.leaf_profile_exhaustion(build.(i), error) end},
      {{RequestPipeline, :leaf_policy_dispatched_error, 1}, choice_contexts,
       &RequestPipeline.leaf_policy_dispatched_error(build.(&1))},
      {{RequestPipeline, :leaf_mixed_method_not_found?, 2},
       for(
         i <- Enum.take_every(choice_contexts, 5),
         error <- Enum.take(errors(), 5),
         do: {i, error}
       ), fn {i, error} -> RequestPipeline.leaf_mixed_method_not_found?(build.(i), error) end},
      {{RequestPipeline, :leaf_retire_last_error, 2}, retirements(),
       fn {i, reason} -> RequestPipeline.leaf_retire_last_error(retiring(i), reason) end},
      {{RequestPipeline, :leaf_no_channels_message, 3},
       for(
         reason <- [
           :no_eligible_providers,
           :archive_required,
           :transport_unavailable,
           :no_providers_configured,
           :providers_excluded,
           :circuit_open
         ],
         wait <- [nil, 0, -5, 999, 1_000, 1_999, 2.5, "x"],
         do: {reason, wait}
       ),
       fn {reason, wait} ->
         RequestPipeline.leaf_no_channels_message(context("eth_getBalance"), reason, wait)
       end},
      {{RequestPipeline, :leaf_bounded_error, 1},
       [
         :deadline_exhausted,
         :dispatch_budget_exhausted,
         :caller_abandoned,
         :candidate_budget_exhausted,
         :other
       ], &RequestPipeline.leaf_bounded_error/1},
      {{RequestPipeline, :leaf_possible_broadcast?, 2}, broadcast,
       fn {ctx, outcome} -> RequestPipeline.leaf_possible_broadcast?(ctx, outcome) end},
      {{RequestPipeline, :leaf_pruned_state_refusal?, 2},
       pruned ++
         for(
           safety <- [:unknown, :replay_safe],
           extra <- [%{}, %{block_facts: %{resource: :state, block: {:number, 1}}}],
           outcome <- [nil, %{}],
           do:
             {:partial,
              LeafParity.Inputs.put(extra, execution_envelope: %{execution_safety: safety}),
              outcome}
         ),
       fn
         # Requests and outcomes missing what a decision never reaches.
         {:partial, ctx, outcome} ->
           RequestPipeline.leaf_pruned_state_refusal?(ctx, outcome)

         {safety, facts, fact} ->
           ctx =
             context("eth_getBalance",
               execution_envelope: %{envelope("eth_getBalance") | execution_safety: safety},
               block_facts: facts
             )

           RequestPipeline.leaf_pruned_state_refusal?(ctx, %{
             fact: fact,
             result:
               {:error, JError.new(-32_000, "missing trie node", category: :block_not_available)}
           })
       end},
      {{RequestPipeline, :leaf_owner_error, 1}, outcomes, &RequestPipeline.leaf_owner_error/1},
      {{RequestPipeline, :leaf_owner_terminal_error, 2}, outcomes,
       &RequestPipeline.leaf_owner_terminal_error(&1, channel)},
      {{RequestPipeline, :leaf_fact_latency_ms, 1}, facts(),
       &RequestPipeline.leaf_fact_latency_ms/1},
      {{RequestPipeline, :leaf_authoritative_not_dispatched?, 1}, facts(),
       &RequestPipeline.leaf_authoritative_not_dispatched?/1},
      {{RequestPipeline, :build_request_terminal, 3},
       for(
         status <- [:ok, :error, :other],
         value <- Enum.take(errors(), 14),
         ctx <- terminal_contexts,
         do: {status, value, ctx}
       ),
       fn {status, value, ctx} -> RequestPipeline.build_request_terminal(status, value, ctx) end}
    ]
  end
end
