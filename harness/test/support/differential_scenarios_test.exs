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
    "a claim audit whose decision writer is slowed" => %{
      kind: :call,
      claim_audit: :on,
      timeout_ms: 1_000,
      slow_writer: {[:lasso, :rpc, :claim_audit, :decision], 50},
      actions: [[{:error, -32_602, "invalid params"}], [{:answer, "0x10"}]]
    },
    # The audit settles as a local terminal before any peer is tried, so the original it
    # releases is still the last error.
    "a claim audit whose decision writer is slowed past the deadline" => %{
      kind: :read,
      claim_audit: :on,
      timeout_ms: 1_000,
      slow_writer: {[:lasso, :rpc, :claim_audit, :decision], 1_200},
      actions: [[{:error, -32_602, "invalid params"}], [{:answer, "0x10"}]]
    },
    "a deadline shorter than one attempt sends nothing" => %{
      kind: :read,
      timeout_ms: 20,
      slow_writer: nil,
      actions: [[{:answer, "0x10"}], [{:answer, "0x10"}]]
    },
    # An abandoned send under the claim audit, with the audit mode restored once the server
    # finishes and, in the other order, before the client closes.
    "an abandoned send read under the claim audit" => %{
      kind: :raw,
      client: :ws_abandoned,
      claim_audit: :on,
      timeout_ms: 600,
      slow_writer: nil,
      actions: [
        [{:error, -32_000, "internal error"}],
        [{:answer, "0x" <> String.duplicate("ab", 32)}]
      ]
    },
    "an abandoned send whose closure is read after the claim audit is switched off" => %{
      kind: :raw,
      client: :ws_abandoned,
      claim_audit: :on,
      restore_audit: :before_close,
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
        claim_audit: Map.get(fixed, :claim_audit, :off),
        restore_audit: Map.get(fixed, :restore_audit, :after_settlement),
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
