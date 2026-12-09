defmodule LassoCore.ShellShapeTest do
  @moduledoc """
  The request shell, read from its compiled modules: the runner steps the Engine at one site,
  and the shell completes, renders and accounts for a request at fixed boundaries.
  """
  use ExUnit.Case, async: true

  @shell Lasso.RPC.RequestPipeline

  test "the runner has one Engine step call site" do
    engine = {LassoCore.Engine, :step, 4}

    sites =
      for {:function, _, name, arity, _} = form <- forms(Lasso.RPC.RequestRunner),
          call <- calls(form),
          call == engine,
          do: {name, arity}

    assert sites == [{:step, 2}]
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
    assert [{:function, _, :decline, 2, [clause]}] =
             for(
               {:function, _, :decline, 2, _} = form <- forms(Lasso.RPC.RequestRunner),
               do: form
             )

    assert [{Lasso.RPC.NullRecovery, :decision, 2}, {:local, :caller_gone?, 1} | _] =
             calls(clause)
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

  test "the shell reads request accounting through RequestContext" do
    exceptions = %{
      "lib/lasso/core/request/request_pipeline.ex" => [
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

  defp variable({:var, _, name}), do: name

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
