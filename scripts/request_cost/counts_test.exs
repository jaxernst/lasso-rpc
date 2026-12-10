Code.require_file("measure.exs", __DIR__)
Code.require_file("workload.exs", __DIR__)

defmodule RequestCost.CountsTest do
  use ExUnit.Case
  alias RequestCost.{Measure, Workload}

  @windows 15

  @tag timeout: 120_000
  test "counts owned request work" do
    :ets.new(Measure, [:named_table, :public])
    Measure.install!()
    samples = String.to_integer(System.get_env("LASSO_COUNT_SAMPLES", "40"))

    counts =
      for scenario <- [:read, :failover, :pinned_failover, :batch, :websocket], into: %{} do
        counts =
          Workload.with_fixture(fn fixture ->
            for _ <- 1..30 do
              Workload.prepare(scenario, fixture)
              Workload.request(scenario, fixture)
            end

            initial = {Workload.calls(fixture.primary), Workload.calls(fixture.alternate)}

            windows =
              for _ <- 1..@windows do
                Measure.sample(fn ->
                  for _ <- 1..samples do
                    Workload.prepare(scenario, fixture)
                    Workload.request(scenario, fixture)
                  end
                end)
              end

            Workload.verify_attempts!(scenario, fixture, initial, @windows * samples)

            for metric <- [:reductions, :words], into: %{} do
              middle =
                windows
                |> Enum.map(&Map.fetch!(&1, metric))
                |> Enum.sort()
                |> Enum.at(div(@windows, 2))

              {metric, middle / samples}
            end
          end)

        {scenario, counts}
      end

    output = %{runtime: runtime(), shapes: counts}
    File.write!(System.fetch_env!("LASSO_COUNT_OUTPUT"), Jason.encode!(output))
  end

  defp runtime do
    {_family, os} = :os.type()
    [arch | _] = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-")
    release = :erlang.system_info(:otp_release)

    otp =
      [:code.root_dir(), "releases", release, "OTP_VERSION"]
      |> Path.join()
      |> File.read!()
      |> String.trim()

    "#{os} #{arch}, OTP #{otp}, Elixir #{System.version()}"
  end
end
