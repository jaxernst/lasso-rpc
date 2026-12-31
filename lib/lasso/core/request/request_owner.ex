defmodule Lasso.Core.Request.RequestOwner do
  @moduledoc false

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Transport.{AttemptProtocol, UpstreamAdmission}

  alias Lasso.RPC.{
    AttemptIdentity,
    AttemptTerminal,
    ExecutionProjector,
    ExecutionReducer,
    Response
  }

  alias LassoCore.{Attempt, Projection}

  defmodule AttemptCompletion do
    @moduledoc false

    @enforce_keys [:result, :terminal_candidate, :completed_at_us]
    defstruct @enforce_keys
  end

  defmodule Outcome do
    @moduledoc false

    @enforce_keys [:result, :fact, :projection, :committed?]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            result: term(),
            fact: struct(),
            projection: Projection.t(),
            committed?: true
          }
  end

  @type option ::
          {:caller_guard, ExecutionScope.CallerGuard.t()}
          | {:test_before_restore, (-> term())}

  defguardp is_shutdown(reason)
            when reason == :shutdown or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown)

  @shutdown_requested {__MODULE__, :shutdown_requested}

  @doc """
  Whether a linked parent asked this process to shut down during an attempt. The request stays
  abandoned for the rest of the process, even when a completion already queued won that attempt.
  """
  @spec shutdown_requested?() :: boolean()
  def shutdown_requested?, do: Process.get(@shutdown_requested, false)

  @spec execute(AttemptIdentity.t(), integer(), (-> term()), [option()]) :: Outcome.t()
  def execute(%AttemptIdentity{} = identity, deadline_us, fun, opts \\ [])
      when is_integer(deadline_us) and is_function(fun, 0) do
    started_us = System.monotonic_time(:microsecond)

    if started_us >= deadline_us do
      deadline_outcome(ExecutionReducer.new(identity, started_us, started_us))
    else
      trapping(fn previous_trap_exit ->
        outcome =
          case launch(identity, started_us, deadline_us, fun, opts, previous_trap_exit) do
            {:running, attempt} -> elem(await(%{identity => attempt}, :infinity), 1)
            {:ended, outcome} -> outcome
          end

        invoke_test_before_restore(Keyword.get(opts, :test_before_restore))
        outcome
      end)
    end
  end

  @doc """
  Runs `fun` with exits trapped, as every attempt needs, and restores the flag. `fun` gets the
  caller's own flag, which `start/5` needs.
  """
  @spec trapping((boolean() -> result)) :: result when result: term()
  def trapping(fun) do
    previous_trap_exit = Process.flag(:trap_exit, true)

    try do
      fun.(previous_trap_exit)
    after
      Process.flag(:trap_exit, previous_trap_exit)
      propagate_pending_exits(previous_trap_exit)
    end
  end

  @doc """
  Starts an attempt inside `trapping/1` without waiting for it, so that a request can have more
  than one out. An attempt that cannot start returns its outcome. Every started attempt must
  reach its outcome through `await/2` or `stop/3`.
  """
  @spec start(AttemptIdentity.t(), integer(), (-> term()), [option()], boolean()) ::
          {:running, map()} | {:ended, Outcome.t()}
  def start(%AttemptIdentity{} = identity, deadline_us, fun, opts, previous_trap_exit) do
    started_us = now_us()

    if started_us >= deadline_us,
      do: {:ended, deadline_outcome(ExecutionReducer.new(identity, started_us, started_us))},
      else: launch(identity, started_us, deadline_us, fun, opts, previous_trap_exit)
  end

  @doc "Waits for the first of the started attempts to end, or until `wake_at_us`."
  @spec await(%{term() => map()}, integer() | :infinity) :: {term(), Outcome.t()} | :wake
  def await(attempts, wake_at_us) do
    [{first, %{caller_monitor: monitor, previous_trap_exit: previous}} | _] =
      Map.to_list(attempts)

    owners =
      for {id, attempt} <- attempts,
          key <- [attempt.task.ref, attempt.task.pid, attempt.cutoff_token],
          into: %{},
          do: {key, id}

    receive do
      {ref, %AttemptCompletion{} = completion} when is_map_key(owners, ref) ->
        ended(attempts, owners[ref], &handle_completion(&1, completion))

      {:request_owner_cutoff, _attempt_ref, token} when is_map_key(owners, token) ->
        ended(attempts, owners[token], &close_deadline/1)

      {:EXIT, pid, :normal} when is_map_key(owners, pid) ->
        await(attempts, wake_at_us)

      {:DOWN, ref, :process, _pid, :normal} when is_map_key(owners, ref) ->
        ended(attempts, owners[ref], &protocol_failure(&1, :missing_completion, now_us()))

      {:EXIT, pid, reason} when is_map_key(owners, pid) ->
        ended(attempts, owners[pid], &handle_task_down(&1, reason))

      {:DOWN, ref, :process, _pid, reason} when is_map_key(owners, ref) ->
        ended(attempts, owners[ref], &handle_task_down(&1, reason))

      {:DOWN, ^monitor, :process, _caller_pid, _reason} when is_reference(monitor) ->
        {first, stop(attempts, first, :caller_abandoned)}

      {:EXIT, _pid, :normal} when previous == false ->
        await(attempts, wake_at_us)

      # Cowboy stops a request handler with :shutdown once its client connection
      # closes. Nobody is left to answer, so cancel the attempt like an abandoned
      # caller and let the handler return instead of exiting mid-attempt.
      {:EXIT, _pid, reason} when previous == false and is_shutdown(reason) ->
        Process.put(@shutdown_requested, true)
        {first, stop(attempts, first, :owner_shutdown)}

      {:EXIT, _pid, reason} when previous == false ->
        exit(reason)
    after
      wake_in_ms(wake_at_us) -> :wake
    end
  end

  defp ended(attempts, id, fun), do: {id, attempts |> Map.fetch!(id) |> fun.() |> finish()}

  defp wake_in_ms(:infinity), do: :infinity
  defp wake_in_ms(at_us), do: max(div(at_us - now_us() + 999, 1_000), 0)

  @doc """
  Cancels one of the started attempts. One that already ended keeps the outcome it had, except
  that `:superseded`, for an attempt that lost to another, is never a missed deadline. The others
  stay as they are.
  """
  @spec stop(%{term() => map()}, term(), atom()) :: Outcome.t()
  def stop(attempts, id, reason) do
    {attempt, others} = Map.pop!(attempts, id)
    siblings = for {_id, %{task: task}} <- others, into: %{}, do: {task.pid, true}
    attempt |> Map.put(:siblings, siblings) |> cancel(reason) |> finish()
  end

  defp launch(identity, started_us, deadline_us, fun, opts, previous_trap_exit) do
    attempt_ref = make_ref()
    context = AttemptProtocol.new_context(self(), attempt_ref, deadline_us)

    caller_guard = Keyword.get(opts, :caller_guard)
    caller_state = caller_state(caller_guard)
    reducer = ExecutionReducer.new(identity, started_us, deadline_us)

    case Attempt.abandonment(caller_state.status, shutdown_requested?()) do
      {:abandon, reason} ->
        {:ended,
         context |> preflight_cancellation(reducer, started_us, reason) |> build_outcome()}

      :proceed ->
        run(context, reducer, caller_state, attempt_ref, deadline_us, fun, previous_trap_exit)
    end
  end

  defp run(context, reducer, caller_state, attempt_ref, deadline_us, fun, previous_trap_exit) do
    cutoff_token = make_ref()
    cutoff_timer = start_cutoff_timer(attempt_ref, cutoff_token, deadline_us)

    if now_us() >= deadline_us do
      cancel_cutoff(cutoff_timer, attempt_ref, cutoff_token)
      AttemptProtocol.close(context)
      {:ended, deadline_outcome(reducer)}
    else
      task = start_transport_task(context, fun)

      {:running,
       %{
         attempt_ref: attempt_ref,
         caller_monitor: caller_state.monitor,
         caller_pid: caller_state.pid,
         context: context,
         cutoff_timer: cutoff_timer,
         cutoff_token: cutoff_token,
         gate_snapshot: nil,
         previous_trap_exit: previous_trap_exit,
         reducer: reducer,
         task: task
       }}
    end
  end

  defp start_transport_task(context, fun) do
    Task.async(
      Lasso.Observability.Tracing.wrap(fn ->
        :ok = AttemptProtocol.install_context(context)

        try do
          result = fun.()

          %AttemptCompletion{
            result: result,
            terminal_candidate: AttemptProtocol.take_terminal_candidate(context),
            completed_at_us: System.monotonic_time(:microsecond)
          }
        after
          AttemptProtocol.clear_context()
        end
      end)
    )
  end

  defp handle_completion(state, %AttemptCompletion{completed_at_us: completed_at_us} = completion) do
    case Attempt.completion(
           state.reducer.deadline_us,
           completion.terminal_candidate,
           completed_at_us,
           Attempt.result_kind(completion.result)
         ) do
      {:deadline, terminal} ->
        release_completion(completion, :deadline)
        close_deadline(state, terminal)

      {:commit, terminal} ->
        commit_terminal(state, completion.result, completed_at_us, terminal)

      {:fail, reason} ->
        release_completion(completion, :invalid_completion)
        protocol_failure(state, reason, completed_at_us)
    end
  end

  defp commit_terminal(state, result, completed_at_us, terminal) do
    commit(state, result, completed_at_us, [terminal])
  rescue
    ArgumentError ->
      release_result(result, :invalid_terminal)
      protocol_failure(state, :invalid_terminal, completed_at_us)
  end

  defp protocol_failure(state, reason, event_us),
    do: end_attempt(state, event_us, {:protocol, reason})

  defp handle_task_down(state, reason),
    do: end_attempt(state, System.monotonic_time(:microsecond), {:exit, reason})

  defp end_attempt(state, event_us, cause) do
    case Attempt.ending(state.reducer.deadline_us, event_us, cause) do
      {:commit, result, observations} -> commit(state, result, event_us, observations)
      :deadline -> close_deadline(state)
    end
  end

  defp cancel(state, reason) do
    marker = make_ref()
    send(self(), {:request_owner_drain, state.attempt_ref, marker})
    closed = close_authorization(state)

    case drain_until_marker(closed, marker) do
      %{result: {:error, :deadline_expired}} when reason == :superseded ->
        cancelled(closed, reason)

      %{fact: %AttemptTerminal.TransportFailure{reason: :timeout}} when reason == :superseded ->
        cancelled(closed, reason)

      %{committed: _committed} = ended ->
        ended

      state ->
        cancelled(state, reason)
    end
  end

  # An attempt that lost to another did so before its deadline, however late it is stopped.
  defp cancelled(%{gate_snapshot: gate, reducer: reducer} = state, reason) do
    at_us = if reason == :superseded, do: min(now_us(), reducer.deadline_us - 1), else: now_us()
    end_attempt(state, at_us, {:cancel, reason, gate.certainty, reducer.started_us})
  end

  defp drain_until_marker(state, marker) do
    task_ref = state.task.ref
    task_pid = state.task.pid
    siblings = state.siblings

    receive do
      {:request_owner_drain, attempt_ref, ^marker} when attempt_ref == state.attempt_ref ->
        state

      {^task_ref, %AttemptCompletion{} = completion} ->
        case handle_completion(state, completion) do
          %{committed: _committed} = committed ->
            drain_committed_until_marker(committed, marker)

          next ->
            drain_until_marker(next, marker)
        end

      {:EXIT, ^task_pid, :normal} ->
        drain_until_marker(state, marker)

      {:DOWN, ^task_ref, :process, ^task_pid, :normal} ->
        state
        |> protocol_failure(:missing_completion, now_us())
        |> drain_committed_until_marker(marker)

      {:EXIT, ^task_pid, reason} ->
        state
        |> handle_task_down(reason)
        |> drain_committed_until_marker(marker)

      {:DOWN, ^task_ref, :process, ^task_pid, reason} ->
        state
        |> handle_task_down(reason)
        |> drain_committed_until_marker(marker)

      {:EXIT, _pid, :normal} when state.previous_trap_exit == false ->
        drain_until_marker(state, marker)

      # Another started attempt's crash stays queued for `await/2`.
      {:EXIT, pid, reason}
      when state.previous_trap_exit == false and not is_map_key(siblings, pid) ->
        exit(reason)
    end
  end

  defp drain_committed_until_marker(state, marker) do
    task_ref = state.task.ref
    task_pid = state.task.pid

    receive do
      {:request_owner_drain, attempt_ref, ^marker} when attempt_ref == state.attempt_ref ->
        state

      {^task_ref, reply} ->
        release_completion(reply, :discarded_completion)
        drain_committed_until_marker(state, marker)

      {:EXIT, ^task_pid, _reason} ->
        drain_committed_until_marker(state, marker)

      {:DOWN, ^task_ref, :process, ^task_pid, _reason} ->
        drain_committed_until_marker(state, marker)
    end
  end

  defp close_deadline(state, late_terminal \\ :none) do
    state = close_authorization(state)
    certainty = Attempt.deadline_certainty(state.gate_snapshot.certainty, late_terminal)
    reducer = ExecutionReducer.close_deadline(state.reducer, certainty)

    fact = ExecutionReducer.terminal_fact(reducer)

    Map.merge(state, %{
      committed: true,
      completed_at_us: state.reducer.deadline_us,
      fact: fact,
      result: {:error, :deadline_expired},
      reducer: reducer
    })
  end

  defp commit(state, result, completed_at_us, terminal_events) do
    state = close_authorization(state)

    observations = Attempt.terminal_observations(terminal_events, state.gate_snapshot)

    reducer =
      state.reducer
      |> ExecutionReducer.observe_many(observations)
      |> ensure_terminal(completed_at_us)
      |> ExecutionReducer.commit()

    fact = ExecutionReducer.terminal_fact(reducer)

    Map.merge(state, %{
      committed: true,
      completed_at_us: completed_at_us,
      fact: fact,
      result: result,
      reducer: reducer
    })
  end

  defp ensure_terminal(%ExecutionReducer{terminal: nil} = reducer, event_us) do
    ExecutionReducer.observe(reducer, %{id: -6, kind: :task_exit, event_us: event_us})
  end

  defp ensure_terminal(reducer, _event_us), do: reducer

  defp preflight_cancellation(context, reducer, event_us, reason) do
    snapshot = AttemptProtocol.close(context)

    reducer =
      reducer
      |> ExecutionReducer.observe_many([Attempt.abandoned(event_us, reason, snapshot.certainty)])
      |> ExecutionReducer.commit()

    %{
      fact: ExecutionReducer.terminal_fact(reducer),
      result: {:error, :caller_abandoned},
      gate_snapshot: snapshot,
      reducer: reducer
    }
  end

  defp close_authorization(%{gate_snapshot: nil} = state),
    do: %{state | gate_snapshot: AttemptProtocol.close(state.context)}

  defp close_authorization(state), do: state

  defp finish(state) do
    cancel_cutoff(state)
    cleanup_task(state.task)
    drain_retired_attempt(state)
    handoff_result(state)
    build_outcome(state)
  end

  defp handoff_result(%{caller_pid: caller_pid, result: result}) when is_pid(caller_pid) do
    transfer_result(result, caller_pid)
  end

  defp handoff_result(_state), do: :ok

  defp build_outcome(%{
         fact: fact,
         result: result,
         reducer: %ExecutionReducer{committed: true}
       }) do
    %Outcome{
      result: result,
      fact: fact,
      projection: ExecutionProjector.project(fact),
      committed?: true
    }
  end

  defp deadline_outcome(reducer) do
    reducer = ExecutionReducer.close_deadline(reducer)

    build_outcome(%{
      fact: ExecutionReducer.terminal_fact(reducer),
      result: {:error, :deadline_expired},
      reducer: reducer
    })
  end

  defp start_cutoff_timer(attempt_ref, cutoff_token, deadline_us) do
    deadline_ms = -Integer.floor_div(-deadline_us, 1_000)

    Process.send_after(
      self(),
      {:request_owner_cutoff, attempt_ref, cutoff_token},
      deadline_ms,
      abs: true
    )
  end

  defp cancel_cutoff(state),
    do: cancel_cutoff(state.cutoff_timer, state.attempt_ref, state.cutoff_token)

  defp cancel_cutoff(timer, attempt_ref, cutoff_token) do
    Process.cancel_timer(timer)

    receive do
      {:request_owner_cutoff, ^attempt_ref, ^cutoff_token} ->
        :ok
    after
      0 -> :ok
    end
  end

  defp cleanup_task(task) do
    task_pid = task.pid
    Process.unlink(task.pid)
    Process.demonitor(task.ref, [:flush])
    if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)

    receive do
      {:EXIT, ^task_pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp drain_retired_attempt(state) do
    task_ref = state.task.ref
    task_pid = state.task.pid

    receive do
      {^task_ref, reply} ->
        release_completion(reply, :retired_attempt)
        drain_retired_attempt(state)

      {:DOWN, ^task_ref, :process, ^task_pid, _reason} ->
        drain_retired_attempt(state)

      {:EXIT, ^task_pid, _reason} ->
        drain_retired_attempt(state)
    after
      0 -> :ok
    end
  end

  defp caller_state(nil), do: %{monitor: nil, pid: nil, status: :alive}

  defp caller_state(%ExecutionScope.CallerGuard{} = caller_guard) do
    %{
      monitor: ExecutionScope.caller_monitor(caller_guard),
      pid: ExecutionScope.caller_pid(caller_guard),
      status: if(ExecutionScope.caller_alive?(caller_guard), do: :alive, else: :down)
    }
  end

  defp propagate_pending_exits(true), do: :ok

  defp propagate_pending_exits(false) do
    receive do
      {:EXIT, _pid, :normal} -> propagate_pending_exits(false)
      {:EXIT, _pid, reason} -> exit(reason)
    after
      0 -> :ok
    end
  end

  defp invoke_test_before_restore(nil), do: :ok
  defp invoke_test_before_restore(hook) when is_function(hook, 0), do: hook.()

  defp release_completion(%AttemptCompletion{result: result}, reason),
    do: release_result(result, reason)

  defp release_completion(_other, _reason), do: :ok

  defp release_result(result, reason) do
    case capacity_lease(result) do
      %UpstreamAdmission.Lease{} = lease -> UpstreamAdmission.release(lease, reason)
      nil -> :ok
    end
  end

  defp transfer_result(result, owner) do
    case capacity_lease(result) do
      %UpstreamAdmission.Lease{} = lease -> UpstreamAdmission.transfer(lease, owner)
      nil -> :ok
    end
  end

  defp capacity_lease(result), do: Response.Capacity.lease(result)

  defp now_us, do: System.monotonic_time(:microsecond)
end
