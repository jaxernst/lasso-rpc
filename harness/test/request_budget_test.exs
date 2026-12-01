defmodule Lasso.Harness.RequestBudgetTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-13"]
  @moduletag timeout: 120_000

  # One token every 12 seconds, capped at one.
  @fractional_budget %{"requests_per_second" => 0.0833, "burst" => 1}

  test "a fractional rate refills continuously: one request of three at t=0, the next after the interval" do
    with_tenant(fn [limited] = fleets ->
      Fleet.script(limited, "eth_getBalance", [], {:answer, "0x1"})

      tenant =
        Tenant.open!(fleets,
          providers: %{limited.name => %{"request_budget" => @fractional_budget}}
        )

      try do
        opened_ms = System.monotonic_time(:millisecond)
        burst = for _ <- 1..3, do: call(tenant, fleets)

        assert [true, false, false] ==
                 Enum.map(burst, fn {response, _sends} ->
                   Map.has_key?(response.body, "result")
                 end)

        [_admitted, {refused, refused_sends} | _] = burst
        assert refused_sends == []
        assert %{"code" => -32_005, "data" => data} = refused.body["error"]
        assert data["reason"] == "upstream_request_budget_exhausted"
        assert data["retry_after_ms"] in 11_000..12_100

        refill_ms = wait_for_admission(tenant, fleets, opened_ms)
        IO.puts("fractional request_budget refill interval: #{refill_ms} ms")
        assert refill_ms in 11_900..12_600
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "a reload accepts budgets at the bounds and rejects values just outside them, naming the field" do
    with_tenant(fn [limited] = fleets ->
      Fleet.script(limited, "eth_getBalance", [], {:answer, "0x1"})
      tenant = Tenant.open!(fleets)

      try do
        for budget <- [
              %{"requests_per_second" => 1 / 86_400, "burst" => 1},
              %{"requests_per_second" => 1_000_000, "burst" => 1_000_000},
              %{"requests_per_second" => 1_000_000}
            ] do
          Tenant.replace!(tenant, fleets, budgeted(limited, budget))
        end

        for {field, value} <- [
              {"requests_per_second", 0},
              {"requests_per_second", 1 / 86_401},
              {"requests_per_second", 1_000_001},
              {"burst", 0},
              {"burst", 1.5},
              {"burst", 1_000_001}
            ] do
          budget = Map.put(%{"requests_per_second" => 1, "burst" => 1}, field, value)

          assert {_file, {:invalid_profile_config, path, _message}} =
                   Tenant.reject_replace!(tenant, fleets, budgeted(limited, budget))

          assert String.ends_with?(path, ".request_budget." <> field),
                 "#{field}: #{inspect(value)} was rejected at #{path}"

          {response, _sends} = call(tenant, fleets)
          assert response.body["result"] == "0x1"
        end
      after
        Tenant.close!(tenant)
      end
    end)
  end

  defp budgeted(fleet, budget), do: [providers: %{fleet.name => %{"request_budget" => budget}}]

  defp wait_for_admission(tenant, fleets, opened_ms) do
    Settle.await(
      "fractional budget refill",
      fn ->
        {response, _sends} = call(tenant, fleets)

        if Map.has_key?(response.body, "result"),
          do: {:ok, System.monotonic_time(:millisecond) - opened_ms},
          else: :refused
      end,
      15_000
    )
  end

  defp call(tenant, fleets) do
    params = [unique_address(), "latest"]

    Settle.closed(
      fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
      fleets,
      %{method: "eth_getBalance", params: params}
    )
  end

  defp unique_address do
    "0x" <>
      (Lasso.Test.Harness.Unique.integer()
       |> Integer.to_string(16)
       |> String.pad_leading(40, "0"))
  end

  defp with_tenant(scenario) do
    fleet = Fleet.start!(self(), "budget-#{Lasso.Test.Harness.Unique.integer()}")

    try do
      scenario.([fleet])
    after
      Fleet.stop(fleet)
    end
  end
end
