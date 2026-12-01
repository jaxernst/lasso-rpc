defmodule LassoCore.PurityTest do
  use ExUnit.Case, async: false

  @planted %{
    "calls Process" => "def f, do: Process.sleep(1)",
    "reads an ETS table" => "def f, do: :ets.lookup(:table, :key)",
    "reads a persistent term" => "def f, do: :persistent_term.get(:key)",
    "reads the system clock" => "def f, do: System.monotonic_time()",
    "reads the clock through :erlang" => "def f, do: :erlang.monotonic_time(:microsecond)",
    "reads the configuration" => "def f, do: Application.get_env(:lasso, :key)",
    "logs" => "require Logger\ndef f, do: Logger.info(\"x\")",
    "emits telemetry" => "def f, do: :telemetry.execute([:x], %{}, %{})",
    "starts a task" => "def f, do: Task.async(fn -> 1 end)",
    "calls a server" => "def f(pid), do: GenServer.call(pid, :x)",
    "sends a message" => "def f(pid), do: send(pid, :x)",
    "spawns" => "def f, do: spawn(fn -> :ok end)",
    "reads its own pid" => "def f, do: self()",
    "receives a message" => "def f do\nreceive do\nx -> x\nend\nend",
    "makes a reference" => "def f, do: make_ref()",
    "draws a random number" => "def f, do: :rand.uniform()",
    "dispatches on a runtime module" => "def f(module), do: module.run()",
    "names a module outside the core" => "def f, do: Lasso.RPC.Channel",
    "aliases a module outside the core" => "alias Lasso.RPC.Channel",
    "builds a struct" => "def f, do: %URI{}",
    "defines a struct" => "defstruct [:field]"
  }

  setup do
    tracers = Code.get_compiler_option(:tracers)
    Code.put_compiler_option(:tracers, [LassoCore.Purity])
    on_exit(fn -> Code.put_compiler_option(:tracers, tracers) end)
  end

  test "the project build runs the purity tracer" do
    assert LassoCore.Purity in Mix.Project.config()[:elixirc_options][:tracers]
  end

  test "a pure core module compiles" do
    assert [{LassoCore.PlantedPure, _}] =
             Code.compile_string("""
             defmodule LassoCore.PlantedPure do
               require Record
               Record.defrecord(:send_command, [:attempt, :deadline])
               @floor 25
               @type attempt :: {:send_command, non_neg_integer(), integer()}

               @spec next([term()], integer()) :: attempt()
               def next(attempts, deadline), do: send_command(attempt: length(attempts), deadline: deadline)
               def allowed?(remaining), do: remaining >= @floor
               def total(values), do: values |> Enum.map(&(&1 * 2)) |> Enum.sum()
               def check!(value) when is_integer(value), do: value
               def check!(value), do: raise(ArgumentError, "not an integer: \#{value}")
             end
             """)
  after
    :code.purge(LassoCore.PlantedPure)
    :code.delete(LassoCore.PlantedPure)
  end

  for {{violation, body}, index} <- Enum.with_index(@planted) do
    test "a core module that #{violation} fails to compile" do
      module = "LassoCore.Planted#{unquote(index)}"

      assert_raise CompileError, ~r/the request core must stay pure/, fn ->
        Code.compile_string("defmodule #{module} do\n#{unquote(body)}\nend", "planted.ex")
      end
    end
  end

  test "a module outside the core is not checked" do
    assert [{Lasso.PlantedShell, _}] =
             Code.compile_string("defmodule Lasso.PlantedShell do\ndef f, do: self()\nend")
  after
    :code.purge(Lasso.PlantedShell)
    :code.delete(Lasso.PlantedShell)
  end
end
