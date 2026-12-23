defmodule Lasso.Test.EngineSimulation do
  @moduledoc false

  alias LassoCore.{Budget, Engine}

  def run(policy, deadline, fleet, options \\ []) do
    abort_at = Keyword.get(options, :abort_at)
    initially_gone = abort_at == 0

    sim = %{
      engine: Engine.new(policy, %{deadline_us: deadline}),
      fleet: fleet,
      cursor: head_order(fleet, Keyword.get(options, :request_height)),
      height: Keyword.get(options, :request_height),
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
      first_share: Keyword.get(options, :first_share),
      in_flight: [],
      instances: %{},
      roles: %{},
      set_aside: [],
      returned: [],
      return: nil,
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

  # Like the cursor, a candidate whose known head is below the request height goes after the
  # rest, which keep their order.
  defp head_order(fleet, nil), do: fleet

  defp head_order(fleet, height) do
    {below, rest} = Enum.split_with(fleet, &(head(&1.head, height) == :below_height))
    rest ++ below
  end

  # As the runner judges a head observed before the read: it credits the observation with at
  # least one block the chain may have made since, so only a head two or more blocks short of
  # the height is known below it.
  defp head(nil, _height), do: :unknown
  defp head(observed, height) when observed >= height, do: :reached_height
  defp head(observed, height) when observed + 1 < height, do: :below_height
  defp head(_observed, _height), do: :unknown

  defp drain(%{timer: nil, events: []} = sim), do: sim

  defp drain(%{timer: timer, events: events} = sim) do
    hedge = hedge_point(sim)

    # The queue wins a tie. A wire report at the deadline is already qualified by the runner.
    case Enum.sort_by(events, &elem(&1, 0)) do
      [{at, event} | rest] when (timer == nil or at <= timer) and (hedge == nil or at <= hedge) ->
        drain(deliver(%{sim | now: at, events: rest}, event))

      _ when hedge != nil and (timer == nil or hedge < timer) ->
        [{id, _at}] = sim.in_flight
        sim = %{sim | now: hedge, in_flight: [{id, :spent}]}
        if hedge_allowed?(sim), do: drain(deliver(sim, :timeout)), else: drain(sim)

      _ ->
        drain(deliver(%{sim | now: timer, timer: nil}, :timeout))
    end
  end

  # Like the runner, a lone attempt in flight hedges once at its own hedge point.
  defp hedge_point(%{in_flight: [{_id, at}]}) when is_integer(at), do: at
  defp hedge_point(_sim), do: nil

  defp hedge_allowed?(%{height: height} = sim) when is_integer(height) do
    case {System.get_env("HEDGE_KNOWN_REACHED"), sim.cursor} do
      {"1", [upstream | _]} -> head(arrived(sim, upstream).head, height) == :reached_height
      {"1", []} -> false
      _off -> true
    end
  end

  defp hedge_allowed?(_sim), do: true

  # Like the runner, a missing block's head window is read from the cursor as the report lands.
  defp deliver(sim, {:report, id, upstream}) do
    sim = %{sim | in_flight: List.keydelete(sim.in_flight, id, 0)}
    result = evidence(upstream.result, upstream, sim)
    deliver(set_aside(sim, id, upstream, result), {:result, id, result})
  end

  defp deliver(sim, {:result, id, result} = event) do
    sim = moved(%{sim | in_flight: List.keydelete(sim.in_flight, id, 0)}, id, result)
    step(sim, event)
  end

  defp deliver(sim, event), do: step(sim, event)

  defp moved(sim, id, {:failure, _, :timeout, _, _}) do
    if System.get_env("MOVE_ON_TIMEOUT") == "1" do
      hung = sim.instances[id]
      {same, others} = Enum.split_with(sim.cursor, &(instance(&1) == hung))
      %{sim | cursor: others ++ same}
    else
      sim
    end
  end

  defp moved(sim, _id, _result), do: sim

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
    sim = %{sim | roles: Map.put(sim.roles, id, role)}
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

  defp dispatch(%{cursor: []} = sim, id, role, binding, deadline) do
    case returning(sim) do
      {:ready, upstream, set_aside} ->
        sim = %{sim | cursor: [upstream], set_aside: set_aside, return: upstream.route}
        dispatch(sim, id, role, binding, deadline)

      :waiting ->
        refusal = {:predispatch, binding, {:route, :hedge_returning}, nil}
        enqueue(sim, sim.now, {:result, id, refusal})

      :none ->
        passed_over = if sim.passed_over == [], do: nil, else: :passed_over
        enqueue(sim, sim.now, {:result, id, {:predispatch, binding, :no_candidate, passed_over}})
    end
  end

  # Like the runner, a hedge waits rather than take a candidate on an instance an attempt is
  # racing on, and any send beside an attempt in flight waits on a candidate its breaker or
  # quota refuses and leaves it next. A set-aside hedge ready to go back is sent first, and a
  # returned hedge refused this way goes back among the set-aside candidates.
  defp dispatch(%{cursor: [upstream | rest]} = sim, id, role, binding, deadline) do
    beside? = role == :hedge or sim.in_flight != []

    cond do
      role == :hedge and racing?(sim, upstream) ->
        refusal = {:predispatch, binding, {:route, :instance_racing}, nil}
        enqueue(sim, sim.now, {:result, id, refusal})

      beside? and sim.now < deadline and refused?(sim, upstream) ->
        wait(sim, id, binding, upstream, rest)

      true ->
        take(sim, id, binding, deadline)
    end
  end

  defp wait(sim, id, binding, upstream, rest) do
    sim = refused(sim, upstream)

    sim =
      if sim.return == upstream.route,
        do: %{sim | cursor: rest, set_aside: sim.set_aside ++ [{upstream, flying(sim)}]},
        else: sim

    case returning(sim) do
      {:ready, ready, set_aside} ->
        sim = %{sim | cursor: [ready | sim.cursor], set_aside: set_aside, return: ready.route}
        enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :walk_on}, nil}})

      _not_ready ->
        refusal = {:predispatch, binding, {:route, :refused_beside}, nil}
        enqueue(sim, sim.now, {:result, id, refusal})
    end
  end

  defp flying(sim), do: Enum.map(sim.in_flight, &elem(&1, 0))

  defp refused?(sim, upstream) do
    case gate(sim, upstream) do
      {:blocked, {:route, :walk_on}} -> true
      _gate -> match?({:budget, _}, Map.get(upstream, :refusal))
    end
  end

  # A gate blocked until a time opens then.
  defp gate(%{now: now}, %{gate: {:blocked_until, at, reason}}) when now < at,
    do: {:blocked, reason}

  defp gate(_sim, %{gate: {:blocked_until, _, _}}), do: :open
  defp gate(_sim, upstream), do: upstream.gate

  # Like the runner, a hedge that finds the block missing goes back once, after the rest of the
  # walk, when every attempt it raced has ended and none is in flight on its instance.
  defp set_aside(sim, id, upstream, {:failure, _, :block_not_available, _, %{head_window: _}}) do
    if sim.roles[id] == :hedge and upstream.route not in sim.returned do
      raced = Enum.map(sim.in_flight, &elem(&1, 0))
      set_aside = sim.set_aside ++ [{upstream, raced}]
      %{sim | returned: [upstream.route | sim.returned], set_aside: set_aside}
    else
      sim
    end
  end

  defp set_aside(sim, _id, _upstream, _result), do: sim

  defp returning(%{set_aside: set_aside, in_flight: in_flight} = sim) do
    flying = Enum.map(in_flight, &elem(&1, 0))

    raced? = fn {upstream, raced} ->
      Enum.any?(raced, &(&1 in flying)) or racing?(sim, upstream)
    end

    case Enum.split_while(set_aside, raced?) do
      {waiting, [{upstream, _raced} | rest]} -> {:ready, upstream, waiting ++ rest}
      {[_ | _], []} -> :waiting
      {[], []} -> if Enum.any?(flying, &returnable?(sim, &1)), do: :waiting, else: :none
    end
  end

  defp returnable?(sim, id) do
    {^id, route} = List.keyfind(sim.sends, id, 0)
    sim.roles[id] == :hedge and route not in sim.returned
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

  defp check_gate(sim, id, binding, %{gate: {:blocked_until, _, _}} = upstream),
    do: check_gate(sim, id, binding, %{upstream | gate: gate(sim, upstream)})

  defp check_gate(sim, id, binding, %{gate: {:blocked, reason}} = upstream) do
    sim = refused(sim, upstream)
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

  defp check_gate(sim, id, binding, %{refusal: {:budget, delay}} = upstream),
    do:
      enqueue(
        refused(sim, upstream),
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

  # Like the budget, a channel takes one send, and a returned hedge's channel one more.
  defp check_gate(sim, id, binding, %{gate: :open, route: route} = upstream) do
    if duplicate?(sim, route),
      do: enqueue(sim, sim.now, {:result, id, {:predispatch, binding, {:route, :walk_on}, nil}}),
      else: send_upstream(sim, id, arrived(sim, upstream))
  end

  defp duplicate?(sim, route) do
    sent = Enum.map(sim.sends, &elem(&1, 1))
    route in sent and not (sim.return == route and Enum.uniq(sent) == sent)
  end

  defp send_upstream(sim, id, upstream) do
    hedge_at = if sim.hedge_after, do: sim.now + sim.hedge_after, else: :spent

    sim = %{
      sim
      | sends: [{id, upstream.route} | sim.sends],
        in_flight: sim.in_flight ++ [{id, hedge_at}],
        instances: Map.put(sim.instances, id, instance(upstream))
    }

    sim = note(sim, {:sent, id, upstream.route})
    report_at = sim.now + upstream.delay

    case cut_at(sim) do
      cut when is_integer(cut) and (upstream.result == :hang or report_at > cut) ->
        enqueue(sim, cut, {:result, id, {:failure, upstream.route, :timeout, :fallback, %{}}})

      _cut ->
        sent(sim, id, upstream, report_at)
    end
  end

  # Like the request budget, the first send, when a candidate is left to fall back on, is cut at
  # a share of the time left, and no shorter than the minimum attempt.
  defp cut_at(%{first_share: share, sends: [_first], cursor: [_ | _]} = sim)
       when is_integer(share) do
    remaining = sim.deadline - sim.now
    sim.now + min(remaining, max(Budget.minimum_attempt_ms(), div(remaining * share, 100)))
  end

  defp cut_at(_sim), do: nil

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
        {head(arrived(sim, upstream).head, height), index}
      end)

    {:failure, route, :block_not_available, :fallback, %{head_window: {method, heads}}}
  end

  defp evidence(result, _upstream, _sim), do: result

  # An upstream catching up answers, and reports the block, once the block reaches it.
  defp arrived(%{now: now}, %{catchup: {at, head, result}} = upstream) when now >= at,
    do: %{upstream | head: head, result: result}

  defp arrived(_sim, upstream), do: upstream

  # Notes a candidate's breaker or quota refusing a send.
  defp refused(sim, upstream), do: note(sim, {:refused, upstream.route})

  defp enqueue(sim, at, event), do: %{sim | events: sim.events ++ [{at, event}]}
  defp note(sim, entry), do: %{sim | log: [{sim.now, entry} | sim.log]}
end
