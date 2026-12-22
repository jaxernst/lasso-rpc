defmodule LassoWeb.MetricsController do
  use LassoWeb, :controller

  require Logger

  alias Lasso.Benchmarking.BenchmarkStore
  alias Lasso.Config.ChainAlias
  alias Lasso.Fleet.SystemView
  alias Lasso.Providers.Catalog
  alias LassoWeb.Dashboard.{MetricsHelpers, ProviderConnection, ProviderStatusProjection}

  @doc """
  Returns comprehensive metrics for a specific chain.
  """
  @spec metrics(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def metrics(conn, %{"chain" => chain_name}) do
    Logger.info("Metrics requested for chain: #{chain_name}")
    snapshot = Catalog.snapshot() || %{}
    view = snapshot[:system_view] || %{}
    profile = SystemView.default_profile_id(view)
    entry = SystemView.entry(view, profile)
    publication = snapshot[:publication]

    with %{chain_id: _} = chain <- SystemView.chain(entry, chain_name),
         metrics <- collect_chain_metrics(chain, entry),
         ^publication <- Catalog.publication() do
      json(conn, metrics)
    else
      _ ->
        conn
        |> put_status(:not_found)
        |> json(%{
          error: "Chain not found",
          chain: chain_name,
          available_chains: available_chain_aliases(entry)
        })
    end
  end

  def metrics(conn, _params) do
    view = SystemView.current()
    entry = SystemView.entry(view, SystemView.default_profile_id(view))

    conn
    |> put_status(:bad_request)
    |> json(%{
      error: "Chain parameter required",
      usage: "/api/metrics/{chain_name}",
      available_chains: available_chain_aliases(entry)
    })
  end

  defp collect_chain_metrics(
         %{chain_id: chain_id, providers: provider_configs} = chain_config,
         entry
       ) do
    profile = entry.meta.profile_id
    # Get performance data from BenchmarkStore
    chain_stats = BenchmarkStore.get_chain_wide_stats(profile, chain_id)
    realtime_stats = BenchmarkStore.get_realtime_stats(profile, chain_id)

    # Get provider leaderboard
    provider_leaderboard = BenchmarkStore.get_provider_leaderboard(profile, chain_id)

    # Calculate VM/system metrics
    vm_metrics = MetricsHelpers.collect_vm_metrics()

    total_calls = chain_stats.total_calls
    success_rate = if total_calls > 0, do: 100.0 * chain_stats.total_successes / total_calls
    {p50, p95} = MetricsHelpers.get_windowed_percentiles_from_ets(profile, chain_id)

    connections =
      ProviderConnection.fetch_connections(%{
        entry
        | providers: Map.take(entry.providers, [chain_id])
      })

    chain_performance = %{
      total_calls: total_calls,
      success_rate: success_rate,
      p50_latency: p50,
      p95_latency: p95,
      failovers_last_minute: nil,
      connected_providers: Enum.count(connections, &ProviderStatusProjection.available?/1),
      total_providers: length(provider_configs),
      recent_activity: nil,
      rpc_calls_per_second: nil,
      error_rate_percent: if(success_rate, do: 100.0 - success_rate)
    }

    configured_ids = MapSet.new(provider_configs, & &1.id)
    connection_by_id = Map.new(connections, &{&1.id, &1})
    ranked_ids = MapSet.new(provider_leaderboard, & &1.provider_id)

    ranked_metrics =
      for %{provider_id: id} = provider <- provider_leaderboard,
          MapSet.member?(configured_ids, id) do
        %{
          id: id,
          name: get_provider_name(id, provider_configs),
          score: Float.round(provider.score || 0.0, 2),
          success_rate: Float.round(provider.success_rate || 0.0, 2),
          total_calls: provider.total_calls || 0,
          avg_latency_ms: Float.round(provider.avg_latency_ms || 0.0, 2),
          calls_last_minute:
            Map.get(
              BenchmarkStore.get_real_time_stats(profile, chain_id, id),
              :calls_last_minute,
              0
            )
        }
        |> Map.merge(provider_state(connection_by_id[id]))
      end

    # The leaderboard holds only providers with a retained call, so configured
    # providers without one are listed with empty stats.
    idle_metrics =
      for %{id: id} <- provider_configs, not MapSet.member?(ranked_ids, id) do
        %{
          id: id,
          name: get_provider_name(id, provider_configs),
          score: nil,
          success_rate: nil,
          total_calls: 0,
          avg_latency_ms: nil,
          calls_last_minute: 0
        }
        |> Map.merge(provider_state(connection_by_id[id]))
      end

    provider_metrics = ranked_metrics ++ idle_metrics

    # Get detailed per-method RPC performance metrics
    rpc_methods = Map.get(realtime_stats, :rpc_methods, [])
    provider_ids = Enum.map(provider_configs, & &1.id)

    # Collect detailed performance data organized by provider
    rpc_performance_by_provider =
      collect_rpc_performance_by_provider(
        profile,
        chain_id,
        provider_ids,
        rpc_methods,
        provider_configs
      )

    # Collect detailed performance data organized by method
    rpc_performance_by_method =
      collect_rpc_performance_by_method(
        profile,
        chain_id,
        provider_ids,
        rpc_methods,
        provider_configs
      )

    # Build comprehensive response
    %{
      chain: ChainAlias.canonical_slug(chain_id, chain_config.url_aliases),
      chain_id: chain_config.chain_id,
      timestamp: System.system_time(:millisecond),
      system_metrics: %{
        memory_mb: vm_metrics.mem_total_mb,
        cpu_percent: vm_metrics.cpu_percent,
        process_count: vm_metrics.process_count,
        run_queue: vm_metrics.run_queue
      },
      chain_performance: chain_performance,
      providers: provider_metrics,
      rpc_methods: rpc_methods,
      rpc_performance_by_provider: rpc_performance_by_provider,
      rpc_performance_by_method: rpc_performance_by_method,
      last_updated: Map.get(realtime_stats, :last_updated, System.system_time(:millisecond))
    }
  end

  # A chain's connections are absent when its head snapshot cannot be read.
  defp provider_state(nil),
    do: %{http_circuit_state: nil, ws_circuit_state: nil, head_lag: nil, blocks_behind: nil}

  defp provider_state(connection),
    do: Map.take(connection, [:http_circuit_state, :ws_circuit_state, :head_lag, :blocks_behind])

  defp get_provider_name(provider_id, provider_configs) do
    case Enum.find(provider_configs, &(&1.id == provider_id)) do
      nil -> provider_id
      provider -> Map.get(provider, :name, provider_id)
    end
  end

  defp collect_rpc_performance_by_provider(
         profile,
         chain_name,
         provider_ids,
         rpc_methods,
         provider_configs
       ) do
    Enum.map(provider_ids, fn provider_id ->
      method_metrics =
        rpc_methods
        |> Enum.map(fn method ->
          collect_method_performance(profile, chain_name, provider_id, method)
        end)
        |> Enum.reject(&is_nil/1)

      %{
        provider_id: provider_id,
        provider_name: get_provider_name(provider_id, provider_configs),
        methods: method_metrics
      }
    end)
    |> Enum.reject(fn provider -> Enum.empty?(provider.methods) end)
  end

  defp collect_rpc_performance_by_method(
         profile,
         chain_name,
         provider_ids,
         rpc_methods,
         provider_configs
       ) do
    rpc_methods
    |> Enum.map(fn method ->
      provider_metrics =
        provider_ids
        |> Enum.map(fn provider_id ->
          case collect_method_performance(profile, chain_name, provider_id, method) do
            nil ->
              nil

            metrics ->
              Map.merge(metrics, %{
                provider_id: provider_id,
                provider_name: get_provider_name(provider_id, provider_configs)
              })
          end
        end)
        |> Enum.reject(&is_nil/1)

      if Enum.empty?(provider_metrics) do
        nil
      else
        %{
          method: method,
          providers: provider_metrics
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp collect_method_performance(profile, chain_name, provider_id, method) do
    case BenchmarkStore.get_rpc_method_performance_with_percentiles(
           profile,
           chain_name,
           provider_id,
           method
         ) do
      nil ->
        nil

      metrics ->
        %{
          method: method,
          avg_latency_ms: round_float(metrics.avg_duration_ms, 2),
          p50_latency_ms: metrics.percentiles.p50,
          p90_latency_ms: metrics.percentiles.p90,
          p95_latency_ms: metrics.percentiles.p95,
          p99_latency_ms: metrics.percentiles.p99,
          success_rate: round_float(metrics.success_rate, 4),
          total_calls: metrics.total_calls,
          last_updated: metrics.last_updated
        }
    end
  end

  defp available_chain_aliases(entry) do
    entry.chains
    |> Enum.map(fn {chain_id, chain} ->
      ChainAlias.canonical_slug(chain_id, chain.url_aliases)
    end)
  end

  defp round_float(nil, _precision), do: nil

  defp round_float(value, precision) when is_float(value) or is_integer(value) do
    Float.round(value / 1, precision)
  end

  defp round_float(value, _precision), do: value
end
