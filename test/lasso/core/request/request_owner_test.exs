defmodule Lasso.Core.Request.RequestOwnerTest do
  use ExUnit.Case, async: false

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.Core.Transport.AttemptProtocol
  alias Lasso.RPC.AttemptIdentity
  alias Lasso.RPC.AttemptTerminal

  setup context do
    if context[:manual_clock] do
      tick = :atomics.new(1, signed: true)
      :atomics.put(tick, 1, 0)
      clock = {tick, self()}
      Process.put(:request_test_clock, clock)

      :ok = :meck.new(System, [:passthrough, :no_link])

      on_exit(fn ->
        :meck.unload(System)
      end)

      :meck.expect(System, :monotonic_time, fn unit ->
        case request_test_clock() do
          {tick, _parent} -> :erlang.convert_time_unit(:atomics.get(tick, 1), :microsecond, unit)
          nil -> :meck.passthrough([unit])
        end
      end)

      :erlang.trace_pattern({:erlang, :send_after, 4}, true, [])
      on_exit(fn -> :erlang.trace_pattern({:erlang, :send_after, 4}, false, []) end)

      {:ok, manual_clock: clock}
    else
      :ok
    end
  end

  defp request_test_clock do
    Process.get(:request_test_clock) ||
      Enum.find_value(Process.get(:"$ancestors", []), fn
        pid when is_pid(pid) ->
          case Process.info(pid, :dictionary) do
            {:dictionary, dictionary} -> Keyword.get(dictionary, :request_test_clock)
            nil -> nil
          end

        _ ->
          nil
      end)
  end

  defp identity(execution_safety \\ :replay_safe) do
    AttemptIdentity.new(
      request_id: "request",
      attempt_id: "attempt",
      profile: "public",
      chain_id: 1,
      upstream_instance_id: "instance",
      transport: :http,
      route_generation: 1,
      circuit_scope: :broad,
      circuit_epoch: 1,
      execution_safety: execution_safety,
      routing_intent: "default",
      workload_key: "eth_blockNumber",
      request_budget_ms: 100,
      candidate_admission_count: 1,
      dispatch_count: 1
    )
  end

  defp deadline_after(ms),
    do: System.monotonic_time(:microsecond) + ms * 1_000

  defp with_caller_guard(caller_pid, fun) do
    caller_guard =
      self()
      |> ExecutionScope.monitored(caller_pid)
      |> ExecutionScope.open()

    try do
      fun.(caller_guard)
    after
      ExecutionScope.close(caller_guard)
    end
  end

  defp success_terminal(context, io_duration_us \\ 1) do
    AttemptProtocol.terminal(context, :response, %{
      response_kind: :success,
      io_duration_us: io_duration_us
    })
  end

  defp await_down(pid) do
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000
  end

  defp wait_past(deadline_us) do
    if System.monotonic_time(:microsecond) <= deadline_us do
      receive do
      after
        1 -> wait_past(deadline_us)
      end
    end
  end

  defp await_mailbox(pid, predicate, timeout_ms \\ 1_000) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    do_await_mailbox(pid, predicate, deadline_ms)
  end

  defp do_await_mailbox(pid, predicate, deadline_ms) do
    messages =
      case Process.info(pid, :messages) do
        {:messages, messages} -> messages
        nil -> flunk("process exited before the expected mailbox state")
      end

    if predicate.(messages) do
      messages
    else
      if System.monotonic_time(:millisecond) >= deadline_ms do
        flunk("expected mailbox state did not arrive")
      else
        receive do
        after
          1 -> do_await_mailbox(pid, predicate, deadline_ms)
        end
      end
    end
  end

  test "the current process owns one linked and monitored transport task" do
    owner = self()

    outcome =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        task = self()

        send(
          owner,
          {:topology, task, Process.info(task, :links), Process.info(task, :monitored_by)}
        )

        success_terminal(AttemptProtocol.context())
        {:ok, :response}
      end)

    assert_receive {:topology, task, {:links, links}, {:monitored_by, monitored_by}}
    assert self() in links
    assert self() in monitored_by
    refute task == self()

    assert outcome.result == {:ok, :response}
    assert outcome.committed?
    assert %AttemptTerminal.Response{} = outcome.fact
    assert outcome.projection.recommended_action == :return_response
  end

  test "a supplied caller guard is observed without creating a second monitor" do
    owner = self()
    caller = spawn(fn -> Process.sleep(:infinity) end)

    outcome =
      with_caller_guard(caller, fn caller_guard ->
        RequestOwner.execute(
          identity(),
          deadline_after(100),
          fn ->
            {:monitors, monitors} = Process.info(owner, :monitors)

            send(
              owner,
              {:caller_monitor_count, Enum.count(monitors, &(&1 == {:process, caller}))}
            )

            success_terminal(AttemptProtocol.context())
            {:ok, :response}
          end,
          caller_guard: caller_guard
        )
      end)

    assert_receive {:caller_monitor_count, 1}
    assert outcome.result == {:ok, :response}
    Process.exit(caller, :kill)
  end

  test "the task result and terminal fact settle as one completion" do
    outcome =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        success_terminal(AttemptProtocol.context(), 7)
        {:ok, :deferred}
      end)

    assert outcome.result == {:ok, :deferred}
    assert %AttemptTerminal.Response{io_duration_us: 7} = outcome.fact
  end

  test "authoritative response facts are unchanged by redundant gate proof" do
    without_gate =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        success_terminal(AttemptProtocol.context(), 7)
        {:ok, :response}
      end)

    with_gate =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        context = AttemptProtocol.context()
        assert :ok = AttemptProtocol.send_started(context)
        assert :ok = AttemptProtocol.send_confirmed(context)
        success_terminal(context, 7)
        {:ok, :response}
      end)

    assert with_gate.fact == without_gate.fact
    assert with_gate.projection == without_gate.projection
  end

  test "compatibility dispatch confirmation is idempotent for owner contexts" do
    outcome =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        context = AttemptProtocol.context()
        assert :ok = AttemptProtocol.send_confirmed(context)
        assert :ok = AttemptProtocol.send_confirmed(context)
        success_terminal(context, 7)
        {:ok, :response}
      end)

    assert outcome.result == {:ok, :response}
    assert %AttemptTerminal.Response{io_duration_us: 7} = outcome.fact
    assert outcome.projection.recommended_action == :return_response
  end

  test "missing, conflicting, mismatched, and malformed terminals fail conservatively" do
    cases = [
      {:missing,
       fn ->
         {:ok, :missing}
       end},
      {:conflicting,
       fn ->
         context = AttemptProtocol.context()
         success_terminal(context)

         AttemptProtocol.terminal(context, :transport_failure, %{
           reason: :closed,
           certainty: :dispatched,
           io_duration_us: 2
         })

         {:ok, :conflicting}
       end},
      {:mismatched,
       fn ->
         success_terminal(AttemptProtocol.context())
         {:error, :contradictory_return}
       end},
      {:predispatch_mismatched,
       fn ->
         AttemptProtocol.predispatch_failure(AttemptProtocol.context(), :not_connected)
         {:ok, :contradictory_return}
       end},
      {:failure_mismatched,
       fn ->
         AttemptProtocol.terminal(AttemptProtocol.context(), :transport_failure, %{
           reason: :closed,
           certainty: :indeterminate
         })

         {:ok, :contradictory_return}
       end},
      {:malformed,
       fn ->
         AttemptProtocol.terminal(AttemptProtocol.context(), :response, %{
           response_kind: :application_error,
           io_duration_us: 1
         })

         {:error, :upstream_error}
       end}
    ]

    for {_name, fun} <- cases do
      started_us = System.monotonic_time(:microsecond)
      outcome = RequestOwner.execute(identity(), deadline_after(1_000), fun)

      assert %AttemptTerminal.TransportFailure{
               reason: :unknown,
               dispatch_certainty: certainty
             } = outcome.fact

      assert certainty in [:indeterminate, :dispatched]
      assert match?({:error, {:attempt_protocol, _bounded_reason}}, outcome.result)
      assert System.monotonic_time(:microsecond) - started_us < 250_000
      assert outcome.committed?
    end
  end

  test "missing terminal proof is unsafe for unknown work" do
    outcome =
      RequestOwner.execute(identity(:unknown), deadline_after(100), fn ->
        {:ok, :missing}
      end)

    assert %AttemptTerminal.TransportFailure{dispatch_certainty: :indeterminate} = outcome.fact
    refute outcome.projection.fallback_eligible
    assert outcome.projection.recommended_action == :finish_unsafe_indeterminate
  end

  test "a response candidate cannot survive task death" do
    outcome =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        success_terminal(AttemptProtocol.context())
        exit({:secret, String.duplicate("credential", 10_000)})
      end)

    assert outcome.result == {:error, {:transport_task_exit, :transport_crashed}}

    assert %AttemptTerminal.TransportFailure{
             reason: :unknown,
             dispatch_certainty: :dispatched
           } = outcome.fact

    refute inspect(outcome) =~ "credential"
  end

  test "authoritative pre-send proof releases tentative send ambiguity" do
    outcome =
      RequestOwner.execute(identity(), deadline_after(100), fn ->
        context = AttemptProtocol.context()
        assert :ok = AttemptProtocol.send_started(context)
        assert :ok = AttemptProtocol.predispatch_failure(context, :not_connected)
        {:error, :not_connected}
      end)

    assert outcome.result == {:error, :not_connected}

    assert %AttemptTerminal.PredispatchFailure{
             reason: :not_connected,
             elapsed_us: 0
           } = outcome.fact

    assert outcome.projection.recommended_action == :try_next_candidate
  end

  test "predispatch proof cannot erase a confirmed send" do
    outcome =
      RequestOwner.execute(identity(:unknown), deadline_after(100), fn ->
        context = AttemptProtocol.context()
        assert :ok = AttemptProtocol.send_started(context)
        assert :ok = AttemptProtocol.send_confirmed(context)
        assert :ok = AttemptProtocol.predispatch_failure(context, :not_connected)
        {:error, :not_connected}
      end)

    assert %AttemptTerminal.TransportFailure{dispatch_certainty: :dispatched} = outcome.fact
    assert outcome.projection.breaker_effect == :failure
    refute outcome.projection.fallback_eligible
  end

  @tag :manual_clock
  test "positive proof after a predispatch candidate prevents unsafe fallback" do
    outcome =
      RequestOwner.execute(identity(:unknown), deadline_after(100), fn ->
        context = AttemptProtocol.context()
        transport_task = self()

        confirmer =
          spawn(fn ->
            receive do
              :confirm ->
                AttemptProtocol.send_confirmed(context)
                send(transport_task, :confirmed)
            end
          end)

        assert :ok = AttemptProtocol.predispatch_failure(context, :not_connected)
        send(confirmer, :confirm)
        assert_receive :confirmed
        {:error, :not_connected}
      end)

    assert %AttemptTerminal.TransportFailure{dispatch_certainty: :dispatched} = outcome.fact
    refute outcome.projection.fallback_eligible
    refute match?(%AttemptTerminal.PredispatchFailure{}, outcome.fact)
  end

  test "D and D+1 terminal stamps are expired" do
    for offset <- [0, 1] do
      deadline_us = deadline_after(100)

      outcome =
        RequestOwner.execute(identity(), deadline_us, fn ->
          assert :ok = AttemptProtocol.send_started(AttemptProtocol.context())
          assert :ok = AttemptProtocol.send_confirmed(AttemptProtocol.context())

          AttemptProtocol.terminal_at(
            AttemptProtocol.context(),
            :response,
            %{response_kind: :success, io_duration_us: 1},
            deadline_us + offset
          )

          {:ok, offset}
        end)

      assert %AttemptTerminal.Deadline{dispatch_certainty: :dispatched} = outcome.fact
      assert outcome.result == {:error, :deadline_expired}
    end
  end

  test "a response at D is ineligible but still proves dispatch" do
    deadline_us = deadline_after(100)

    outcome =
      RequestOwner.execute(identity(:unknown), deadline_us, fn ->
        AttemptProtocol.terminal_at(
          AttemptProtocol.context(),
          :response,
          %{response_kind: :success, io_duration_us: 1},
          deadline_us
        )

        {:ok, :too_late}
      end)

    assert outcome.result == {:error, :deadline_expired}
    assert %AttemptTerminal.Deadline{dispatch_certainty: :dispatched} = outcome.fact
    refute outcome.projection.fallback_eligible
  end

  test "a negative proof after D cannot erase D-1 ambiguity" do
    test_pid = self()

    owner =
      spawn(fn ->
        deadline_us = deadline_after(1_000)

        outcome =
          RequestOwner.execute(identity(:unknown), deadline_us, fn ->
            context = AttemptProtocol.context()
            assert :ok = AttemptProtocol.send_started_at(context, deadline_us - 1)
            send(test_pid, {:negative_transport_ready, self(), deadline_us})
            assert_receive :report_late_negative, 2_000

            assert :ok =
                     AttemptProtocol.observe_at(
                       context,
                       :predispatch_failure,
                       deadline_us + 1,
                       %{reason: :not_connected, elapsed_us: 0}
                     )

            {:error, :not_connected}
          end)

        send(test_pid, {:negative_owner_outcome, outcome})
      end)

    on_exit(fn -> if Process.alive?(owner), do: Process.exit(owner, :kill) end)

    assert_receive {:negative_transport_ready, task, deadline_us}, 1_500
    assert :erlang.suspend_process(owner)
    wait_past(deadline_us)

    await_mailbox(owner, fn messages ->
      Enum.any?(messages, &match?({:request_owner_cutoff, _, _}, &1))
    end)

    send(task, :report_late_negative)
    late_proof_us = deadline_us + 1

    await_mailbox(owner, fn messages ->
      Enum.any?(messages, fn
        {_ref,
         %RequestOwner.AttemptCompletion{
           terminal_candidate: {:ok, %{kind: :predispatch_failure, event_us: ^late_proof_us}}
         }} ->
          true

        _ ->
          false
      end)
    end)

    assert :erlang.resume_process(owner)

    assert_receive {:negative_owner_outcome, outcome}, 1_000
    assert outcome.result == {:error, :deadline_expired}
    assert %AttemptTerminal.Deadline{dispatch_certainty: :indeterminate} = outcome.fact
    refute outcome.projection.fallback_eligible
  end

  @tag :manual_clock
  test "runtime error categories map to the four canonical application classes" do
    cases = [
      {:invalid_params, :deterministic, :return_response, :none},
      {:rate_limit, :quota, :try_next_candidate, :none},
      {:method_not_found, :capability, :try_next_candidate, :none},
      {:server_error, :provider_failure, :try_next_candidate, :failure}
    ]

    for {runtime_category, canonical_category, action, breaker_effect} <- cases do
      outcome =
        RequestOwner.execute(identity(), deadline_after(100), fn ->
          AttemptProtocol.terminal(AttemptProtocol.context(), :response, %{
            response_kind: :error,
            error_code: -32_000,
            error_category: runtime_category,
            io_duration_us: 1
          })

          {:error, :application_error}
        end)

      assert %AttemptTerminal.Response{
               kind: :application_error,
               error_category: ^canonical_category
             } = outcome.fact

      assert outcome.projection.recommended_action == action
      assert outcome.projection.breaker_effect == breaker_effect
    end
  end

  test "a completion already queued before the cutoff marker remains eligible" do
    for _iteration <- 1..20 do
      test_pid = self()
      deadline_us = deadline_after(50)

      owner =
        spawn(fn ->
          outcome =
            RequestOwner.execute(identity(), deadline_us, fn ->
              send(test_pid, {:transport_ready, self()})
              assert_receive :complete
              success_terminal(AttemptProtocol.context())
              {:ok, :timely}
            end)

          send(test_pid, {:owner_outcome, outcome})
        end)

      assert_receive {:transport_ready, task}, 1_000
      assert :erlang.suspend_process(owner)
      send(task, :complete)

      await_mailbox(owner, fn messages ->
        Enum.any?(messages, &match?({_task_ref, %RequestOwner.AttemptCompletion{}}, &1))
      end)

      wait_past(deadline_us)

      await_mailbox(owner, fn messages ->
        Enum.any?(messages, &match?({:request_owner_cutoff, _, _}, &1))
      end)

      assert :erlang.resume_process(owner)

      assert_receive {:owner_outcome, outcome}, 1_000
      assert outcome.result == {:ok, :timely}
      assert %AttemptTerminal.Response{} = outcome.fact
    end
  end

  @tag :manual_clock
  test "a D-1 stamp delivered after the prearmed cutoff marker is late", %{manual_clock: clock} do
    test_pid = self()

    owner =
      spawn(fn ->
        Process.put(:request_test_clock, clock)
        :erlang.trace(self(), true, [:call, {:tracer, test_pid}])
        deadline_us = deadline_after(100)

        outcome =
          RequestOwner.execute(identity(), deadline_us, fn ->
            send(test_pid, {:transport_waiting, self(), deadline_us})
            assert_receive :complete_after_cutoff, 1_000

            AttemptProtocol.terminal_at(
              AttemptProtocol.context(),
              :response,
              %{response_kind: :success, io_duration_us: 1},
              deadline_us - 1
            )

            {:ok, :too_late}
          end)

        send(test_pid, {:owner_outcome, outcome})
      end)

    assert_receive {:transport_waiting, task, deadline_us}, 1_000
    assert :erlang.suspend_process(owner)

    assert_receive {:trace, ^owner, :call,
                    {:erlang, :send_after, [_delay, ^owner, marker, _opts]}},
                   1_000

    :atomics.put(elem(clock, 0), 1, deadline_us)
    send(owner, marker)

    await_mailbox(owner, fn messages ->
      Enum.any?(messages, &match?({:request_owner_cutoff, _, _}, &1))
    end)

    send(task, :complete_after_cutoff)
    await_down(task)

    assert :erlang.resume_process(owner)

    assert_receive {:owner_outcome, outcome}, 1_000
    assert outcome.result == {:error, :deadline_expired}
    assert %AttemptTerminal.Deadline{} = outcome.fact
  end

  # The cutoff closes the attempt without draining the mailbox, so a completion
  # stamped before D but queued behind the marker loses to the deadline.
  @tag :manual_clock
  test "a completion stamped before D but queued behind the cutoff marker is expired",
       %{manual_clock: clock} do
    test_pid = self()

    owner =
      spawn(fn ->
        Process.put(:request_test_clock, clock)
        :erlang.trace(self(), true, [:call, {:tracer, test_pid}])
        deadline_us = deadline_after(100)

        outcome =
          RequestOwner.execute(identity(), deadline_us, fn ->
            send(test_pid, {:transport_waiting, self(), deadline_us})
            assert_receive :complete, 1_000
            success_terminal(AttemptProtocol.context())
            {:ok, :timely}
          end)

        send(test_pid, {:owner_outcome, outcome})
      end)

    assert_receive {:transport_waiting, task, deadline_us}, 1_000
    assert :erlang.suspend_process(owner)

    assert_receive {:trace, ^owner, :call,
                    {:erlang, :send_after, [_delay, ^owner, marker, _opts]}},
                   1_000

    send(owner, marker)
    send(task, :complete)

    await_mailbox(owner, fn messages ->
      Enum.any?(
        messages,
        &match?(
          {_task_ref, %RequestOwner.AttemptCompletion{completed_at_us: stamp}}
          when stamp < deadline_us,
          &1
        )
      )
    end)

    :atomics.put(elem(clock, 0), 1, deadline_us)
    assert :erlang.resume_process(owner)

    assert_receive {:owner_outcome, outcome}, 1_000
    assert outcome.result == {:error, :deadline_expired}
    assert %AttemptTerminal.Deadline{} = outcome.fact
  end

  test "a caller already down prevents transport task creation" do
    test_pid = self()
    caller = spawn(fn -> :ok end)
    await_down(caller)

    outcome =
      with_caller_guard(caller, fn caller_guard ->
        RequestOwner.execute(
          identity(),
          deadline_after(100),
          fn ->
            send(test_pid, :transport_should_not_run)
            {:ok, :impossible}
          end,
          caller_guard: caller_guard
        )
      end)

    refute_receive :transport_should_not_run
    assert outcome.result == {:error, :caller_abandoned}

    assert %AttemptTerminal.Cancelled{
             dispatch_certainty: :not_dispatched,
             censoring_boundary_us: 0
           } = outcome.fact
  end

  test "caller death uses the strongest dispatch certainty and a truthful censor" do
    phases = [
      {fn _context -> :ok end, :not_dispatched, 0},
      {fn context -> assert :ok = AttemptProtocol.send_started(context) end, :indeterminate,
       :positive},
      {fn context ->
         assert :ok = AttemptProtocol.send_started(context)
         assert :ok = AttemptProtocol.send_confirmed(context)
       end, :dispatched, :positive}
    ]

    for {prepare, certainty, expected_boundary} <- phases do
      test_pid = self()
      caller = spawn(fn -> Process.sleep(:infinity) end)

      killer =
        spawn(fn ->
          receive do
            {:task_ready, task_pid} ->
              monitor = Process.monitor(task_pid)
              Process.exit(caller, :kill)

              receive do
                {:DOWN, ^monitor, :process, ^task_pid, reason} ->
                  send(test_pid, {:transport_stopped, reason})
              end
          end
        end)

      outcome =
        with_caller_guard(caller, fn caller_guard ->
          RequestOwner.execute(
            identity(),
            deadline_after(100),
            fn ->
              prepare.(AttemptProtocol.context())
              send(killer, {:task_ready, self()})
              Process.sleep(:infinity)
            end,
            caller_guard: caller_guard
          )
        end)

      assert_receive {:transport_stopped, :killed}

      assert %AttemptTerminal.Cancelled{
               reason: :caller_abandoned,
               dispatch_certainty: ^certainty,
               censoring_boundary_us: boundary
             } = outcome.fact

      if expected_boundary == :positive, do: assert(boundary > 0), else: assert(boundary == 0)
      assert outcome.result == {:error, :caller_abandoned}
      assert outcome.committed?
    end
  end

  test "caller abandonment overrides an unpaired response candidate" do
    caller = spawn(fn -> Process.sleep(:infinity) end)

    killer =
      spawn(fn ->
        receive do
          {:candidate_ready, task_pid} ->
            Process.exit(caller, :kill)
            send(task_pid, :hold)
        end
      end)

    outcome =
      with_caller_guard(caller, fn caller_guard ->
        RequestOwner.execute(
          identity(),
          deadline_after(100),
          fn ->
            success_terminal(AttemptProtocol.context())
            send(killer, {:candidate_ready, self()})
            assert_receive :hold
            Process.sleep(:infinity)
          end,
          caller_guard: caller_guard
        )
      end)

    assert outcome.result == {:error, :caller_abandoned}
    assert %AttemptTerminal.Cancelled{dispatch_certainty: :dispatched} = outcome.fact
  end

  test "task death is conservative before send, during send, and after dispatch proof" do
    phases = [
      {fn _context -> :ok end, :indeterminate},
      {fn context -> assert :ok = AttemptProtocol.send_started(context) end, :indeterminate},
      {fn context ->
         assert :ok = AttemptProtocol.send_started(context)
         assert :ok = AttemptProtocol.send_confirmed(context)
       end, :dispatched}
    ]

    for {prepare, certainty} <- phases do
      outcome =
        RequestOwner.execute(identity(), deadline_after(5_000), fn ->
          prepare.(AttemptProtocol.context())
          exit(:transport_crashed)
        end)

      assert %AttemptTerminal.TransportFailure{
               reason: :unknown,
               dispatch_certainty: ^certainty
             } = outcome.fact

      assert outcome.result == {:error, {:transport_task_exit, :transport_crashed}}
      assert outcome.committed?
    end
  end

  test "restoring trap_exit preserves the caller's unrelated exit semantics" do
    parent = self()

    for {prior, reason, expected} <- [
          {false, :normal, :survives},
          {false, :unrelated_failure, :dies},
          {true, :normal, :traps},
          {true, :unrelated_failure, :traps}
        ] do
      {helper, monitor} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, prior)

          outcome =
            RequestOwner.execute(
              identity(),
              deadline_after(100),
              fn ->
                success_terminal(AttemptProtocol.context())
                {:ok, :done}
              end,
              test_before_restore: fn ->
                linked = spawn_link(fn -> exit(reason) end)

                await_mailbox(self(), fn messages ->
                  Enum.any?(messages, &match?({:EXIT, ^linked, ^reason}, &1))
                end)

                send(parent, {:helper_before_restore, self(), linked})
                assert_receive {:restore, ^parent}, 1_000
              end
            )

          pending_exit =
            receive do
              {:EXIT, _pid, pending_reason} -> pending_reason
            after
              0 -> nil
            end

          send(parent, {:helper_survived, self(), outcome, pending_exit})
        end)

      try do
        # Start the restoration assertion only once the unrelated exit is pending.
        assert_receive {:helper_before_restore, ^helper, linked}, 1_000
        assert {:trap_exit, true} = Process.info(helper, :trap_exit)
        assert {:messages, messages} = Process.info(helper, :messages)
        assert {:EXIT, linked, reason} in messages
        send(helper, {:restore, parent})

        case expected do
          :dies ->
            assert_receive {:DOWN, ^monitor, :process, ^helper, :unrelated_failure}
            refute_receive {:helper_survived, ^helper, _outcome, _pending}

          :survives ->
            assert_receive {:helper_survived, ^helper, outcome, nil}
            assert outcome.committed?
            assert_receive {:DOWN, ^monitor, :process, ^helper, :normal}, 1_000

          :traps ->
            assert_receive {:helper_survived, ^helper, outcome, ^reason}
            assert outcome.committed?
            assert_receive {:DOWN, ^monitor, :process, ^helper, :normal}, 1_000
        end
      after
        if Process.alive?(helper), do: Process.exit(helper, :kill)
        await_down(helper)
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  describe "two attempts at the same time" do
    test "the first to end is returned, and stopping the other cancels only it" do
      RequestOwner.trapping(fn trap ->
        slow = start_attempt(trap, fn -> Process.sleep(:infinity) end)
        quick = start_attempt(trap, &answer/0)

        assert {:quick, outcome} = RequestOwner.await(%{slow: slow, quick: quick}, :infinity)
        assert outcome.result == {:ok, :response}
        assert Process.alive?(slow.task.pid)

        stopped = RequestOwner.stop(%{slow: slow}, :slow, :superseded)
        assert %AttemptTerminal.Cancelled{reason: :superseded} = stopped.fact
        refute Process.alive?(slow.task.pid)
      end)

      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "an attempt that lost before its deadline is cancelled, though it is stopped after it" do
      RequestOwner.trapping(fn trap ->
        deadline_us = deadline_after(50)
        slow = start_attempt(trap, fn -> Process.sleep(:infinity) end, deadline_us)
        quick = start_attempt(trap, &answer/0)
        assert {:quick, _outcome} = RequestOwner.await(%{slow: slow, quick: quick}, :infinity)
        assert System.monotonic_time(:microsecond) < deadline_us

        Process.sleep(60)
        stopped = RequestOwner.stop(%{slow: slow}, :slow, :superseded)
        assert %AttemptTerminal.Cancelled{reason: :superseded} = stopped.fact
      end)
    end

    test "an attempt that lost is cancelled, though its transport's timeout is already waiting" do
      RequestOwner.trapping(fn trap ->
        slow =
          start_attempt(trap, fn ->
            receive do: (:time_out -> :ok)

            AttemptProtocol.terminal(AttemptProtocol.context(), :transport_failure, %{
              reason: :timeout,
              certainty: :indeterminate
            })

            {:error, :timeout}
          end)

        quick = start_attempt(trap, &answer/0)
        assert {:quick, _outcome} = RequestOwner.await(%{slow: slow, quick: quick}, :infinity)

        send(slow.task.pid, :time_out)
        await_down(slow.task.pid)
        stopped = RequestOwner.stop(%{slow: slow}, :slow, :superseded)
        assert %AttemptTerminal.Cancelled{reason: :superseded} = stopped.fact
      end)
    end

    test "a wake time ends the wait and leaves the attempts running" do
      RequestOwner.trapping(fn trap ->
        slow = start_attempt(trap, fn -> Process.sleep(:infinity) end)
        wake_at_us = deadline_after(5)

        assert RequestOwner.await(%{slow: slow}, wake_at_us) == :wake
        assert System.monotonic_time(:microsecond) >= wake_at_us
        assert Process.alive?(slow.task.pid)
        RequestOwner.stop(%{slow: slow}, :slow, :superseded)
      end)
    end

    test "stopping one attempt leaves the other's crash for the next wait" do
      RequestOwner.trapping(fn trap ->
        slow = start_attempt(trap, fn -> Process.sleep(:infinity) end)
        crashed = start_attempt(trap, fn -> exit(:broken) end)
        await_down(crashed.task.pid)

        both = %{slow: slow, crashed: crashed}
        assert %AttemptTerminal.Cancelled{} = RequestOwner.stop(both, :slow, :superseded).fact
        assert {:crashed, outcome} = RequestOwner.await(%{crashed: crashed}, :infinity)
        assert {:error, _reason} = outcome.result
      end)
    end

    defp start_attempt(trap, fun, deadline_us \\ deadline_after(1_000)) do
      assert {:running, attempt} = RequestOwner.start(identity(), deadline_us, fun, [], trap)

      attempt
    end

    defp answer do
      success_terminal(AttemptProtocol.context())
      {:ok, :response}
    end
  end

  test "deadline expiry terminates an unfinished transport" do
    assert_deadline_expiry()
  end

  @tag :slow
  test "deadline wakeup p95 stays within the bounded runtime tolerance" do
    overshoots = for _iteration <- 1..30, do: assert_deadline_expiry()
    p95 = overshoots |> Enum.sort() |> Enum.at(28)

    assert p95 <= 25_000,
           "deadline wakeup p95 exceeded 25ms: p95=#{p95}us max=#{Enum.max(overshoots)}us"
  end

  defp assert_deadline_expiry do
    deadline_us = deadline_after(5)
    outcome = RequestOwner.execute(identity(), deadline_us, fn -> Process.sleep(:infinity) end)
    assert outcome.result == {:error, :deadline_expired}
    assert %AttemptTerminal.Deadline{} = outcome.fact
    max(System.monotonic_time(:microsecond) - deadline_us, 0)
  end
end
