if file = System.get_env("LASSO_DIFF_TRACE"), do: Lasso.Test.Differential.Recorder.attach(file)

ExUnit.start(max_cases: 1, timeout: 30_000, exclude: [:differential, :slow_route, :lifetime])
{:ok, _} = Application.ensure_all_started(:lasso)
