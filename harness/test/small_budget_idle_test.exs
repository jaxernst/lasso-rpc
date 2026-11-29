defmodule Lasso.Harness.SmallBudgetIdleTest do
  use ExUnit.Case, async: false
  alias Lasso.Test.Harness.{Fleet, Rpc, Settle, Tenant}

  @moduletag :harness
  @moduletag feature: ["core-routing-14"]
  @moduletag timeout: 120_000

  # Chain defaults that would poll heads and check identity every second. The small-budget
  # rule ignores chain defaults, so only a provider-level setting brings that work back.
  @observing_chain %{
    "monitoring" => %{"http_heads_interval_ms" => 1_000, "chain_identity_interval_ms" => 1_000}
  }
  # Five requests a minute: one token every 12 seconds, capped at one.
  @five_a_minute %{"requests_per_second" => 0.0833, "burst" => 1}
  @half_a_second %{"requests_per_second" => 0.5, "burst" => 5}
  @observe_ms 5_000

  test "a budget below one request a second spends its tokens on client reads, not idle polls" do
    with_fleet(fn [metered] = fleets ->
      tenant =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @five_a_minute,
              "background_observations" => nil
            }
          }
        )

      try do
        started_ms = System.monotonic_time(:millisecond)

        # A read every 4.5 s for 18 s. The 12 s refill admits the first read and the one at
        # 13.5 s; the spacing stays inside the endpoint's keep-alive window.
        served =
          for step <- 0..4 do
            wait_until(started_ms + step * 4_500)
            served?(tenant, fleets)
          end

        idle = background(metered)
        IO.puts("reads served at 0, 4.5, 9, 13.5 and 18 s: #{inspect(served)}")
        IO.puts("idle requests the upstream received: #{length(idle)}")
        assert served == [true, false, false, true, false]
        assert idle == []
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "an explicit head interval brings back head polls but not identity checks" do
    with_fleet(fn [metered] = fleets ->
      tenant =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @half_a_second,
              "background_observations" => nil,
              "observation_overrides" => %{"http_heads_interval_ms" => 1_000}
            }
          }
        )

      try do
        observed = observe(metered)
        assert "eth_blockNumber" in observed
        refute "eth_chainId" in observed
      after
        Tenant.close!(tenant)
      end
    end)
  end

  test "a budget of one request a second, or an explicit background_observations: true, keeps all idle observation" do
    for fields <- [
          %{"request_budget" => %{"requests_per_second" => 1, "burst" => 10}},
          %{"request_budget" => @half_a_second, "background_observations" => true}
        ] do
      with_fleet(fn [metered] = fleets ->
        tenant =
          Tenant.open!(fleets,
            chain: @observing_chain,
            providers: %{metered.name => Map.put_new(fields, "background_observations", nil)}
          )

        try do
          observed = observe(metered)
          assert "eth_blockNumber" in observed, inspect(fields)
          assert "eth_chainId" in observed, inspect(fields)
        after
          Tenant.close!(tenant)
        end
      end)
    end
  end

  test "an unbudgeted reference to the same upstream keeps observing and spends the shared budget" do
    with_fleet(fn [metered] = fleets ->
      budgeted =
        Tenant.open!(fleets,
          chain: @observing_chain,
          providers: %{
            metered.name => %{
              "request_budget" => @half_a_second,
              "background_observations" => nil
            }
          }
        )

      try do
        assert observe(metered) == []

        unbudgeted =
          Tenant.open!(fleets,
            chain: @observing_chain,
            providers: %{metered.name => %{"background_observations" => nil}}
          )

        try do
          observed = observe(metered)
          assert "eth_blockNumber" in observed
          assert "eth_chainId" in observed
        after
          Tenant.close!(unbudgeted)
        end
      after
        Tenant.close!(budgeted)
      end
    end)
  end

  defp observe(fleet) do
    Fleet.drain(fleet)
    count = length(Fleet.drain(fleet))
    wait_until(System.monotonic_time(:millisecond) + @observe_ms)
    fleet |> Fleet.drain() |> Enum.drop(count) |> methods()
  end

  defp background(fleet), do: fleet |> Fleet.drain() |> methods()

  defp methods(reports) do
    for %{request: %{"method" => method}} <- reports,
        method in ["eth_blockNumber", "eth_chainId", "eth_subscribe"],
        do: method
  end

  defp served?(tenant, fleets) do
    params = [
      "0x" <>
        (System.unique_integer([:positive])
         |> Integer.to_string(16)
         |> String.pad_leading(40, "0")),
      "latest"
    ]

    {response, _sends} =
      Settle.closed(
        fn -> Rpc.call(Tenant.credentials(tenant), "eth_getBalance", params) end,
        fleets,
        %{method: "eth_getBalance", params: params}
      )

    Map.has_key?(response.body, "result")
  end

  defp wait_until(deadline_ms) do
    receive do
    after
      max(0, deadline_ms - System.monotonic_time(:millisecond)) -> :ok
    end
  end

  defp with_fleet(scenario) do
    fleet = Fleet.start!(self(), "small-budget-#{System.unique_integer([:positive])}")

    try do
      scenario.([fleet])
    after
      Fleet.stop(fleet)
    end
  end
end
