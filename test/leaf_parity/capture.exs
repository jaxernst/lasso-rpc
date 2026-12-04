defmodule LeafParity.Capture do
  @moduledoc """
  Traces every export of the given core modules while `record` runs, and keeps each distinct
  call with what it returned or raised and the case input it came from, up to `@cap` calls per
  function.
  """

  @cap 3_000

  def run(modules, record) do
    tracer = spawn(fn -> loop(%{stacks: %{}, calls: %{}, case: nil}) end)
    Process.put(:leaf_capture, tracer)
    spec = [{:_, [], [{:return_trace}, {:exception_trace}]}]

    for module <- modules,
        {name, arity} <- module.__info__(:functions),
        do: :erlang.trace_pattern({module, name, arity}, spec, [:local])

    :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    recorded = record.()
    :erlang.trace(self(), false, [:call])
    ref = :erlang.trace_delivered(self())

    receive do
      {:trace_delivered, _, ^ref} -> :ok
    end

    send(tracer, {:done, self()})

    receive do
      {:calls, calls} -> {recorded, calls}
    end
  end

  defp loop(state) do
    receive do
      {:trace, pid, :call, {m, f, args}} ->
        loop(
          update_in(
            state.stacks,
            &Map.update(&1, pid, [{m, f, args}], fn s -> [{m, f, args} | s] end)
          )
        )

      {:trace, pid, :return_from, _mfa, value} ->
        loop(pop(state, pid, {:ok, value}))

      {:trace, pid, :exception_from, _mfa, {class, reason}} ->
        loop(pop(state, pid, {:raise, class, raised(reason)}))

      {:case, position} ->
        loop(%{state | case: position})

      {:done, from} ->
        send(
          from,
          {:calls, Map.new(state.calls, fn {mfa, calls} -> {mfa, Map.values(calls)} end)}
        )
    end
  end

  defp raised(%{__exception__: true} = error), do: error.__struct__
  defp raised(reason), do: reason

  defp pop(state, pid, result) do
    [{m, f, args} | rest] = Map.fetch!(state.stacks, pid)
    state = put_in(state.stacks[pid], rest)
    mfa = {m, f, length(args)}
    key = :erlang.phash2(args, 4_294_967_296)
    calls = Map.get(state.calls, mfa, %{})

    case calls do
      %{^key => {args, result, cases}} when length(cases) < 4 ->
        put_in(state.calls[mfa], Map.put(calls, key, {args, result, [state.case | cases]}))

      %{^key => _} ->
        state

      _ when map_size(calls) >= @cap ->
        :erlang.trace_pattern(mfa, false, [:local])
        state

      _ ->
        %{
          state
          | calls: Map.put(state.calls, mfa, Map.put(calls, key, {args, result, [state.case]}))
        }
    end
  end
end
