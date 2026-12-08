defmodule LassoCore.ShellShapeTest do
  @moduledoc """
  The request shell, read from its compiled module, has one loop: it calls the request machine
  at one site and takes the effects, query and result from the step it returned. A shell
  that took a decision back from the machine would need a second call site or an action the
  machine did not return.
  """
  use ExUnit.Case, async: true

  @shell Lasso.RPC.RequestPipeline
  @machine {LassoCore.Request, :step, 2}

  test "only the shell's loop calls the request machine" do
    callers =
      for {module, forms} <- compiled(),
          {:function, _, name, arity, _} = form <- forms,
          remote_call <- calls(form),
          remote_call === @machine,
          do: {module, name, arity}

    assert callers == [{@shell, :walk, 2}]
  end

  test "the runner has one Engine step call site" do
    engine = {LassoCore.Engine, :step, 4}

    sites =
      for {:function, _, name, arity, _} = form <- forms(Lasso.RPC.RequestRunner),
          call <- calls(form),
          call == engine,
          do: {name, arity}

    assert sites == [{:step, 2}]
  end

  test "the loop takes effects, queries and results from the step" do
    forms = forms(@shell)

    sites =
      for {:function, _, name, arity, _} = form <- forms,
          {:local, callee, callee_arity} <- calls(form),
          {callee, callee_arity} in [query: 2, finish: 2, effect: 2, effects: 2],
          do: {{callee, callee_arity}, {name, arity}}

    assert Enum.sort(sites) == [
             {{:effect, 2}, {:effects, 2}},
             {{:effects, 2}, {:effects, 2}},
             {{:effects, 2}, {:walk, 2}},
             {{:effects, 2}, {:walk, 2}},
             {{:finish, 2}, {:walk, 2}},
             {{:query, 2}, {:walk, 2}}
           ]

    [{:function, _, :walk, 2, [walk]}] = for {:function, _, :walk, 2, _} = f <- forms, do: f

    assert {:clause, _, [_observation, _shell], [],
            [
              {:case, _,
               {:call, _, {:remote, _, {:atom, _, LassoCore.Request}, {:atom, _, :step}}, _},
               [await, done]}
            ]} = walk

    assert {:clause, _, [{:tuple, _, [{:atom, _, :await}, _, await_effects, query]}], [],
            await_body} = await

    assert {:clause, _,
            [{:tuple, _, [{:atom, _, :done}, done_effects, {:tuple, _, [_, result]}]}], [],
            done_body} = done

    assert [{:local, :query, 2, [_, _]}, {:local, :effects, 2, [_, _]}] =
             calls_with_args(await_body)

    assert [{:local, :finish, 2, [_, _]}, {:local, :effects, 2, [_, _]}] =
             calls_with_args(done_body)

    assert action_variables(await_body) == [variable(query), variable(await_effects)]
    assert action_variables(done_body) == [variable(result), variable(done_effects)]
  end

  test "the request completes its prepared answer at one boundary" do
    [{:function, _, :finish, 2, [prepared, finish]}] =
      for {:function, _, :finish, 2, _} = form <- forms(@shell), do: form

    assert {:clause, _, [_, shell], [], body} = prepared
    assert [{:local, :complete, 1, [answer]}] = calls_with_args(body)
    assert variable(answer) == variable(shell)

    assert {:clause, _, [outcome, shell], [], body} = finish

    assert [
             {:local, :complete, 1, [_]},
             {:local, :prepare_answer, 2, [prepared_outcome, prepared_shell]}
           ] = calls_with_args(body)

    assert variable(prepared_outcome) == variable(outcome)
    assert variable(prepared_shell) == variable(shell)
  end

  test "the missing-block decline reads only caller liveness after the decision writer" do
    assert [{:function, _, :query, 2, clauses}] =
             for({:function, _, :query, 2, _} = form <- forms(@shell), do: form)

    assert [body] =
             for(
               {:clause, _, [{:tuple, _, [{:atom, _, :decline_missing}, _]}, _], [], body} <-
                 clauses,
               do: body
             )

    assert calls(body) == [
             {Lasso.RPC.NullRecovery, :decision, 2},
             {:local, :walk, 2},
             {:local, :caller_status, 1}
           ]
  end

  test "the owner terminal renderer consumes the request's choice" do
    assert [{:function, _, :owner_terminal_error, 3, clauses}] =
             for({:function, _, :owner_terminal_error, 3, _} = form <- forms(@shell), do: form)

    assert {LassoCore.Request, :owner_terminal, 3} in calls(clauses)
    refute {LassoCore.Request.ErrorChoice, :owner_terminal, 2} in calls(clauses)
  end

  test "completion applies the core's chosen reason without rewriting or stepping again" do
    assert [{:function, _, :finalize_error, 3, clauses}] =
             for({:function, _, :finalize_error, 3, _} = form <- forms(@shell), do: form)

    assert [{:function, _, :error_openness, 3, guard}] =
             for({:function, _, :error_openness, 3, _} = form <- forms(@shell), do: form)

    assert {:local, :error_openness, 3} in calls(clauses)
    assert {LassoCore.Request, :completion_guard, 2} in calls(guard)
    refute {:local, :walk, 2} in calls(clauses ++ guard)
    refute {Lasso.RPC.RequestContext, :put_terminal_reason, 2} in calls(clauses ++ guard)
  end

  test "exhaustion renders the preliminary, profile and final choices in order" do
    assert [{:function, _, :prepare_answer, 2, clauses}] =
             for({:function, _, :prepare_answer, 2, _} = form <- forms(@shell), do: form)

    assert [{choices, body}] =
             for(
               {:clause, _, [{:tuple, _, [{:atom, _, :exhausted} | choices]}, _], [], body} <-
                 clauses,
               do: {Enum.take(choices, 3), body}
             )

    assert Enum.map(choices, &variable/1) ==
             for(
               {:local, :render_error, 3, [choice | _]} <- calls_with_args(body),
               do: variable(choice)
             )
  end

  test "the shell reads request accounting through RequestContext" do
    exceptions = %{
      "lib/lasso/core/request/request_pipeline.ex" => [
        :walk,
        :error_openness,
        :release_execution_payloads
      ]
    }

    consumers = [
      "lib/lasso/core/request/request_pipeline.ex",
      "lib/lasso/core/request/request_pipeline/observability.ex",
      "lib/lasso/core/request/stale_hedge.ex",
      "lib/lasso/core/request/transaction_confirmation.ex",
      "lib/lasso/core/request/missing_block.ex",
      "lib/lasso/core/selection/sibling_last.ex",
      "lib/lasso/core/support/gap_filler.ex",
      "lib/lasso/core/provider_knowledge/evidence.ex",
      "lib/lasso/observability/observability.ex",
      "lib/lasso/observability/tracing.ex"
    ]

    reads =
      for file <- consumers,
          ast =
            Macro.prewalk(Code.string_to_quoted!(File.read!(file)), fn
              {kind, _, [{name, _, _} | _]} = node when kind in [:def, :defp] ->
                if name in Map.get(exceptions, file, []), do: nil, else: node

              node ->
                node
            end),
          node <- Macro.prewalker(ast),
          match?({{:., _, [_, :request]}, _, []}, node) or
            (match?({:%{}, _, _}, node) and Keyword.has_key?(elem(node, 2), :request)),
          do: {file, Macro.to_string(node)}

    assert reads == []
  end

  defp action_variables(body) do
    for {:local, callee, _, [argument | _]} <- calls_with_args(body),
        callee in [:effects, :finish, :query],
        do: variable(argument)
  end

  defp variable({:var, _, name}), do: name

  defp compiled do
    for path <- :code.get_path(),
        to_string(path) =~ "lasso/ebin",
        file <- Path.wildcard(Path.join(to_string(path), "Elixir.*.beam")),
        module = file |> Path.basename(".beam") |> String.to_atom(),
        not String.starts_with?(Atom.to_string(module), "Elixir.LassoCore"),
        do: {module, forms(module)}
  end

  defp forms(module) do
    {:ok, {^module, [abstract_code: {:raw_abstract_v1, forms}]}} =
      :beam_lib.chunks(:code.which(module), [:abstract_code])

    forms
  end

  defp calls(form),
    do:
      for(
        {kind, callee, arity, _args} <- calls_with_args(form),
        do: if(kind == :local, do: {:local, callee, arity}, else: callee)
      )

  defp calls_with_args(term) do
    term
    |> collect([])
    |> Enum.reverse()
  end

  defp collect({:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args} = call, acc),
    do: collect_children(call, [{:remote, {m, f, length(args)}, length(args), args} | acc])

  defp collect({:call, _, {:atom, _, f}, args} = call, acc),
    do: collect_children(call, [{:local, f, length(args), args} | acc])

  defp collect(term, acc), do: collect_children(term, acc)

  defp collect_children(term, acc) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.reduce(acc, &collect/2)

  defp collect_children(term, acc) when is_list(term), do: Enum.reduce(term, acc, &collect/2)
  defp collect_children(_term, acc), do: acc
end
