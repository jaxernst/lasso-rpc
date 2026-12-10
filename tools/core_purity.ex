defmodule LassoCore.Purity do
  @moduledoc """
  Compile tracer that keeps the request core free of effects.

  A module under `LassoCore.` lives in `lib/lasso_core/`, and every module defined there is
  under `LassoCore.`. A core module may call other core modules and the functions listed
  below, each by name and arity. Only the public Outcome data type may define a struct.
  A core module may not name any other module, define a
  protocol, call a function value, call a module only known at runtime (including field
  access on a value that might be a module), catch or throw, receive a message, or declare a
  load or compilation hook. A violation fails the build.

  Core code is checked statically. No listed function dispatches on a protocol or calls a
  function found in its data, so the core can neither call nor dispatch on its inputs. The list
  is trusted for well-typed arguments: some listed functions warn or inspect a misused argument
  before raising. Code in a module attribute runs at compile time and is not walked.

  The list holds only what the core needs. Clock, process, table, configuration, logging,
  telemetry, randomness, atom creation, term-order sorting and open protocol conversion
  (`inspect`, `to_string`, interpolation) stay out of it.

  Each core module records this file as an external resource, so editing the tracer
  recompiles and rechecks the whole core.

  The tracer sees only what the compiler traces, so `Mix.Tasks.Compile.CorePurity` checks the
  compiled modules too: every module named under `LassoCore.` was compiled from
  `lib/lasso_core/`, every module compiled from there is named under it, and a core module's
  compiled code calls only the functions allowed here and the Erlang functions they compile
  to. A module created at compile time from a shell file, or a comprehension's enumeration
  that expansion leaves for later passes, reaches only this check. The same task requires each
  file in `lib/lasso_core/` to hold one `defmodule` and nothing beside it, since code at file
  scope runs outside any module the tracer checks.
  """

  @namespace "Elixir.LassoCore."
  @folders ["lib/lasso_core/"]

  @language [
    {Kernel, :@, 1},
    {Kernel, :def, 1},
    {Kernel, :def, 2},
    {Kernel, :defp, 2},
    {Kernel, :defmacro, 2},
    {Kernel, :if, 2},
    {Kernel, :and, 2},
    {Kernel, :or, 2},
    {Kernel, :not, 1},
    {Kernel, :in, 2},
    {Kernel, :match?, 2},
    {Kernel, :|>, 2},
    {Kernel, :||, 2},
    {Kernel, :<>, 2},
    {Kernel, :sigil_r, 2},
    {Kernel, :sigil_w, 2},
    {Kernel, :==, 2},
    {Kernel, :!=, 2},
    {Kernel, :<, 2},
    {Kernel, :<=, 2},
    {Kernel, :>, 2},
    {Kernel, :>=, 2},
    {Kernel, :+, 2},
    {Kernel, :-, 1},
    {Kernel, :-, 2},
    {Kernel, :*, 2},
    {Kernel, :/, 2},
    {Kernel, :div, 2},
    {Kernel, :trunc, 1},
    {Kernel, :max, 2},
    {Kernel, :min, 2},
    {Kernel, :++, 2},
    {Kernel, :--, 2},
    {Kernel, :=~, 2},
    {Kernel, :elem, 2},
    {Kernel, :byte_size, 1},
    {Kernel, :binary_part, 3},
    {Kernel, :is_binary, 1},
    {Kernel, :is_integer, 1},
    {Kernel, :is_list, 1},
    {Kernel, :is_map, 1},
    {Kernel, :is_number, 1},
    {Kernel, :length, 1},
    {:erlang, :"=:=", 2},
    {:erlang, :andalso, 2},
    {:erlang, :orelse, 2},
    {:erlang, :element, 2},
    {:erlang, :error, 1}
  ]

  # Higher-order list functions, which take their function first. The function must be a
  # literal `fn`, a capture of a local function or a capture of an allowed function that is
  # not itself listed here, so a callback can never call a function from data.
  @callbacks [
    {:lists, :all, 2},
    {:lists, :any, 2},
    {:lists, :filter, 2},
    {:lists, :flatmap, 2},
    {:lists, :foldl, 3},
    {:lists, :map, 2},
    {:lists, :search, 2},
    {:lists, :sort, 2},
    {:lists, :uniq, 2}
  ]

  @values @callbacks ++
            [
              {List, :delete, 2},
              {:lists, :member, 2},
              {:lists, :min, 1},
              {:lists, :nth, 2},
              {:lists, :reverse, 2},
              {:lists, :sublist, 2},
              {:lists, :sum, 1},
              {:lists, :uniq, 1},
              {:lists, :zip, 2},
              {Map, :fetch!, 2},
              {Map, :get, 2},
              {Map, :get, 3},
              {Map, :has_key?, 2},
              {Map, :put, 3},
              {Map, :values, 1},
              {Integer, :to_string, 1},
              {:math, :log, 1},
              {:math, :pow, 2},
              {String, :contains?, 2},
              {String, :downcase, 1},
              {String, :pad_trailing, 3},
              {String, :slice, 3},
              {String, :split, 2},
              {String, :to_integer, 1},
              {String, :trim_leading, 2},
              {Regex, :compile!, 2},
              {Regex, :match?, 2},
              {Regex, :run, 2},
              {Regex, :run, 3},
              {Base, :decode16, 2},
              {:binary, :decode_unsigned, 1},
              {Record, :defrecord, 2},
              {Record, :__access__, 4},
              {Record, :__access__, 5},
              {Record, :__record__, 5}
            ]

  @compiler [
    {Module, :__put_attribute__, 5},
    {Module, :__get_attribute__, 4},
    {Module, :compile_definition_attributes, 6},
    {Kernel.Typespec, :deftypespec, 6},
    {:elixir_def, :store_definition, 3},
    {:elixir_utils, :noop, 0},
    {:elixir_env, :to_caller, 1}
  ]

  # Erlang functions the allowed calls and operators compile to, and the module info functions
  # every module defines. A compiled core module may import only these, the allowed functions
  # and other core modules, which also covers code the expansion leaves for later passes, such
  # as a comprehension's enumeration.
  @compiled [
    {:erlang, :+, 2},
    {:erlang, :-, 2},
    {:erlang, :*, 2},
    {:erlang, :++, 2},
    {:erlang, :div, 2},
    {:erlang, :==, 2},
    {:erlang, :"=/=", 2},
    {:erlang, :"/=", 2},
    {:erlang, :<, 2},
    {:erlang, :>, 2},
    {:erlang, :>=, 2},
    {:erlang, :not, 1},
    {:erlang, :max, 2},
    {:erlang, :min, 2},
    {:erlang, :is_binary, 1},
    {:erlang, :is_map, 1},
    {:erlang, :is_tuple, 1},
    {:erlang, :length, 1},
    {:erlang, :byte_size, 1},
    {:erlang, :binary_part, 3},
    {:erlang, :binary_to_integer, 1},
    {:erlang, :integer_to_binary, 1},
    {:erlang, :map_get, 2},
    {:erlang, :is_map_key, 2},
    {:erlang, :get_module_info, 1},
    {:erlang, :get_module_info, 2},
    {:maps, :values, 1},
    {:lists, :reverse, 1}
  ]

  @allowed MapSet.new(@language ++ @values ++ @compiler)
  @imports MapSet.union(@allowed, MapSet.new(@compiled))
  @callback_set MapSet.new(@callbacks)
  @modules MapSet.new(@language ++ @values ++ @compiler, &elem(&1, 0))
  @hooks [:on_load, :before_compile, :after_compile]

  # General Elixir habits reach for these, so their violations say what the core uses instead.
  @dispatching [Enum, Stream, MapSet, Keyword, Enumerable, Collectable, Inspect, String.Chars]
  @dispatching_kernel [:inspect, :to_string, :defstruct, :defprotocol, :defimpl]
  @plain_data "\ncore code uses plain maps, tagged tuples, records and `:lists` with static " <>
                "callbacks (a literal `fn` or a local capture)"

  @doc "Every function and macro a core module may call, by module, name and arity."
  def allowed, do: @allowed

  @doc false
  def trace(event, %Macro.Env{module: module} = env) when is_atom(module) and module != nil do
    cond do
      core?(module) ->
        ensure_resource(env)
        check(event, env)

      match?({:on_module, _, _}, event) and core_file?(env.file) ->
        violation(
          "is defined in #{Enum.join(@folders, ", ")} outside the core namespace",
          [],
          env
        )

      true ->
        :ok
    end
  end

  def trace(_event, _env), do: :ok

  @doc "Each way a compiled module, given as a beam file or its bytes, breaks the core's rules."
  def compiled_violations(beam) do
    {:ok, {module, [compile_info: info]}} = :beam_lib.chunks(beam, [:compile_info])
    source = info |> Keyword.get(:source, ~c"") |> List.to_string()

    case {core?(module), core_file?(source)} do
      {true, true} ->
        Enum.map(forbidden_imports(beam), &"#{inspect(module)} #{&1}")

      {true, false} ->
        ["#{inspect(module)} is compiled from #{source}, outside #{Enum.join(@folders, ", ")}"]

      {false, true} ->
        [
          "#{inspect(module)} is compiled from #{Enum.join(@folders, ", ")} outside the core namespace"
        ]

      {false, false} ->
        []
    end
  end

  defp forbidden_imports(beam) do
    {:ok, {core_module, [imports: imports]}} = :beam_lib.chunks(beam, [:imports])

    for {module, name, arity} = import <- imports,
        not core?(module) and not MapSet.member?(@imports, import),
        not (core_module == LassoCore.Outcome and import == {Enum, :reduce, 3}),
        do: "compiles to a call to #{inspect(module)}.#{name}/#{arity}#{hint(module, name)}"
  end

  @doc "Each way a core source file's text holds more than one module definition."
  def source_violations(text) do
    case Code.string_to_quoted!(text) do
      {:defmodule, _meta, [_name, [do: _body]]} -> []
      _forms -> ["holds code beside its one defmodule"]
    end
  end

  @doc "Whether a module belongs to the request core."
  def core?(module), do: String.starts_with?(Atom.to_string(module), @namespace)

  @doc "Whether a source file lives in the core folder."
  def core_file?(file), do: String.starts_with?(Path.relative_to_cwd(file), @folders)

  @doc false
  def source_files do
    Enum.flat_map(@folders, &Path.wildcard(Path.join(&1, "**/*.ex")))
  end

  defp check({:imported_macro, _, Kernel, :defstruct, 1}, %{module: LassoCore.Outcome}),
    do: :ok

  # Kernel emits these compile-time calls while defining the public data type.
  defp check({:alias_reference, _, module}, %{module: LassoCore.Outcome, function: nil})
       when module in [Kernel.Utils, Protocol],
       do: :ok

  defp check({:remote_function, _, Kernel.Utils, :defstruct, 4}, %{
         module: LassoCore.Outcome,
         function: nil
       }),
       do: :ok

  defp check({:remote_function, _, Protocol, :__derive__, 3}, %{
         module: LassoCore.Outcome,
         function: nil
       }),
       do: :ok

  defp check({:remote_macro, _, :elixir_bootstrap, :def, 2}, %{
         module: LassoCore.Outcome,
         function: nil
       }),
       do: :ok

  defp check({:remote_function, _, Kernel.Utils, :announce_struct, 1}, %{
         module: LassoCore.Outcome,
         function: nil
       }),
       do: :ok

  defp check({:alias_reference, _, Enum}, %{module: LassoCore.Outcome, function: {:__struct__, 1}}),
       do: :ok

  defp check({:remote_function, _, Enum, :reduce, 3}, %{
         module: LassoCore.Outcome,
         function: {:__struct__, 1}
       }),
       do: :ok

  defp check({kind, meta, module, name, arity}, env)
       when kind in [:remote_function, :remote_macro, :imported_function, :imported_macro] do
    if core?(module) or MapSet.member?(@allowed, {module, name, arity}),
      do: :ok,
      else: violation("calls #{inspect(module)}.#{name}/#{arity}#{hint(module, name)}", meta, env)
  end

  defp check({:alias_reference, meta, module}, env), do: reference(module, meta, env)
  defp check({:alias_expansion, meta, _as, module}, env), do: reference(module, meta, env)
  defp check({:alias, meta, module, _as, _opts}, env), do: reference(module, meta, env)

  defp check({kind, meta, module, _opts}, env) when kind in [:import, :require],
    do: reference(module, meta, env)

  defp check({:struct_expansion, _, LassoCore.Outcome, _keys}, %{module: LassoCore.Outcome}),
    do: :ok

  defp check({:struct_expansion, meta, module, _keys}, env),
    do: violation("builds a #{inspect(module)} struct" <> @plain_data, meta, env)

  defp check({:on_module, bytecode, _ignore}, env) do
    unless core_file?(env.file),
      do: violation("is defined outside #{Enum.join(@folders, ", ")}", [], env)

    for description <- forbidden_imports(bytecode), do: violation(description, [], env)

    for hook <- @hooks,
        Module.get_attribute(env.module, hook) not in [nil, []],
        do: violation("declares @#{hook}", [], env)

    definitions(env)
  end

  defp check(_event, _env), do: :ok

  defp reference(module, meta, env) do
    if core?(module) or MapSet.member?(@modules, module),
      do: :ok,
      else: violation("references #{inspect(module)}#{hint(module, nil)}", meta, env)
  end

  defp hint(module, _name) when module in @dispatching, do: @plain_data
  defp hint(Kernel, name) when name in @dispatching_kernel, do: @plain_data
  defp hint(_module, _name), do: ""

  # Mix recompiles a module when one of its external resources changes.
  defp ensure_resource(%Macro.Env{module: module, function: nil}) do
    if Module.open?(module) and
         __ENV__.file not in Module.get_attribute(module, :external_resource, []),
       do: Module.put_attribute(module, :external_resource, __ENV__.file)
  end

  defp ensure_resource(_env), do: :ok

  # Constructs the tracer has no event for, read from the expanded definitions.
  defp definitions(%Macro.Env{module: module} = env) do
    for {name, arity} = definition <- Module.definitions_in(module),
        {:v1, kind, _meta, clauses} = Module.get_definition(module, definition),
        kind in [:def, :defp],
        {_meta, args, guards, body} <- clauses do
      Macro.prewalk([args, guards, body], &construct(&1, "#{name}/#{arity}", env))
    end

    :ok
  end

  defp construct({form, meta, _} = node, where, env) when form in [:try, :receive] do
    violation("uses #{form} in #{where}", meta, env)
    node
  end

  defp construct({{:., meta, [module, name]}, _, [callback | args]} = node, where, env)
       when is_atom(module) do
    if MapSet.member?(@callback_set, {module, name, length(args) + 1}) and
         not static_callback?(callback),
       do:
         violation(
           "passes #{inspect(module)}.#{name} a function that is not a literal fn or a capture " <>
             "of a named function in #{where}",
           meta,
           env
         )

    node
  end

  defp construct({{:., meta, [callee]}, _, _} = node, where, env) do
    violation("calls a function value #{Macro.to_string(callee)} in #{where}", meta, env)
    node
  end

  defp construct({{:., meta, [callee, name]}, _, _} = node, where, env)
       when not is_atom(callee) do
    violation("calls #{name} on a runtime value in #{where}", meta, env)
    node
  end

  defp construct(node, _where, _env), do: node

  defp static_callback?({:fn, _meta, _clauses}), do: true

  defp static_callback?({:&, _, [{:/, _, [{name, _, context}, arity]}]})
       when is_atom(name) and is_atom(context) and is_integer(arity),
       do: true

  defp static_callback?({:&, _, [{:/, _, [{{:., _, [module, name]}, _, []}, arity]}]})
       when is_atom(module) and is_atom(name) and is_integer(arity),
       do:
         core?(module) or
           (MapSet.member?(@allowed, {module, name, arity}) and
              not MapSet.member?(@callback_set, {module, name, arity}))

  defp static_callback?(_callback), do: false

  defp violation(description, meta, env) do
    raise CompileError,
      file: env.file,
      line: Keyword.get(meta, :line, env.line),
      description: "the request core must stay pure: #{inspect(env.module)} #{description}"
  end
end

defmodule Mix.Tasks.Compile.CorePurity do
  @moduledoc "Checks the compiled modules against `LassoCore.Purity`'s placement and call rules."
  use Mix.Task.Compiler

  @impl true
  def run(_args) do
    compiled =
      for beam <- Path.wildcard(Path.join(Mix.Project.compile_path(), "*.beam")),
          message <- LassoCore.Purity.compiled_violations(String.to_charlist(beam)),
          do: {beam, message}

    sources =
      for source <- LassoCore.Purity.source_files(),
          message <- LassoCore.Purity.source_violations(File.read!(source)),
          do: {source, "#{source} #{message}"}

    diagnostics =
      for {file, message} <- compiled ++ sources do
        %Mix.Task.Compiler.Diagnostic{
          compiler_name: "core_purity",
          file: file,
          message: "the request core must stay pure: " <> message,
          position: nil,
          severity: :error
        }
      end

    Enum.each(diagnostics, &Mix.shell().error(&1.message))
    if diagnostics == [], do: {:noop, []}, else: {:error, diagnostics}
  end
end
