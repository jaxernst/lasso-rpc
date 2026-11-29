defmodule Lasso.RPC.Strategies.EvidenceRankingTest do
  use ExUnit.Case, async: false

  alias Lasso.Config.ConfigStore
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.AttemptProjection
  alias Lasso.RPC.RoutingEvidence.Summary
  alias Lasso.RPC.Strategies.{Fastest, BalancedFast}

  setup do
    clear_test_control()

    on_exit(fn ->
      clear_test_control()

      AttemptProjection.reconcile_routes(
        ConfigStore.route_generation(),
        Catalog.routing_control_routes()
      )
    end)

    :ok
  end

  test "fastest ranks stale and unmeasured routes behind every measured one" do
    channels = channels(["stale", "slow", "fast", "unknown"])

    put_summaries(%{
      {"stale-instance", :http} => summary("stale", :stale, 1.0, 2.0),
      {"slow-instance", :http} => summary("slow", :qualified, 120.0, 180.0),
      {"fast-instance", :http} => summary("fast", :qualified, 40.0, 90.0)
    })

    ctx = Fastest.prepare_context("public", 1, "eth_getBalance", 5_000)
    :rand.seed(:exsss, {11, 12, 13})

    for _ <- 1..200 do
      ranked =
        channels
        |> Fastest.rank_channels("eth_getBalance", ctx, "public", 1)
        |> Enum.map(& &1.provider_id)

      assert ranked |> Enum.take(2) |> Enum.sort() == ["fast", "slow"]
      assert ranked |> Enum.drop(2) |> Enum.sort() == ["stale", "unknown"]
    end
  end

  test "fastest weights measured routes by mean latency at exponent eight" do
    channels = channels(["b", "a", "c"])

    put_summaries(%{
      {"a-instance", :http} => summary("a", :qualified, 50.0, nil),
      {"b-instance", :http} => summary("b", :qualified, 50.0, nil),
      {"c-instance", :http} => summary("c", :qualified, 40.0, nil)
    })

    ctx = Fastest.prepare_context("public", 1, "eth_getBalance", 5_000)
    :rand.seed(:exsss, {21, 22, 23})
    samples = 10_000

    c_first =
      Enum.count(1..samples, fn _ ->
        [first | _] = Fastest.rank_channels(channels, "eth_getBalance", ctx, "public", 1)
        first.provider_id == "c"
      end)

    # P(c first) = 1 / (1 + 2 * 0.8^8), about 0.749; exponent 3 would give about 0.494.
    assert_in_delta c_first / samples, 1 / (1 + 2 * :math.pow(0.8, 8)), 0.02
  end

  test "fastest preserves availability and counts degradation when nothing qualifies" do
    channels = channels(["b", "a"])
    put_summaries(%{{"b-instance", :http} => summary("b", :stale, 1.0, 1.0)})
    ctx = Fastest.prepare_context("public", 1, "eth_getBalance", 5_000)
    before_count = degradation_count(:fastest)

    ranked = Fastest.rank_channels(channels, "eth_getBalance", ctx, "public", 1)

    assert Enum.sort(Enum.map(ranked, & &1.provider_id)) == ["a", "b"]
    assert degradation_count(:fastest) == before_count + 1
  end

  test "a system prior ranks a cold route by the same latency weights as client evidence" do
    channels = channels(["slow-client", "fast-prior"])

    prior =
      summary("fast-prior", :unqualified, 10.0, nil)
      |> Map.merge(%{comparable_attempts: 0, usable_successes: 0, support_source: :system_prior})

    cold_ctx = %{
      Fastest.prepare_context("public", 1, "eth_getBalance", 5_000)
      | routing_summaries: %{
          {"slow-client-instance", :http} => summary("slow-client", :qualified, 100.0, nil),
          {"fast-prior-instance", :http} => prior
        }
    }

    :rand.seed(:exsss, {31, 32, 33})

    # A tenfold gap at exponent eight leaves the slower route first about once in 10^8 draws.
    for _ <- 1..100 do
      assert ["fast-prior", "slow-client"] ==
               channels
               |> Fastest.rank_channels("eth_getBalance", cold_ctx, "public", 1)
               |> Enum.map(& &1.provider_id)
    end
  end

  test "missing direct control rows preserve live candidates through degradation" do
    channels = channels(["b", "a"])
    ctx = Fastest.prepare_context("public", 1, "eth_getBalance", 5_000)
    before_count = degradation_count(:fastest)

    assert ["a", "b"] ==
             channels
             |> Fastest.rank_channels("eth_getBalance", ctx, "public", 1)
             |> Enum.map(& &1.provider_id)
             |> Enum.sort()

    assert degradation_count(:fastest) == before_count

    assert [] =
             :ets.lookup(
               :lasso_instance_state,
               {:routing_control_scope, "public", 1}
             )
  end

  test "relative latency weights are scale invariant and have no absolute floor" do
    weights_ms = BalancedFast.relative_weights([10.0, 20.0, 40.0], 2.0)
    weights_scaled = BalancedFast.relative_weights([100.0, 200.0, 400.0], 2.0)

    Enum.zip(weights_ms, weights_scaled)
    |> Enum.each(fn {left, right} -> assert_in_delta left, right, 1.0e-12 end)

    assert weights_ms == [1.0, 0.25, 0.0625]
  end

  test "exponential-race permutation follows the requested relative weights" do
    :rand.seed(:exsss, {41, 42, 43})

    first_counts =
      Enum.reduce(1..30_000, %{fast: 0, slow: 0}, fn _, counts ->
        first =
          BalancedFast.weighted_permutation(fast: 1.0, slow: 0.5)
          |> hd()

        Map.update!(counts, first, &(&1 + 1))
      end)

    fast_share = first_counts.fast / 30_000
    assert fast_share > 0.65
    assert fast_share < 0.685
  end

  test "balanced fast ranks a faster unreliable route behind a reliable one" do
    channels = channels(["unreliable", "reliable"])

    put_summaries(%{
      {"unreliable-instance", :http} => summary("unreliable", :unreliable, 1.0, 1.0),
      {"reliable-instance", :http} => summary("reliable", :qualified, 100.0, 120.0)
    })

    ctx = BalancedFast.prepare_context("public", 1, "eth_getBalance", 5_000)

    for _ <- 1..100 do
      assert [first | _] =
               BalancedFast.rank_channels(
                 channels,
                 "eth_getBalance",
                 ctx,
                 "public",
                 1
               )

      assert first.provider_id == "reliable"
    end
  end

  test "balanced fast ranks no unmeasured route ahead of a measured one" do
    channels = channels(["cold-a", "cold-b", "measured"])
    put_summaries(%{{"measured-instance", :http} => summary("measured", :qualified, 50.0, 60.0)})
    ctx = BalancedFast.prepare_context("public", 1, "eth_getBalance", 5_000)

    for _ <- 1..200 do
      ranked = BalancedFast.rank_channels(channels, "eth_getBalance", ctx, "public", 1)
      assert hd(ranked).provider_id == "measured"
    end
  end

  test "the hedge target is a stale reliable route behind a measured first pick" do
    channels = channels(["stale", "unknown", "fast", "failing"])

    summaries = %{
      {"stale-instance", :http} => summary("stale", :stale, 1.0, 2.0),
      {"fast-instance", :http} => summary("fast", :qualified, 200.0, nil),
      {"failing-instance", :http} => summary("failing", :unreliable, 5.0, nil)
    }

    ctx = %{
      Fastest.prepare_context("public", 1, "eth_getBalance", 2_000)
      | routing_summaries: summaries
    }

    :rand.seed(:exsss, {51, 52, 53})

    targets =
      for _ <- 1..500, into: MapSet.new() do
        ranked = Fastest.rank_channels(channels, "eth_getBalance", ctx, "public", 1)
        assert hd(ranked).provider_id == "fast"
        Fastest.hedge_target(ranked, ctx).provider_id
      end

    assert targets == MapSet.new(["stale", "unknown"])

    cold = Enum.reject(channels, &(&1.provider_id == "fast"))
    assert BalancedFast.hedge_target(cold, ctx) == nil
  end

  test "balanced fast treats a zero mean latency as unmeasured instead of failing" do
    channels = channels(["instant", "measured"])

    put_summaries(%{
      {"instant-instance", :http} => summary("instant", :unqualified, 0.0, 0.0),
      {"measured-instance", :http} => summary("measured", :unqualified, 5.0, 6.0)
    })

    ctx = BalancedFast.prepare_context("public", 1, "eth_getBalance", 5_000)

    for _ <- 1..20 do
      assert ["instant", "measured"] ==
               channels
               |> BalancedFast.rank_channels("eth_getBalance", ctx, "public", 1)
               |> Enum.map(& &1.provider_id)
               |> Enum.sort()
    end
  end

  defp channels(provider_ids) do
    Enum.map(provider_ids, fn provider_id ->
      %{
        profile: "public",
        provider_id: provider_id,
        instance_id: "#{provider_id}-instance",
        transport: :http
      }
    end)
  end

  defp summary(provider_id, state, mean, p95) do
    %Summary{
      upstream_instance_id: "#{provider_id}-instance",
      chain_id: 1,
      transport: :http,
      workload_key: :client,
      state: state,
      mean_latency_ms: mean,
      successful_p95_latency_ms: p95,
      comparable_attempts: 100,
      usable_successes: 99,
      support_source: :direct_local,
      generation: ConfigStore.route_generation()
    }
  end

  defp put_summaries(summaries) do
    generation = ConfigStore.route_generation()

    routes =
      Enum.map(summaries, fn {{instance_id, transport}, _summary} ->
        %{profile: "public", chain_id: 1, instance_id: instance_id, transport: transport}
      end)

    AttemptProjection.reconcile_routes(generation, routes)

    Enum.each(summaries, fn
      {_key, %Summary{state: :stale}} ->
        :ok

      {{instance_id, transport}, %Summary{} = summary} ->
        key = {:routing_control, "public", 1, instance_id, transport, "client"}
        [{^key, row}] = :ets.lookup(:lasso_instance_state, key)
        observed_at_us = System.monotonic_time(:microsecond)

        counts =
          case summary.state do
            :qualified ->
              %{comparable_attempts: 100, usable_successes: 99, recent_success_probability: 1.0}

            :unreliable ->
              %{
                comparable_attempts: 100,
                usable_successes: 99,
                recent_success_probability: 0.5,
                consecutive_failures: 3
              }

            _ ->
              %{comparable_attempts: 0, usable_successes: 0, recent_success_probability: nil}
          end

        :ets.insert(
          :lasso_instance_state,
          {key,
           Map.merge(row, counts)
           |> Map.merge(%{
             observed_at_us: observed_at_us,
             oldest_observed_at_us: observed_at_us,
             mean_latency_ms: summary.mean_latency_ms,
             successful_p95_latency_ms: summary.successful_p95_latency_ms
           })}
        )
    end)
  end

  defp degradation_count(strategy),
    do: AttemptProjection.availability_degradation_count("public", 1, strategy, :client)

  defp clear_test_control do
    :ets.match_delete(:lasso_instance_state, {{:routing_control_scope, "public", 1}, :_})
    :ets.match_delete(:lasso_instance_state, {{:routing_control, "public", 1, :_, :_, :_}, :_})
  rescue
    ArgumentError -> :ok
  end
end
