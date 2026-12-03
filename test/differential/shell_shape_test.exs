defmodule Lasso.Test.Differential.ShellShapeTest do
  @moduledoc """
  The request shell, read from its compiled module, has one loop: it calls the request machine
  at one site and performs, at one site each, only the commands that call returned. A shell
  that took a decision back from the machine would need a second call site or a command the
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

  test "the loop performs each command the machine returned, at one site each" do
    forms = forms(@shell)

    sites =
      for {:function, _, name, arity, _} = form <- forms,
          {:local, callee, callee_arity} <- calls(form),
          {callee, callee_arity} in [perform: 2, effect: 2, run: 2],
          do: {{callee, callee_arity}, {name, arity}}

    assert Enum.sort(sites) == [
             {{:effect, 2}, {:run, 2}},
             {{:perform, 2}, {:run, 2}},
             {{:run, 2}, {:run, 2}},
             {{:run, 2}, {:walk, 2}}
           ]

    [{:function, _, :walk, 2, [walk]}] = for {:function, _, :walk, 2, _} = f <- forms, do: f

    assert {:clause, _, [_observation, _shell], [],
            [
              {:match, _, {:tuple, _, [_state, {:var, _, commands}]},
               {:call, _, {:remote, _, {:atom, _, LassoCore.Request}, {:atom, _, :step}}, _}},
              {:call, _, {:atom, _, :run}, [{:var, _, commands}, _]}
            ]} = walk

    [{:function, _, :run, 2, runs}] = for {:function, _, :run, 2, _} = f <- forms, do: f

    for {:clause, _, [list, _shell], [], body} <- runs do
      head =
        case list do
          {:cons, _, {:var, _, head}, {nil, _}} -> head
          {:cons, _, {:var, _, head}, {:var, _, _tail}} -> head
        end

      performed =
        for {:local, callee, 2, [{:var, _, argument}, _]} <- calls_with_args(body),
            callee in [:perform, :effect],
            do: argument

      assert performed == [head]
    end
  end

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
