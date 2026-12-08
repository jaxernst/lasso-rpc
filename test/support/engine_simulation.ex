defmodule Lasso.Test.EngineSimulation do
  @moduledoc false

  alias LassoCore.Engine

  # A lookup is a small read; the upstream's delay models its send.
  @lookup_us 1_000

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
      events:
        if(abort_at && not initially_gone, do: [{abort_at, {:abort, :caller_gone}}], else: []),
      sends: [],
      lookups: [],
      log: []
    }

    event =
      if initially_gone,
        do: {:abort, :caller_gone},
        else: {:start, Keyword.get(options, :start, %{}), %{}, %{}}

    sim = sim |> deliver(event) |> drain()

    %{
      sim
      | log: Enum.reverse(sim.log),
        sends: Enum.reverse(sim.sends),
        lookups: Enum.reverse(sim.lookups)
    }
  end

  defp drain(%{timer: nil, events: []} = sim), do: sim

  defp drain(%{timer: timer, events: events} = sim) do
    # The queue wins a tie. A wire report at the deadline is already qualified by the runner.
    case Enum.sort_by(events, &elem(&1, 0)) do
      [{at, event} | rest] when timer == nil or at <= timer ->
        drain(deliver(%{sim | now: at, events: rest}, event))

      _ ->
        drain(deliver(%{sim | now: timer, timer: nil}, :timeout))
    end
  end

  defp deliver(sim, event) do
    {engine, commands} = Engine.step(sim.engine, event, sim.now, div(sim.now, 1_000))
    Enum.reduce(commands, note(%{sim | engine: engine}, {:event, event}), &execute/2)
  end

  defp execute(command, sim), do: apply_command(command, note(sim, command))

  defp apply_command({:timer, at}, sim), do: %{sim | timer: at}
  defp apply_command({:finish, _}, sim), do: %{sim | timer: nil}

  # Keep the queued report so it can still race with cancellation. Hung attempts have no report.
  defp apply_command({:cancel, _, _}, sim), do: sim

  defp apply_command({:dispatch, id, _, binding, :request, deadline}, sim) do
    dispatch(move(sim, binding), id, binding, deadline)
  end

  defp apply_command({:dispatch, id, _, binding, {:signed_send, audience}, deadline}, sim) do
    cursor =
      Enum.map(sim.cursor, fn upstream ->
        if authorized?(upstream, audience) and
             not Enum.any?(sim.sends, &(elem(&1, 1) == upstream.route)),
           do: upstream,
           else: %{upstream | gate: {:blocked, {:route, :walk_on}}}
      end)

    dispatch(move(%{sim | cursor: cursor}, binding), id, binding, deadline)
  end

  defp apply_command(
         {:dispatch, id, :confirm, {:route, route} = binding, {:lookup, _hash, audience},
          _deadline},
         sim
       ) do
    upstream = Enum.find(sim.fleet, &(&1.route == route))

    if authorized?(upstream, audience) and upstream.lookup != :refused do
      sim = %{sim | lookups: [{route, upstream.lookup} | sim.lookups]}
      enqueue(sim, sim.now + @lookup_us, {:result, id, {:lookup, upstream.lookup}})
    else
      enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :refused}, nil}})
    end
  end

  defp authorized?(upstream, audience), do: upstream.audience == audience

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

  defp dispatch(%{cursor: []} = sim, id, binding, _deadline)
       when binding == :next or elem(binding, 0) == :next do
    passed_over = if sim.passed_over == [], do: nil, else: :passed_over
    enqueue(sim, sim.now, {:result, id, {:predispatch, binding, :no_candidate, passed_over}})
  end

  defp dispatch(%{cursor: [upstream | rest]} = sim, id, binding, deadline)
       when binding == :next or elem(binding, 0) == :next do
    sim = %{
      sim
      | cursor: rest,
        current: upstream,
        deadline: deadline,
        timer: min(sim.timer, deadline)
    }

    admit(sim, id, binding, upstream)
  end

  defp dispatch(sim, id, {:route, route} = binding, _deadline) do
    admit(sim, id, binding, Enum.find(sim.fleet, &(&1.route == route)))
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
       do: enqueue(sim, sim.deadline, {:result, id, evidence(result, sim)})

  defp check_gate(sim, id, _binding, %{gate: :open} = upstream) do
    sim = %{sim | sends: [{id, upstream.route} | sim.sends]}
    sim = note(sim, {:sent, id, upstream.route})
    report_at = sim.now + upstream.delay
    sent(sim, id, upstream, report_at)
  end

  defp sent(sim, _id, %{result: :hang}, _at), do: sim

  defp sent(sim, id, upstream, at) do
    sim =
      if length(sim.sends) == sim.gone_at, do: enqueue(sim, at, {:abort, :caller_gone}), else: sim

    enqueue(sim, at, {:result, id, evidence(upstream.result, sim)})
  end

  defp evidence(
         {:failure, route, :block_not_available, :fallback, _},
         %{current: %{steer: {method, height}}} = sim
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

  defp evidence(result, _sim), do: result

  defp enqueue(sim, at, event), do: %{sim | events: sim.events ++ [{at, event}]}
  defp note(sim, entry), do: %{sim | log: [{sim.now, entry} | sim.log]}
end
