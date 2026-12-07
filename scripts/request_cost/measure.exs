defmodule RequestCost.Measure do
  @moduledoc false

  # Install only in the measurement VM. The candidate's application and dependency binaries
  # on disk are unmodified. Profile the adapter entry points and the work they delegate.
  def install! do
    instrument(Plug.Cowboy.Handler, [{:init, 2, :root}])
    instrument(LassoWeb.RPCSocket, [{:handle_in, 2, :root}, {:handle_info, 2, :socket_info}])
    instrument(Lasso.Observability.Tracing, [{:wrap, 1, :child}])
    instrument(Lasso.Core.Request.ExecutionScope, [])
    instrument(Lasso.RPC.StaleHedge, [])
  end

  defp instrument(module, functions) do
    {^module, beam, file} = :code.get_object_code(module)

    {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(beam, [:abstract_code])

    forms =
      Enum.flat_map(forms, fn
        {:function, line, name, arity, clauses} = form ->
          case Enum.find(functions, &match?({^name, ^arity, _}, &1)) do
            {^name, ^arity, kind} ->
              original = :"request_cost_original_#{name}"
              args = for n <- 1..arity, do: {:var, line, :"RequestCostArg#{n}"}
              call = {:call, line, {:atom, line, original}, args}
              fun = {:fun, line, {:clauses, [{:clause, line, [], [], [call]}]}}
              extra = if kind == :socket_info, do: Enum.take(args, 1), else: []
              wrapped = remote(line, kind, extra ++ [fun])

              [
                {:function, line, name, arity, [{:clause, line, args, [], [wrapped]}]},
                {:function, line, original, arity, clauses}
              ]

            nil ->
              [rewrite_spawn(form)]
          end

        form ->
          [form]
      end)

    {:ok, ^module, updated, _warnings} = :compile.forms(forms, [:return, :binary])
    {:module, ^module} = :code.load_binary(module, file, updated)
  end

  defp rewrite_spawn({:call, line, {:atom, _, :spawn}, [fun]}),
    do: {:call, line, {:atom, line, :spawn}, [remote(line, :child_function, [fun])]}

  defp rewrite_spawn({:call, line, {:remote, _, {:atom, _, module}, {:atom, _, name}}, [fun]})
       when {module, name} in [{:erlang, :spawn}, {Task, :start}],
       do:
         {:call, line, {:remote, line, {:atom, line, module}, {:atom, line, name}},
          [remote(line, :child_function, [fun])]}

  defp rewrite_spawn(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&rewrite_spawn/1) |> List.to_tuple()

  defp rewrite_spawn(term) when is_list(term), do: Enum.map(term, &rewrite_spawn/1)
  defp rewrite_spawn(term), do: term

  defp remote(line, name, args),
    do: {:call, line, {:remote, line, {:atom, line, __MODULE__}, {:atom, line, name}}, args}

  def root(fun) do
    case :ets.lookup(__MODULE__, :active) do
      [{:active, session}] -> measure(session, fun)
      [] -> fun.()
    end
  end

  def socket_info({:rpc_item_result, _, _, _}, fun), do: root(fun)
  def socket_info(_message, fun), do: fun.()

  def child(fun), do: child_function(fun.())

  def child_function(fun) do
    case Process.get(__MODULE__) do
      nil -> fun
      session -> fn -> measure(session, fun) end
    end
  end

  defp measure(session, fun) do
    Process.put(__MODULE__, session)
    :ets.update_counter(__MODULE__, :running, 1)
    1 = :trace.process(session, self(), true, [:call, :silent])
    {:reductions, before} = Process.info(self(), :reductions)

    try do
      fun.()
    after
      {:reductions, after_call} = Process.info(self(), :reductions)
      1 = :trace.process(session, self(), false, [:call, :silent])
      :ets.update_counter(__MODULE__, :reductions, after_call - before)
      Process.delete(__MODULE__)
      :ets.update_counter(__MODULE__, :running, -1)
    end
  end

  def sample(fun) do
    session = :trace.session_create(:request_cost, self(), [])
    :trace.function(session, :on_load, true, [:call_memory])
    :trace.function(session, {:_, :_, :_}, true, [:call_memory])
    :ets.insert(__MODULE__, [{:reductions, 0}, {:running, 0}, {:active, session}])

    try do
      fun.()
      await_owners()
      :ets.delete(__MODULE__, :active)
      [{:reductions, reductions}] = :ets.lookup(__MODULE__, :reductions)

      words =
        for {module, _} <- :code.all_loaded(),
            {name, arity} <- module.module_info(:functions),
            {:call_memory, allocations} <- [
              :trace.info(session, {module, name, arity}, :call_memory)
            ],
            is_list(allocations),
            {_pid, _calls, words} <- allocations,
            reduce: 0 do
          total -> total + words
        end

      true = reductions > 0 and words > 0
      %{reductions: reductions, words: words}
    after
      :ets.delete(__MODULE__, :active)
      :trace.session_destroy(session)
    end
  end

  defp await_owners do
    case :ets.lookup(__MODULE__, :running) do
      [{:running, 0}] ->
        :ok

      _ ->
        Process.sleep(1)
        await_owners()
    end
  end
end
