defmodule LassoCore.SecondShellTest do
  @moduledoc """
  A second shell for the request core. It drives the request machine, `LassoCore.Request.step/2`,
  over a scripted fleet: it applies effects against the script, answers each query
  from it, and reports what it found, without deciding anything the core decides. Every upstream answer
  carries a capacity lease, which the shell releases as the core directs and records, so a
  second release of one lease fails the walk instead of disappearing.

  Named scenarios walk the paths the pipeline takes: a stale and a failed source before a
  served answer, a claim audit that holds the original while a peer answers, a missing block
  recovered from an alternate or returned when the alternate fails, and a deadline that closes
  the walk. Around the walk it drives the phases the pipeline runs before and after it: head
  admission's publication, the rank order of the fleet, transaction confirmation's lookups with
  their leases, and a hedge's claim and run. Generated fleets check that every walk finishes once, within a bounded number of
  steps, with every lease released at most once and never both released and handed off.
  """
  use ExUnit.Case, async: true

  require LassoCore.Ending
  require LassoCore.Request.Recovery

  alias LassoCore.{Budget, Ending, Head, Rank, Request}
  alias LassoCore.Request.{Claim, Confirmation, Recovery}

  @timeout_ms 1_000
  @step_us 1_000
  @height 100
  @max_steps 400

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
    :claim_peer,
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

    test "a claim audit closed for its caller before a peer releases its original once" do
      run =
        walk(
          %{
            "a" =>
              upstream(
                answer: {:error, :invalid_params},
                claim: :eligible_claim
              ),
            "b" => upstream(answer: :success)
          },
          claim_mode: :on,
          caller: {:gone_at, 1}
        )

      assert run.answer == {:closed, :caller_abandoned}
      assert run.sends == ["a"]
      assert run.commands == [{:release, {"a", 1}, :claim_audit_local_terminal}]
      assert run.handed_off == []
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
      for seed <- 1..20_000 do
        {fleet, options} = fleet(seed)
        {seed, walk(fleet, options)}
      end

    for {seed, run} <- runs do
      assert run.steps < @max_steps, "seed #{seed}"
      assert run.finished, "seed #{seed}"

      released = for {:release, token, _reason} <- run.commands, do: token
      assert released == Enum.uniq(released), "seed #{seed}"
      assert run.handed_off -- released == run.handed_off, "seed #{seed}"
      assert (released ++ run.handed_off) -- run.leases == [], "seed #{seed}"

      %{dispatch_count: count, dispatched_channels: channels} = run.request.budget
      assert count == length(channels), "seed #{seed}"
    end

    performed =
      for {_seed, run} <- runs, command <- run.performed, into: MapSet.new(), do: name(command)

    assert MapSet.subset?(MapSet.new(@reached), performed),
           inspect(MapSet.difference(MapSet.new(@reached), performed))
  end

  defp name(action) when action in [:discard_passed_over, :fallback_exhausted, :fallback_failed],
    do: :fallback_end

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
      request: Request.new(budget, "eth_getBlockByNumber", :unpinned),
      finished: false,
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
      original: nil,
      sends: [],
      leases: [],
      commands: [],
      steps: 0,
      performed: [],
      answer: nil,
      handed_off: []
    }

    observe(shell, {:method, "eth_getBlockByNumber"})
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
    do: perform(apply_effects(shell, request, effects, result), result)

  defp apply_effects(shell, request, effects, action) do
    performed = [action | Enum.reverse(effects, shell.performed)]
    Enum.reduce(effects, %{shell | request: request, performed: performed}, &effect/2)
  end

  defp effect(:note_failure, shell), do: failed(shell)
  defp effect({:release_answer, reason}, shell), do: release(shell, shell.attempt, reason)
  defp effect({:commit, _credential}, shell), do: shell

  defp effect(effect, shell)
       when effect in [
              :initialize_head,
              :abandon_receipt,
              :log_identity_rejection,
              :retire_dispatched_error,
              :order_rest
            ],
       do: shell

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
        {:reservation, {shell.channel, :http}, shell.now_us,
         if(shell.rest == [], do: :no_fallback, else: :fallback_available)}
      )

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
        leases: shell.leases ++ [token]
    }

    observe(
      shell,
      {:attempted,
       %{
         ending: ending(answer),
         certainty: certainty(answer),
         timed_out: answer == :timeout,
         fallback_eligible: upstream_of(shell, attempt).fallback?,
         breaker_effect: projection(answer),
         held_error: shell.last_error != nil,
         identity: %{instance_id: shell.channel, transport: :http, provider_id: shell.channel},
         route: {:some, {shell.channel, :http}},
         error: report(answer)
       }}
    )
  end

  defp perform(shell, {:report, _probe}) do
    {disposition, rejection} = qualified(disposition(shell), shell.attempt)

    observe(
      shell,
      {:reported,
       %{
         disposition: disposition,
         rejection: rejection,
         refused_vendor_groups: [],
         historical: false,
         details: error_details(shell),
         answer: answer_shape(shell.attempt.answer),
         claim: {:prepared, false},
         refusal: :answered
       }}
    )
  end

  defp perform(shell, :check_missing) do
    claim_peer = shell.claim != nil

    evidence =
      {"eth_getBlockByNumber", :client, false, {:some, @height},
       {:some, {recovery_head(shell), {shell.attempt.channel, :http}}}}

    answer =
      cond do
        claim_peer -> :claim_peer
        shell.recovery != nil -> :held
        true -> :unheld
      end

    observe(shell, {:settled, answer, evidence})
  end

  defp perform(shell, :check_caller),
    do: observe(shell, {:caller, caller_status(shell)})

  defp perform(shell, :read_claim_mode),
    do: observe(shell, {:claim_mode, shell.claim_mode})

  defp perform(shell, {:read_clock, purpose}),
    do: observe(shell, {:clock, purpose, shell.now_us})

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

  defp perform(shell, :discard_passed_over), do: next(%{shell | source: [], passed_over: []})

  defp perform(shell, :fallback_exhausted),
    do: finish(shell, {:bounded, :dispatch_budget_exhausted})

  defp perform(shell, :fallback_failed), do: terminal(shell)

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

  defp perform(shell, :serve_success), do: serve(shell)

  defp perform(shell, {:recover, _height, routes}) do
    alternates = for {instance, :http} <- routes, instance in shell.rest, do: instance

    case alternates do
      [alternate | _] ->
        next(%{shell | recovery: shell.attempt, source: [alternate], passed_over: []})

      [] ->
        return_original(%{shell | recovery: shell.attempt})
    end
  end

  defp perform(shell, {:decline_missing, _reason}),
    do: observe(shell, {:missing_declined, caller_and_deadline(shell)})

  defp perform(shell, :no_channels), do: finish(shell, {:bounded, :no_channels})
  defp perform(shell, {:selection_bounded, _}), do: finish(shell, {:bounded, :deadline_exhausted})
  # A caller-abandoned close releases a held recovery original, settles a claim audit as a local
  # terminal, and replaces the last error with an answer that carries no lease.
  defp perform(shell, {:stop, :caller_abandoned}) do
    shell = %{release(shell, shell.recovery, :caller_abandoned) | recovery: nil}

    shell =
      case shell.claim do
        %{original: original} -> release_original(shell, original, :claim_audit_local_terminal)
        nil -> shell
      end

    shell
    |> release(shell.last_error, :translated_or_replaced)
    |> finish({:closed, :caller_abandoned})
  end

  defp perform(shell, :exhaust), do: finish(shell, {:bounded, :exhausted})

  defp perform(shell, :exhaust_dispatch),
    do: finish(shell, {:bounded, :dispatch_budget_exhausted})

  defp perform(shell, {:stop, reason}), do: finish(shell, {:bounded, reason})

  defp perform(shell, :policy_retry) do
    shell = release(shell, shell.attempt, :head_policy_rejected)
    next(%{shell | source: shell.rest, passed_over: []})
  end

  defp follow(shell, verdict)
       when verdict in [:terminal, :method_unavailable, :peer_inconclusive, :indeterminate_send],
       do: terminal(shell)

  defp follow(shell, {:range_terminal, _error}), do: terminal(shell)

  defp follow(shell, :success_rejected),
    do: shell |> release(shell.attempt, :head_policy_rejected) |> finish({:bounded, :head_policy})

  defp follow(shell, :peer_policy_rejected),
    do: shell |> release(shell.attempt, :head_policy_rejected) |> terminal_held()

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
        shell = release_original(shell, original, :claim_audit_local_terminal)
        finish_error(shell, shell.last_error)

      _inconclusive ->
        finish_error(%{shell | claim: nil}, original)
    end
  end

  defp terminal_held(shell), do: finish_error(shell, shell.last_error)

  defp finish_error(shell, answer) do
    shell =
      case lease(shell.last_error) == lease(answer) do
        true -> shell
        false -> release(shell, shell.last_error, :translated_or_replaced)
      end

    finish(shell, {:error, answer})
  end

  defp serve(%{claim: %{original: original}} = shell),
    do: shell |> release_original(original, :claim_audit_succeeded) |> serve()

  defp serve(shell), do: finish(shell, answer_of(shell.attempt))

  # Settling a claim audit releases its original; a last error that is the original gives up
  # its lease with it.
  defp release_original(shell, original, reason) do
    shell = %{release(shell, original, reason) | claim: nil}

    case shell.last_error == original do
      true -> %{shell | last_error: %{original | token: nil}}
      false -> shell
    end
  end

  defp return_original(%{recovery: original} = shell) do
    shell = retire(%{shell | original: original}, :null_recovery_discarded)
    observe(%{shell | recovery: nil}, {:original_held, caller_status(shell)})
  end

  defp retire(%{last_error: nil} = shell, _reason), do: shell

  defp retire(%{last_error: error} = shell, reason) do
    case Request.retirement(:uncaptured, :other, :typed, reason, holds?(shell)) do
      :summarize -> %{shell | last_error: %{error | token: nil}}
      :discard -> %{release(shell, error, reason) | last_error: %{error | token: nil}}
    end
  end

  defp holds?(%{claim: %{original: error}, last_error: error}), do: true
  defp holds?(%{recovery: original, last_error: error}), do: original == error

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

  # How the script's answer qualifies under the head policy, and what it does to a circuit.
  defp disposition(%{attempt: %{answer: answer}} = shell) when answer in [:success, :null],
    do: upstream_of(shell, shell.attempt).head_decision

  defp disposition(_shell), do: :continue

  defp qualified(:retry, attempt), do: {:retry, report(attempt.answer)}
  defp qualified(disposition, _attempt), do: {disposition, :none}

  defp report({:error, category}), do: {:typed, category, :none, :none}
  defp report(:timeout), do: {:untyped, :timeout}
  defp report(_answer), do: :opaque

  defp projection(answer) when answer in [:success, :null], do: :success
  defp projection(_answer), do: :failure

  defp certainty(:timeout), do: :indeterminate
  defp certainty(_answer), do: :dispatched

  defp error_details(%{attempt: %{answer: {:error, category}} = attempt} = shell) do
    resolution =
      case upstream_of(shell, attempt).claim do
        :eligible_claim -> %{baseline_path: :message, category: :invalid_params}
        :ineligible -> nil
      end

    %{category: category, resolution: resolution}
  end

  defp error_details(_shell), do: :none

  defp answer_shape(:success), do: {:success, :other}
  defp answer_shape(:null), do: {:success, :null}
  defp answer_shape(_answer), do: :other

  defp recovery_head(shell) do
    observations =
      for {instance, %{head: head}} <- Enum.sort(shell.fleet), head != nil do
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
