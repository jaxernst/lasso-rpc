defmodule LassoCore.SecondShellTest do
  @moduledoc """
  A second shell for the request core. It drives the request machine, `LassoCore.Request.step/2`,
  over a scripted fleet: it applies effects against the script, answers each query
  from it, and reports what it found, without deciding anything the core decides. Every upstream answer
  carries a capacity lease, which the shell releases as the core directs and records, so a
  second release of one lease fails the walk instead of disappearing.

  Named scenarios walk the paths the pipeline takes: a stale and a failed source before a
  served answer, a missing block
  recovered from an alternate or returned when the alternate fails, and a deadline that closes
  the walk. Around the walk it drives the phases the pipeline runs before and after it: head
  admission's publication, the rank order of the fleet, transaction confirmation's lookups with
  their leases, and a hedge's claim and run. Generated fleets check that every walk finishes once, within a bounded number of
  steps, with every lease released at most once and never both released and handed off.
  """
  use ExUnit.Case, async: true

  require LassoCore.Ending
  require LassoCore.Request.Recovery

  alias Lasso.Core.Request.TransactionConfirmation
  alias Lasso.Core.Support.{LogRangeLimit, TransactionOutcome}
  alias Lasso.JSONRPC.Error
  alias Lasso.RPC.{AttemptTerminal, RequestContext, Response.Success}
  alias Lasso.Test.EngineSimulation
  alias LassoCore.Classify.Transaction
  alias LassoCore.{Budget, Classify, Ending, Head, Projection, Rank, Request}
  alias LassoCore.Request.{Confirmation, ErrorChoice, Recovery}

  @baseline_walks 20_000
  @range_cap_walks [[200, 100], [100, 200], [nil, 100], [100, nil], [100, 100]]
  @range_budget_walk 2 * @baseline_walks + 12 + length(@range_cap_walks)
  @read_walks @range_budget_walk
  @send_walks 8_000
  @signed_method "eth_sendRawTransaction"
  @signed_params ["0x1234"]
  @timeout_ms 1_000
  @step_us 1_000
  @height 100
  @max_steps 400
  @upstream_constraints [:capability_violation, :block_not_available, :requires_archival]
  @log_range_refusal LogRangeLimit.declared_refusal(100)

  # Actions the generated walks must reach between them, so the checks are not vacuous.
  @reached [
    :capture_route,
    :pop,
    :demote,
    :pass_over,
    :walk_on,
    :retry_passed_over,
    :send,
    :report,
    :check_missing,
    :follow,
    :fallback,
    :fallback_end,
    :serve_success,
    :recover,
    :alternate_replaced,
    :alternate_null,
    :alternate_failed,
    :serve_original,
    :abandon_original,
    :stop,
    :exhausted
  ]

  describe "named paths" do
    test "a stale route and a failing route give way to a served answer" do
      run =
        walk(%{
          "a" => upstream(activation: :stale),
          "b" => upstream(answer: {:error, :server_error}),
          "c" => upstream(answer: :success)
        })

      assert run.answer == {:ok, "c"}
      assert disposed(run) == %{{"b", 1} => :retry_started}
      assert run.handed_off == [{"c", 1}]
    end

    test "a half-open circuit busy with its probe passes its route over as an open circuit" do
      run = walk(%{"a" => upstream(breaker: {:rejected, :half_open_busy})})

      assert run.answer == {:bounded, :admission_unavailable}
      assert run.request.terminal_reason == :circuit_open
    end

    test "a source whose every route fails ends exhausted with the last error" do
      run =
        walk(%{
          "a" => upstream(answer: {:error, :server_error}),
          "b" => upstream(answer: {:error, :server_error}, fallback?: false)
        })

      assert run.answer == {:error, "b"}
      assert disposed(run) == %{{"a", 1} => :retry_started}
    end

    test "a missing block is replaced by an alternate that has it" do
      run =
        walk(%{
          "a" => upstream(answer: :null, head: @height - 5),
          "b" => upstream(answer: :success, head: @height)
        })

      assert run.answer == {:ok, "b"}
      assert disposed(run) == %{{"a", 1} => :null_recovery_replaced}
    end

    test "a missing block whose alternate fails returns the original" do
      run =
        walk(%{
          "a" => upstream(answer: :null, head: @height - 5),
          "b" => upstream(answer: {:error, :server_error}, head: @height)
        })

      assert run.answer == {:ok, "a"}
      assert run.handed_off == [{"a", 1}]
    end

    test "a request past its deadline closes without a send" do
      run = walk(%{"a" => upstream(answer: :success)}, start_us: @timeout_ms * 1_000)

      assert run.answer == {:bounded, :deadline_exhausted}
      assert run.sends == []
    end
  end

  test "an observation that does not answer the query the request waits on is refused" do
    request =
      Request.new(
        Budget.new(@timeout_ms, {:replay_safe, :registry}, :none, "nonce"),
        "eth_getBalance",
        :unpinned
      )

    assert_raise ErlangError, ~r/unanswered/, fn ->
      Request.step(request, {:activated, :ok})
    end

    assert_raise ErlangError, ~r/unanswered/, fn ->
      Request.step(request, {:declared, :serves})
    end

    {:await, request, [:initialize_head], :capture_route} =
      Request.step(request, {:method, "eth_getBalance"})

    assert_raise ErlangError, ~r/unanswered/, fn ->
      Request.step(request, {:next, :ok})
    end

    {:done, [], {request, {:stop, :deadline_exhausted}}} =
      Request.step(request, {:route_captured, :deadline_exhausted})

    assert_raise ErlangError, ~r/unanswered/, fn ->
      Request.step(request, {:declared, :serves})
    end
  end

  describe "phases around the walk" do
    test "a granted publication serves the latest header without a send" do
      acquisition = Head.protected(:client, "eth_getBlockByNumber", ["latest", false])

      assert {:some, acquisition} = acquisition

      assert Head.admit(acquisition, {:granted, :grant}, :other) == {:serve_published, :header}
      assert Head.protected(:system, "eth_blockNumber", []) == :none
    end

    test "unranked candidates are walked in the order the core ranks them" do
      fleet = %{
        "a" => upstream(priority: 3, answer: {:error, :server_error}),
        "b" => upstream(priority: 1, answer: {:error, :server_error}),
        "c" => upstream(priority: 2, answer: :success)
      }

      run = walk(fleet)

      assert run.sends == ["b", "c"]
      assert run.answer == {:ok, "c"}
    end

    test "a failed raw send that may have broadcast is confirmed by lookup" do
      hash = "0x" <> String.duplicate("ab", 32)
      first = %{profile: "p", provider_id: "a"}
      last = %{profile: "p", provider_id: "b"}
      answers = %{first => :null, last => {:hash, hash}}

      assert Confirmation.path({:error, :server_error}, :send_raw, :other, :some, :uncaptured) ==
               :confirm

      broadcasts = Confirmation.broadcasts([first, last], last)
      {:routes, routes} = Confirmation.lookup_routes([last], broadcasts)

      evidence =
        Enum.reduce_while(routes, Confirmation.initial(routes), fn route, evidence ->
          :ask = Confirmation.lookup(:some, 500, true)
          answer = Map.fetch!(answers, route)
          Confirmation.combine(evidence, Confirmation.evidence(answer, hash))
        end)

      assert Confirmation.verdict(evidence, broadcasts) == :found
    end

    test "a served read may claim the stale hedge, and a found route takes the send" do
      assert Request.hedge_claim?(:client, :replay_safe, :state, false, false, :any)
      assert Request.hedge_within_span?(:any)
      refute Request.hedge_within_span?({{:some, 10}, {:ok, 5}, {:ok, 16}})
    end
  end

  test "every generated walk finishes once and disposes of each lease at most once" do
    runs =
      for seed <- 1..@read_walks do
        {fleet, options} = fleet(seed)
        {seed, walk(fleet, options)}
      end

    for {seed, run} <- runs do
      assert run.steps < @max_steps, "seed #{seed}"
      assert run.finished, "seed #{seed}"

      released = for {:release, token, _reason} <- run.commands, do: token
      assert released == Enum.uniq(released), "seed #{seed}"
      assert run.handed_off -- released == run.handed_off, "seed #{seed}"
      assert Enum.sort(released ++ run.handed_off) == Enum.sort(run.leases), "seed #{seed}"

      %{dispatch_count: count, dispatched_channels: channels} = run.request.budget
      assert count == length(channels), "seed #{seed}"
    end

    performed =
      for {_seed, run} <- runs, command <- run.performed, into: MapSet.new(), do: name(command)

    assert MapSet.subset?(MapSet.new(@reached), performed),
           inspect(MapSet.difference(MapSet.new(@reached), performed))
  end

  test "the Engine agrees with the legacy walk on covered actions" do
    {covered, excluded, groups, endings} = differential(1..@read_walks, &fleet/1, :plain?)
    assert groups == %{}

    IO.puts("Engine differential: #{covered} covered, #{Enum.sum(Map.values(excluded))} excluded")
    IO.inspect(Enum.sort(excluded), label: "First uncovered action")
    IO.inspect(Enum.sort(groups), label: "Accepted error choices")

    plain_endings = for {{true, ending}, count} <- endings, into: %{}, do: {ending, count}
    IO.inspect(plain_endings, label: "Plain-read endings")
  end

  test "captured and uncaptured raw sends agree with the legacy walk" do
    {covered, excluded, groups, endings} = differential(1..@send_walks, &send_fleet/1, :captured?)

    # An uncaptured send that spends its cap with a route left keeps the upstream's retry flag,
    # which legacy cleared. The flag then depends on the upstream, not on a spare route.
    assert groups == %{send_cap_keeps_upstream_retry: 10}

    reached = [
      {true, {:held, :no_candidate, :as_is, false}},
      {true, {:held, :fallback_exhausted, :as_is, false}},
      {true, {:held, :dispatch_budget_exhausted, :as_is, false}},
      {true, :admission_unavailable},
      {false, :upstream_attempts_exhausted},
      {false, {:held, :dispatch_budget_exhausted, :as_is, false}}
    ]

    assert Enum.all?(reached, &(Map.get(endings, &1, 0) > 0)), inspect(endings)

    IO.puts("Send differential: #{covered} covered, #{Enum.sum(Map.values(excluded))} excluded")
    IO.inspect(Enum.sort(excluded), label: "First uncovered send action")
    IO.inspect(Enum.sort(groups), label: "Accepted send error choices")
    IO.inspect(Enum.sort(endings), label: "Send endings by captured route")
  end

  defp differential(seeds, fleet_of, group) do
    {covered, excluded, caller_departures, differences, endings} =
      Enum.reduce(
        seeds,
        {0, %{}, [], [], %{}},
        fn seed, {covered, excluded, accepted, pending, endings} ->
          {fleet, options} = fleet_of.(seed)
          legacy = walk(fleet, options)

          case {legacy.late_answer?,
                Enum.find(Enum.reverse(legacy.performed), &engine_exclusion?/1)} do
            {true, _} ->
              {covered, Map.update(excluded, :late_past_attempt_deadline, 1, &(&1 + 1)), accepted,
               pending, endings}

            {false, nil} ->
              case Keyword.fetch!(options, :caller) do
                {:gone_at, n} when length(legacy.sends) > n ->
                  difference = {seed, "legacy sent after the caller left"}
                  {covered, excluded, [difference | accepted], pending, endings}

                caller ->
                  if match?({:gone_at, _}, caller) do
                    {:gone_at, n} = caller
                    assert length(legacy.sends) <= n
                  end

                  engine = engine_walk(fleet, options)
                  pending = assert_parity(seed, legacy, engine, caller, pending)
                  ending = differential_ending(engine)
                  key = {Keyword.fetch!(options, group), ending}

                  {covered + 1, excluded, accepted, pending,
                   Map.update(endings, key, 1, &(&1 + 1))}
              end

            {false, action} ->
              {covered, Map.update(excluded, name(action), 1, &(&1 + 1)), accepted, pending,
               endings}
          end
        end
      )

    assert covered > 0
    total = excluded |> Map.values() |> Enum.sum()
    assert covered + total + length(caller_departures) == Enum.count(seeds)
    assert caller_departures == []

    {covered, excluded, Enum.frequencies(differences), endings}
  end

  defp differential_ending(engine) do
    Enum.find_value(engine.log, fn
      {_, {:finish, %{reply: {:held, id, retry}, ending: ending}}} ->
        category =
          Enum.find_value(engine.log, fn
            {_, {:event, {:result, ^id, {:failure, _, category, _, _}}}} -> category
            _ -> nil
          end)

        {:held, ending, retry, category == :method_not_found}

      {_, {:finish, %{reply: {:local, {:upstream_request_budget_exhausted, _}}}}} ->
        :upstream_request_budget_exhausted

      {_, {:finish, %{reply: {:local, {:request, reason}}}}} ->
        reason

      {_, {:finish, %{reply: {:local, reason}}}} ->
        reason

      {_, {:finish, %{reply: {kind, _}}}} ->
        kind

      _ ->
        nil
    end)
  end

  test "signed sends agree with the legacy walk and confirmation shell" do
    hash = TransactionOutcome.hash(@signed_params)

    {covered, excluded} =
      Enum.reduce(1..4_000, {0, %{}}, fn seed, {covered, excluded} ->
        fleet = signed_fleet(seed, hash)
        legacy = walk(fleet, method: @signed_method)

        if legacy.late_answer? do
          {covered, Map.update(excluded, :late_past_attempt_deadline, 1, &(&1 + 1))}
        else
          engine = signed_engine(fleet, hash)

          context =
            "seed #{seed}\nlegacy: #{inspect(legacy, limit: :infinity)}\nEngine: #{inspect(engine.log, limit: :infinity)}"

          assert Enum.map(engine.sends, fn {_, route} -> route.provider_id end) == legacy.sends,
                 context

          {reply, lookups} = signed_reply(engine, fleet)

          case legacy_signed_reply(legacy, hash) do
            :select ->
              assert lookups == [] and reply == {:local, :indeterminate_dispatch}, context
              {covered, Map.update(excluded, :unrestricted_lookup_select, 1, &(&1 + 1))}

            {legacy_reply, legacy_lookups} ->
              assert lookups == legacy_lookups, context
              assert served(reply) == served(legacy_reply), context
              assert synth(reply) == synth(legacy_reply), context

              assert reply == legacy_reply, context

              {covered + 1, excluded}
          end
        end
      end)

    assert covered + Enum.sum(Map.values(excluded)) == 4_000

    assert covered > 0 and excluded[:unrestricted_lookup_select] > 0

    IO.puts("Signed differential: #{covered} covered, #{Enum.sum(Map.values(excluded))} excluded")
    IO.inspect(excluded, label: "First uncovered signed action")
  end

  test "already known after two possible broadcasts can confirm beyond the send cap" do
    hash = TransactionOutcome.hash(@signed_params)

    fleet = %{
      "a" => signed_upstream({:tx, -32_000, "upstream failed", %{}}, :null),
      "b" => signed_upstream({:tx, -32_000, "upstream failed", %{}}, :null),
      "c" => signed_upstream({:tx, -32_000, "already known", %{}}, {:hash, hash})
    }

    legacy = walk(fleet, method: @signed_method)
    engine = signed_engine(fleet, hash)
    assert legacy.sends == ["a", "b", "c"]
    assert Enum.map(engine.sends, fn {_, route} -> route.provider_id end) == legacy.sends
    expected = {{:synthesized, hash}, ["c"]}
    assert legacy_signed_reply(legacy, hash) == expected
    assert signed_reply(engine, fleet) == expected
  end

  defp signed_fleet(seed, hash) do
    expanded? = seed > @baseline_walks
    seed = if expanded?, do: seed - @baseline_walks, else: seed
    draw = :rand.seed_s(:exsss, {seed, seed * 3, seed * 5})
    {count, draw} = int(draw, 1..3)

    {fleet, _} =
      Enum.map_reduce(1..count, draw, fn index, draw ->
        {answer, draw} =
          pick(draw, [
            :success,
            :timeout,
            {:tx, -32_000, "unknown rejection", %{x: index}},
            {:tx, -32_000, "already known", %{x: index}},
            {:tx, -32_001, "nonce too low", %{x: index}}
          ])

        {lookup, draw} = pick(draw, [:null, :null, :failed, {:hash, hash}, {:hash, "0xdead"}])
        {cost_us, draw} = pick(draw, [@step_us, @step_us, div(@timeout_ms * 1_000, 2)])
        {{<<?a + index - 1>>, signed_upstream(answer, lookup, cost_us)}, draw}
      end)

    Map.new(fleet)
  end

  defp signed_upstream(answer, lookup, cost_us \\ @step_us) do
    fallback? =
      case answer do
        {:tx, code, message, _} -> Transaction.resolution(code, message).retriable?
        _ -> true
      end

    upstream(answer: answer, lookup: lookup, fallback?: fallback?, cost_us: cost_us)
  end

  defp signed_engine(fleet, hash) do
    ordered =
      for {id, upstream} <- Enum.sort(fleet) do
        route = tx_route(id)

        %{
          route: route,
          gate: engine_gate(upstream),
          audience: :public,
          lookup: upstream.lookup,
          result: signed_result(route, upstream.answer),
          delay: upstream.cost_us
        }
      end

    policy = %{max_sends: 3, hedge_after_us: :none, settle: :first_accepted}

    EngineSimulation.run(policy, @timeout_ms * 1_000, ordered,
      start: %{signed_send: {:send_raw, hash, :public}}
    )
  end

  defp signed_result(route, :success), do: {:ok, route}
  defp signed_result(route, :timeout), do: {:send_error, route, :retry, :transport, :possible}

  defp signed_result(route, {:tx, code, message, _}) do
    {action, reason} = Transaction.classify(code, message)
    disposition = if action == :failover, do: :retry, else: :stop
    broadcast = if reason == :other and code != -32_601, do: :possible, else: :rejected
    {:send_error, route, disposition, :response, broadcast}
  end

  defp signed_reply(engine, fleet) do
    {_, {:finish, %{reply: reply}}} = Enum.find(engine.log, &match?({_, {:finish, _}}, &1))

    reply =
      case reply do
        {:held, id, :as_is} ->
          {^id, route} = List.keyfind(engine.sends, id, 0)
          signed_answer(route.provider_id, fleet[route.provider_id].answer)

        {:attempt, id} ->
          {^id, route} = List.keyfind(engine.sends, id, 0)
          signed_answer(route.provider_id, fleet[route.provider_id].answer)

        reply ->
          reply
      end

    {reply, Enum.map(engine.lookups, fn {route, _} -> route.provider_id end)}
  end

  defp signed_answer(id, :success), do: {:ok, id}
  defp signed_answer(id, :timeout), do: {:error, id, :timeout}
  defp signed_answer(id, {:tx, code, _message, data}), do: {:error, id, {code, data}}

  defp synth({:synthesized, _} = reply), do: reply
  defp synth(_), do: :none

  defp legacy_signed_reply(%{answer: {:ok, _} = reply}, _hash), do: {reply, []}

  defp legacy_signed_reply(legacy, hash) do
    id = List.last(legacy.sends)
    route = tx_route(id)
    answer = legacy.fleet[id].answer
    answered = if match?({:tx, _, _, _}, answer), do: [route], else: []
    broadcasts = Confirmation.broadcasts(legacy.request.possible_broadcasts, route)

    case Confirmation.lookup_routes(answered, broadcasts) do
      :select -> :select
      {:routes, _} -> legacy_confirmation(legacy, route, answer, answered, hash)
    end
  end

  defp legacy_confirmation(legacy, route, answer, answered, hash) do
    started_at = System.monotonic_time(:microsecond) - legacy.now_us

    ctx = %RequestContext{
      request: legacy.request,
      started_at_us: started_at,
      start_time: started_at,
      chain_id: 1,
      method: @signed_method,
      params: @signed_params,
      opts: %Lasso.RPC.RequestOptions{timeout_ms: @timeout_ms},
      terminal_attempt_channel: route,
      terminal_attempt_fact:
        if(answered != [],
          do: %AttemptTerminal.Response{
            identity: nil,
            kind: :application_error,
            io_duration_us: 1
          }
        )
    }

    {code, message, data} =
      case answer do
        {:tx, code, message, data} -> {code, message, data}
        :timeout -> {-32_000, "timeout", nil}
      end

    error =
      Error.new(code, message,
        data: data,
        category: category(%{answer: answer}),
        provider_id: route.provider_id
      )

    ref = make_ref()

    execute = fn _, 1, "eth_getTransactionByHash", [^hash], opts ->
      send(self(), {ref, opts.captured_channel.provider_id})
      lookup_response(legacy.fleet[opts.captured_channel.provider_id].lookup)
    end

    outcome =
      TransactionConfirmation.confirm(
        {:error, error, ctx},
        nil,
        nil,
        execute,
        fn _ -> List.first(answered) end,
        fn _, binding -> binding end
      )

    reply =
      case outcome do
        {:ok, %Success{raw_bytes: body}, _} ->
          {:synthesized, Jason.decode!(body)["result"]}

        {:error, %{category: :indeterminate_dispatch}, _} ->
          {:local, :indeterminate_dispatch}

        {:error, returned, _} ->
          signed_answer(route.provider_id, legacy_error(answer, returned, data))
      end

    {reply, lookup_log(ref)}
  end

  defp legacy_error(:timeout, _error, _data), do: :timeout

  defp legacy_error({:tx, _, _, _}, error, data),
    do: {:tx, error.code, error.message, Map.take(error.data, Map.keys(data))}

  defp lookup_response(:failed), do: {:error, :timeout, nil}

  defp lookup_response(:null),
    do: {:ok, %Success{id: 1, jsonrpc: "2.0", raw_bytes: ~s({"result":null})}, nil}

  defp lookup_response({:hash, hash}),
    do:
      {:ok, %Success{id: 1, jsonrpc: "2.0", raw_bytes: Jason.encode!(%{result: %{hash: hash}})},
       nil}

  defp lookup_log(ref) do
    receive do
      {^ref, id} -> [id | lookup_log(ref)]
    after
      0 -> []
    end
  end

  defp tx_route(id),
    do: %{profile: "p", provider_id: id, instance_id: id, transport: :http, route_generation: 1}

  defp engine_exclusion?({:exhausted, initial, profile, choice, _}),
    do: Enum.any?([initial, profile, choice], &translated_error?/1)

  defp engine_exclusion?(_action), do: false

  defp translated_error?({:last_attempt_summary, _, _}), do: true
  defp translated_error?({:replaced, _, choice}), do: translated_error?(choice)
  defp translated_error?(_), do: false

  defp engine_walk(fleet, options) do
    deadline = Keyword.fetch!(options, :timeout_ms) * 1_000
    method = Keyword.get(options, :method, "eth_getBlockByNumber")
    safety = if method == @signed_method, do: :raw_transaction_broadcast, else: :replay_safe
    budget = Budget.new(div(deadline, 1_000), {safety, :registry}, :none, "nonce")

    policy = %{
      max_sends: budget.dispatch_limit,
      hedge_after_us: :none,
      settle: :first_accepted,
      dispatched_error: dispatched_error(method, Keyword.get(options, :captured?, false))
    }

    head = fleet_head(fleet)
    plain? = Keyword.get(options, :plain?, false)

    ordered =
      for route <- ranked_routes(fleet) do
        upstream = Map.fetch!(fleet, route)

        %{
          route: route,
          gate: engine_gate(upstream),
          activation: upstream.activation,
          refusal: upstream.refusal,
          result: engine_result(route, upstream, method, head),
          refused?: upstream.refused?,
          params: upstream.params,
          steer: unless(plain?, do: {method, @height}),
          head: upstream.head,
          delay: upstream.cost_us
        }
      end

    caller = Keyword.fetch!(options, :caller)

    gone_at =
      case caller do
        :alive -> nil
        {:gone_at, n} -> n
      end

    EngineSimulation.run(policy, deadline, ordered,
      abort_at: if(gone_at == 0, do: 0),
      gone_at: gone_at,
      minimum_send_us: Budget.minimum_attempt_ms() * 1_000,
      candidate_limit: Budget.max_candidate_admissions()
    )
  end

  defp dispatched_error(@signed_method, true), do: :captured_broadcast
  defp dispatched_error(@signed_method, false), do: :broadcast
  defp dispatched_error(_method, _captured?), do: :replay_safe

  defp engine_gate(%{breaker: {:rejected, _}}), do: {:blocked, {:route, :walk_on}}
  defp engine_gate(%{identity: :rejected}), do: {:blocked, {:route, :walk_on}}
  defp engine_gate(_), do: :open

  defp engine_result(route, %{head_decision: verdict, typed_policy?: true}, _method, _head),
    do: {:rejected_stale, route, {:typed, if(verdict == :retry, do: :retry, else: :stop)}}

  defp engine_result(route, %{head_decision: verdict, answer: answer}, _method, _head)
       when answer in [:success, :null] and verdict in [:error, :retry],
       do: {:rejected_stale, route, if(verdict == :retry, do: :retry, else: :stop)}

  defp engine_result(route, %{answer: :success}, _method, _head), do: {:ok, route}

  defp engine_result(route, %{answer: :null}, method, head) do
    evidence = {method, :client, false, {:some, @height}, {:some, {head, {route, :http}}}}
    {:missing_block, route, {:success, :null}, evidence}
  end

  defp engine_result(route, %{range_advice: advice}, _method, _head) when not is_nil(advice),
    do:
      {:failure, route, :log_range_limit, :fallback, %{range_cap: advice.data[:max_block_range]}}

  defp engine_result(route, %{answer: {:tx, code, message, _}, fallback?: fallback?}, _, _) do
    resolution = Transaction.resolution(code, message)
    evidence = if resolution.category == :quota, do: %{budget_effect: :exclude}, else: %{}

    {:failure, route, resolution.category, if(fallback?, do: :fallback, else: :terminal),
     evidence}
  end

  defp engine_result(
         route,
         %{answer: answer, fallback?: fallback?, cutoff: cutoff} = upstream,
         _method,
         _head
       ) do
    category =
      case answer do
        {:error, category} -> category
        :timeout -> :timeout
      end

    evidence =
      cond do
        cutoff == :not_dispatched -> %{budget_effect: :release}
        upstream.historical? and upstream.message != nil -> %{budget_effect: :exclude}
        true -> %{}
      end

    {:failure, route, category, if(fallback?, do: :fallback, else: :terminal), evidence}
  end

  defp assert_parity(seed, legacy, engine, caller, differences) do
    finish =
      Enum.find_value(engine.log, fn
        {_, {:finish, %{reply: reply}}} -> reply
        _ -> nil
      end)

    engine_reply =
      case finish do
        {:held, id, _retry} ->
          Enum.find_value(engine.log, fn
            {_, {:event, {:result, ^id, {:failure, route, category, _, _}}}} ->
              {:error, route, category}

            {_, {:event, {:result, ^id, {:rejected_stale, route, {:typed, _}}}}} ->
              {:policy_error, route}

            _ ->
              nil
          end)

        {:attempt, id} ->
          Enum.find_value(engine.log, fn
            {_, {:event, {:result, ^id, {:ok, route}}}} ->
              {:ok, route}

            {_, {:event, {:result, ^id, {:missing_block, route, _, _}}}} ->
              {:ok, route}

            {_, {:event, {:result, ^id, {:failure, route, category, _, _}}}} ->
              {:error, route, category}

            _ ->
              nil
          end)

        reply ->
          reply
      end

    sends = Enum.map(engine.sends, &elem(&1, 1))
    gone? = match?({:gone_at, n} when length(legacy.sends) >= n, caller)
    assert finish
    assert Enum.any?(engine.log, &match?({_, {:finish, %{sends: n}}} when n == length(sends), &1))

    unless gone? do
      declines = for {:decline_missing, reason} <- legacy.performed, do: reason

      assert for(
               {_, {:finish, %{ending: {:recovery_declined, reason}}}} <- engine.log,
               do: reason
             ) ==
               declines
    end

    assert sends == legacy.sends and (gone? or served(engine_reply) == served(legacy.answer)),
           """
           seed #{seed}
           legacy: #{inspect(Enum.reverse(legacy.performed), limit: :infinity)}
           legacy reply and sends: #{inspect({legacy.answer, legacy.sends})}
           Engine: #{inspect(engine.log, limit: :infinity)}
           """

    legacy_reply = legacy_reply(legacy)

    cond do
      gone? ->
        assert engine_reply == {:stopped, :caller_gone}
        differences

      normalize_reply(legacy_reply) == normalize_reply(engine_reply) ->
        case {finish, engine_reply} do
          {{:held, _, retry}, {:error, route, category}} ->
            answer =
              case legacy.fleet[route].answer do
                {:tx, _, _, _} = answer -> answer
                _ -> {:error, category}
              end

            cond do
              retriable?(answer, retry) == legacy.retry -> differences
              send_cap_departure?(legacy, retry) -> [:send_cap_keeps_upstream_retry | differences]
              true -> flunk(inspect({seed, legacy_reply, finish}))
            end

          {{:held, _, retry}, {:policy_error, _}} ->
            assert retry == :as_is == legacy.retry
            differences

          _ ->
            differences
        end

      true ->
        pair = {reply_reason(legacy_reply), reply_reason(engine_reply)}

        assert match?({:held, _, :as_is}, finish), inspect({seed, pair, legacy.performed, finish})
        [pair | differences]
    end
  end

  # Legacy cleared the flag of a send that spent its cap with a route left; the Engine keeps
  # the upstream's own flag.
  defp send_cap_departure?(%{method: @signed_method, retry: false} = legacy, :as_is),
    do:
      match?(
        [{:exhausted, {:held, :last_attempt, :not_retriable}, _, {:held, :given, _}, _} | _],
        legacy.performed
      )

  defp send_cap_departure?(_legacy, _retry), do: false

  defp legacy_reply(%{answer: {:error, route}, range_error: {_, %{channel: route}}}),
    do: {:error, route, :log_range_limit}

  defp legacy_reply(%{answer: {:error, route}, fleet: fleet}) do
    %{answer: answer} = Map.fetch!(fleet, route)

    reason =
      case answer do
        {:error, reason} -> reason
        {:tx, code, message, _} -> Transaction.resolution(code, message).category
        :timeout -> :timeout
      end

    {:error, route, reason}
  end

  defp legacy_reply(%{answer: reply}), do: reply

  # Strip shell and request-scope tags. Both caller-departure spellings report the same stop.
  defp normalize_reply({:bounded, reason}), do: {:local, reason}
  defp normalize_reply({:bounded, reason, _category}), do: {:local, reason}
  defp normalize_reply({:local, {:request, reason}}), do: {:local, reason}
  defp normalize_reply({:closed, :caller_abandoned}), do: {:stopped, :caller_gone}
  defp normalize_reply(reply), do: reply

  defp served({:ok, route}), do: {:ok, route}
  defp served({:synthesized, hash}), do: {:synthesized, hash}
  defp served(_reply), do: :none

  defp reply_reason(reply) do
    case normalize_reply(reply) do
      {:ok, _route} -> :success
      {:error, _route, reason} -> reason
      {_tag, reason} -> reason
    end
  end

  test "missing-block error steers within the ordinary dispatch budget" do
    fleet = %{
      "a" => upstream(answer: {:error, :block_not_available}),
      "b" => upstream(head: @height - 1),
      "c" => upstream(head: @height)
    }

    run = walk(fleet, method: "eth_getBalance")
    assert run.answer == {:ok, "c"}
    assert {:read_missing_heads, 8} in run.performed
    assert {:steer_missing, [1, 0], {:proposed, false}} in run.performed
    assert {:fallback, :plain} in run.performed
    assert run.request.budget.dispatch_count == 2
  end

  test "a missing-block error at the dispatch limit does not read another head window" do
    run =
      walk(
        %{
          "a" => upstream(answer: {:error, :block_not_available}),
          "b" => upstream(answer: {:error, :block_not_available}),
          "c" => upstream(answer: {:error, :block_not_available}),
          "d" => upstream([])
        },
        method: "eth_getBalance"
      )

    assert length(run.sends) == run.request.budget.dispatch_limit

    assert Enum.count(run.performed, &match?({:read_missing_heads, 8}, &1)) ==
             run.request.budget.dispatch_limit - 1
  end

  defp name(action) when action in [:discard_passed_over, :fallback_failed],
    do: :fallback_end

  defp name({:prepare_exhaustion, :fallback}), do: :fallback_end
  defp name({:restore_original, :alternate_null}), do: :alternate_null
  defp name({:restore_original, :alternate_failed}), do: :alternate_failed
  defp name({:release_answer, :held, :caller_abandoned}), do: :abandon_original

  defp name(command) when is_tuple(command), do: elem(command, 0)
  defp name(command), do: command

  # The scripted fleet: each upstream's breaker, identity, parameter check, activation and
  # answer, its learned refusal and fallback eligibility, and its head.
  defp upstream(fields) do
    Map.merge(
      %{
        breaker: :admitted,
        identity: :ok,
        params: :ok,
        activation: :ok,
        refusal: :none,
        answer: :success,
        refused?: false,
        fallback?: true,
        head: @height,
        head_decision: :ok,
        typed_policy?: false,
        historical?: false,
        message: nil,
        cost_us: @step_us,
        priority: 1,
        transport: :http,
        instance: nil,
        range_advice: nil,
        cutoff: nil
      },
      Map.new(fields)
    )
  end

  # A hanging provider takes the first slice over HTTP, then all remaining time over WS.
  # A lower-priority candidate, when present, is popped but cannot send at the cutoff.
  defp fleet(seed) when seed in (2 * @baseline_walks + 1)..(2 * @baseline_walks + 2)//1 do
    channels = %{
      "a-http" =>
        upstream(instance: "a", answer: :timeout, cutoff: :indeterminate, cost_us: 360_000),
      "a-ws" =>
        upstream(
          instance: "a",
          transport: :ws,
          answer: :timeout,
          cutoff: :indeterminate,
          cost_us: 240_000
        )
    }

    channels =
      if seed == 2 * @baseline_walks + 2,
        do: Map.put(channels, "b", upstream(priority: 2)),
        else: channels

    {channels, caller: :alive, timeout_ms: 600, method: "eth_getBalance", plain?: true}
  end

  # The third attempt reaches its cutoff without reaching the upstream.
  defp fleet(seed) when seed in (2 * @baseline_walks + 3)..(2 * @baseline_walks + 4)//1 do
    channels = %{
      "a" => upstream(answer: {:error, :server_error}, priority: 1),
      "b" => upstream(answer: {:error, :server_error}, priority: 2),
      "c" => upstream(answer: :timeout, cutoff: :not_dispatched, priority: 3)
    }

    channels =
      if seed == 2 * @baseline_walks + 4,
        do: Map.put(channels, "d", upstream(priority: 4)),
        else: channels

    {channels, caller: :alive, timeout_ms: 600, method: "eth_getBalance", plain?: true}
  end

  defp fleet(@range_budget_walk) do
    {fleet, options} = fleet(@range_budget_walk - 1)

    blocked =
      for index <- 1..Budget.max_candidate_admissions(), into: %{} do
        {"blocked-#{index}", upstream(identity: :rejected, priority: 2)}
      end

    {Map.merge(Map.take(fleet, ["a"]), blocked), options}
  end

  defp fleet(seed) when seed > 2 * @baseline_walks + 11 do
    caps = Enum.fetch!(@range_cap_walks, seed - 2 * @baseline_walks - 12)

    fleet =
      caps
      |> Enum.with_index(fn cap, index ->
        route = <<?a + index>>

        {:ok, :upstream, advice} =
          LogRangeLimit.translate(
            "eth_getLogs",
            %{"error" => %{"code" => -32_602, "message" => "block range too large"}},
            provider_id: route,
            capabilities: %{limits: %{max_block_range: cap}}
          )

        {route, upstream(answer: {:error, :invalid_params}, range_advice: advice)}
      end)
      |> Map.new()

    {fleet, caller: :alive, timeout_ms: @timeout_ms, method: "eth_getLogs", plain?: true}
  end

  defp fleet(seed) when seed > 2 * @baseline_walks + 4 do
    {fleet, method} =
      case seed - 2 * @baseline_walks do
        n when n in [5, 6] ->
          fleet = Map.new(error_fleet([:server_error, :server_error, :capability_violation]))
          pruned = %{fleet["c"] | historical?: n == 5, message: "state is pruned"}
          {Map.merge(fleet, %{"c" => pruned, "d" => upstream([])}), "eth_getBalance"}

        n when n in [7, 8] ->
          rejection = if n == 7, do: :retry, else: :error

          {%{"a" => upstream(head_decision: rejection, typed_policy?: true)},
           "eth_getBlockByNumber"}

        n when n in [9, 10] ->
          fleet = %{
            "a" => upstream(answer: {:error, :block_not_available}),
            "b" => upstream(head: @height - 2),
            "c" => upstream(head: if(n == 9, do: @height, else: nil))
          }

          {fleet, "eth_getBalance"}

        11 ->
          {%{"a" => upstream(answer: :null)}, "eth_getBlockByNumber"}
      end

    {fleet, caller: :alive, timeout_ms: @timeout_ms, method: method, plain?: false}
  end

  defp fleet(seed) do
    expanded? = seed > @baseline_walks
    seed = if expanded?, do: seed - @baseline_walks, else: seed
    draw = :rand.seed_s(:exsss, {seed, seed * 3, seed * 5})
    {count, draw} = int(draw, 1..4)

    {upstreams, draw} =
      case if(expanded?, do: rem(seed, 100), else: :baseline) do
        0 ->
          rejected =
            for index <- 0..Budget.max_candidate_admissions(),
                do: {<<?a + index>>, upstream(identity: :rejected)}

          {rejected, draw}

        1 ->
          {error_fleet([:method_not_found, :method_not_found, :method_not_found]), draw}

        2 ->
          {error_fleet([:method_not_found, :server_error, :method_not_found]), draw}

        _ ->
          Enum.map_reduce(1..count, draw, fn index, draw ->
            {fields, draw} = upstream_draw(draw, expanded?)
            {{<<?a + index - 1>>, upstream(fields)}, draw}
          end)
      end

    {caller, draw} =
      pick(draw, [:alive, :alive, :alive, {:gone_at, 0}, {:gone_at, 1}, {:gone_at, 2}])

    {timeout_ms, _draw} = pick(draw, [@timeout_ms, 30, 5])

    method = if expanded?, do: "eth_getBalance", else: "eth_getBlockByNumber"

    {Map.new(upstreams),
     caller: caller, timeout_ms: timeout_ms, method: method, plain?: expanded?}
  end

  # Raw sends, half on a captured route, over the read gates and refusals with
  # transaction answers. Every tenth fleet admits four routes, so sends reach the cap.
  defp send_fleet(seed) do
    draw = :rand.seed_s(:exsss, {seed, seed * 7, seed * 11})
    {count, draw} = if rem(seed, 10) == 0, do: {4, draw}, else: int(draw, 1..4)

    {upstreams, draw} =
      Enum.map_reduce(1..count, draw, fn index, draw ->
        {fields, draw} =
          if rem(seed, 10) == 0, do: {[], draw}, else: upstream_draw(draw, true)

        {answer, draw} =
          pick(draw, [
            :success,
            :timeout,
            {:tx, -32_005, "relay quota", %{x: index}},
            {:tx, -32_005, "relay quota", %{x: index}},
            {:tx, -32_000, "unknown rejection", %{x: index}},
            {:tx, -32_000, "unknown rejection", %{x: index}},
            {:tx, -32_000, "already known", %{x: index}},
            {:tx, -32_000, "nonce too low", %{x: index}}
          ])

        fields = Keyword.merge(fields, answer: answer, fallback?: send_fallback?(answer))
        {{<<?a + index - 1>>, upstream(fields)}, draw}
      end)

    {caller, draw} = pick(draw, [:alive, :alive, :alive, {:gone_at, 1}, {:gone_at, 2}])
    {timeout_ms, draw} = pick(draw, [@timeout_ms, @timeout_ms, 30])
    {captured?, _draw} = pick(draw, [true, false])

    {Map.new(upstreams),
     caller: caller,
     timeout_ms: timeout_ms,
     method: @signed_method,
     plain?: true,
     captured?: captured?}
  end

  defp send_fallback?({:tx, code, message, _}),
    do: Transaction.resolution(code, message).retriable?

  defp send_fallback?(_answer), do: true

  defp error_fleet(categories) do
    Enum.with_index(categories, fn category, index ->
      {<<?a + index>>, upstream(answer: {:error, category})}
    end)
  end

  defp upstream_draw(draw, expanded?) do
    {breaker, draw} = pick(draw, [:admitted, :admitted, :admitted, {:rejected, :circuit_open}])
    {identity, draw} = pick(draw, [:ok, :ok, :ok, :rejected])

    {params, draw} =
      pick(draw, [:ok, :ok, :ok, {:rejected, :observed}, {:rejected, :declared}])

    {activation, draw} = pick(draw, [:ok, :ok, :ok, :stale])

    {answer, draw} =
      pick(draw, [
        :success,
        :success,
        :null,
        :null,
        :timeout,
        {:error, :server_error},
        {:error, :invalid_params},
        {:error, :rate_limit},
        {:error, :capability_violation},
        {:error, :block_not_available},
        {:error, :requires_archival},
        {:error, :log_range_limit}
      ])

    {refused?, draw} = pick(draw, [false, false, false, true])
    {fallback?, draw} = pick(draw, [true, true, false])
    {head, draw} = pick(draw, [@height, @height, @height - 5, nil])
    {head_decision, draw} = pick(draw, [:ok, :ok, :ok, :error, :retry])
    {cost_us, draw} = pick(draw, [@step_us, 10_000, 40_000])

    {refusal, draw} =
      if expanded?,
        do:
          pick(draw, [
            :none,
            :none,
            :none,
            :none,
            {:budget, 200},
            {:budget, 1_500},
            :connect_failure
          ]),
        else: {:none, draw}

    {answer, head_decision, fallback?} =
      if expanded? do
        case answer do
          :null -> {:success, :ok, fallback?}
          {:error, :log_range_limit} -> {{:error, :method_not_found}, :ok, true}
          _ -> {answer, :ok, fallback?}
        end
      else
        {answer, head_decision, fallback?}
      end

    {[
       breaker: breaker,
       identity: identity,
       params: params,
       activation: activation,
       refusal: refusal,
       answer: answer,
       refused?: refused?,
       fallback?: fallback_eligible?(answer, fallback?),
       head: head,
       head_decision: head_decision,
       cost_us: cost_us
     ], draw}
  end

  defp fallback_eligible?({:error, category} = answer, _fallback?)
       when category in [:log_range_limit | @upstream_constraints],
       do: Projection.project(ending(answer), Projection.version()).fallback_eligible

  defp fallback_eligible?({:error, :invalid_params}, _fallback?), do: false

  defp fallback_eligible?(_answer, fallback?), do: fallback?

  # The walk. The shell keeps the fleet's order as the selection, the clock, the caller and
  # what the request holds: the attempt's answer, the last error and the recovery's original.
  defp walk(fleet, options \\ []) do
    timeout_ms = Keyword.get(options, :timeout_ms, @timeout_ms)
    method = Keyword.get(options, :method, "eth_getBlockByNumber")
    safety = if method == @signed_method, do: :raw_transaction_broadcast, else: :replay_safe
    budget = Budget.new(timeout_ms, {safety, :registry}, :none, "nonce")

    shell = %{
      method: method,
      plain?: Keyword.get(options, :plain?, false),
      captured?: Keyword.get(options, :captured?, false),
      fleet: fleet,
      request: Request.new(budget, method, :unpinned),
      finished: false,
      now_us: Keyword.get(options, :start_us, 0),
      caller: Keyword.get(options, :caller, :alive),
      source: ranked_routes(fleet),
      channel: nil,
      rest: [],
      passed_over: [],
      attempt: nil,
      last_error: nil,
      range_error: nil,
      recovery: nil,
      head_error: nil,
      sends: [],
      attempt_deadline_us: nil,
      late_answer?: false,
      leases: [],
      commands: [],
      steps: 0,
      performed: [],
      answer: nil,
      retry: nil,
      handed_off: []
    }

    observe(shell, {:method, method})
  end

  defp ranked_routes(fleet) do
    Rank.by_priority(
      for {id, upstream} <- fleet,
          do: {id, upstream.priority, Map.get(upstream, :transport, :http)}
    )
  end

  defp channel_key(shell) do
    upstream = current(shell)
    {Map.get(upstream, :instance) || shell.channel, Map.get(upstream, :transport, :http)}
  end

  defp observe(%{steps: steps} = shell, _observation) when steps >= @max_steps,
    do: finish(shell, {:error, :steps})

  defp observe(shell, observation) do
    shell = %{shell | steps: shell.steps + 1, now_us: shell.now_us + 1}
    run(shell, Request.step(shell.request, observation))
  end

  defp run(shell, {:await, request, effects, query}),
    do: perform(apply_effects(shell, request, effects, query), query)

  defp run(shell, {:done, effects, {request, result}}),
    do: complete(apply_effects(shell, request, effects, result), prepare(result))

  defp apply_effects(shell, request, effects, action) do
    performed = [action | Enum.reverse(effects, shell.performed)]
    Enum.reduce(effects, %{shell | request: request, performed: performed}, &effect/2)
  end

  defp effect({:steer_missing, [], _decision}, shell), do: shell

  defp effect({:steer_missing, order, _decision}, shell) do
    {window, tail} = Enum.split(shell.rest, length(order))
    %{shell | rest: Enum.map(order, &Enum.at(window, &1)) ++ tail}
  end

  defp effect(:note_failure, shell), do: failed(shell)
  defp effect({:commit, _credential}, shell), do: shell

  defp effect({:release_answer, :held, reason}, shell),
    do: %{release(shell, shell.recovery, reason) | recovery: nil}

  defp effect({:release_answer, source, reason}, shell) when source in [:qualified, :attempt],
    do: release(shell, shell.attempt, reason)

  defp effect({:retire_error, reason}, shell),
    do: shell |> release(shell.last_error, reason) |> summarize()

  defp effect({:restore_original, _decision}, shell), do: shell

  defp effect(effect, shell)
       when effect in [
              :initialize_head,
              :abandon_receipt,
              :log_identity_rejection,
              :order_rest,
              :note_alternate_latency
            ],
       do: shell

  defp summarize(%{last_error: nil} = shell), do: shell
  defp summarize(%{last_error: error} = shell), do: %{shell | last_error: %{error | token: nil}}

  defp next(shell), do: observe(shell, {:next, caller_and_deadline(shell)})

  defp perform(shell, :capture_route),
    do: observe(shell, {:route_captured, caller_and_deadline(shell)})

  defp perform(shell, :prepare_payload),
    do: observe(shell, {:payload, :ok, caller_and_deadline(shell)})

  defp perform(shell, :check_override), do: observe(shell, {:override, :ok})

  defp perform(shell, :check_declared), do: observe(shell, {:declared, :serves})

  defp perform(shell, :check_local),
    do: observe(shell, {:local, :continue, caller_and_deadline(shell)})

  defp perform(shell, :select),
    do:
      observe(
        shell,
        {:selected, if(shell.source == [], do: :none, else: :some), caller_and_deadline(shell)}
      )

  defp perform(shell, :start_upstream), do: next(shell)

  defp perform(shell, :pop) do
    case shell.source do
      [channel | rest] ->
        observe(%{shell | channel: channel, rest: rest, source: rest}, {:popped, :listed})

      [] ->
        passed_over = if(shell.passed_over == [], do: :none, else: :some)
        observe(shell, {:popped_none, passed_over, :done})
    end
  end

  defp perform(shell, :check_refusal),
    do: observe(shell, {:refused, current(shell).refused?})

  defp perform(shell, :check_rest_refusal),
    do:
      observe(
        shell,
        {:rest_refused, Enum.all?(shell.rest, &Map.fetch!(shell.fleet, &1).refused?)}
      )

  defp perform(shell, :admit_candidate),
    do: observe(shell, {:admission_clock, shell.now_us})

  defp perform(shell, :retry_passed_over),
    do: next(%{shell | source: shell.passed_over, passed_over: []})

  defp perform(shell, :demote), do: next(%{shell | source: shell.rest ++ [shell.channel]})

  defp perform(shell, :validate_params),
    do: observe(shell, {:params, current(shell).params})

  defp perform(shell, :pass_over),
    do: next(%{shell | source: shell.rest, passed_over: shell.passed_over ++ [shell.channel]})

  defp perform(shell, :drop_candidate), do: next(%{shell | source: shell.rest})
  defp perform(shell, :walk_on), do: next(%{shell | source: shell.rest, passed_over: []})

  defp perform(shell, :admit_breaker),
    do: observe(shell, {:breaker, current(shell).breaker})

  defp perform(shell, :check_identity), do: observe(shell, {:identity, current(shell).identity})

  defp perform(shell, :reserve),
    do:
      observe(
        shell,
        {:reservation, channel_key(shell), shell.now_us,
         if(shell.rest == [], do: :no_fallback, else: :fallback_available)}
      )

  defp perform(shell, {:activate, deadline_us}) do
    shell = %{shell | attempt_deadline_us: deadline_us}

    case current(shell).activation do
      :ok -> observe(shell, {:activated, :ok, retirement_inputs(shell)})
      :stale -> observe(shell, {:activated, {:stale, {shell.channel, :http}}})
    end
  end

  defp perform(shell, :send), do: send_or_refuse(shell)

  defp perform(shell, {:report, _probe}) do
    {disposition, rejection} = qualified(disposition(shell), shell.attempt)

    observe(
      shell,
      {:reported,
       %{
         disposition: disposition,
         rejection: rejection,
         refused_vendor_groups: [],
         historical: upstream_of(shell, shell.attempt).historical?,
         details: error_details(shell),
         answer: answer_shape(shell.attempt.answer),
         refusal: budget_observation(shell)
       }}
    )
  end

  defp perform(
         %{plain?: false, attempt: %{answer: {:error, :block_not_available}}} =
           shell,
         :check_missing
       ),
       do: observe(shell, {:settled, :ordinary, {:steer, shell.method}})

  defp perform(shell, {:read_missing_heads, count}) do
    evidence =
      for channel <- Enum.take(shell.rest, count) do
        case Map.fetch!(shell.fleet, channel).head do
          nil -> :unknown
          height when height < @height -> :below_height
          _height -> :reached_height
        end
      end

    observe(shell, {:missing_heads, Enum.with_index(evidence)})
  end

  defp perform(shell, :check_missing) do
    evidence =
      {"eth_getBlockByNumber", :client, false, {:some, @height},
       {:some, {recovery_head(shell), {shell.attempt.channel, :http}}}}

    observe(shell, {:settled, :ordinary, evidence})
  end

  defp perform(shell, :check_caller),
    do: observe(shell, {:caller, caller_status(shell)})

  defp perform(shell, :read_recovery_clock),
    do: observe(shell, {:recovery_clock, shell.now_us})

  defp perform(shell, :translate_range) do
    case current(shell).range_advice do
      nil -> observe(shell, {:range, :not_range_limit})
      _ -> observe(shell, {:range, {:range_limit, :upstream}})
    end
  end

  defp perform(shell, {:fallback, kind}) do
    shell = if kind == :range_limit, do: keep_range_advice(shell), else: shell

    case shell.rest do
      [_next | _] -> next(%{failed(shell) | source: shell.rest, passed_over: []})
      [] -> observe(shell, :fallback_none)
    end
  end

  defp perform(shell, :discard_passed_over), do: next(%{shell | source: [], passed_over: []})

  defp perform(shell, :check_original_caller),
    do: observe(shell, {:original_held, caller_status(shell)})

  defp perform(shell, {:prepare_exhaustion, source}) do
    facts = %{
      given: if(source == :selection, do: {:some, :provider_error}, else: :none),
      head: if(shell.head_error, do: {:some, :block_not_available}, else: :none),
      last: if(shell.last_error, do: {:some, category(shell.last_error)}, else: :none),
      range: if(shell.range_error, do: {:typed, :log_range_limit}, else: :none),
      captured?: shell.captured?,
      terminal_response?: is_map(shell.attempt) and match?({:error, _}, shell.attempt.answer)
    }

    given = if source == :selection, do: {:bounded, :no_channels}
    observe(Map.put(shell, :given_error, given), {:exhaustion_facts, facts})
  end

  defp perform(shell, {:recover, _height, routes}) do
    alternates = for {instance, :http} <- routes, instance in shell.rest, do: instance

    case alternates do
      [alternate | _] ->
        next(%{shell | recovery: shell.attempt, source: [alternate], passed_over: []})

      [] ->
        observe(%{shell | recovery: shell.attempt}, :alternate_unavailable)
    end
  end

  defp perform(shell, {:decline_missing, _reason}),
    do: observe(shell, {:missing_declined, caller_status(shell)})

  defp perform(shell, :policy_retry) do
    head_error =
      if upstream_of(shell, shell.attempt).typed_policy?,
        do: shell.attempt.channel,
        else: shell.head_error

    next(%{shell | source: shell.rest, passed_over: [], head_error: head_error})
  end

  defp send_or_refuse(shell) do
    case current(shell).refusal do
      :none -> send_upstream(shell)
      refusal -> refuse_attempt(shell, refusal)
    end
  end

  defp refuse_attempt(shell, refusal) do
    shell = %{shell | attempt: %{channel: shell.channel, answer: {:unsent, refusal}}}

    reason =
      if match?({:budget, _}, refusal), do: :upstream_request_budget_exhausted, else: refusal

    observe(
      shell,
      {:attempted,
       %{
         ending: Ending.predispatch_failure(reason: reason, elapsed_us: 0),
         certainty: :not_dispatched,
         timed_out: false,
         fallback_eligible: true,
         breaker_effect: :none,
         held_error: held_error(shell),
         identity: tx_route(shell.channel),
         route: {:some, channel_key(shell)},
         error: :opaque
       }}
    )
  end

  defp send_upstream(shell) do
    %{answer: answer, cost_us: cost_us, cutoff: cutoff} = current(shell)
    now_us = if cutoff, do: shell.attempt_deadline_us, else: shell.now_us + cost_us

    terminal =
      if cutoff,
        do:
          Ending.deadline(
            dispatch_certainty: cutoff,
            execution_safety: :replay_safe,
            censoring_boundary_us: now_us
          ),
        else: ending(answer)

    sent? = not Ending.authoritative_not_dispatched?(terminal)
    token = {shell.channel, 1}
    attempt = %{channel: shell.channel, answer: answer, token: token}

    shell = %{
      shell
      | attempt: attempt,
        now_us: now_us,
        late_answer?:
          shell.late_answer? or (is_nil(cutoff) and now_us >= shell.attempt_deadline_us),
        sends: if(sent?, do: shell.sends ++ [shell.channel], else: shell.sends),
        leases: shell.leases ++ [token]
    }

    observe(
      shell,
      {:attempted,
       %{
         ending: terminal,
         certainty: cutoff || certainty(answer),
         timed_out: answer == :timeout,
         fallback_eligible: upstream_of(shell, attempt).fallback?,
         breaker_effect: projection(answer),
         held_error: held_error(shell),
         identity: tx_route(shell.channel),
         route: {:some, channel_key(shell)},
         error: report(answer)
       }}
    )
  end

  defp keep_range_advice(shell) do
    advice = current(shell).range_advice
    previous = if shell.range_error, do: elem(shell.range_error, 0)

    if LogRangeLimit.keep_advice(previous, advice) == advice do
      attempt = %{shell.attempt | answer: {:error, :log_range_limit}, token: nil}
      %{shell | range_error: {advice, attempt}}
    else
      shell
    end
  end

  defp budget_observation(%{attempt: %{answer: {:unsent, {:budget, delay}}}, now_us: now_us}),
    do: {:refused, delay, div(now_us, 1_000)}

  defp budget_observation(%{attempt: %{answer: answer}}) when answer in [:success, :null],
    do: :answered

  defp budget_observation(_shell), do: :other

  defp prepare(result) when result in [:alternate_replaced, :serve_success], do: :serve
  defp prepare(:serve_original), do: :serve_original

  defp prepare({:selection_bounded, _}), do: {:bounded, :deadline_exhausted}
  defp prepare({:stop, :caller_abandoned}), do: {:closed, :caller_abandoned}
  defp prepare({:stop, reason}), do: {:bounded, reason}

  defp prepare({:exhausted, initial, profile, choice, _adopt?}),
    do: {:exhaustion, initial, profile, choice}

  defp prepare({:follow, :method_unavailable}), do: {:guarded, :owner_error}
  defp prepare(:fallback_failed), do: :fallback_failed
  defp prepare({:follow, verdict}), do: Request.follow_error(verdict)

  defp complete(shell, :serve), do: finish(shell, answer_of(shell.attempt))

  defp complete(shell, :serve_original),
    do: finish(%{shell | recovery: nil}, answer_of(shell.recovery))

  defp complete(shell, {:guarded, prepared}) do
    {shell, answer} = guarded_error(shell, prepared, :checked)
    render_error(shell, answer)
  end

  defp complete(shell, prepared) do
    {shell, answer} = prepare_error(shell, prepared)
    render_error(shell, answer)
  end

  defp guarded_error(shell, prepared, guard) do
    {shell, answer} = prepare_error(shell, prepared)
    {category, _reason} = error_facts(answer, shell.request.terminal_reason)

    {request, choice} =
      case Request.error_openness(guard, shell.request, category) do
        {request, :ask} ->
          observation = if caller_alive?(shell), do: {:waiting, shell.now_us}, else: :gone
          Request.completion_guard(request, observation)

        decision ->
          decision
      end

    shell = %{shell | request: request}

    case choice do
      :render ->
        {shell, answer}

      {:close, :caller_abandoned} ->
        {shell, {:closed, :caller_abandoned}}

      {:close, :deadline_exhausted} ->
        {shell, {:bounded, :deadline_exhausted}}
    end
  end

  defp prepare_error(%{range_error: {_, attempt}} = shell, :fallback_failed),
    do: {failed(shell), {:error, attempt}}

  defp prepare_error(shell, :fallback_failed), do: prepare_error(shell, :owner_error)

  defp prepare_error(shell, :owner_error) do
    shell = failed(shell)
    choice = Request.owner_terminal(false, false, ending(shell.attempt.answer))
    {shell, owner_answer(choice, shell.last_error)}
  end

  defp prepare_error(
         %{attempt: %{channel: route}, fleet: fleet} = shell,
         {:held, :head_policy, retry}
       )
       when :erlang.map_get(:typed_policy?, :erlang.map_get(route, fleet)),
       do: {shell, {:policy_error, route, retry}}

  defp prepare_error(shell, {:held, :head_policy, _retry}), do: {shell, {:bounded, :head_policy}}

  defp prepare_error(shell, {:held, :last_attempt, retry}),
    do: {shell, {:error, Map.put(shell.last_error, :retry, retry)}}

  defp prepare_error(shell, {:exhaustion, initial, profile, choice}) do
    given = exhaustion_answer(initial, shell, shell.given_error)
    error = exhaustion_answer(profile, shell, given)
    {shell, exhaustion_answer(choice, shell, error)}
  end

  defp prepare_error(%{range_error: {_, _}} = shell, {:bounded, _} = answer) do
    choice = Request.error_advice(shell.request, {:typed, :log_range_limit}, answer)
    {shell, exhaustion_answer(choice, shell, answer)}
  end

  defp prepare_error(shell, answer), do: {shell, answer}

  defp owner_answer(:from_reason, answer), do: {:error, answer}

  defp exhaustion_answer({:held, :given, _retry}, _shell, given), do: given

  defp exhaustion_answer({:replaced, _made, choice}, shell, given),
    do: exhaustion_answer(choice, shell, given)

  defp exhaustion_answer({:held, :log_range, retry}, shell, _given) do
    {_advice, attempt} = shell.range_error
    {:error, Map.put(attempt, :retry, retry)}
  end

  defp exhaustion_answer({:held, :head_policy, retry}, shell, _given),
    do: {:policy_error, shell.head_error, retry}

  defp exhaustion_answer({:held, :last_attempt, retry}, shell, _given),
    do: {:error, Map.put(shell.last_error, :retry, retry)}

  defp exhaustion_answer({:last_attempt_summary, _code, _category} = choice, _shell, _given),
    do: local_error(choice, :dispatch_budget_exhausted)

  defp exhaustion_answer({:no_upstream_completed, _reason} = choice, _shell, _given),
    do: local_error(choice, elem(choice, 1))

  defp exhaustion_answer(:budget_exhausted = choice, shell, _given),
    do:
      local_error(
        choice,
        {:upstream_request_budget_exhausted, shell.request.budget_retry_at_ms * 1_000}
      )

  defp exhaustion_answer({:bounded, reason} = choice, _shell, _given),
    do: local_error(choice, reason)

  defp local_error(choice, reason), do: {:bounded, reason, ErrorChoice.local_category(choice)}

  # A failed attempt becomes the request's last error, which keeps its lease until the next
  # send retires it or the finish replaces it.
  defp failed(%{attempt: %{answer: {:unsent, _}}} = shell), do: shell
  defp failed(%{attempt: %{answer: answer}} = shell) when answer in [:success, :null], do: shell
  defp failed(shell), do: %{shell | last_error: shell.attempt}

  defp error_facts({:closed, :caller_abandoned}, _reason), do: {:cancelled, :caller_abandoned}

  defp error_facts({:bounded, :deadline_exhausted} = choice, _reason),
    do: {ErrorChoice.local_category(choice), :deadline_exhausted}

  defp error_facts({:bounded, _shown, category}, reason), do: {category, reason}

  defp error_facts({:bounded, _}, reason), do: {:provider_error, reason}
  defp error_facts({:policy_error, _, _}, reason), do: {:block_not_available, reason}

  defp error_facts({:error, answer}, reason), do: {category(answer), reason}

  defp render_error(shell, {:policy_error, route, retry}),
    do: %{finish(shell, {:policy_error, route}) | retry: retry == :as_is}

  defp render_error(shell, {:bounded, reason, _category}),
    do: render_error(shell, {:bounded, reason})

  defp render_error(shell, {kind, answer} = result) do
    kept = if kind == :error, do: answer, else: nil

    shell =
      if lease(shell.last_error) == lease(kept),
        do: shell,
        else: release(shell, shell.last_error, :translated_or_replaced)

    finish(shell, result)
  end

  defp retirement_inputs(%{last_error: nil}), do: :none
  defp retirement_inputs(%{captured?: true}), do: :captured
  defp retirement_inputs(_), do: :uncaptured

  defp held_error(%{captured?: true} = shell), do: retirement_inputs(shell)
  defp held_error(_shell), do: :none

  defp release(shell, nil, _reason), do: shell

  defp release(%{finished: true}, _answer, _reason), do: flunk("released after the finish")

  defp release(shell, answer, reason) do
    case lease(answer) do
      {:some, token} -> %{shell | commands: shell.commands ++ [{:release, token, reason}]}
      :none -> shell
    end
  end

  defp finish(%{finished: true}, _answer), do: flunk("finished twice")

  defp finish(shell, answer) do
    handed = handed(answer)

    %{
      shell
      | finished: true,
        retry: held_retry(answer),
        answer: shown(answer),
        handed_off: for({:some, token} <- [handed], do: token)
    }
  end

  defp held_retry({:error, attempt}),
    do: retriable?(attempt.answer, Map.get(attempt, :retry, :as_is))

  defp held_retry(_answer), do: nil

  defp retriable?(_answer, :not_retriable), do: false
  defp retriable?({:error, :log_range_limit}, :as_is), do: @log_range_refusal.retriable?
  defp retriable?({:error, category}, :as_is), do: Classify.retriable_for_category?(category)
  defp retriable?(:timeout, :as_is), do: Classify.retriable_for_category?(:timeout)

  defp retriable?({:tx, code, message, _}, :as_is),
    do: Transaction.resolution(code, message).retriable?

  defp handed({kind, %{token: token}}) when kind in [:ok, :error] and token != nil,
    do: {:some, token}

  defp handed(_answer), do: :none

  defp shown({kind, %{channel: channel}}), do: {kind, channel}
  defp shown(answer), do: answer

  defp answer_of(%{answer: answer} = attempt) when answer in [:success, :null], do: {:ok, attempt}
  defp answer_of(attempt), do: {:error, attempt}

  defp lease(%{token: token}) when token != nil, do: {:some, token}
  defp lease(_answer), do: :none

  defp category(%{answer: {:tx, code, message, _}}),
    do: Transaction.resolution(code, message).category

  defp category(%{answer: {:error, category}}), do: category
  defp category(_answer), do: :network_error

  defp ending(:success), do: response(:success, :none)
  defp ending(:null), do: response(:success, :none)

  # Model the local range refusal after the shell has translated it.
  defp ending({:error, :log_range_limit}),
    do:
      Ending.response(
        kind: :application_error,
        error_code: {:some, @log_range_refusal.code},
        error_category: {:some, :local_safety},
        execution_safety: :replay_safe,
        io_duration_us: 1
      )

  defp ending({:error, category}) when category in @upstream_constraints,
    do: response(:application_error, {:some, Classify.application_category(category)})

  defp ending({:error, category}), do: response(:application_error, {:some, category})

  defp ending({:tx, code, message, _}),
    do:
      Ending.response(
        kind: :application_error,
        error_code: {:some, code},
        error_category: {:some, Transaction.resolution(code, message).category},
        execution_safety: :raw_transaction_broadcast,
        io_duration_us: 1
      )

  defp ending(:timeout),
    do:
      Ending.transport_failure(
        dispatch_certainty: :indeterminate,
        execution_safety: :replay_safe,
        io_duration_us: :none
      )

  defp response(kind, category) do
    Ending.response(
      kind: kind,
      error_code: if(kind == :success, do: :none, else: {:some, -32_000}),
      error_category: category,
      execution_safety: :replay_safe,
      io_duration_us: 1
    )
  end

  defp current(%{fleet: fleet, channel: channel}), do: Map.fetch!(fleet, channel)

  # How the script's answer qualifies under the head policy, and what it does to a circuit.
  defp disposition(%{attempt: %{answer: answer}} = shell) when answer in [:success, :null],
    do: upstream_of(shell, shell.attempt).head_decision

  defp disposition(_shell), do: :continue

  defp qualified(:retry, attempt), do: {:retry, report(attempt.answer)}
  defp qualified(disposition, _attempt), do: {disposition, :none}

  defp report({:error, :log_range_limit}),
    do: {:typed, :log_range_limit, {:some, @log_range_refusal.code}, :none}

  defp report({:error, :method_not_found}),
    do: {:typed, :method_not_found, {:some, -32_601}, :none}

  defp report({:error, category}), do: {:typed, category, :none, :none}

  defp report({:tx, code, message, _}),
    do: {:typed, Transaction.resolution(code, message).category, {:some, code}, :none}

  defp report(:timeout), do: {:untyped, :timeout}
  defp report(_answer), do: :opaque

  defp projection(answer) when answer in [:success, :null], do: :success

  defp projection({:error, category} = answer)
       when category in [:log_range_limit | @upstream_constraints],
       do: Projection.project(ending(answer), Projection.version()).breaker_effect

  defp projection(_answer), do: :failure

  defp certainty(:timeout), do: :indeterminate
  defp certainty(_answer), do: :dispatched

  defp error_details(%{attempt: %{answer: {:tx, code, message, _}}}),
    do: %{code: code, message: message, resolution: Transaction.resolution(code, message)}

  defp error_details(%{attempt: %{answer: {:error, category}} = attempt} = shell),
    do: %{
      category: category,
      resolution: nil,
      http_status: nil,
      message: upstream_of(shell, attempt).message
    }

  defp error_details(_shell), do: :none

  defp answer_shape(:success), do: {:success, :other}
  defp answer_shape(:null), do: {:success, :null}
  defp answer_shape(_answer), do: :other

  defp recovery_head(shell), do: fleet_head(shell.fleet)

  defp fleet_head(fleet) do
    observations =
      for {instance, %{head: head}} <- Enum.sort(fleet), head != nil do
        Recovery.observation(route: {instance, :http}, fresh?: true, height: {:some, head})
      end

    Recovery.head(observations: observations, band: 2)
  end

  defp upstream_of(shell, %{channel: channel}), do: Map.fetch!(shell.fleet, channel)

  defp caller_and_deadline(shell) do
    cond do
      not caller_alive?(shell) -> :caller_abandoned
      shell.now_us >= shell.request.budget.deadline_us -> :deadline_exhausted
      true -> :ok
    end
  end

  defp caller_status(shell), do: if(caller_alive?(shell), do: :waiting, else: :gone)

  defp caller_alive?(%{caller: :alive}), do: true
  defp caller_alive?(%{caller: {:gone_at, sends}, sends: done}), do: length(done) < sends

  defp disposed(run),
    do: Map.new(for {:release, token, reason} <- run.commands, do: {token, reason})

  defp int(draw, first..last//1) do
    {value, draw} = :rand.uniform_s(last - first + 1, draw)
    {first + value - 1, draw}
  end

  defp pick(draw, options) do
    {index, draw} = :rand.uniform_s(length(options), draw)
    {Enum.at(options, index - 1), draw}
  end
end
