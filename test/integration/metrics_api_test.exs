defmodule LassoWeb.MetricsAPITest do
  use Lasso.Test.LassoIntegrationCase

  import Phoenix.ConnTest
  alias Lasso.Benchmarking.BenchmarkStore

  @endpoint LassoWeb.Endpoint
  @moduletag :integration

  test "configured providers are reported before any benchmark observations", %{chain: chain} do
    setup_providers([%{id: "metrics-local", behavior: :healthy}], profile: "public")

    body = build_conn() |> get("/api/metrics/#{chain}") |> json_response(200)
    assert body["chain_performance"]["total_providers"] == 1
    assert body["chain_performance"]["total_calls"] == 0
    assert body["chain_performance"]["success_rate"] == nil
    assert body["chain_performance"]["rpc_calls_per_second"] == nil
    assert body["chain_performance"]["failovers_last_minute"] == nil
  end

  test "chain metrics reflect recorded upstream outcomes", %{chain: chain} do
    setup_providers([%{id: "metrics-local", behavior: :healthy}], profile: "public")

    BenchmarkStore.record_rpc_call(
      "public",
      chain,
      "metrics-local",
      "eth_call@http",
      20,
      :success
    )

    BenchmarkStore.record_rpc_call("public", chain, "metrics-local", "eth_call@http", 80, :error)

    body = build_conn() |> get("/api/metrics/#{chain}") |> json_response(200)
    assert body["chain_performance"]["total_calls"] == 2
    assert body["chain_performance"]["success_rate"] == 50.0
    assert body["chain_performance"]["error_rate_percent"] == 50.0
    assert is_number(body["chain_performance"]["p50_latency"])
    assert [%{"id" => "metrics-local", "total_calls" => 2}] = body["providers"]
  end

  test "a provider without recorded calls is listed with its state", %{chain: chain} do
    setup_providers(
      [%{id: "metrics-busy", behavior: :healthy}, %{id: "metrics-idle", behavior: :healthy}],
      profile: "public"
    )

    BenchmarkStore.record_rpc_call("public", chain, "metrics-busy", "eth_call@http", 20, :success)
    BenchmarkStore.record_rpc_call("public", chain, "metrics-gone", "eth_call@http", 20, :success)

    body = build_conn() |> get("/api/metrics/#{chain}") |> json_response(200)
    assert body["chain_performance"]["total_providers"] == 2
    assert body["chain_performance"]["total_calls"] == 2
    ids = body["providers"] |> Enum.map(& &1["id"]) |> Enum.sort()
    assert ids == ~w(metrics-busy metrics-idle)

    idle = Enum.find(body["providers"], &(&1["id"] == "metrics-idle"))

    assert %{
             "total_calls" => 0,
             "score" => nil,
             "success_rate" => nil,
             "avg_latency_ms" => nil,
             "calls_last_minute" => 0,
             "ws_circuit_state" => "unavailable"
           } = idle

    assert Map.has_key?(idle, "http_circuit_state")
    assert idle["head_lag"] in ~w(synced lagging degraded_no_data unavailable)
    assert Map.has_key?(idle, "blocks_behind")

    busy = Enum.find(body["providers"], &(&1["id"] == "metrics-busy"))

    assert %{"total_calls" => 1, "name" => name} = busy
    assert is_binary(name)

    for key <- ~w(score success_rate avg_latency_ms calls_last_minute) do
      assert is_number(busy[key])
    end
  end
end
