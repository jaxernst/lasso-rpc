Code.require_file("harness.exs", __DIR__)

defmodule Lasso.LimitsComparisonTest do
  @moduledoc """
  Compares four handlings of old-block reads through Lasso's HTTP surface against synthetic
  upstreams: today's declared limits (A), no declarations with learning from refusals (B), B
  plus declarations only where a provider answers old logs with [] (B′), and probe-measured
  depths written as `history_from` (C). Every run of every arm shares this node, each with its
  own chain and providers.

  It runs only on demand: `LIMITS_MODE=practice|scored LIMITS_OUT=dir mix test --only
  limits_comparison test/limits_comparison`. Raw results land in LIMITS_OUT as JSON lines for
  `score.py`.
  """
  use ExUnit.Case, async: false

  alias Lasso.LimitsComparison.{Client, Harness}

  @moduletag :slow
  @moduletag :limits_comparison
  @moduletag timeout: :infinity

  test "old-block handling arms over shared synthetic upstreams" do
    mode = System.get_env("LIMITS_MODE", "practice")
    dir = System.get_env("LIMITS_OUT", "limits_out")
    previous = Application.get_env(:lasso, :http_client)
    Application.put_env(:lasso, :http_client, Lasso.RPC.Transport.HTTP.Client.Finch)
    on_exit(fn -> Application.put_env(:lasso, :http_client, previous) end)
    start_supervised!(Client.child_spec())

    leaks = Harness.run(mode, dir)
    assert leaks == [], "runs are not isolated: #{inspect(Enum.take(leaks, 20))}"
  end
end
