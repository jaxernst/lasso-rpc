defmodule Lasso.Test.Differential.Replay do
  @moduledoc """
  Replays every request machine step a recording holds through this build's machine.

  The recorder keeps each session's calls of `LassoCore.Request.step/2` in order, with the
  state and observation it was given and the state and commands it returned. A replay fails
  on any step that:

    * returns anything else, or raises, when run again on the same state and observation;
    * is given a state other than the one the request's previous step returned, which means
      the shell edited the machine's state, including across a send. A session may run further
      requests of its own, such as a sent transaction's lookups; each starts at a method
      observation;
    * is given an observation, or returns a command, outside the machine's declared
      `observation` and `command` types;
    * is given or returns a state holding a process, port, reference, function or struct.

  A type is checked against the compiled typespec, which may use only atoms, integers,
  binaries, tuples, lists, maps, unions and named types built from them; any other form fails
  the replay rather than passing unchecked.

  It then drives each request as a shell that decides nothing would: from the request's first
  observation, each step's commands are followed by the observation recorded after them, and
  the request's sends, lease endings and answer must each come from a command of the step
  before it, `{:send, route, ...}`, `{:end_lease, token, ...}` or `{:answer, status, ...}`.
  It reports, without failing, every place the chain breaks because the shell changed the state
  between steps, and every effect no command accounts for; those are where the shell still
  decides.
  """

  @machine LassoCore.Request

  def main([trace]) do
    logs = trace |> File.read!() |> :erlang.binary_to_term() |> Map.get(:machine, %{})
    {steps, problems} = check(logs)

    for {label, id, problem} <- problems,
        do: IO.puts("STEP #{label} session #{id}: #{inspect(problem, limit: 12)}")

    IO.puts("#{map_size(logs)} sessions, #{steps} steps replayed, #{length(problems)} problems")

    drive(logs)
    if problems !== [] or steps === 0, do: System.halt(1)
  end

  @doc """
  Replays a recording's machine logs, keyed by session, and returns how many steps it replayed
  and every problem it found, with the session's label and id.
  """
  def check(logs) do
    types = types(@machine)

    problems =
      for {id, {label, events}} <- Enum.sort(logs),
          problem <- session(steps(events), types) ++ join(events),
          do: {label, id, problem}

    {logs
     |> Map.values()
     |> Enum.map(fn {_label, events} -> length(steps(events)) end)
     |> Enum.sum(), problems}
  end

  # Each request starts at a method observation and ends at an answer, once its machine has
  # ended. The shell performs every command a step returns, once, in order and with the payload
  # it was given, before the request's next step or answer, and performs nothing else.
  defp join(events) do
    {problems, requests} = Enum.flat_map_reduce(events, %{}, &join_event/2)
    problems ++ for {request, {:open, left, _state}} <- requests, do: {:unanswered, request, left}
  end

  defp join_event({:step, request, _state, observation, next, commands}, open) do
    problems =
      case {kind(observation), Map.get(open, request, :idle)} do
        {:method, :idle} -> []
        {:method, {:open, left, _state}} -> [{:restarted, left}]
        {kind, :idle} -> [{:no_start, kind}]
        {_kind, {:open, [], _state}} -> []
        {kind, {:open, left, _state}} -> [{:unperformed, left, kind}]
      end

    {problems, Map.put(open, request, {:open, commands, next})}
  end

  defp join_event({:performed, request, command}, open) do
    case Map.get(open, request, :idle) do
      {:open, [^command | left], state} -> {[], Map.put(open, request, {:open, left, state})}
      {:open, left, _state} -> {[{:performed, command, left}], open}
      :idle -> {[{:performed, command, :no_request}], open}
    end
  end

  defp join_event({:answer, request, _status}, open) do
    problems =
      case Map.get(open, request, :idle) do
        :idle ->
          []

        {:open, [_ | _] = left, _state} ->
          [{:unperformed, left, :answer}]

        {:open, [], state} ->
          if @machine.ended?(state), do: [], else: [{:not_ended, state.awaiting}]
      end

    {problems, Map.put(open, request, :idle)}
  end

  defp join_event(_event, open), do: {[], open}

  # Every step of each request, in order, as the state and observation it was given and what it
  # returned.
  defp steps(events) do
    events
    |> Enum.filter(&match?({:step, _, _, _, _, _}, &1))
    |> Enum.group_by(&elem(&1, 1), fn {:step, _request, state, observation, next, commands} ->
      {state, observation, next, commands}
    end)
    |> Map.values()
    |> Enum.concat()
  end

  defp drive(logs) do
    findings = Enum.flat_map(logs, fn {_id, {_label, events}} -> drive_session(events) end)
    requests = logs |> Map.values() |> Enum.map(fn {_, events} -> requests(events) end)
    driven = Enum.count(logs, fn {_id, {_label, events}} -> drive_session(events) === [] end)

    for {finding, count} <- findings |> Enum.frequencies() |> Enum.sort_by(&(-elem(&1, 1))),
        do: IO.puts("DRIVE #{count} #{inspect(finding, limit: 8)}")

    IO.puts(
      "drive: #{map_size(logs)} sessions, #{Enum.sum(requests)} requests, #{driven} sessions " <>
        "driven whole, #{Enum.count(findings, &match?({:break, _, _}, &1))} chain breaks, " <>
        "#{Enum.count(findings, &match?({:unaccounted, _, _}, &1))} effects unaccounted"
    )
  end

  defp requests(events),
    do: events |> Enum.filter(&match?({:answer, _, _}, &1)) |> length()

  # Follows the session's log in order, keeping each request's last state and the commands of
  # the session's last step.
  defp drive_session(events) do
    {findings, _acc} =
      Enum.flat_map_reduce(events, {%{}, :none}, fn event, {states, last} ->
        drive_event(event, states, last)
      end)

    findings
  end

  defp drive_event({:step, request, state, observation, next, commands}, states, last) do
    findings =
      case {observation, Map.fetch(states, request), last} do
        {_observation, _previous, _last} when elem(observation, 0) === :method ->
          []

        {_observation, :error, _last} ->
          [{:break, :no_start, kind(observation)}]

        {_observation, {:ok, ^state}, _last} ->
          []

        {_observation, {:ok, _edited}, {_, before}} ->
          [{:break, kinds(before), kind(observation)}]
      end

    {findings, {Map.put(states, request, next), {request, commands}}}
  end

  defp drive_event({:answer, request, status}, states, {request, commands} = last) do
    findings = if accounts?(commands, [:answer, status]), do: [], else: unaccounted(:answer, last)
    {findings, {Map.delete(states, request), last}}
  end

  defp drive_event({:answer, request, _status}, states, last),
    do: {unaccounted(:answer, last), {Map.delete(states, request), last}}

  defp drive_event({:performed, _request, _command}, states, last), do: {[], {states, last}}

  defp drive_event({effect, value}, states, {_request, commands} = last) do
    findings =
      if accounts?(commands, [effect_command(effect), value]),
        do: [],
        else: unaccounted(effect, last)

    {findings, {states, last}}
  end

  defp drive_event({effect, _value}, states, :none),
    do: {[{:unaccounted, effect, :before_machine}], {states, :none}}

  defp effect_command(:send), do: :send
  defp effect_command(:lease_end), do: :end_lease

  defp unaccounted(effect, {_request, commands}), do: [{:unaccounted, effect, kinds(commands)}]
  defp unaccounted(effect, :none), do: [{:unaccounted, effect, :before_machine}]

  defp accounts?(commands, prefix) do
    Enum.any?(commands, fn command ->
      is_tuple(command) and tuple_size(command) >= length(prefix) and
        Enum.take(Tuple.to_list(command), length(prefix)) === prefix
    end)
  end

  defp kinds(commands), do: Enum.map(commands, &kind/1)
  defp kind(term) when is_tuple(term), do: elem(term, 0)
  defp kind(term), do: term

  defp session(steps, types) do
    {problems, _previous} =
      steps
      |> Enum.with_index(1)
      |> Enum.flat_map_reduce(:none, fn {{state, observation, next, commands}, n}, previous ->
        previous = if kind(observation) === :method, do: :none, else: previous
        {step(n, state, observation, next, commands, previous, types), {:some, next}}
      end)

    problems
  end

  defp step(n, state, observation, next, commands, previous, types) do
    replayed =
      try do
        apply(@machine, :step, [state, observation])
      rescue
        error -> {:raised, error}
      end

    [
      replayed !== {next, commands} && {:replayed, n, observation, replayed, {next, commands}},
      previous not in [:none, {:some, state}] && {:edited, n, observation},
      not conforms?(observation, {:user_type, 0, :observation, []}, types) &&
        {:observation, n, observation},
      not conforms?(state, {:user_type, 0, :t, []}, types) && {:state, n, observation},
      not conforms?(next, {:user_type, 0, :t, []}, types) && {:next_state, n, observation},
      impure(state) && {:impure_state, n, impure(state)},
      impure(next) && {:impure_state, n, impure(next)}
    ]
    |> Enum.filter(& &1)
    |> Kernel.++(
      for command <- commands,
          not conforms?(command, {:user_type, 0, :command, []}, types),
          do: {:command, n, command}
    )
  end

  defp impure(term) when is_pid(term) or is_port(term) or is_reference(term), do: term
  defp impure(term) when is_function(term), do: term
  defp impure(%{__struct__: module}), do: {:struct, module}
  defp impure(term) when is_map(term), do: term |> Map.to_list() |> impure()
  defp impure([head | tail]), do: impure(head) || impure(tail)
  defp impure(term) when is_tuple(term), do: term |> Tuple.to_list() |> impure()
  defp impure(_term), do: false

  defp types(module) do
    {:ok, types} = Code.Typespec.fetch_types(module)

    Map.new(types, fn {_kind, {name, type, args}} -> {{module, name, length(args)}, type} end)
    |> Map.put(:module, module)
  end

  defp conforms?(term, {:user_type, _, name, args}, types),
    do: conforms?(term, Map.fetch!(types, {types.module, name, length(args)}), types)

  defp conforms?(term, {:remote_type, _, [{:atom, _, module}, {:atom, _, name}, args]}, _types) do
    remote = types(module)
    conforms?(term, Map.fetch!(remote, {module, name, length(args)}), remote)
  end

  defp conforms?(term, {:ann_type, _, [_name, type]}, types), do: conforms?(term, type, types)

  defp conforms?(term, {:type, _, :union, alternatives}, types),
    do: Enum.any?(alternatives, &conforms?(term, &1, types))

  defp conforms?(term, {:atom, _, atom}, _types), do: term === atom
  defp conforms?(term, {:integer, _, value}, _types), do: term === value

  defp conforms?(term, {:op, _, :-, {:integer, _, value}}, _types), do: term === -value

  defp conforms?(term, {:type, _, :tuple, :any}, _types), do: is_tuple(term)

  defp conforms?(term, {:type, _, :tuple, elements}, types) when is_tuple(term) do
    tuple_size(term) == length(elements) and
      term
      |> Tuple.to_list()
      |> Enum.zip(elements)
      |> Enum.all?(fn {t, e} -> conforms?(t, e, types) end)
  end

  defp conforms?(_term, {:type, _, :tuple, _elements}, _types), do: false

  defp conforms?(term, {:type, _, :list, [element]}, types),
    do: is_list(term) and Enum.all?(term, &conforms?(&1, element, types))

  defp conforms?(term, {:type, _, :list, []}, _types), do: is_list(term)
  defp conforms?(term, {:type, _, nil, []}, _types), do: term === []
  defp conforms?(term, {:type, _, :map, :any}, _types), do: is_map(term) and not is_struct(term)

  defp conforms?(term, {:type, _, :map, fields}, types)
       when is_map(term) and not is_struct(term) do
    exact = for {:type, _, :map_field_exact, [{:atom, _, key}, type]} <- fields, do: {key, type}
    optional = for {:type, _, :map_field_assoc, [key, value]} <- fields, do: {key, value}

    Enum.all?(exact, fn {key, type} ->
      Map.has_key?(term, key) and conforms?(Map.fetch!(term, key), type, types)
    end) and
      Enum.all?(Map.drop(term, Keyword.keys(exact)), fn {key, value} ->
        Enum.any?(optional, fn {key_type, value_type} ->
          conforms?(key, key_type, types) and conforms?(value, value_type, types)
        end)
      end)
  end

  defp conforms?(_term, {:type, _, :map, _fields}, _types), do: false
  defp conforms?(term, {:type, _, :atom, []}, _types), do: is_atom(term)
  defp conforms?(term, {:type, _, :boolean, []}, _types), do: is_boolean(term)
  defp conforms?(term, {:type, _, :integer, []}, _types), do: is_integer(term)

  defp conforms?(term, {:type, _, :non_neg_integer, []}, _types),
    do: is_integer(term) and term >= 0

  defp conforms?(term, {:type, _, :pos_integer, []}, _types), do: is_integer(term) and term > 0
  defp conforms?(term, {:type, _, :binary, [_, _]}, _types), do: is_binary(term)
  defp conforms?(term, {:type, _, :binary, []}, _types), do: is_binary(term)

  defp conforms?(term, {:type, _, :range, [low, high]}, types),
    do: is_integer(term) and term >= value(low, types) and term <= value(high, types)

  defp conforms?(_term, type, _types),
    do: raise(ArgumentError, "the machine's types may not use #{inspect(type)}")

  defp value({:integer, _, value}, _types), do: value
  defp value({:op, _, :-, {:integer, _, value}}, _types), do: -value
end
