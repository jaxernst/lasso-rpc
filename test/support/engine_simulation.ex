defmodule Lasso.Test.EngineSimulation do
  @moduledoc false

  alias LassoCore.Engine

  def run(policy, deadline, fleet, options \\ []) do
    abort_at = Keyword.get(options, :abort_at)
    initially_gone = abort_at == 0

    sim = %{
      engine: Engine.new(policy, %{deadline_us: deadline}),
      fleet: fleet,
      cursor: fleet,
      current: nil,
      passed_over: [],
      bypass_limits: false,
      gone_at: Keyword.get(options, :gone_at),
      deadline: deadline,
      minimum_send_us: Keyword.get(options, :minimum_send_us, 0),
      candidate_limit: Keyword.get(options, :candidate_limit, :unlimited),
      candidates: 0,
      now: 0,
      timer: deadline,
      hedge_after: Keyword.get(options, :hedge_after),
      in_flight: [],
      instances: %{},
      deferred: [],
      events:
        if(abort_at && not initially_gone, do: [{abort_at, {:abort, :caller_gone}}], else: []),
      sends: [],
      log: []
    }

    event =
      if initially_gone,
        do: {:abort, :caller_gone},
        else: {:start, %{}, %{}, %{}}

    sim = sim |> deliver(event) |> drain()

    %{sim | log: Enum.reverse(sim.log), sends: Enum.reverse(sim.sends)}
  end

  defp drain(%{timer: nil, events: []} = sim), do: sim

  defp drain(%{timer: timer, events: events} = sim) do
    hedge = hedge_point(sim)

    # The queue wins a tie. A wire report at the deadline is already qualified by the runner.
    case Enum.sort_by(events, &elem(&1, 0)) do
      [{at, event} | rest] when (timer == nil or at <= timer) and (hedge == nil or at <= hedge) ->
        drain(deliver(%{sim | now: at, events: rest}, event))

      _ when hedge != nil and (timer == nil or hedge < timer) ->
        [{id, _at}] = sim.in_flight
        drain(deliver(%{sim | now: hedge, in_flight: [{id, :spent}]}, :timeout))

      _ ->
        drain(deliver(%{sim | now: timer, timer: nil}, :timeout))
    end
  end

  # Like the runner, a lone attempt in flight hedges once at its own hedge point.
  defp hedge_point(%{in_flight: [{_id, at}]}) when is_integer(at), do: at
  defp hedge_point(_sim), do: nil

  # Like the runner, candidates a hedge passed over return to the cursor as an attempt ends, and
  # a missing block's head window is read from the cursor as the report lands.
  defp deliver(sim, {:report, id, upstream}) do
    in_flight = List.keydelete(sim.in_flight, id, 0)
    sim = %{sim | in_flight: in_flight, cursor: sim.deferred ++ sim.cursor, deferred: []}
    deliver(sim, {:result, id, evidence(upstream.result, upstream, sim)})
  end

  defp deliver(sim, {:result, id, _} = event),
    do: step(%{sim | in_flight: List.keydelete(sim.in_flight, id, 0)}, event)

  defp deliver(sim, event), do: step(sim, event)

  defp step(sim, event) do
    {engine, commands} = Engine.step(sim.engine, event, sim.now, div(sim.now, 1_000))
    Enum.reduce(commands, note(%{sim | engine: engine}, {:event, event}), &execute/2)
  end

  defp execute(command, sim), do: apply_command(command, note(sim, command))

  defp apply_command({:finish, _}, sim), do: %{sim | timer: nil}

  # Keep the queued report so it can still race with cancellation. Hung attempts have no report.
  defp apply_command({:cancel, id, _}, sim),
    do: %{sim | in_flight: List.keydelete(sim.in_flight, id, 0)}

  defp apply_command({:dispatch, id, role, binding, :request, deadline}, sim) do
    dispatch(move(sim, binding), id, role, binding, deadline)
  end

  defp move(sim, {:next, :demote}), do: %{sim | cursor: sim.cursor ++ [sim.current]}
  defp move(sim, {:next, :pass_over}), do: %{sim | passed_over: sim.passed_over ++ [sim.current]}

  defp move(sim, {:next, :retry_passed_over}),
    do: %{sim | cursor: sim.passed_over, passed_over: [], bypass_limits: true}

  defp move(sim, {:next, action}) when action in [:walk_on, :discard_passed_over],
    do: %{sim | passed_over: []}

  defp move(sim, {:next, {:fallback, {:steered, order, _decision}}}),
    do: move(sim, {:next, {:fallback, order}})

  defp move(sim, {:next, {:fallback, order}}) do
    {window, rest} = Enum.split(sim.cursor, length(order))
    %{sim | cursor: Enum.map(order, &Enum.at(window, &1)) ++ rest, passed_over: []}
  end

  defp move(sim, {:next, {:recover, routes}}) do
    cursor =
      Enum.find_value(routes, [], fn {route, :http} ->
        case Enum.find(sim.cursor, &(&1.route == route)) do
          nil -> nil
          upstream -> [upstream]
        end
      end)

    %{sim | cursor: cursor, passed_over: []}
  end

  defp move(sim, _binding), do: sim

  defp dispatch(%{cursor: [], deferred: [_ | _]} = sim, id, _role, binding, _deadline) do
    refusal = {:predispatch, binding, {:route, :instance_racing}, nil}
    enqueue(sim, sim.now, {:result, id, refusal})
  end

  defp dispatch(%{cursor: []} = sim, id, _role, binding, _deadline) do
    passed_over = if sim.passed_over == [], do: nil, else: :passed_over
    enqueue(sim, sim.now, {:result, id, {:predispatch, binding, :no_candidate, passed_over}})
  end

  # Like the runner, a hedge passes over a candidate on an instance an attempt is racing on.
  defp dispatch(%{cursor: [upstream | rest]} = sim, id, role, binding, deadline) do
    if role == :hedge and racing?(sim, upstream) do
      sim = %{sim | cursor: rest, deferred: sim.deferred ++ [upstream]}
      dispatch(sim, id, role, binding, deadline)
    else
      take(sim, id, binding, deadline)
    end
  end

  defp racing?(sim, upstream),
    do: Enum.any?(sim.in_flight, fn {id, _} -> sim.instances[id] == instance(upstream) end)

  defp instance(upstream), do: Map.get(upstream, :instance, upstream.route)

  defp take(%{cursor: [upstream | rest]} = sim, id, binding, deadline) do
    sim = %{
      sim
      | cursor: rest,
        current: upstream,
        deadline: deadline,
        timer: min(sim.timer, deadline)
    }

    admit(sim, id, binding, upstream)
  end

  defp admit(%{now: now, deadline: deadline} = sim, id, binding, _upstream)
       when now >= deadline do
    enqueue(
      sim,
      now,
      {:result, id, {:predispatch, binding, {:request, :deadline_exhausted}, nil}}
    )
  end

  defp admit(sim, id, binding, %{refused?: true} = upstream) do
    if Enum.any?(sim.cursor, &(not &1.refused?)) do
      enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :demote}, nil}})
    else
      admit_candidate(sim, id, binding, upstream)
    end
  end

  defp admit(sim, id, binding, upstream), do: admit_candidate(sim, id, binding, upstream)

  defp admit_candidate(
         %{candidates: count, candidate_limit: count} = sim,
         id,
         binding,
         _upstream
       ),
       do:
         enqueue(
           sim,
           sim.now,
           {:result, id, {:predispatch, binding, {:request, :candidate_budget_exhausted}, nil}}
         )

  defp admit_candidate(sim, id, binding, upstream),
    do: check_gate(%{sim | candidates: sim.candidates + 1}, id, binding, upstream)

  defp check_gate(sim, id, binding, %{params: params, gate: gate}) when params != :ok do
    case {params, sim.bypass_limits} do
      {{:rejected, :observed}, false} ->
        enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :pass_over}, nil}})

      {{:rejected, :declared}, false} ->
        enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :declared}, nil}})

      {_, true} ->
        check_gate(sim, id, binding, %{sim.current | params: :ok, gate: gate, refused?: false})
    end
  end

  defp check_gate(sim, id, binding, %{gate: {:blocked, reason}}) do
    enqueue(sim, sim.now, {:result, id, {:predispatch, binding, reason, nil}})
  end

  defp check_gate(
         %{deadline: deadline, now: now, minimum_send_us: minimum} = sim,
         id,
         binding,
         _upstream
       )
       when deadline - now < minimum do
    enqueue(
      sim,
      now,
      {:result, id, {:predispatch, binding, {:request, :deadline_exhausted}, nil}}
    )
  end

  defp check_gate(sim, id, binding, %{activation: :stale}),
    do: enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :walk_on}, nil}})

  defp check_gate(sim, id, binding, %{refusal: {:budget, delay}}),
    do:
      enqueue(
        sim,
        sim.now,
        {:result, id,
         {:predispatch, binding, {:quota, :upstream_request_budget_exhausted}, delay}}
      )

  defp check_gate(sim, id, binding, %{refusal: :connect_failure}),
    do:
      enqueue(
        sim,
        sim.now,
        {:result, id,
         {:predispatch, binding, {:route, {:attempt_refused, :connect_failure}}, nil}}
      )

  # The held third attempt uses the remaining request time and never sends.
  defp check_gate(sim, id, _binding, %{
         gate: :open,
         result: {:failure, _, _, _, %{budget_effect: :release}} = result
       }),
       do: enqueue(sim, sim.deadline, {:result, id, evidence(result, sim.current, sim)})

  defp check_gate(sim, id, _binding, %{gate: :open} = upstream) do
    hedge_at = if sim.hedge_after, do: sim.now + sim.hedge_after, else: :spent

    sim = %{
      sim
      | sends: [{id, upstream.route} | sim.sends],
        in_flight: sim.in_flight ++ [{id, hedge_at}],
        instances: Map.put(sim.instances, id, instance(upstream))
    }

    sim = note(sim, {:sent, id, upstream.route})
    report_at = sim.now + upstream.delay
    sent(sim, id, upstream, report_at)
  end

  defp sent(sim, _id, %{result: :hang}, _at), do: sim

  defp sent(sim, id, upstream, at) do
    sim =
      if length(sim.sends) == sim.gone_at, do: enqueue(sim, at, {:abort, :caller_gone}), else: sim

    enqueue(sim, at, {:report, id, upstream})
  end

  defp evidence(
         {:failure, route, :block_not_available, :fallback, _},
         %{steer: {method, height}},
         sim
       ) do
    [:head_window | _] = Engine.result_evidence().block_not_available

    heads =
      sim.cursor
      |> Enum.take(8)
      |> Enum.with_index(fn upstream, index ->
        status =
          case upstream.head do
            nil -> :unknown
            observed when observed < height -> :below_height
            _ -> :reached_height
          end

        {status, index}
      end)

    {:failure, route, :block_not_available, :fallback, %{head_window: {method, heads}}}
  end

  defp evidence(result, _upstream, _sim), do: result

  defp enqueue(sim, at, event), do: %{sim | events: sim.events ++ [{at, event}]}
  defp note(sim, entry), do: %{sim | log: [{sim.now, entry} | sim.log]}
end
