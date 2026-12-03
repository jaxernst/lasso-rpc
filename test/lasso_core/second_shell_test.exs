defmodule LassoCore.SecondShellTest do
  @moduledoc """
  A second shell for the request core. It drives the request machine, `LassoCore.Request.step/2`,
  over a scripted fleet: it performs each command against the script, answers each question
  from it, and reports what it found, without deciding anything the core decides. Every upstream answer
  carries a capacity lease, which the shell holds and disposes of through `LassoCore.Leases`
  as each command directs.

  Named scenarios walk the paths the pipeline takes: a stale and a failed source before a
  served answer, a claim audit that holds the original while a peer answers, a missing block
  recovered from an alternate or returned when the alternate fails, and a deadline that closes
  the walk. Around the walk it drives the phases the pipeline runs before and after it: head
  admission's publication, the rank order of the fleet, transaction confirmation's lookups with
  their leases, and a hedge's claim and run. Generated fleets check that every walk finishes once, within a bounded number of
  steps, with every lease released once or handed off with the answer.
  """
  use ExUnit.Case, async: true

  require LassoCore.Ending
  require LassoCore.Recovery

  alias LassoCore.{
    Budget,
    Claim,
    Confirmation,
    Ending,
    Head,
    Hedge,
    Leases,
    Rank,
    Recovery,
    Request
  }

  @timeout_ms 1_000
  @step_us 1_000
  @height 100
  @max_steps 400

  # Commands the generated walks must reach between them, so the checks are not vacuous.
  @reached [
    :pop,
    :demote,
    :pass_over,
    :walk_on,
    :retry_passed_over,
    :send,
    :follow,
    :claim_peer,
    :fallback,
    :fallback_ended,
    :assess_missing,
    :serve_success,
    :recover,
    :alternate_replaced,
    :alternate_null,
    :alternate_failed,
    :serve_original,
    :abandon_original,
    :close,
    :bounded,
    :exhaust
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

      assert run.answer == {:bounded, :exhausted}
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

    test "a claim audit holds the original while a peer answers" do
      run =
        walk(
          %{
            "a" => upstream(answer: {:error, :invalid_params}, claim: :eligible_claim),
            "b" => upstream(answer: :success)
          },
          claim_mode: :on
        )

      assert run.answer == {:ok, "b"}
      assert disposed(run) == %{{"a", 1} => :claim_audit_succeeded}
    end

    test "a failed peer leaves the claim audit's original as the answer" do
      run =
        walk(
          %{
            "a" => upstream(answer: {:error, :invalid_params}, claim: :eligible_claim),
            "b" => upstream(answer: {:error, :server_error})
          },
          claim_mode: :on
        )

      assert run.answer == {:error, "a"}
      assert disposed(run) == %{{"b", 1} => :translated_or_replaced}
      assert run.handed_off == [{"a", 1}]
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

  test "an observation that does not answer the command the request waits on is refused" do
    request = Request.new(Budget.new(@timeout_ms, {:replay_safe, :registry}, :none, "nonce"))

    assert_raise ErlangError, ~r/unanswered/, fn -> Request.step(request, {:activated, :ok}) end

    {request, [:initialize_head]} = Request.step(request, {:method, :allowed, "eth_getBalance"})
    assert_raise ErlangError, ~r/unanswered/, fn -> Request.step(request, {:next, :ok}) end

    {request, [:capture_route]} = Request.step(request, :head_initialized)

    {request, [{:bounded, :deadline_exhausted}]} =
      Request.step(request, {:route_captured, :deadline_exhausted})

    assert_raise ErlangError, ~r/unanswered/, fn -> Request.step(request, :head_initialized) end
  end

  describe "phases around the walk" do
    test "a granted publication serves the latest header without a send" do
      acquisition = Head.protected(:client, "eth_getBlockByNumber", ["latest", false])

      assert ask(&Head.admit(acquisition, &1), fn :grant, _ -> {:granted, :grant} end) ==
               {:serve_published, :header}

      assert ask(&Head.admit(Head.protected(:system, "eth_blockNumber", []), &1), &unasked/2) ==
               :continue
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

      ledger = Leases.hold(Leases.new(), {:some, :send})

      {evidence, ledger} =
        Enum.reduce_while(routes, {Confirmation.initial(routes), ledger}, fn route,
                                                                             {evidence, ledger} ->
          :ask = ask(&Confirmation.lookup(:some, &1), &lookup_fact/2)
          answer = Map.fetch!(answers, route)
          ledger = Leases.hold(ledger, {:some, route})
          {ledger, _released} = Leases.release(ledger, {:some, route}, :transaction_lookup)
          {next, evidence} = Confirmation.combine(evidence, Confirmation.evidence(answer, hash))
          {next, {evidence, ledger}}
        end)

      assert Confirmation.verdict(evidence, broadcasts) == :found

      {ledger, [{:release, :send, :transaction_found}]} =
        Leases.release(ledger, {:some, :send}, :transaction_found)

      assert %{held: []} = Leases.finish(ledger, :none)
    end

    test "a served read claims the stale hedge, and the hedge keeps its window once sent" do
      claim = %{attempted: false, small_budget: false, claim: true}

      assert ask(&Hedge.claim(:client, :replay_safe, :state, :other, &1), scripted(claim)) ==
               :start

      hedge = %{
        target: {:found, {"c", :http}},
        supported: true,
        params_valid: true,
        dispatched: true
      }

      assert ask(&Hedge.run(:other, &1), scripted(hedge)) == :record

      assert ask(&Hedge.run(:other, &1), scripted(%{hedge | dispatched: false})) ==
               :reopen
    end
  end

  test "every generated walk finishes once and disposes of each lease at most once" do
    runs =
      for seed <- 1..20_000 do
        {fleet, options} = fleet(seed)
        {seed, walk(fleet, options)}
      end

    for {seed, run} <- runs do
      assert run.steps < @max_steps, "seed #{seed}"
      assert run.ledger.finished, "seed #{seed}"

      released = for {:release, token, _reason} <- run.commands, do: token
      assert released == Enum.uniq(released), "seed #{seed}"

      assert Enum.sort(released ++ run.handed_off ++ run.ledger.held) == Enum.sort(run.leases),
             "seed #{seed}"

      %{dispatch_count: count, dispatched_channels: channels} = run.request.budget
      assert count == length(channels), "seed #{seed}"
    end

    performed =
      for {_seed, run} <- runs, command <- run.performed, into: MapSet.new(), do: name(command)

    assert MapSet.subset?(MapSet.new(@reached), performed),
           inspect(MapSet.difference(MapSet.new(@reached), performed))
  end

  defp name(command) when is_tuple(command), do: elem(command, 0)
  defp name(command), do: command

  # The scripted fleet: each upstream's breaker, identity, parameter check, activation and
  # answer, its learned refusal, claim assessment and fallback eligibility, and its head.
  defp upstream(fields) do
    Map.merge(
      %{
        breaker: :admitted,
        identity: :ok,
        params: :ok,
        activation: :ok,
        answer: :success,
        refused?: false,
        claim: :ineligible,
        fallback?: true,
        head: @height,
        head_decision: :ok,
        cost_us: @step_us,
        priority: 1
      },
      Map.new(fields)
    )
  end

  defp fleet(seed) do
    draw = :rand.seed_s(:exsss, {seed, seed * 3, seed * 5})
    {count, draw} = int(draw, 1..4)

    {upstreams, draw} =
      Enum.map_reduce(1..count, draw, fn index, draw ->
        {fields, draw} = upstream_draw(draw)
        {{<<?a + index - 1>>, upstream(fields)}, draw}
      end)

    {claim_mode, draw} = pick(draw, [:on, :off])

    {caller, draw} =
      pick(draw, [:alive, :alive, :alive, {:gone_at, 0}, {:gone_at, 1}, {:gone_at, 2}])

    {timeout_ms, _draw} = pick(draw, [@timeout_ms, 30, 5])

    {Map.new(upstreams), claim_mode: claim_mode, caller: caller, timeout_ms: timeout_ms}
  end

  defp upstream_draw(draw) do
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
        {:error, :rate_limit}
      ])

    {refused?, draw} = pick(draw, [false, false, false, true])
    {claim, draw} = pick(draw, [:ineligible, :eligible_claim])
    {fallback?, draw} = pick(draw, [true, true, false])
    {head, draw} = pick(draw, [@height, @height, @height - 5, nil])
    {head_decision, draw} = pick(draw, [:ok, :ok, :ok, :error, :retry])
    {cost_us, draw} = pick(draw, [@step_us, 10_000, 40_000])

    {[
       breaker: breaker,
       identity: identity,
       params: params,
       activation: activation,
       answer: answer,
       refused?: refused?,
       claim: claim,
       fallback?: fallback?,
       head: head,
       head_decision: head_decision,
       cost_us: cost_us
     ], draw}
  end

  # The walk. The shell keeps the fleet's order as the selection, the clock, the caller and
  # what the request holds: the attempt's answer, the last error, the claim audit's original
  # and the recovery's original.
  defp walk(fleet, options \\ []) do
    timeout_ms = Keyword.get(options, :timeout_ms, @timeout_ms)
    budget = Budget.new(timeout_ms, {:replay_safe, :registry}, :none, "nonce")

    shell = %{
      fleet: fleet,
      request: Request.new(budget),
      ledger: Leases.new(),
      now_us: Keyword.get(options, :start_us, 0),
      caller: Keyword.get(options, :caller, :alive),
      claim_mode: Keyword.get(options, :claim_mode, :off),
      source:
        Rank.by_priority(for {id, %{priority: priority}} <- fleet, do: {id, priority, :http}),
      channel: nil,
      rest: [],
      passed_over: [],
      attempt: nil,
      last_error: nil,
      claim: nil,
      recovery: nil,
      missing: [],
      original: nil,
      sends: [],
      leases: [],
      commands: [],
      steps: 0,
      performed: [],
      answer: nil,
      handed_off: []
    }

    observe(shell, {:method, :allowed, "eth_getBalance"})
  end

  defp observe(%{steps: steps} = shell, _observation) when steps >= @max_steps,
    do: finish(shell, {:error, :steps})

  defp observe(shell, observation) do
    shell = %{shell | steps: shell.steps + 1, now_us: shell.now_us + 1}
    {request, commands} = Request.step(shell.request, observation)
    run(%{shell | request: request, performed: Enum.reverse(commands, shell.performed)}, commands)
  end

  # Every command before the last is an effect the script has no answer for.
  defp run(shell, [command]), do: perform(shell, command)
  defp run(shell, [_effect | commands]), do: run(shell, commands)

  defp next(shell), do: observe(shell, {:next, openness(shell)})

  defp perform(shell, :initialize_head), do: observe(shell, :head_initialized)
  defp perform(shell, :capture_route), do: observe(shell, {:route_captured, openness(shell)})
  defp perform(shell, :prepare_payload), do: observe(shell, {:payload, :ok, openness(shell)})
  defp perform(shell, :check_override), do: observe(shell, {:override, :ok, :unpinned})
  defp perform(shell, :check_declared), do: observe(shell, {:declared, :serves})
  defp perform(shell, :check_local), do: observe(shell, {:local, :continue, openness(shell)})

  defp perform(shell, :select),
    do:
      observe(shell, {:selected, if(shell.source == [], do: :none, else: :some), openness(shell)})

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

  defp perform(shell, :check_refusal), do: observe(shell, {:refused, current(shell).refused?})

  defp perform(shell, :check_rest_refusal),
    do:
      observe(
        shell,
        {:rest_refused, Enum.all?(shell.rest, &Map.fetch!(shell.fleet, &1).refused?)}
      )

  defp perform(shell, :admit_candidate), do: observe(shell, {:admission_clock, shell.now_us})

  defp perform(shell, :retry_passed_over),
    do: next(%{shell | source: shell.passed_over, passed_over: []})

  defp perform(shell, :demote), do: next(%{shell | source: shell.rest ++ [shell.channel]})
  defp perform(shell, :validate_params), do: observe(shell, {:params, current(shell).params})

  defp perform(shell, :pass_over),
    do: next(%{shell | source: shell.rest, passed_over: shell.passed_over ++ [shell.channel]})

  defp perform(shell, :drop_candidate), do: next(%{shell | source: shell.rest})
  defp perform(shell, :walk_on), do: next(%{shell | source: shell.rest, passed_over: []})
  defp perform(shell, :admit_breaker), do: observe(shell, {:breaker, current(shell).breaker})
  defp perform(shell, :check_identity), do: observe(shell, {:identity, current(shell).identity})

  defp perform(shell, :reserve),
    do: observe(shell, {:reservation, {shell.channel, :http}, shell.now_us, shell.rest != []})

  defp perform(shell, {:activate, _deadline_us}) do
    case current(shell).activation do
      :ok -> observe(shell, {:activated, :ok})
      :stale -> observe(shell, {:activated, {:stale, {shell.channel, :http}}})
    end
  end

  defp perform(shell, :send) do
    shell = retire(shell, :retry_started)
    %{answer: answer, cost_us: cost_us} = current(shell)
    token = {shell.channel, 1}
    attempt = %{channel: shell.channel, answer: answer, token: token}

    shell = %{
      shell
      | attempt: attempt,
        now_us: shell.now_us + cost_us,
        sends: shell.sends ++ [shell.channel],
        leases: shell.leases ++ [token],
        ledger: Leases.hold(shell.ledger, {:some, token})
    }

    observe(
      shell,
      {:attempted, ending(answer), certainty(answer), answer == :timeout,
       upstream_of(shell, attempt).fallback?, shell.last_error != nil,
       %{instance_id: shell.channel, transport: :http, provider_id: shell.channel},
       {:some, {shell.channel, :http}}, report(answer)}
    )
  end

  defp perform(shell, :qualify), do: observe(shell, qualified(disposition(shell), shell.attempt))

  defp perform(shell, {:qualify_projection, _qualification}),
    do: observe(shell, {:projected, projection(shell.attempt.answer)})

  defp perform(shell, :mark_siblings), do: observe(shell, {:siblings_marked, []})
  defp perform(shell, :read_commit_facts), do: observe(shell, {:commit_facts, false, :answered})

  defp perform(shell, :check_missing),
    do:
      observe(
        shell,
        {:settled, shell.recovery != nil or shell.claim != nil, shell.claim != nil}
      )

  defp perform(shell, :check_caller), do: observe(shell, {:caller, caller_alive?(shell)})
  defp perform(shell, :order_rest), do: observe(shell, :rest_ordered)
  defp perform(shell, :read_claim_mode), do: observe(shell, {:claim_mode, shell.claim_mode})

  defp perform(shell, :assess_claim),
    do: observe(shell, {:claim_assessment, upstream_of(shell, shell.attempt).claim})

  defp perform(shell, :translate_range), do: observe(shell, {:range, :not_range_limit})
  defp perform(shell, :check_upstream_limit), do: observe(shell, {:upstream_limit, false})
  defp perform(shell, {:read_clock, purpose}), do: observe(shell, {:clock, purpose, shell.now_us})

  defp perform(shell, :check_null),
    do: observe(shell, {:null_result, shell.attempt.answer == :null})

  defp perform(shell, :check_mixed_not_found), do: observe(shell, {:mixed_not_found, false})

  defp perform(shell, {:follow, verdict}), do: follow(shell, verdict)

  defp perform(shell, :find_peer) do
    case shell.rest do
      [_peer | _remaining] -> observe(shell, {:peer, :some})
      [] -> observe(shell, {:peer, :none})
    end
  end

  defp perform(shell, :claim_peer) do
    shell = failed(shell)
    claim = %{original: shell.attempt, status: :peer}
    next(%{shell | claim: claim, source: shell.rest, passed_over: []})
  end

  defp perform(shell, {:claim_denied, _denied}), do: terminal(shell)

  defp perform(shell, {:fallback, _kind}) do
    case shell.rest do
      [_next | _] -> next(%{failed(shell) | source: shell.rest, passed_over: []})
      [] -> observe(shell, :fallback_none)
    end
  end

  defp perform(shell, {:fallback_ended, recorded, next}) do
    shell = if recorded == :recorded, do: failed(shell), else: shell

    case next do
      :exhaust_dispatch -> finish(shell, {:bounded, :dispatch_budget_exhausted})
      :walk_on -> next(%{shell | source: [], passed_over: []})
      :terminal -> terminal(shell)
    end
  end

  defp perform(shell, {:alternate_failed, _explained}),
    do: return_original(failed(shell))

  defp perform(shell, {:return_original, _decision}), do: return_original(shell)

  defp perform(shell, :serve_original), do: finish(shell, answer_of(shell.original))

  defp perform(shell, :abandon_original),
    do:
      shell |> release(shell.original, :caller_abandoned) |> finish({:closed, :caller_abandoned})

  defp perform(shell, :alternate_null) do
    shell
    |> release(shell.attempt, :null_recovery_alternate_null)
    |> return_original()
  end

  defp perform(shell, :alternate_replaced) do
    shell
    |> release(shell.recovery, :null_recovery_replaced)
    |> Map.put(:recovery, nil)
    |> serve()
  end

  defp perform(shell, :assess_missing) do
    case ask(&Recovery.assess/1, &recovery_fact(&1, &2, shell)) do
      {:recover, _height, routes} -> observe(%{shell | missing: routes}, {:missing, :recover})
      assessment -> observe(shell, {:missing, assessment})
    end
  end

  defp perform(shell, :serve_success), do: serve(shell)

  defp perform(shell, :recover) do
    alternates = for {instance, :http} <- shell.missing, instance in shell.rest, do: instance

    case alternates do
      [alternate | _] ->
        next(%{shell | recovery: shell.attempt, source: [alternate], passed_over: []})

      [] ->
        return_original(%{shell | recovery: shell.attempt})
    end
  end

  defp perform(shell, {:decline_missing, _reason}),
    do: observe(shell, {:missing_declined, openness(shell)})

  defp perform(shell, :finish_missing), do: serve(shell)

  defp perform(shell, {:missing_closed, reason}),
    do: shell |> release(shell.attempt, reason) |> finish({:closed, reason})

  defp perform(shell, :no_channels), do: finish(shell, {:bounded, :no_channels})
  defp perform(shell, {:selection_bounded, _}), do: finish(shell, {:bounded, :deadline_exhausted})
  defp perform(shell, {:close, reason}), do: finish(shell, {:closed, reason})
  defp perform(shell, :exhaust), do: finish(shell, {:bounded, :exhausted})

  defp perform(shell, :exhaust_dispatch),
    do: finish(shell, {:bounded, :dispatch_budget_exhausted})

  defp perform(shell, {:bounded, reason}), do: finish(shell, {:bounded, reason})

  defp follow(shell, verdict)
       when verdict in [:terminal, :method_unavailable, :peer_inconclusive, :indeterminate_send],
       do: terminal(shell)

  defp follow(shell, {:range_terminal, _error}), do: terminal(shell)

  defp follow(shell, :success_rejected),
    do: shell |> release(shell.attempt, :head_policy_rejected) |> finish({:bounded, :head_policy})

  defp follow(shell, {:serve, :caller_abandoned}),
    do: shell |> release(shell.attempt, :caller_abandoned) |> finish({:closed, :caller_abandoned})

  defp follow(shell, :peer_policy_rejected),
    do: shell |> release(shell.attempt, :head_policy_rejected) |> terminal_held()

  defp follow(shell, :policy_retry) do
    shell = release(shell, shell.attempt, :head_policy_rejected)
    next(%{shell | source: shell.rest, passed_over: []})
  end

  # A failed attempt becomes the request's last error, which keeps its lease until the next
  # send retires it or the finish replaces it.
  defp failed(%{attempt: %{answer: answer}} = shell) when answer in [:success, :null], do: shell
  defp failed(shell), do: %{shell | last_error: shell.attempt}

  defp terminal(shell), do: shell |> failed() |> terminal_held()

  # An error finish: a claim audit still holding its original settles first, then the last
  # error the answer replaces leaves with its lease.
  defp terminal_held(%{claim: %{original: original}} = shell) do
    case Claim.settlement(shell.request.terminal_reason, category(shell.last_error)) do
      :local_terminal ->
        shell
        |> release(original, :claim_audit_local_terminal)
        |> Map.put(:claim, nil)
        |> finish_error(shell.last_error)

      _inconclusive ->
        finish_error(%{shell | claim: nil}, original)
    end
  end

  defp terminal_held(shell), do: finish_error(shell, shell.last_error)

  defp finish_error(shell, answer) do
    {ledger, commands} =
      Leases.replace(
        shell.ledger,
        lease(shell.last_error),
        lease(answer),
        :translated_or_replaced
      )

    finish(%{shell | ledger: ledger, commands: shell.commands ++ commands}, {:error, answer})
  end

  defp serve(%{claim: %{original: original}} = shell),
    do: shell |> release(original, :claim_audit_succeeded) |> Map.put(:claim, nil) |> serve()

  defp serve(shell), do: finish(shell, answer_of(shell.attempt))

  defp return_original(%{recovery: original} = shell) do
    shell = retire(%{shell | original: original}, :null_recovery_discarded)
    observe(%{shell | recovery: nil}, {:original_held, caller_alive?(shell)})
  end

  defp retire(%{last_error: nil} = shell, _reason), do: shell

  defp retire(%{last_error: error} = shell, reason) do
    rule = &Request.retirement(:uncaptured, :other, :typed, reason, &1)

    case ask(rule, &retirement_fact(&1, &2, shell)) do
      :keep -> shell
      :summarize -> %{shell | last_error: %{error | token: nil}}
      :discard -> %{release(shell, error, reason) | last_error: %{error | token: nil}}
    end
  end

  defp retirement_fact(:claim_holds, _facts, %{claim: %{original: original}, last_error: error}),
    do: original == error

  defp retirement_fact(:claim_holds, _facts, _shell), do: false

  defp retirement_fact(:recovery_holds, _facts, %{recovery: original, last_error: error}),
    do: original == error

  defp release(shell, nil, _reason), do: shell

  defp release(shell, answer, reason) do
    {ledger, commands} = Leases.release(shell.ledger, lease(answer), reason)
    %{shell | ledger: ledger, commands: shell.commands ++ commands}
  end

  defp finish(%{ledger: %{finished: true}}, _answer), do: flunk("finished twice")

  defp finish(shell, answer) do
    handed = handed(answer)

    %{
      shell
      | ledger: Leases.finish(shell.ledger, handed),
        answer: shown(answer),
        handed_off: for({:some, token} <- [handed], do: token)
    }
  end

  defp handed({kind, %{token: token}}) when kind in [:ok, :error] and token != nil,
    do: {:some, token}

  defp handed(_answer), do: :none

  defp shown({kind, %{channel: channel}}), do: {kind, channel}
  defp shown(answer), do: answer

  defp answer_of(%{answer: answer} = attempt) when answer in [:success, :null], do: {:ok, attempt}
  defp answer_of(attempt), do: {:error, attempt}

  defp lease(%{token: token}) when token != nil, do: {:some, token}
  defp lease(_answer), do: :none

  defp category(%{answer: {:error, category}}), do: category
  defp category(_answer), do: :network_error

  defp ending(:success), do: response(:success, :none)
  defp ending(:null), do: response(:success, :none)

  defp ending({:error, category}), do: response(:application_error, {:some, category})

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

  defp lookup_fact(:remaining_ms, _facts), do: 500
  defp lookup_fact(:caller_alive, _facts), do: true

  defp unasked(key, _facts), do: flunk("asked for #{key}")
  defp scripted(answers), do: fn key, _facts -> Map.fetch!(answers, key) end

  # A rule asks for one fact at a time until it decides.
  defp ask(rule, read, facts \\ %{}) do
    case rule.(facts) do
      {:read, key} -> ask(rule, read, Map.put(facts, key, read.(key, facts)))
      verdict -> verdict
    end
  end

  # How the script's answer qualifies under the head policy, and what it does to a circuit.
  defp disposition(%{attempt: %{answer: answer}} = shell) when answer in [:success, :null],
    do: upstream_of(shell, shell.attempt).head_decision

  defp disposition(_shell), do: :continue

  defp qualified(:retry, attempt), do: {:qualified, :retry, report(attempt.answer)}
  defp qualified(disposition, _attempt), do: {:qualified, disposition}

  defp report({:error, category}), do: {:typed, category, :none, :none}
  defp report(:timeout), do: {:untyped, :timeout}
  defp report(_answer), do: :opaque

  defp projection(answer) when answer in [:success, :null], do: :success
  defp projection(_answer), do: :failure

  defp certainty(:timeout), do: :indeterminate
  defp certainty(_answer), do: :dispatched

  defp recovery_fact(:origin, _facts, _shell), do: :client
  defp recovery_fact(:head_policy?, _facts, _shell), do: false
  defp recovery_fact(:recovering?, _facts, shell), do: shell.recovery != nil
  defp recovery_fact(:height, _facts, _shell), do: {:some, @height}
  defp recovery_fact(:method, _facts, _shell), do: "eth_getBlockByNumber"
  defp recovery_fact(:head?, _facts, _shell), do: true
  defp recovery_fact(:route, _facts, shell), do: {shell.attempt.channel, :http}
  defp recovery_fact(:checked?, _facts, shell), do: shell.attempt.answer == :null

  defp recovery_fact(:kind, _facts, %{attempt: %{answer: answer}})
       when answer in [:success, :null],
       do: :success

  defp recovery_fact(:kind, _facts, _shell), do: :other

  defp recovery_fact(:head, _facts, shell) do
    observations =
      for {instance, %{head: head}} <- Enum.sort(shell.fleet), head != nil do
        Recovery.observation(route: {instance, :http}, fresh?: true, height: {:some, head})
      end

    Recovery.head(observations: observations, band: 2)
  end

  defp upstream_of(shell, %{channel: channel}), do: Map.fetch!(shell.fleet, channel)

  defp openness(shell) do
    cond do
      not caller_alive?(shell) -> :caller_abandoned
      shell.now_us >= shell.request.budget.deadline_us -> :deadline_exhausted
      true -> :ok
    end
  end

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
