defmodule LassoCore.RequestStepTest do
  use ExUnit.Case, async: true

  alias LassoCore.Request

  @route {"p", :http}
  @ws_route {"p", :ws}
  @identity %{
    profile: "public",
    provider_id: "p",
    instance_id: "p",
    transport: :http,
    route_generation: 1
  }
  @success {:response, :success, :none, :none, :replay_safe, 2_000}
  @rpc_error {:response, :application_error, {:some, -32_000}, {:some, :server_error},
              :replay_safe, 2_000}
  @server_error {:typed, :server_error, {:some, -32_000}, :none}
  @predispatch {:predispatch_failure, :connect_failure, 100}
  @deadline {:deadline, :dispatched, :replay_safe, 2_000}
  @transport_timeout {:transport_failure, :indeterminate, :replay_safe, {:some, 2_000}}
  @transport_closed {:transport_failure, :indeterminate, :replay_safe, :none}

  # Independent fixture in the branch protocol representation. RequestContext and
  # ExecutionEnvelope supply the base defaults. No fixture is obtained by stepping the machine.
  defp state(awaiting, overrides \\ %{}) do
    Map.merge(
      %{
        budget: %{
          deadline_us: 100_000,
          original_timeout_ms: 100,
          execution_safety: :replay_safe,
          classified_by: :registry,
          execution_nonce: "vector",
          dispatch_limit: 3,
          dispatch_count: 0,
          candidate_admission_limit: 16,
          candidate_admission_count: 0,
          dispatched_channels: [],
          extra_send: :available
        },
        attempted_instance_transports: %{},
        phase_attempt_count: 0,
        retries: 0,
        repeated_error_categories: %{},
        attempted_channels: [],
        possible_broadcasts: [],
        budget_refusals: [],
        budget_retry_at_ms: nil,
        non_budget_attempts: 0,
        refused_vendor_groups: [],
        terminal_reason: nil,
        request_dispatch_certainty: :not_dispatched,
        bypass_observed_limits: false,
        pin: :unpinned,
        recovering: false,
        transaction: :none,
        log_read: false,
        attempt: :none,
        awaiting: awaiting
      },
      overrides
    )
  end

  defp attempt(ending, overrides \\ %{}) do
    Map.merge(
      %{
        ending: ending,
        certainty: :dispatched,
        timed_out: false,
        fallback_eligible: false,
        identity: @identity,
        route: {:some, @route},
        error: @server_error,
        rejection: :none,
        exhaustion: :default,
        disposition: :continue,
        held: false,
        claim_peer: false,
        claim_eligible: false,
        budget_effect: :keep,
        refusal: :answered
      },
      overrides
    )
  end

  defp budget(state, overrides), do: Map.merge(state.budget, overrides)

  # 549f3e034:request_context.ex:633-692. A failure records its normalized category and code,
  # with the category it exhausts on; a success records neither. Either marks its instance and
  # transport and counts in the phase.
  @failed %{
    channel: @identity,
    outcome: :error,
    category: :server_error,
    code: -32_000,
    exhaustion_category: :server_error
  }
  @served %{channel: @identity, outcome: :success, category: nil, code: nil}

  defp recorded(input, entry, changes \\ %{}) do
    Map.merge(
      %{
        attempted_channels: input.attempted_channels ++ [entry],
        attempted_instance_transports: Map.put(input.attempted_instance_transports, @route, true),
        phase_attempt_count: input.phase_attempt_count + 1
      },
      changes
    )
  end

  defp transition(input, observation, commands, changes \\ %{}) do
    expected = input |> Map.merge(changes) |> Map.put(:awaiting, List.last(commands))

    assert Request.step(input, observation) === {expected, commands},
           "observation #{inspect(observation)}, awaiting #{inspect(input.awaiting)}, expected #{inspect({expected, commands})}"
  end

  # request_pipeline.ex:175-186 and 242-276. A method refusal never enters
  # the recovery code at 1973-1994. A live prepared payload checks the pin next.
  test "method, capture and payload take the old preparation branches" do
    transition(state(:start), {:method, :disallowed}, [:refuse_method])
    transition(state(:start), {:method, :allowed, "eth_getBalance"}, [:initialize_head])

    transition(
      state(:start),
      {:method, :allowed, "eth_sendRawTransaction"},
      [:initialize_head],
      %{transaction: :raw}
    )

    transition(
      state(:start),
      {:method, :allowed, "eth_sendRawTransactionSync"},
      [:initialize_head],
      %{transaction: :sync}
    )

    transition(state(:initialize_head), :head_initialized, [:capture_route])
    transition(state(:capture_route), {:route_captured, :ok}, [:prepare_payload])
    transition(state(:prepare_payload), {:payload, :ok, :ok}, [:check_override])
    transition(state(:prepare_payload), {:payload, :invalid}, [:refuse_payload])

    for {closed, command} <- [
          caller_abandoned: {:close, :caller_abandoned},
          deadline_exhausted: {:bounded, :deadline_exhausted}
        ] do
      transition(state(:capture_route), {:route_captured, closed}, [command])
      transition(state(:prepare_payload), {:payload, :ok, closed}, [command])
    end
  end

  # request_pipeline.ex:295-327, 354-375 and 644-646. Only an outside or
  # reserved provider receives an extra reason. An accepted pin blocks demotion.
  test "pin refusal distinguishes a missing member from an outside provider" do
    for {scope, reason} <- [
          {{:only_route, :member}, :not_found},
          {{:only_route, :outside}, :outside_route},
          {{:shared_route, :open}, :not_found},
          {{:shared_route, :reserved}, :reserved},
          {:uncaptured, :not_found}
        ] do
      transition(state(:check_override), {:override, :missing, scope}, [{:refuse_pin, reason}])
    end

    transition(state(:check_override), {:override, :ok, :pinned}, [:check_declared], %{
      pin: :pinned
    })

    transition(state(:check_override), {:override, :ok, :unpinned}, [:check_declared])
  end

  # fe712f3f1:request_pipeline.ex:253-262 and 794-830. Declarations that rule out every
  # provider the request may reach answer it locally, before publication and selection, and
  # end it as having no candidates; otherwise publication is checked next.
  test "declarations that rule out every reachable provider refuse the request locally" do
    transition(state(:check_declared), {:declared, :serves}, [:check_local])

    for refusal <- [:unsupported_method, :declared_limit] do
      transition(state(:check_declared), {:declared, refusal}, [{:refuse_declared, refusal}], %{
        terminal_reason: :no_candidates
      })
    end
  end

  # 549f3e034:request_pipeline.ex:209-239. Publication has a final caller/deadline check; a
  # continuation reads openness before selection at 386-390.
  test "local publication continues, serves, closes or returns its own error" do
    transition(state(:check_local), {:local, :continue, :ok}, [:select])
    transition(state(:check_local), {:local, :served, :ok}, [:serve_local])
    transition(state(:check_local), {:local, :error}, [:return_local_error])

    for {reason, command} <- [
          caller_abandoned: {:close, :caller_abandoned},
          deadline_exhausted: {:bounded, :deadline_exhausted}
        ] do
      transition(state(:check_local), {:local, :closed, reason}, [command])
      transition(state(:check_local), {:local, :served, reason}, [command])
      transition(state(:check_local), {:local, :continue, reason}, [command])
    end
  end

  # request_pipeline.ex:414-458 and 736-757. Staleness makes selection empty
  # and records the configuration change before the openness check.
  test "selection preserves the stale-cursor reason and the bounded empty case" do
    transition(state(:select), {:selected, :some, :ok}, [:start_upstream])
    transition(state(:select), {:selected, :none, :ok}, [:no_channels])

    for found <- [:some, :none] do
      transition(state(:select), {:selected, found, :deadline_exhausted}, [
        {:selection_bounded, found}
      ])

      transition(state(:select), {:selected, found, :caller_abandoned}, [
        {:close, :caller_abandoned}
      ])
    end

    for {open, command} <- [
          ok: :no_channels,
          caller_abandoned: {:close, :caller_abandoned},
          deadline_exhausted: {:selection_bounded, :none}
        ] do
      transition(state(:select), {:selected, :stale, open}, [command], %{
        terminal_reason: :routing_configuration_changed
      })
    end
  end

  # request_pipeline.ex:560-689, 733-757, 788-800 and 2405-2408.
  test "the walk keeps retry, demotion, and recovering exhaustion separate" do
    transition(state(:start_upstream), {:next, :ok}, [:pop])
    transition(state(:start_upstream), {:next, :caller_abandoned}, [{:close, :caller_abandoned}])

    transition(state(:start_upstream), {:next, :deadline_exhausted}, [
      {:bounded, :deadline_exhausted}
    ])

    # 549f3e034:request_pipeline.ex:2013-2019 counts the alternate as a retry before the walk.
    transition(
      state(:recover, %{recovering: true}),
      {:next, :deadline_exhausted},
      [{:return_original, :alternate_failed}],
      %{retries: 1}
    )

    transition(state(:pop), {:popped, :listed}, [:check_refusal])
    transition(state(:pop), {:popped, :cursor}, [:admit_candidate])
    transition(state(:pop, %{pin: :pinned}), {:popped, :listed}, [:admit_candidate])

    # fe712f3f1:request_pipeline.ex:617-631. The observed-limit retry still meets learned refusals.
    transition(state(:pop, %{bypass_observed_limits: true}), {:popped, :listed}, [:check_refusal])
    transition(state(:check_refusal), {:refused, true}, [:check_rest_refusal])
    transition(state(:check_refusal), {:refused, false}, [:admit_candidate])
    transition(state(:check_rest_refusal), {:rest_refused, true}, [:admit_candidate])
    transition(state(:check_rest_refusal), {:rest_refused, false}, [:demote])
    transition(state(:pop), {:popped_none, :none, :done}, [:exhaust])

    transition(state(:pop), {:popped_none, :some, :done}, [:retry_passed_over], %{
      bypass_observed_limits: true
    })

    transition(state(:pop, %{phase_attempt_count: 1}), {:popped_none, :some, :done}, [:exhaust])

    transition(state(:pop), {:popped_none, :none, :stale}, [:exhaust], %{
      terminal_reason: :routing_configuration_changed
    })

    transition(state(:pop), {:popped_none, :some, :stale}, [:retry_passed_over], %{
      terminal_reason: :routing_configuration_changed,
      bypass_observed_limits: true
    })

    transition(state(:pop, %{recovering: true}), {:popped_none, :none, :done}, [
      {:return_original, :alternate_unavailable}
    ])

    transition(
      state(:pop, %{recovering: true}),
      {:popped_none, :some, :done},
      [:retry_passed_over],
      %{bypass_observed_limits: true}
    )
  end

  # execution_envelope.ex:141-149 and request_pipeline.ex:625-689.
  test "candidate admission refuses at equality and spends only on success" do
    input = state(:admit_candidate)

    transition(input, {:admission_clock, 99_999}, [:validate_params], %{
      budget: budget(input, %{candidate_admission_count: 1})
    })

    transition(input, {:admission_clock, 100_000}, [{:bounded, :deadline_exhausted}])
    exhausted = %{input | budget: budget(input, %{candidate_admission_count: 16})}
    transition(exhausted, {:admission_clock, 0}, [{:bounded, :candidate_budget_exhausted}])
    bypass = %{input | bypass_observed_limits: true}

    transition(bypass, {:admission_clock, 0}, [:admit_breaker], %{
      budget: budget(bypass, %{candidate_admission_count: 1})
    })

    transition(state(:validate_params), {:params, :ok}, [:admit_breaker])

    # fe712f3f1:request_pipeline.ex:770-777. Only a channel probe-observed limits refused stays a
    # last resort; a declared refusal leaves it out and keeps the others passed over.
    transition(state(:validate_params), {:params, {:rejected, :observed}}, [:pass_over], %{
      retries: 1
    })

    transition(state(:validate_params), {:params, {:rejected, :declared}}, [:drop_candidate], %{
      retries: 1
    })
  end

  # request_pipeline.ex:868-930, 1257-1309 and 2124-2149. Identity rejection
  # gives back the receipt before logging and continuing the walk.
  test "breaker and chain identity preserve every rejection reason and effect order" do
    transition(state(:admit_breaker), {:breaker, :admitted}, [:check_identity])
    transition(state(:admit_breaker), {:breaker, :unidentified}, [:walk_on], %{retries: 1})

    for {reason, terminal} <- [
          circuit_open: :circuit_open,
          half_open_busy: :circuit_open,
          admission_timeout: :breaker_admission_timeout,
          admission_unavailable: :breaker_unavailable
        ] do
      transition(state(:admit_breaker), {:breaker, {:rejected, reason}}, [:walk_on], %{
        retries: 1,
        terminal_reason: terminal
      })
    end

    transition(state(:check_identity), {:identity, :ok}, [:reserve])

    transition(
      state(:check_identity),
      {:identity, :rejected},
      [:abandon_receipt, :log_identity_rejection, :walk_on],
      %{retries: 1, terminal_reason: :chain_identity_rejected}
    )
  end

  # execution_envelope.ex:161-198, 219-230 and request_pipeline.ex:985-1012,
  # 1222-1255. First replay-safe send gets 60% only if fallback is available.
  test "reservation preserves the exact whole allocation or the split cutoff" do
    input = state(:reserve)
    sent = budget(input, %{dispatch_count: 1, dispatched_channels: [@route]})
    transition(input, {:reservation, @route, 0, true}, [{:activate, 60_000}], %{budget: sent})
    transition(input, {:reservation, @route, 1_000, true}, [{:activate, 60_000}], %{budget: sent})
    transition(input, {:reservation, @route, 0, false}, [{:activate, 100_000}], %{budget: sent})

    transition(input, {:reservation, @route, 75_000, false}, [{:activate, 100_000}], %{
      budget: sent
    })

    transition(
      input,
      {:reservation, @route, 75_001, false},
      [:abandon_receipt, {:bounded, :deadline_exhausted}],
      %{terminal_reason: :deadline_exhausted}
    )

    transition(%{input | budget: sent}, {:reservation, @route, 0, true}, [
      :abandon_receipt,
      :walk_on
    ])

    exhausted = %{
      input
      | budget:
          budget(input, %{
            dispatch_count: 3,
            dispatched_channels: [{"x", :http}, {"y", :http}, {"z", :http}]
          })
    }

    transition(
      exhausted,
      {:reservation, @route, 0, true},
      [:abandon_receipt, :exhaust_dispatch],
      %{terminal_reason: :dispatch_budget_exhausted}
    )

    transition(state({:activate, 100_000}), {:activated, :ok}, [:send])
    wssent = budget(input, %{dispatch_count: 1, dispatched_channels: [@ws_route]})

    transition(
      state({:activate, 100_000}, %{budget: wssent}),
      {:activated, {:stale, @ws_route}},
      [:abandon_receipt, :walk_on],
      %{budget: input.budget, retries: 1, terminal_reason: :breaker_receipt_stale}
    )
  end

  # request_pipeline.ex:1620-1710. Eligibility beats ordinary range handling,
  # capability refusal beats eligibility and exactly 25 ms is sufficient. At 549f3e034 a denied
  # or peerless claim records the failure at 1680-1710 and 1790-1797 through 1855-1867; a
  # capability refusal answers with its own error at 1637-1644, and an upstream range limit
  # exhausts on the range limit at 1650-1662.
  test "claim and fallback honor precedence and both budget boundaries" do
    input = state(:read_claim_mode, %{attempt: attempt(@rpc_error)})
    transition(input, {:claim_mode, :on}, [:assess_claim])
    transition(input, {:claim_mode, :off}, [:translate_range])
    assessed = %{input.attempt | claim_eligible: true}

    transition(
      %{input | awaiting: :assess_claim},
      {:claim_assessment, :eligible_claim},
      [:translate_range],
      %{attempt: assessed}
    )

    transition(%{input | awaiting: :assess_claim}, {:claim_assessment, :disabled}, [
      :translate_range
    ])

    eligible = %{input | awaiting: :translate_range, attempt: assessed}
    refusal = {:typed, :capability_violation, {:some, -32_602}, :none}

    transition(
      eligible,
      {:range, {:capability_refusal, refusal}},
      [{:fallback, :capability_refusal}],
      %{
        attempt: %{assessed | error: refusal}
      }
    )

    transition(eligible, {:range, :range_limit}, [{:read_clock, :claim}])

    at_limit = %{
      eligible
      | budget:
          budget(eligible, %{
            dispatch_count: 3,
            dispatched_channels: [@route, {"q", :http}, {"r", :http}]
          })
    }

    transition(
      at_limit,
      {:range, :not_range_limit},
      [{:claim_denied, :dispatch_budget_denied}],
      recorded(at_limit, @failed)
    )

    ordinary = %{input | awaiting: :translate_range}
    transition(ordinary, {:range, :range_limit}, [:check_upstream_limit])

    transition(
      ordinary,
      {:range, :not_range_limit},
      [{:follow, :terminal}],
      recorded(ordinary, @failed)
    )

    transition(
      %{ordinary | attempt: %{ordinary.attempt | fallback_eligible: true}},
      {:range, :not_range_limit},
      [{:fallback, :plain}]
    )

    transition(
      %{input | awaiting: :check_upstream_limit},
      {:upstream_limit, true},
      [{:fallback, :range_limit}],
      %{attempt: %{input.attempt | exhaustion: :log_range_limit}}
    )

    transition(
      %{input | awaiting: :check_upstream_limit},
      {:upstream_limit, false},
      [{:follow, :range_terminal}],
      recorded(input, @failed)
    )

    clock = %{eligible | awaiting: {:read_clock, :claim}}
    transition(clock, {:clock, :claim, 74_999}, [:find_peer])
    transition(clock, {:clock, :claim, 75_000}, [:find_peer])

    transition(
      clock,
      {:clock, :claim, 75_001},
      [{:claim_denied, :deadline_denied}],
      recorded(clock, @failed)
    )

    # 549f3e034:request_pipeline.ex:1690-1708 and execution_envelope.ex:118-121. A peer spends
    # the extra send, then the failure is recorded and counted as a retry; without a peer, or
    # with the extra send spent, the failure is the answer.
    finding = %{eligible | awaiting: :find_peer}

    transition(finding, {:peer, :none}, [{:claim_denied, :no_peer}], recorded(finding, @failed))

    spent = %{finding | budget: budget(finding, %{extra_send: :spent})}

    transition(
      spent,
      {:peer, :some},
      [{:claim_denied, :extra_send_spent}],
      recorded(spent, @failed)
    )

    transition(
      finding,
      {:peer, :some},
      [:claim_peer],
      recorded(finding, @failed, %{retries: 1, budget: budget(finding, %{extra_send: :spent})})
    )
  end

  # null_recovery.ex:87-107 and request_pipeline.ex:1573-1593, 1937-2016,
  # 2040-2063 and 2078-2096. Recovery reserves 25 ms for the original answer.
  test "recovery keeps the original and applies the extra-send and clock rules in order" do
    input = state(:assess_missing, %{attempt: attempt(@success, %{disposition: :ok})})
    # 549f3e034:request_pipeline.ex:2112-2127 records the served attempt.
    transition(input, {:missing, :ordinary}, [:serve_success], recorded(input, @served))

    # 549f3e034:request_context.ex:678-686. A channel whose instance the catalog no longer
    # holds is counted in the phase but marks no instance and transport.
    unmarked = %{input | attempt: %{input.attempt | route: :none}}

    transition(
      unmarked,
      {:missing, :ordinary},
      [:serve_success],
      recorded(unmarked, @served, Map.take(unmarked, [:attempted_instance_transports]))
    )

    transition(input, {:missing, {:declined, :no_alternate}}, [{:decline_missing, :no_alternate}])
    transition(input, {:missing, :recover}, [{:read_clock, :recovery}])
    max = %{dispatch_count: 3, dispatched_channels: [@route, {"q", :http}, {"r", :http}]}

    transition(%{input | budget: budget(input, max)}, {:missing, :recover}, [
      {:decline_missing, :dispatch_budget_denied}
    ])

    transition(
      %{input | budget: budget(input, Map.put(max, :extra_send, :spent))},
      {:missing, :recover},
      [{:decline_missing, :extra_send_spent}]
    )

    clock = %{input | awaiting: {:read_clock, :recovery}}
    reserved = budget(input, %{deadline_us: 75_000, extra_send: :spent})

    # 549f3e034:request_pipeline.ex:2006-2008 and 2046-2050 record the original as served
    # before the alternate is chosen.
    for now <- [49_999, 50_000] do
      transition(
        clock,
        {:clock, :recovery, now},
        [:recover],
        recorded(clock, @served, %{recovering: true, budget: reserved})
      )
    end

    transition(clock, {:clock, :recovery, 50_001}, [{:decline_missing, :deadline_denied}])

    declined = %{input | awaiting: {:decline_missing, :no_alternate}}

    transition(
      declined,
      {:missing_declined, :ok},
      [:finish_missing],
      recorded(declined, @served)
    )

    for {open, command} <- [
          caller_abandoned: {:missing_closed, :caller_abandoned},
          deadline_exhausted: {:missing_closed, :deadline_exhausted}
        ] do
      transition(declined, {:missing_declined, open}, [command])
    end

    recovering =
      state(:check_null, %{recovering: true, budget: reserved, attempt: attempt(@success)})

    # 549f3e034:request_pipeline.ex:1957-1969 records a null alternate as served, and a
    # replacing one through 2112-2127.
    transition(recovering, {:null_result, true}, [:alternate_null], recorded(recovering, @served))

    transition(
      recovering,
      {:null_result, false},
      [:alternate_replaced],
      recorded(recovering, @served)
    )

    transition(%{recovering | awaiting: :alternate_null}, {:original_held, true}, [
      :serve_original
    ])

    transition(%{recovering | awaiting: :alternate_null}, {:original_held, false}, [
      :abandon_original
    ])

    # 549f3e034:request_pipeline.ex:1582-1593 records the alternate's failure.
    failed = %{recovering | attempt: attempt(@rpc_error)}
    transition(%{failed | awaiting: :read_claim_mode}, {:claim_mode, :on}, [:assess_claim])

    transition(
      %{failed | awaiting: :read_claim_mode},
      {:claim_mode, :off},
      [{:alternate_failed, :unexplained}],
      recorded(failed, @failed)
    )

    transition(
      %{failed | awaiting: :assess_claim},
      {:claim_assessment, :eligible_claim},
      [{:alternate_failed, :explained}],
      recorded(failed, @failed)
    )

    transition(
      %{failed | awaiting: :assess_claim},
      {:claim_assessment, :disabled},
      [{:alternate_failed, :unexplained}],
      recorded(failed, @failed)
    )
  end

  # 549f3e034:request_pipeline.ex:1097-1143. Retirement precedes qualification, then
  # breaker reporting, optional probe, projection, evidence and sibling marking. A held error
  # retires unless the ending proves nothing was sent (1110-1112); certainty, timeout and
  # fallback eligibility are kept as reported.
  test "attempt qualification preserves the effect order and probe predicate" do
    connect = {:untyped, :connect_failure}
    closed = {:untyped, :closed}

    for {ending, certainty, timed_out, fallback, held, error, commands} <- [
          {@success, :dispatched, false, false, false, :opaque, [:qualify]},
          {@rpc_error, :dispatched, false, false, true, @server_error,
           [:retire_dispatched_error, :qualify]},
          {@predispatch, :not_dispatched, false, false, true, connect, [:qualify]},
          {@predispatch, :not_dispatched, false, false, false, connect, [:qualify]},
          {@transport_timeout, :indeterminate, true, true, true, {:untyped, :timeout},
           [:retire_dispatched_error, :qualify]},
          {@transport_closed, :indeterminate, false, true, true, closed,
           [:retire_dispatched_error, :qualify]},
          {@transport_closed, :indeterminate, false, false, true, closed,
           [:retire_dispatched_error, :qualify]},
          {@transport_closed, :indeterminate, false, false, false, closed, [:qualify]}
        ] do
      transition(
        state(:send),
        {:attempted, ending, certainty, timed_out, fallback, held, @identity, :none, error},
        commands,
        %{
          attempt:
            attempt(ending, %{
              certainty: certainty,
              timed_out: timed_out,
              fallback_eligible: fallback,
              route: :none,
              error: error
            })
        }
      )
    end

    start = state(:qualify, %{attempt: attempt(@success)})

    for {disposition, projection} <- [ok: :accepted, error: :policy_rejected, continue: :accepted] do
      transition(start, {:qualified, disposition}, [{:qualify_projection, projection}], %{
        attempt: %{start.attempt | disposition: disposition}
      })
    end

    rejection = {:typed, :head_policy, {:some, -32_000}, :none}

    transition(
      start,
      {:qualified, :retry, rejection},
      [{:qualify_projection, :policy_rejected}],
      %{attempt: %{start.attempt | disposition: :retry, rejection: rejection}}
    )

    for {ending, timed_out, effect, probes} <- [
          {@deadline, false, :failure, [:request_probe]},
          {@deadline, false, :none, []},
          {@transport_timeout, true, :failure, [:request_probe]},
          {@transport_timeout, false, :failure, []},
          {@rpc_error, false, :failure, []}
        ] do
      input =
        state({:qualify_projection, :accepted}, %{
          attempt: attempt(ending, %{timed_out: timed_out})
        })

      transition(
        input,
        {:projected, effect},
        [:report_breaker] ++ probes ++ [:project_attempt, :gather_evidence, :mark_siblings]
      )
    end

    transition(
      state(:mark_siblings),
      {:siblings_marked, [:vendor]},
      [:record_knowledge, :observe_shadow, :observe_learning, :read_commit_facts],
      %{refused_vendor_groups: [:vendor]}
    )
  end

  # 549f3e034:request_pipeline.ex:1173 enters the commit, which observes credential health on a
  # success at 1336-1338; census and the missing-block check follow at 1175 and 1461-1467. The
  # attempt the commit records is the request's own state, which no other process sees.
  test "a committed success enters the commit, then observes credential health" do
    transition(
      state(:read_commit_facts, %{attempt: attempt(@success)}),
      {:commit_facts, false, :answered},
      [:commit_attempt, :observe_credential_success, :census, :check_missing],
      %{request_dispatch_certainty: :dispatched}
    )
  end

  # request_pipeline.ex:1336-1437 and 1913-1927. A refusal retains dispatch
  # evidence, while a proven predispatch failure returns the reservation.
  test "commit preserves stronger certainty and the earliest refusal retry instant" do
    commands = [:commit_attempt, :census, :check_missing]

    input =
      state(:read_commit_facts, %{attempt: attempt(@rpc_error), terminal_reason: :circuit_open})

    transition(input, {:commit_facts, false, :other}, commands, %{
      terminal_reason: nil,
      request_dispatch_certainty: :dispatched,
      non_budget_attempts: 1
    })

    held = %{
      input
      | request_dispatch_certainty: :dispatched,
        attempt: attempt(@transport_timeout, %{certainty: :indeterminate})
    }

    transition(held, {:commit_facts, false, :other}, commands, %{
      terminal_reason: nil,
      non_budget_attempts: 1
    })

    transition(
      %{held | request_dispatch_certainty: :not_dispatched},
      {:commit_facts, false, :other},
      commands,
      %{terminal_reason: nil, request_dispatch_certainty: :indeterminate, non_budget_attempts: 1}
    )

    transition(
      %{input | request_dispatch_certainty: :indeterminate},
      {:commit_facts, false, :other},
      commands,
      %{terminal_reason: nil, request_dispatch_certainty: :dispatched, non_budget_attempts: 1}
    )

    refusal = %{
      provider_id: "p",
      transport: :http,
      reason: :upstream_request_budget_exhausted,
      retry_after_ms: 7
    }

    for {old, expected} <- [{nil, 17}, {16, 16}, {18, 17}] do
      transition(
        %{input | budget_retry_at_ms: old},
        {:commit_facts, false, {:refused, 7, 10}},
        commands,
        %{
          terminal_reason: nil,
          request_dispatch_certainty: :dispatched,
          budget_retry_at_ms: expected,
          budget_refusals: [refusal]
        }
      )
    end

    sent = budget(input, %{dispatch_count: 1, dispatched_channels: [@route]})

    released = %{
      input
      | budget: sent,
        attempt: attempt(@predispatch, %{certainty: :not_dispatched})
    }

    transition(released, {:commit_facts, true, :other}, commands, %{
      terminal_reason: nil,
      budget: input.budget,
      non_budget_attempts: 1,
      attempt: %{released.attempt | budget_effect: :release}
    })

    historical = %{input | budget: sent, attempt: attempt(@rpc_error)}
    pruned = %{historical.attempt | refusal: :other}
    transition(historical, {:commit_facts, true, :other}, [:check_pruned], %{attempt: pruned})
    checked = %{historical | awaiting: :check_pruned, attempt: pruned}

    transition(checked, {:pruned, true}, commands, %{
      budget: %{sent | dispatch_limit: 4},
      terminal_reason: nil,
      request_dispatch_certainty: :dispatched,
      non_budget_attempts: 1,
      attempt: %{pruned | budget_effect: :exclude}
    })

    transition(checked, {:pruned, false}, commands, %{
      terminal_reason: nil,
      request_dispatch_certainty: :dispatched,
      non_budget_attempts: 1
    })
  end

  # request_pipeline.ex:1351-1404 and 213-217 of execution_envelope.ex.
  # Use actual upstream rejections. Ruling 2 remains proposed and this group
  # avoids the local envelope limit whose treatment differs from base.
  test "raw send rejection distinguishes method refusal, quota, and possible broadcast" do
    rpc =
      {:response, :application_error, {:some, -32_601}, {:some, :method_not_found},
       :raw_transaction_broadcast, 2_000}

    quota =
      {:response, :application_error, {:some, -32_005}, {:some, :quota},
       :raw_transaction_broadcast, 2_000}

    input = state(:read_commit_facts, %{transaction: :raw, attempt: attempt(rpc)})

    sent =
      budget(input, %{
        execution_safety: :raw_transaction_broadcast,
        dispatch_count: 1,
        dispatched_channels: [@route]
      })

    excluded = %{sent | dispatch_limit: 4}
    commands = [:commit_attempt, :census, :check_missing]

    transition(%{input | budget: sent}, {:commit_facts, false, :other}, commands, %{
      budget: excluded,
      attempt: %{input.attempt | budget_effect: :exclude},
      request_dispatch_certainty: :dispatched,
      non_budget_attempts: 1
    })

    quota_attempt = attempt(quota, %{budget_effect: :exclude, refusal: :other})

    transition(
      %{input | budget: sent, attempt: attempt(quota)},
      {:commit_facts, false, :other},
      [:read_rejection],
      %{attempt: quota_attempt}
    )

    transition(
      %{input | budget: sent, awaiting: :read_rejection, attempt: quota_attempt},
      {:rejection, {:some, :quota}},
      commands,
      %{budget: excluded, request_dispatch_certainty: :dispatched, non_budget_attempts: 1}
    )

    ambiguous = attempt({:invalid_response, :raw_transaction_broadcast, 100}, %{refusal: :other})

    for rejection <- [{:some, :other}, :none] do
      transition(
        %{input | budget: sent, awaiting: :read_rejection, attempt: ambiguous},
        {:rejection, rejection},
        commands,
        %{
          possible_broadcasts: [@identity],
          request_dispatch_certainty: :dispatched,
          non_budget_attempts: 1
        }
      )
    end
  end

  # 549f3e034:request_pipeline.ex:1473-1618, 1949-1981 and approved ruling 1.
  test "the settled attempt chooses a caller check, a retry, or the terminal decision" do
    input = state(:check_missing, %{attempt: attempt(@success, %{disposition: :ok})})

    transition(input, {:settled, true, false}, [:check_caller], %{
      attempt: %{input.attempt | held: true}
    })

    transition(input, {:settled, false, false}, [:assess_missing])
    transition(%{input | awaiting: :check_caller}, {:caller, true}, [:assess_missing])

    # 549f3e034:request_pipeline.ex:1529-1544 records a rejected or abandoned success as
    # served, and 1555-1562 records a policy retry's rejection and counts the retry.
    transition(
      %{input | awaiting: :check_caller},
      {:caller, false},
      [{:follow, {:serve, :caller_abandoned}}],
      recorded(input, @served)
    )

    transition(%{input | recovering: true, awaiting: :check_caller}, {:caller, true}, [
      :check_null
    ])

    transition(
      %{input | attempt: %{input.attempt | disposition: :error}},
      {:settled, false, false},
      [{:follow, :success_rejected}],
      recorded(input, @served)
    )

    retry = %{
      input.attempt
      | disposition: :retry,
        rejection: {:typed, :head_policy, {:some, -32_000}, :none}
    }

    rejected = %{@failed | category: :head_policy, exhaustion_category: :head_policy}

    transition(
      %{input | attempt: retry},
      {:settled, false, false},
      [{:follow, :policy_retry}],
      recorded(input, rejected, %{retries: 1})
    )

    transition(
      %{input | recovering: true, attempt: retry},
      {:settled, false, false},
      [{:follow, :policy_retry}],
      recorded(input, rejected, %{retries: 1})
    )

    transition(
      %{input | attempt: retry},
      {:settled, true, true},
      [{:follow, :peer_policy_rejected}],
      recorded(input, rejected, %{retries: 1, attempt: %{retry | held: true, claim_peer: true}})
    )

    ordinary = %{input | attempt: attempt(@rpc_error)}

    # 549f3e034:request_pipeline.ex:1790-1797 records the failure every terminal answers with.
    # A claim peer's answer is always held, 1534-1536.
    transition(
      ordinary,
      {:settled, true, true},
      [{:follow, :peer_inconclusive}],
      recorded(ordinary, @failed, %{attempt: %{ordinary.attempt | held: true, claim_peer: true}})
    )

    # A later failure records its own channel, not the first attempt's.
    later = %{
      ordinary
      | attempted_channels: [%{@failed | channel: %{@identity | provider_id: "q"}}]
    }

    transition(
      later,
      {:settled, true, true},
      [{:follow, :peer_inconclusive}],
      recorded(later, @failed, %{attempt: %{later.attempt | held: true, claim_peer: true}})
    )

    transition(%{ordinary | recovering: true}, {:settled, false, false}, [:read_claim_mode])
    # Synthetic overlap. Base 1573-1606 checks recovery before claim peer.
    transition(%{ordinary | recovering: true}, {:settled, true, true}, [:read_claim_mode], %{
      attempt: %{ordinary.attempt | held: true, claim_peer: true}
    })

    transition(ordinary, {:settled, false, false}, [:order_rest])
    transition(%{ordinary | awaiting: :order_rest}, :rest_ordered, [:read_claim_mode])

    unavailable =
      {:response, :application_error, {:some, -32_601}, {:some, :method_not_found}, :unknown,
       2_000}

    default = %{
      ordinary
      | budget:
          budget(ordinary, %{
            classified_by: :default,
            execution_safety: :unknown,
            dispatch_limit: 1
          }),
        attempt: attempt(unavailable)
    }

    transition(
      default,
      {:settled, false, false},
      [{:follow, :method_unavailable}],
      recorded(default, @failed)
    )

    # Synthetic overlap. The fact guard at base 1505-1516 takes precedence.
    transition(
      %{default | attempt: %{default.attempt | disposition: :error}},
      {:settled, false, false},
      [{:follow, :method_unavailable}],
      recorded(default, @failed)
    )

    signed = %{
      ordinary
      | budget:
          budget(ordinary, %{
            execution_safety: :unknown,
            classified_by: :signed_bytes,
            dispatch_limit: 1
          })
    }

    transition(signed, {:settled, false, false}, [:order_rest])

    for ending <- [
          {:invalid_response, :unknown, 80},
          {:response, :application_error, {:some, -32_000}, {:some, :ambiguous}, :unknown, 100},
          {:deadline, :dispatched, :unknown, 100},
          {:transport_failure, :dispatched, :unknown, {:some, 100}}
        ] do
      input = %{
        ordinary
        | budget:
            budget(ordinary, %{
              execution_safety: :unknown,
              classified_by: :signed_bytes,
              dispatch_limit: 1
            }),
          attempt: attempt(ending)
      }

      transition(
        input,
        {:settled, false, false},
        [{:follow, :indeterminate_send}],
        recorded(input, @failed)
      )
    end

    for {ending, timed_out, next} <- [
          {@deadline, true, {:follow, :indeterminate_send}},
          {@transport_timeout, true, {:follow, :indeterminate_send}},
          {@transport_timeout, false, :order_rest},
          {{:deadline, :not_dispatched, :replay_safe, 2_000}, true, :order_rest},
          {{:transport_failure, :not_dispatched, :replay_safe, :none}, true, :order_rest}
        ] do
      input = %{ordinary | transaction: :sync, attempt: attempt(ending, %{timed_out: timed_out})}
      transition(input, {:settled, false, false}, [next], settled_record(input, next))
    end
  end

  defp settled_record(input, {:follow, _verdict}), do: recorded(input, @failed)
  defp settled_record(_input, _next), do: %{}

  # 549f3e034:request_pipeline.ex:1724-1779. Dispatch exhaustion precedes the special
  # predispatch case, while a mixed method-not-found error walks on. A silent upstream cut off
  # at the attempt deadline exhausts dispatch like any other recorded failure; the shell then
  # answers with its timeout error at 1758-1761.
  test "fallback exhaustion preserves whether the failure was recorded" do
    input = state({:fallback, :plain}, %{attempt: attempt(@rpc_error)})
    transition(input, :fallback_none, [:check_mixed_not_found])

    transition(%{input | attempt: attempt(@predispatch)}, :fallback_none, [
      {:fallback_ended, :unrecorded, :walk_on}
    ])

    full = %{
      input
      | budget:
          budget(input, %{
            dispatch_count: 3,
            dispatched_channels: [@route, {"q", :http}, {"r", :http}]
          })
    }

    transition(
      full,
      :fallback_none,
      [{:fallback_ended, :recorded, :exhaust_dispatch}],
      recorded(full, @failed, %{terminal_reason: :dispatch_budget_exhausted})
    )

    # Synthetic overlap to pin the explicit precedence of the base cond at 1755-1762.
    # A real predispatch commit normally releases its slot before this decision.
    transition(
      %{full | attempt: attempt(@predispatch)},
      :fallback_none,
      [{:fallback_ended, :recorded, :exhaust_dispatch}],
      %{terminal_reason: :dispatch_budget_exhausted}
    )

    transition(
      %{full | attempt: attempt(@deadline)},
      :fallback_none,
      [{:fallback_ended, :recorded, :exhaust_dispatch}],
      recorded(full, @failed, %{terminal_reason: :dispatch_budget_exhausted})
    )

    transition(
      %{input | awaiting: :check_mixed_not_found},
      {:mixed_not_found, true},
      [{:fallback_ended, :recorded, :walk_on}],
      recorded(input, @failed)
    )

    transition(
      %{input | awaiting: :check_mixed_not_found},
      {:mixed_not_found, false},
      [{:fallback_ended, :unrecorded, :terminal}],
      recorded(input, @failed, %{terminal_reason: :providers_exhausted})
    )

    # 549f3e034:request_pipeline.ex:1722-1732 records a fallback's failure once the next
    # candidate is taken, counts a retry and tracks its category, which 2837-2839 reads from a
    # typed error or the open circuit and otherwise takes as unknown. An upstream range limit
    # exhausts on the range limit; a log read claiming its block span or result volume does too,
    # at request_context.ex:766-774.
    for {attempt, entry, category} <- [
          {attempt(@rpc_error), @failed, :server_error},
          {attempt(@rpc_error, %{exhaustion: :log_range_limit}),
           %{@failed | exhaustion_category: :log_range_limit}, :server_error},
          {attempt(@rpc_error, %{error: {:untyped, :circuit_open}}),
           %{@failed | category: :circuit_open, code: nil, exhaustion_category: :circuit_open},
           :circuit_open},
          {attempt(@rpc_error, %{error: {:untyped, :timeout}}),
           %{@failed | category: :timeout, code: nil, exhaustion_category: :timeout}, :unknown},
          {attempt(@rpc_error, %{error: :opaque}),
           %{@failed | category: :unknown, code: nil, exhaustion_category: :unknown}, :unknown},
          {attempt(@rpc_error, %{error: {:typed, nil, :none, :none}}),
           %{@failed | category: :unknown, code: nil, exhaustion_category: :unknown}, :unknown},
          {attempt(@rpc_error, %{error: {:typed, nil, {:some, -32_000}, :none}}),
           %{@failed | category: nil, exhaustion_category: nil}, :unknown},
          {attempt(@predispatch, %{route: :none, error: {:untyped, :connect_failure}}), nil,
           :unknown}
        ] do
      walked = %{input | attempt: attempt, repeated_error_categories: %{unknown: 1}}

      counted = %{
        retries: 1,
        repeated_error_categories: Map.update(%{unknown: 1}, category, 1, &(&1 + 1))
      }

      changes =
        case entry do
          nil -> counted
          entry -> recorded(walked, entry, counted)
        end

      transition(walked, {:next, :ok}, [:pop], changes)
    end

    claim = {:typed, :invalid_params, {:some, -32_602}, {:some, :block_span}}
    claimed = %{@failed | category: :invalid_params, code: -32_602}

    for {log_read, error, exhaustion} <- [
          {true, claim, :log_range_limit},
          {true, put_elem(claim, 3, {:some, :result_volume}), :log_range_limit},
          {true, put_elem(claim, 3, {:some, :method}), :invalid_params},
          {false, claim, :invalid_params}
        ] do
      walked = %{input | log_read: log_read, attempt: attempt(@rpc_error, %{error: error})}

      transition(
        walked,
        {:next, :ok},
        [:pop],
        recorded(walked, %{claimed | exhaustion_category: exhaustion}, %{
          retries: 1,
          repeated_error_categories: %{invalid_params: 1}
        })
      )
    end

    transition(
      state(:start),
      {:method, :allowed, "eth_getLogs"},
      [:initialize_head],
      %{log_read: true}
    )
  end

  # The walk after each of these effects is the caller check at request_pipeline.ex:560-571.
  # Returning the held original repeats the caller check at 2078-2096.
  test "continuation commands accept their corresponding observation" do
    for command <- [
          :start_upstream,
          :demote,
          :pass_over,
          :walk_on,
          :retry_passed_over,
          :claim_peer,
          {:follow, :policy_retry},
          {:fallback_ended, :recorded, :walk_on}
        ] do
      transition(state(command), {:next, :ok}, [:pop])
    end

    # 549f3e034:request_pipeline.ex:2013-2019 counts the alternate as a retry.
    transition(state(:recover), {:next, :ok}, [:pop], %{retries: 1})

    for command <- [
          :recover,
          {:return_original, :alternate_failed},
          {:return_original, :alternate_unavailable},
          {:alternate_failed, :explained},
          :alternate_null
        ] do
      transition(state(command, %{recovering: true}), {:original_held, true}, [:serve_original])
    end
  end
end
