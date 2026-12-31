Code.require_file("workload.exs", __DIR__)

defmodule RequestCost.CertifyTest do
  use ExUnit.Case
  alias RequestCost.Workload

  @apps [:lasso, :lasso_core, :lasso_shared]

  @tag timeout: :timer.minutes(90)
  test "alternating builds meet the CPU bars" do
    candidate = Path.join(Mix.Project.build_path(), "lib")
    baseline = System.fetch_env!("LASSO_CERT_BASE")
    samples = String.to_integer(System.get_env("LASSO_CERT_BLOCK_SAMPLES", "6250"))

    counter =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        {:line, 128},
        {:args, [Path.join(__DIR__, "cpu_counter.py"), System.pid()]}
      ])

    try do
      results =
        for pair <- 1..8,
            {side, path} <- order(pair, baseline, candidate),
            {scenario, values} <- block(path, counter, samples),
            reduce: %{} do
          results -> Map.update(results, {side, scenario}, values, &(values ++ &1))
        end

      bars =
        for {metric, percentile, limit} <- [{:median, 0.5, 0.03}, {:p99, 0.99, 0.05}] do
          comparisons =
            for scenario <- [:read, :failover] do
              base = quantile(Map.fetch!(results, {:baseline, scenario}), percentile)
              head = quantile(Map.fetch!(results, {:candidate, scenario}), percentile)
              {scenario, base, head, head / base - 1}
            end

          pass? = Enum.all?(comparisons, fn {_, _, _, delta} -> delta <= limit end)

          details =
            Enum.map_join(comparisons, ", ", fn {scenario, base, head, delta} ->
              "#{scenario} #{base}ns → #{head}ns (#{Float.round(delta * 100, 2)}%)"
            end)

          IO.puts("CPU #{metric} #{if pass?, do: "PASS", else: "FAIL"}: #{details}")
          pass?
        end

      assert Enum.all?(bars)
    after
      Port.close(counter)
    end
  end

  defp order(pair, baseline, candidate) do
    sides = [baseline: baseline, candidate: candidate]
    if rem(pair, 2) == 1, do: sides, else: Enum.reverse(sides)
  end

  defp block(path, counter, samples) do
    switch_build!(path)

    Workload.with_fixture(fn fixture ->
      for scenario <- [:read, :failover] do
        for _ <- 1..50 do
          Workload.prepare(scenario, fixture)
          Workload.request(scenario, fixture)
        end

        initial = {Workload.calls(fixture.primary), Workload.calls(fixture.alternate)}

        values =
          for _ <- 1..samples do
            Workload.prepare(scenario, fixture)
            start = cpu(counter)
            Workload.request(scenario, fixture)
            cpu(counter) - start
          end

        Workload.verify_attempts!(scenario, fixture, initial, samples)
        {scenario, values}
      end
    end)
  end

  defp switch_build!(path) do
    loaded = Enum.filter(@apps, &Application.spec/1)
    modules = Enum.flat_map(loaded, &Application.spec(&1, :modules))
    {fixtures, previous} = Enum.split_with(modules, &support_module?/1)
    env = Application.get_all_env(:lasso)

    for app <- loaded do
      :ok = Application.stop(app)
      :ok = Application.unload(app)
    end

    for module <- previous, :code.is_loaded(module) != false do
      true = :code.soft_purge(module)
      true = :code.delete(module)
      true = :code.soft_purge(module)
    end

    # A baseline from before a project was split out keeps its modules in :lasso.
    dependencies = Keyword.fetch!(app_properties!(path, :lasso), :applications)

    for app <- @apps, app == :lasso or app in dependencies do
      properties = app_properties!(path, app)
      current = Keyword.fetch!(properties, :modules) |> Enum.reject(&support_module?/1)

      for module <- current do
        beam = Path.join([path, "#{app}", "ebin", Atom.to_string(module)])
        {:module, ^module} = :code.load_abs(String.to_charlist(beam))
      end

      listed = if app == :lasso, do: current ++ fixtures, else: current
      :ok = :application.load({:application, app, Keyword.put(properties, :modules, listed)})
    end

    Application.put_all_env(lasso: env)
    {:ok, _} = Application.ensure_all_started(:lasso)
  end

  defp app_properties!(path, app) do
    file = Path.join([path, "#{app}", "ebin", "#{app}.app"])
    {:ok, [{:application, ^app, properties}]} = :file.consult(String.to_charlist(file))
    properties
  end

  defp support_module?(module),
    do:
      String.starts_with?(Atom.to_string(module), ["Elixir.Lasso.Test.", "Elixir.Lasso.Testing."])

  defp cpu(counter) do
    true = Port.command(counter, "\n")

    receive do
      {^counter, {:data, {:eol, value}}} -> String.to_integer(value)
      {^counter, {:exit_status, status}} -> raise "CPU counter exited with status #{status}"
    after
      5_000 -> raise "CPU counter timed out"
    end
  end

  defp quantile(values, percentile),
    do: values |> Enum.sort() |> Enum.at(ceil(length(values) * percentile) - 1)
end
