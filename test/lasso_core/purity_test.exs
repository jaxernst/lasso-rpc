defmodule LassoCore.PurityTest do
  use ExUnit.Case, async: false

  @file_in_core "lasso_core/lib/lasso_core/planted.ex"

  @planted %{
    "calls Process" => "def f, do: Process.sleep(1)",
    "reads an ETS table" => "def f, do: :ets.lookup(:table, :key)",
    "reads a persistent term" => "def f, do: :persistent_term.get(:key)",
    "reads the system clock" => "def f, do: System.monotonic_time()",
    "reads the clock through :erlang" => "def f, do: :erlang.monotonic_time(:microsecond)",
    "reads the calendar" => "def f, do: :erlang.date()",
    "reads the configuration" => "def f, do: Application.get_env(:lasso, :key)",
    "reads the configuration at compile time" =>
      "@x Application.compile_env(:lasso, :key, nil)\ndef f, do: @x",
    "reads the environment at compile time" => "@x System.get_env(\"KEY\")\ndef f, do: @x",
    "logs" => "require Logger\ndef f, do: Logger.info(\"x\")",
    "emits telemetry" => "def f, do: :telemetry.execute([:x], %{}, %{})",
    "starts a task" => "def f, do: Task.async(fn -> 1 end)",
    "uses Agent" => "use Agent",
    "calls a server" => "def f(pid), do: GenServer.call(pid, :x)",
    "sends a message" => "def f(pid), do: send(pid, :x)",
    "spawns" => "def f, do: spawn(fn -> :ok end)",
    "reads its own pid" => "def f, do: self()",
    "reads its node" => "def f, do: node()",
    "exits" => "def f, do: exit(:normal)",
    "receives a message" => "def f do\nreceive do\nx -> x\nend\nend",
    "receives through a macro" =>
      "require LassoCore.PlantedHooks\ndef f, do: LassoCore.PlantedHooks.wait()",
    "makes a reference" => "def f, do: make_ref()",
    "draws a random number" => "def f, do: :rand.uniform()",
    "picks a random element" => "def f(x), do: Enum.random(x)",
    "shuffles" => "def f(x), do: Enum.shuffle(x)",
    "takes random elements" => "def f(x), do: Enum.take_random(x, 1)",
    "creates an atom" => "def f(x), do: String.to_atom(x)",
    "sorts by term order" => "def f(x), do: Enum.sort(Map.keys(x))",
    "lists a map in iteration order" => "def f(x), do: :maps.to_list(x)",
    "uses MapSet" => "def f(x), do: MapSet.to_list(x)",
    "uses Keyword" => "def f(x), do: Keyword.get(x, :now)",
    "inspects" => "def f(x), do: inspect(x)",
    "converts through a protocol" => "def f(x), do: to_string(x)",
    "interpolates" => "def f(x), do: \"value \#{x}\"",
    "dispatches over a forged file struct" =>
      "def f, do: Enum.count(%{__struct__: File.Stream, path: \"unused\"})",
    "dispatches over a quoted file struct tag" =>
      ~S|def f, do: Enum.count(%{__struct__: :"Elixir.File.Stream", path: "unused"})|,
    "dispatches over a plain atom struct tag" =>
      "def f, do: Enum.count(%{__struct__: :probe_tag})",
    "dispatches over a core tag implemented in the shell" =>
      "def f, do: Enum.count(%{__struct__: LassoCore.ShellImplemented})",
    "dispatches to a shadowable built-in implementation" =>
      "def f, do: Enum.reduce(fn _, _ -> :unused end, 0, &+/2)",
    "looks up an existing atom" => "def f(x), do: String.to_existing_atom(x)",
    "creates an Erlang atom" => "def f(x), do: :erlang.binary_to_atom(x)",
    "looks up an existing Erlang atom" => "def f(x), do: :erlang.binary_to_existing_atom(x)",
    "constructs a module atom" => "def f(x), do: Module.concat(x)",
    "counts an enumerable" => "def f(x), do: Enum.count(x)",
    "maps through Enumerable" => "def f(x), do: Enum.map(x, &(&1 + 1))",
    "passes a function value as a callback" => "def f(g, x), do: :lists.map(g, x)",
    "passes a remote capture as a callback" => "def f(x), do: :lists.map(&System.get_env/1, x)",
    "passes a higher-order function as a callback" =>
      "def f(funs), do: :lists.foldl(&:lists.map/2, [1], funs)",
    "reads through Access" => "def f(x), do: x[:key]",
    "applies" => "def f(x), do: apply(x, :run, [])",
    "dispatches on a runtime module" => "def f(module), do: module.run()",
    "reads a field that may be a module call" => "def f(value), do: value.field",
    "calls a function value" => "def f(x), do: x.()",
    "captures a remote function" => "def f, do: &System.monotonic_time/0",
    "delegates" => "defdelegate now(), to: System, as: :monotonic_time",
    "imports" => "import System, only: [monotonic_time: 0]\ndef now, do: monotonic_time()",
    "aliases a module outside the core" => "alias Lasso.RPC.Channel",
    "names a module outside the core" => "def f, do: Lasso.RPC.Channel",
    "evaluates code" => "def f, do: Code.ensure_loaded?(Enum)",
    "catches" => "def f(x), do: (try do x catch v -> v end)",
    "rescues" => "def f(x), do: (try do x rescue e -> e end)",
    "throws" => "def f(x), do: throw(x)",
    "raises" => "def f, do: raise(ArgumentError)",
    "raises with a message" => "def f, do: raise(ArgumentError, \"no\")",
    "builds a struct" => "def f, do: %URI{}",
    "defines a struct" => "defstruct [:field]",
    "defines a protocol" => "defprotocol P do\ndef f(x)\nend",
    "implements a protocol" =>
      "defimpl String.Chars, for: List do\ndef to_string(_), do: \"list\"\nend",
    "nests a module" => "defmodule Nested do\ndef f, do: 1\nend",
    "declares a load hook" => "@on_load :init\ndef init, do: :ok",
    "declares a before-compile hook" => "@before_compile LassoCore.PlantedHooks\ndef f, do: 1",
    "declares an after-compile hook" => "@after_compile LassoCore.PlantedHooks\ndef f, do: 1"
  }

  setup_all do
    tracers = Code.get_compiler_option(:tracers)
    Code.put_compiler_option(:tracers, [LassoCore.Purity])

    Code.compile_string(
      """
      defmodule LassoCore.PlantedHooks do
        defmacro __before_compile__(_env), do: quote(do: :ok)
        def __after_compile__(_env, _bytecode), do: :ok
        defmacro wait, do: quote(do: receive(do: (message -> message)))
      end
      """,
      @file_in_core
    )

    on_exit(fn ->
      Code.put_compiler_option(:tracers, tracers)
      :code.purge(LassoCore.PlantedHooks)
      :code.delete(LassoCore.PlantedHooks)
    end)
  end

  test "the core project's build runs the purity tracer and the compiled-module check" do
    config = Mix.Project.in_project(:lasso_core, "lasso_core", fn _ -> Mix.Project.config() end)

    assert LassoCore.Purity in config[:elixirc_options][:tracers]
    assert :core_purity in config[:compilers]
    assert config[:version] == Mix.Project.config()[:version]
  end

  test "the shell's build runs the purity tracer and the compiled-module check" do
    assert LassoCore.Purity in Mix.Project.config()[:elixirc_options][:tracers]
    assert :core_purity in Mix.Project.config()[:compilers]
  end

  test "a pure core module compiles" do
    assert [{LassoCore.PlantedPure, _}] =
             Code.compile_string(
               """
               defmodule LassoCore.PlantedPure do
                 require Record
                 Record.defrecord(:send_command, [:attempt, :deadline])
                 @floor 25
                 @type attempt :: {:send_command, non_neg_integer(), integer()}

                 @spec next(non_neg_integer(), integer()) :: attempt()
                 def next(attempt, deadline), do: send_command(attempt: attempt + 1, deadline: deadline)
                 def allowed?(remaining), do: remaining >= @floor
                 def doubled(values), do: :lists.map(&(&1 * 2), values)
                 def kept(values), do: :lists.filter(&allowed?/1, values)
                 def deadline(%{deadline_us: deadline_us}), do: deadline_us
               end
               """,
               @file_in_core
             )
  after
    :code.purge(LassoCore.PlantedPure)
    :code.delete(LassoCore.PlantedPure)
  end

  for {{violation, body}, index} <- Enum.with_index(@planted) do
    test "a core module that #{violation} fails to compile" do
      module = "LassoCore.Planted#{unquote(index)}"

      assert_raise CompileError, ~r/the request core must stay pure/, fn ->
        Code.compile_string("defmodule #{module} do\n#{unquote(body)}\nend", @file_in_core)
      end
    end
  end

  test "a core module that calls Enum is told what to use instead" do
    error =
      assert_raise CompileError, fn ->
        Code.compile_string(
          "defmodule LassoCore.PlantedEnum do\ndef f(x), do: Enum.count(x)\nend",
          @file_in_core
        )
      end

    assert Exception.message(error) =~ "plain maps, tagged tuples, records and `:lists`"
  end

  test "the compiled-module check catches what the tracer never saw" do
    modules = [
      {LassoCore.Untraced, @file_in_core, "def f, do: :lists.map(&(&1 + 1), [1])"},
      {LassoCore.UntracedEffect, @file_in_core, "def f, do: Process.sleep(1)"},
      {LassoCore.UntracedOutside, "lib/lasso/untraced.ex", "def f, do: 1"},
      {Lasso.UntracedInside, @file_in_core, "def f, do: 1"}
    ]

    tracers = Code.get_compiler_option(:tracers)
    Code.put_compiler_option(:tracers, [])

    compiled =
      try do
        for {module, file, body} <- modules,
            {^module, beam} <-
              Code.compile_string("defmodule #{inspect(module)} do\n#{body}\nend", file),
            do: LassoCore.Purity.compiled_violations(beam)
      after
        Code.put_compiler_option(:tracers, tracers)

        for {module, _file, _body} <- modules do
          :code.purge(module)
          :code.delete(module)
        end
      end

    assert [[], [effect], [outside], [inside]] = compiled
    assert effect =~ "Process.sleep/1"
    assert outside =~ "outside lasso_core/lib/lasso_core/"
    assert inside =~ "outside the core namespace"
  end

  test "a core module outside the core project's folder fails to compile" do
    for {file, index} <- Enum.with_index(["lib/x.ex", "lib/lasso_core/misplaced.ex"]) do
      assert_raise CompileError, ~r/is defined outside lasso_core\/lib\/lasso_core\//, fn ->
        Code.compile_string("defmodule LassoCore.Misplaced#{index} do\ndef f, do: 1\nend", file)
      end
    end
  end

  test "a module in the core folder outside the core namespace fails to compile" do
    assert_raise CompileError, ~r/outside the core namespace/, fn ->
      Code.compile_string("defmodule Lasso.Misplaced do\ndef f, do: 1\nend", @file_in_core)
    end
  end

  test "a core file holds one module definition and nothing at file scope" do
    module = "defmodule LassoCore.Planted do\ndef f, do: 1\nend"

    assert LassoCore.Purity.source_violations(module) == []
    assert [_] = LassoCore.Purity.source_violations("_ = System.monotonic_time()\n" <> module)
    assert [_] = LassoCore.Purity.source_violations(module <> "\n" <> module)
  end

  test "a module outside the core is not checked" do
    assert [{Lasso.PlantedShell, _}] =
             Code.compile_string("defmodule Lasso.PlantedShell do\ndef f, do: self()\nend")
  after
    :code.purge(Lasso.PlantedShell)
    :code.delete(Lasso.PlantedShell)
  end

  test "every core module in the build comes from Elixir source in the core folder" do
    sources =
      for app <- [:lasso_core, :lasso_shared, :lasso],
          module <- Application.spec(app, :modules),
          source = to_string(module.module_info(:compile)[:source]),
          LassoCore.Purity.core?(module) or LassoCore.Purity.core_file?(source),
          do: {module, Path.relative_to_cwd(source)}

    assert sources != []

    for {module, source} <- sources do
      assert LassoCore.Purity.core?(module), "#{inspect(module)} is built from #{source}"
      assert LassoCore.Purity.core_file?(source), "#{inspect(module)} is built from #{source}"
      assert Path.extname(source) == ".ex", "#{inspect(module)} is built from #{source}"
    end
  end
end
