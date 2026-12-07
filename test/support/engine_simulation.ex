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
      deadline: deadline,
      minimum_send_us: Keyword.get(options, :minimum_send_us, 0),
      now: 0,
      timer: deadline,
      events:
        if(abort_at && not initially_gone, do: [{abort_at, {:abort, :caller_gone}}], else: []),
      sends: [],
      log: []
    }

    event = if initially_gone, do: {:abort, :caller_gone}, else: {:start, %{}, %{}, %{}}
    sim = sim |> deliver(event) |> drain()
    %{sim | log: Enum.reverse(sim.log), sends: Enum.reverse(sim.sends)}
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

  defp apply_command({:dispatch, id, _, :next, :request, _}, %{cursor: []} = sim) do
    enqueue(sim, sim.now, {:result, id, {:predispatch, :next, :no_candidate, nil}})
  end

  defp apply_command({:dispatch, id, _, :next, :request, _}, %{cursor: [upstream | rest]} = sim) do
    admit(%{sim | cursor: rest}, id, :next, upstream)
  end

  defp apply_command({:dispatch, id, _, {:route, route} = binding, :request, _}, sim) do
    admit(sim, id, binding, Enum.find(sim.fleet, &(&1.route == route)))
  end

  defp admit(sim, id, binding, %{gate: {:blocked, reason}}) do
    enqueue(sim, sim.now, {:result, id, {:predispatch, binding, reason, nil}})
  end

  defp admit(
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

  defp admit(sim, id, _binding, %{gate: :open} = upstream) do
    sim = %{sim | sends: [{id, upstream.route} | sim.sends]}
    sim = note(sim, {:sent, id, upstream.route})
    report_at = sim.now + upstream.delay
    sent(sim, id, upstream, report_at)
  end

  defp sent(sim, _id, %{result: :hang}, _at), do: sim
  defp sent(sim, id, upstream, at), do: enqueue(sim, at, {:result, id, upstream.result})

  defp enqueue(sim, at, event), do: %{sim | events: sim.events ++ [{at, event}]}
  defp note(sim, entry), do: %{sim | log: [{sim.now, entry} | sim.log]}
end
