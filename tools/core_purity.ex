defmodule LassoCore.Purity do
  @moduledoc """
  Compile tracer that keeps the request core free of effects.

  Every module under `LassoCore.` may call only other core modules and a short list of pure
  standard modules. It may not name any other module, define a struct, read a clock, touch a
  process, a table or the configuration, log, emit telemetry, receive a message or dispatch on a
  module only known at runtime. A violation fails the build.
  """

  @namespace "Elixir.LassoCore."

  @pure_modules [
    Kernel,
    Kernel.SpecialForms,
    Enum,
    List,
    Map,
    Integer,
    Tuple,
    Record,
    String,
    String.Chars,
    Regex,
    Access,
    ArgumentError,
    Base,
    :binary,
    :lists,
    :maps,
    :erlang
  ]

  @impure_functions [
    {Kernel, :self},
    {Kernel, :send},
    {Kernel, :spawn},
    {Kernel, :spawn_link},
    {Kernel, :spawn_monitor},
    {Kernel, :make_ref},
    {Kernel, :node},
    {Kernel, :apply},
    {Kernel, :exit},
    {Kernel, :dbg},
    {Kernel, :defstruct},
    {Kernel, :defexception},
    {Kernel, :defprotocol},
    {Kernel, :defimpl},
    {:erlang, :self},
    {:erlang, :send},
    {:erlang, :send_after},
    {:erlang, :start_timer},
    {:erlang, :cancel_timer},
    {:erlang, :read_timer},
    {:erlang, :spawn},
    {:erlang, :spawn_link},
    {:erlang, :spawn_monitor},
    {:erlang, :spawn_opt},
    {:erlang, :make_ref},
    {:erlang, :monotonic_time},
    {:erlang, :system_time},
    {:erlang, :time_offset},
    {:erlang, :timestamp},
    {:erlang, :now},
    {:erlang, :unique_integer},
    {:erlang, :put},
    {:erlang, :get},
    {:erlang, :erase},
    {:erlang, :get_keys},
    {:erlang, :process_flag},
    {:erlang, :process_info},
    {:erlang, :is_process_alive},
    {:erlang, :link},
    {:erlang, :unlink},
    {:erlang, :monitor},
    {:erlang, :demonitor},
    {:erlang, :exit},
    {:erlang, :register},
    {:erlang, :unregister},
    {:erlang, :whereis},
    {:erlang, :node},
    {:erlang, :nodes},
    {:erlang, :apply},
    {:erlang, :open_port},
    {:erlang, :statistics},
    {:erlang, :system_info},
    {:erlang, :garbage_collect},
    {:erlang, :group_leader},
    {:erlang, :halt},
    {:erlang, :display},
    {:erlang, :binary_to_atom},
    {:erlang, :list_to_atom},
    {String, :to_atom},
    {String, :to_existing_atom}
  ]

  @compiler_functions [
    {Module, :compile_definition_attributes},
    {Module, :__put_attribute__},
    {Module, :__get_attribute__}
  ]

  @compiler_modules [Module, Kernel.Typespec, :elixir_env, :elixir_def, :elixir_utils]

  @effect_ops [
    :loop_rec,
    :loop_rec_end,
    :wait,
    :wait_timeout,
    :recv_marker_reserve,
    :apply,
    :apply_last
  ]

  @doc false
  def trace(event, %Macro.Env{module: module} = env) when is_atom(module) and module != nil do
    if core?(module), do: check(event, env), else: :ok
  end

  def trace(_event, _env), do: :ok

  @doc "Whether a module belongs to the request core."
  def core?(module), do: String.starts_with?(Atom.to_string(module), @namespace)

  defp check({kind, meta, module, name, _arity}, env)
       when kind in [:remote_function, :remote_macro, :imported_function, :imported_macro],
       do: call(module, name, meta, env)

  defp check({kind, meta, module}, env) when kind in [:alias_reference],
    do: reference(module, meta, env)

  defp check({:struct_expansion, meta, module, _keys}, env), do: reference(module, meta, env)
  defp check({:alias_expansion, meta, _as, module}, env), do: reference(module, meta, env)
  defp check({:alias, meta, module, _as, _opts}, env), do: reference(module, meta, env)

  defp check({kind, meta, module, _opts}, env) when kind in [:import, :require],
    do: reference(module, meta, env)

  defp check({:on_module, bytecode, _ignore}, env), do: bytecode(bytecode, env)
  defp check(_event, _env), do: :ok

  defp call(module, name, meta, env) do
    cond do
      {module, name} in @compiler_functions ->
        :ok

      is_nil(env.function) and module in @compiler_modules ->
        :ok

      {module, name} in @impure_functions ->
        violation("calls #{name_of(module, name)}", meta, env)

      core?(module) or module in @pure_modules ->
        :ok

      true ->
        violation("calls #{name_of(module, name)}", meta, env)
    end
  end

  defp reference(module, meta, env) do
    if core?(module) or module in @pure_modules or module in @compiler_modules,
      do: :ok,
      else: violation("references #{inspect(module)}", meta, env)
  end

  defp bytecode(bytecode, env) do
    {:ok, {_, [imports: imports]}} = :beam_lib.chunks(bytecode, [:imports])

    Enum.each(imports, fn {module, name, _arity} ->
      if {module, name} in @impure_functions,
        do: violation("calls #{name_of(module, name)}", [], env)
    end)

    {:beam_file, _, _, _, _, functions} = :beam_disasm.file(bytecode)

    for {:function, name, arity, _entry, instructions} <- functions,
        not String.starts_with?(Atom.to_string(name), "MACRO-"),
        instruction <- instructions,
        is_tuple(instruction) and elem(instruction, 0) in @effect_ops do
      description =
        if elem(instruction, 0) in [:apply, :apply_last],
          do: "dispatches on a runtime module in #{name}/#{arity}",
          else: "receives a message in #{name}/#{arity}"

      violation(description, [], env)
    end

    :ok
  end

  defp name_of(module, name), do: "#{inspect(module)}.#{name}"

  defp violation(description, meta, env) do
    raise CompileError,
      file: env.file,
      line: Keyword.get(meta, :line, env.line),
      description: "the request core must stay pure: #{inspect(env.module)} #{description}"
  end
end
