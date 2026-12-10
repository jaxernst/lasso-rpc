defmodule Lasso.Test.Harness.DifferentialScenariosTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Differential.Scenario

  @moduletag :differential
  @moduletag timeout: 60_000

  {first, last} =
    case System.get_env("LASSO_DIFF_SEEDS", "1-50") |> String.split("-") do
      [first, last] -> {String.to_integer(first), String.to_integer(last)}
      [only] -> {String.to_integer(only), String.to_integer(only)}
    end

  for seed <- first..last do
    test "seed #{seed}" do
      Scenario.run(Scenario.generate(unquote(seed)))
    end
  end

  test "an embedded failover pin tries its peers in priority order" do
    Scenario.run(%{
      seed: :pinned_failover,
      kind: :read,
      client: :pinned_failover,
      timeout_ms: 1_500,
      head_policy: "off",
      slow_writer: nil,
      upstreams: [
        %{name: "up1", actions: [{:status, 503, [], "unavailable"}], lookup: {:answer, nil}},
        %{name: "up2", actions: [{:status, 503, [], "unavailable"}], lookup: {:answer, nil}},
        %{name: "up3", actions: [{:answer, "0x33"}], lookup: {:answer, nil}}
      ]
    })
  end

  # Scenarios the seeds reach too rarely to count on.
  @fixed %{
    "a rate-limited first route whose capacity writer is slowed past the deadline" => %{
      kind: :read,
      timeout_ms: 1_000,
      slow_writer: {[:lasso, :rpc, :upstream_capacity], 1_200},
      actions: [[{:error, -32_005, "limit exceeded"}], [{:answer, "0x10"}]]
    },
    "a rate-limited first route whose capacity writer is slowed briefly" => %{
      kind: :read,
      timeout_ms: 1_000,
      slow_writer: {[:lasso, :rpc, :upstream_capacity], 50},
      actions: [[{:status, 429, [], "Too Many Requests"}], [{:answer, "0x10"}]]
    },
    "a route that rejects its credential fails over" => %{
      kind: :read,
      timeout_ms: 1_000,
      slow_writer: nil,
      actions: [[{:status, 401, [], "unauthorized"}], [{:answer, "0x10"}]]
    },
    "a deadline shorter than one attempt sends nothing" => %{
      kind: :read,
      timeout_ms: 20,
      slow_writer: nil,
      actions: [[{:answer, "0x10"}], [{:answer, "0x10"}]]
    },
    "an abandoned send cannot fail over" => %{
      kind: :raw,
      client: :ws_abandoned,
      timeout_ms: 600,
      slow_writer: nil,
      actions: [
        [{:error, -32_000, "internal error"}],
        [{:answer, "0x" <> String.duplicate("ab", 32)}]
      ]
    }
  }

  for {name, fixed} <- @fixed do
    test name do
      fixed = unquote(Macro.escape(fixed))

      %{
        seed: unquote(name),
        kind: fixed.kind,
        client: Map.get(fixed, :client, :http),
        timeout_ms: fixed.timeout_ms,
        head_policy: "off",
        slow_writer: fixed.slow_writer,
        upstreams:
          for {actions, index} <- Enum.with_index(fixed.actions, 1) do
            %{name: "up#{index}", actions: actions, lookup: {:answer, nil}}
          end
      }
      |> Scenario.held_for_abandonment()
      |> Scenario.run()
    end
  end
end
