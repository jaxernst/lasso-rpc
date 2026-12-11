defmodule LassoWeb.Dashboard.StatusHelpers do
  @moduledoc """
  Status-related helper functions for providers and events.
  Enhanced with comprehensive status classification logic including block sync validation.
  """

  alias Lasso.BlockSync.{Observation, Registry}
  alias Lasso.Providers.{Catalog, HeadEvidence}
  alias LassoWeb.Dashboard.SystemProfile

  # Configuration: maximum blocks a provider can lag behind before showing as "syncing"
  # Read from application config at runtime
  def lag_threshold_blocks(profile_id, chain_id) do
    with profile when is_binary(profile) <- profile_id,
         chain when is_integer(chain) and chain > 0 <- chain_id,
         {:ok, config} <- SystemProfile.chain(profile, chain),
         threshold when is_integer(threshold) and threshold >= 0 <-
           config.monitoring.lag_alert_threshold_blocks do
      threshold
    else
      _other ->
        Application.get_env(:lasso, :dashboard_status, [])
        |> Keyword.get(:lag_threshold_blocks, 10)
    end
  end

  @doc """
  Determine the comprehensive status of a provider based on multiple factors:
  - Rate limiting (highest priority - even if circuit open)
  - Circuit breaker state
  - Block sync status (for healthy providers)
  - WebSocket reconnection attempts
  - Health check status
  - Failure patterns

  Returns one of:
  - :healthy - All systems operational, synced
  - :lagging - Responsive but lagging blocks
  - :recovering - WebSocket recovering connection
  - :degraded - Has issues but still trying
  - :rate_limited - In cooldown (takes priority even over circuit open)
  - :circuit_open - Complete failure
  - :testing_recovery - Circuit testing recovery
  - :unknown - Cannot determine (rare)
  """
  def determine_provider_status(provider) do
    fields = extract_status_fields(provider)
    circuit_status = transport_circuit_status_from_fields(fields)
    rate_limit_status = transport_rate_limit_status(fields)

    cond do
      circuit_status == :open ->
        :circuit_open

      rate_limit_status == :rate_limited ->
        :rate_limited

      circuit_status == :degraded or rate_limit_status == :degraded ->
        :degraded

      circuit_status == :half_open ->
        :testing_recovery

      ws_recovering?(fields) ->
        :recovering

      fields.health_status == :healthy ->
        block_lag_to_status(
          fields.chain_id,
          fields.instance_id || fields.provider_id,
          fields.profile_id
        )

      fields.health_status in [:unhealthy, :degraded, :misconfigured] ->
        :degraded

      max(fields.consecutive_failures, fields.probe_consecutive_failures) in 3..9 ->
        :degraded

      fields.connection_status == :connecting ->
        :recovering

      fields.connection_status == :connected ->
        block_lag_to_status(
          fields.chain_id,
          fields.instance_id || fields.provider_id,
          fields.profile_id
        )

      fields.connection_status in [:disconnected, :rate_limited] ->
        :degraded

      true ->
        :unknown
    end
  end

  @doc "Returns the provider-wide circuit state across supported transports."
  def transport_circuit_status(provider) when is_map(provider) do
    provider
    |> extract_status_fields()
    |> transport_circuit_status_from_fields()
  end

  defp extract_status_fields(provider) do
    %{
      circuit_state: Map.get(provider, :circuit_state, :closed),
      http_circuit_state: Map.get(provider, :http_circuit_state, :closed),
      ws_circuit_state: Map.get(provider, :ws_circuit_state, :closed),
      http_supported: transport_supported?(provider, :http),
      ws_supported: transport_supported?(provider, :ws),
      health_status: Map.get(provider, :health_status, :unknown),
      connection_status: Map.get(provider, :status, :unknown),
      consecutive_failures: Map.get(provider, :consecutive_failures, 0),
      probe_consecutive_failures: Map.get(provider, :probe_consecutive_failures, 0),
      chain_id: Map.get(provider, :chain_id),
      profile_id: Map.get(provider, :profile_id),
      provider_id: Map.get(provider, :id),
      instance_id: Map.get(provider, :instance_id),
      http_rate_limited: Map.get(provider, :http_rate_limited, false),
      ws_rate_limited: Map.get(provider, :ws_rate_limited, false),
      is_in_cooldown: Map.get(provider, :is_in_cooldown, false),
      reconnect_attempts: Map.get(provider, :reconnect_attempts, 0),
      ws_status: Map.get(provider, :ws_status)
    }
  end

  defp transport_circuit_status_from_fields(fields) do
    states =
      []
      |> maybe_add_transport(fields.http_supported, fields.http_circuit_state)
      |> maybe_add_transport(fields.ws_supported, fields.ws_circuit_state)

    cond do
      states == [] -> fields.circuit_state
      Enum.all?(states, &(&1 == :open)) -> :open
      Enum.any?(states, &(&1 == :open)) -> :degraded
      Enum.any?(states, &(&1 == :half_open)) -> :half_open
      Enum.any?(states, &(&1 == :unknown)) -> :unknown
      true -> :closed
    end
  end

  defp transport_supported?(provider, :http) do
    is_binary(Map.get(provider, :url)) or Map.get(provider, :type) in [:http, :both]
  end

  defp transport_supported?(provider, :ws) do
    is_binary(Map.get(provider, :ws_url)) or Map.get(provider, :type) in [:websocket, :both]
  end

  defp maybe_add_transport(states, true, state), do: [state | states]
  defp maybe_add_transport(states, false, _state), do: states

  defp transport_rate_limit_status(fields) do
    states =
      []
      |> maybe_add_transport(fields.http_supported, fields.http_rate_limited)
      |> maybe_add_transport(fields.ws_supported, fields.ws_rate_limited)

    cond do
      states != [] and Enum.all?(states) -> :rate_limited
      Enum.any?(states) -> :degraded
      states == [] and fallback_rate_limited?(fields) -> :rate_limited
      true -> :clear
    end
  end

  defp fallback_rate_limited?(fields),
    do:
      fields.http_rate_limited or fields.ws_rate_limited or
        fields.health_status == :rate_limited or fields.is_in_cooldown

  defp ws_recovering?(fields) do
    fields.reconnect_attempts > 0 and
      fields.ws_status in [:disconnected, :reconnecting]
  end

  defp block_lag_to_status(chain, provider_id, profile_id) do
    case check_block_lag(chain, provider_id, profile_id) do
      :synced -> :healthy
      :lagging -> :lagging
      :degraded_no_data -> :degraded
      :unavailable -> :unknown
    end
  end

  @doc """
  Check whether all assessable transports lag a qualified profile reference.

  HTTP uses its poll-start reference, and WebSocket uses the fresh observed head.
  Missing, stale, or ambiguous evidence never establishes a lagging verdict.

  Returns:
  - :synced - Within acceptable lag threshold
  - :lagging - Beyond lag threshold
  - :degraded_no_data - Block height polling is failing (distinct from startup transient)
  - :unavailable - No lag data available (fail-open for startup/transient)
  """
  def check_block_lag(chain_id, provider_id), do: check_block_lag(chain_id, provider_id, nil)

  def check_block_lag(chain_id, provider_id, profile_id)
      when is_integer(chain_id) and chain_id > 0 and is_binary(provider_id) do
    SystemProfile.read(profile_id, :unavailable, fn ->
      profile_block_lag(chain_id, provider_id, profile_id)
    end)
  end

  def check_block_lag(_chain, _provider_id, _profile_id), do: :unavailable

  defp profile_block_lag(chain_id, provider_id, profile_id) do
    threshold = lag_threshold_blocks(profile_id, chain_id)

    cond do
      not profile_instance?(profile_id, chain_id, provider_id) ->
        :unavailable

      threshold == 0 ->
        :synced

      true ->
        classify_head_lag(chain_id, provider_id, profile_id, threshold)
    end
  end

  defp profile_instance?(profile_id, chain_id, instance_id) when is_binary(profile_id) do
    profile_id
    |> Catalog.get_profile_providers(chain_id)
    |> Enum.any?(&(&1.instance_id == instance_id))
  end

  defp profile_instance?(_profile_id, _chain_id, _instance_id), do: false

  defp classify_head_lag(chain_id, instance_id, profile_id, threshold) do
    assessments = transport_assessments(chain_id, instance_id, profile_id, threshold)
    assessed = Enum.reject(assessments, &(&1.status == :unknown))

    cond do
      Enum.any?(assessed, &(&1.status == :eligible)) ->
        :synced

      assessed != [] and Enum.all?(assessed, &(&1.status == :lagging)) ->
        :lagging

      check_block_height_source_status(chain_id, instance_id) == :polling_failing ->
        :degraded_no_data

      true ->
        :unavailable
    end
  end

  defp transport_assessments(chain_id, instance_id, profile_id, threshold)
       when is_binary(profile_id) do
    SystemProfile.read(profile_id, [], fn ->
      scoped_assessments(chain_id, instance_id, profile_id, threshold)
    end)
  end

  defp transport_assessments(_chain_id, _instance_id, _profile_id, _threshold), do: []

  defp scoped_assessments(chain_id, instance_id, profile_id, threshold) do
    case HeadEvidence.snapshot(profile_id, chain_id) do
      {:ok, snapshot} ->
        chain_id
        |> Registry.get_observations(instance_id)
        |> Enum.map(fn observation ->
          Observation.assess_transport(
            chain_id,
            instance_id,
            observation.transport,
            snapshot,
            threshold
          )
        end)

      _unavailable ->
        []
    end
  end

  @doc """
  Blocks behind the profile's qualified head, from the provider's best assessable
  transport. Uses the same assessments as `check_block_lag/3`, so the displayed
  lag and the lagging status always agree. Returns nil when no transport can be
  compared with a qualified profile reference.
  """
  def blocks_behind(chain_id, instance_id, profile_id)
      when is_integer(chain_id) and chain_id > 0 and is_binary(instance_id) do
    lags =
      for %{lag: lag} when is_integer(lag) <-
            transport_assessments(
              chain_id,
              instance_id,
              profile_id,
              lag_threshold_blocks(profile_id, chain_id)
            ),
          do: lag

    if lags != [], do: max(0, -Enum.max(lags))
  end

  @doc """
  Check the status of block height tracking for a provider.

  Returns:
  - :ok - Block height tracking is working (has recent height data)
  - :polling_failing - No recent height data
  """
  def check_block_height_source_status(chain_id, provider_id)
      when is_integer(chain_id) and chain_id > 0 and is_binary(provider_id) do
    now_ms = System.system_time(:millisecond)
    observations = Registry.get_observations(chain_id, provider_id)

    cond do
      observations == [] ->
        :ok

      Enum.any?(observations, fn observation ->
        now_ms - observation.observed_at_ms <=
            Observation.effective_stale_after_ms(observation, nil)
      end) ->
        :ok

      true ->
        :polling_failing
    end
  catch
    :exit, _ -> :ok
  end

  def check_block_height_source_status(_chain, _provider_id), do: :ok

  @doc "Get provider status label with enhanced classifications"
  def provider_status_label(provider) do
    provider |> determine_provider_status() |> status_label()
  end

  def status_label(status) do
    case status do
      :circuit_open -> "Circuit Open"
      :testing_recovery -> "Recovering"
      :rate_limited -> "Rate Limited"
      :recovering -> "Recovering"
      :degraded -> "Degraded"
      :lagging -> "Lagging"
      :healthy -> "Healthy"
      :unknown -> "Awaiting Evidence"
    end
  end

  @doc """
  Get comprehensive color scheme for a provider status.
  Returns a map with all color variants for consistent styling across the UI.

  Keys:
  - :hex - Hex color code (for SVG/canvas)
  - :text - Text color class
  - :bg - Background color class
  - :bg_muted - Muted/transparent background class
  - :border - Border color class
  - :dot - Status indicator dot class
  """
  def status_color_scheme(status) do
    case status do
      :circuit_open ->
        %{
          hex: "#dc2626",
          text: "text-red-500",
          bg: "bg-red-500",
          bg_muted: "bg-red-900/40",
          border: "border-red-500",
          dot: "bg-red-500"
        }

      :testing_recovery ->
        %{
          hex: "#f59e0b",
          text: "text-amber-400",
          bg: "bg-amber-400",
          bg_muted: "bg-amber-900/30",
          border: "border-gray-600",
          dot: "bg-amber-400"
        }

      :rate_limited ->
        %{
          hex: "#8b5cf6",
          text: "text-purple-300",
          bg: "bg-purple-400",
          bg_muted: "bg-purple-900/30",
          border: "border-purple-500",
          dot: "bg-purple-400"
        }

      :recovering ->
        %{
          hex: "#f59e0b",
          text: "text-amber-400",
          bg: "bg-amber-400",
          bg_muted: "bg-amber-900/30",
          border: "border-gray-600",
          dot: "bg-amber-400"
        }

      :degraded ->
        %{
          hex: "#f97316",
          text: "text-orange-400",
          bg: "bg-orange-400",
          bg_muted: "bg-orange-900/30",
          border: "border-orange-500",
          dot: "bg-orange-400"
        }

      :lagging ->
        %{
          hex: "#38bdf8",
          text: "text-sky-400",
          bg: "bg-sky-400",
          bg_muted: "bg-sky-900/30",
          border: "border-sky-500",
          dot: "bg-sky-400"
        }

      :healthy ->
        %{
          hex: "#10b981",
          text: "text-emerald-400",
          bg: "bg-emerald-400",
          bg_muted: "bg-emerald-900/30",
          border: "border-gray-600",
          dot: "bg-emerald-400"
        }

      :unknown ->
        %{
          hex: "#6b7280",
          text: "text-gray-400",
          bg: "bg-gray-400",
          bg_muted: "bg-gray-900/30",
          border: "border-gray-600",
          dot: "bg-gray-400"
        }
    end
  end

  @doc "Get provider status CSS text class with enhanced colors"
  def provider_status_class_text(provider) do
    provider |> determine_provider_status() |> status_color_scheme() |> Map.get(:text)
  end

  @doc "Get provider status indicator color (for dots/circles)"
  def provider_status_indicator_class(provider) do
    provider |> determine_provider_status() |> status_color_scheme() |> Map.get(:dot)
  end

  @doc "Get provider status badge classes (background + border for pill badges)"
  def provider_status_badge_class(provider) do
    case determine_provider_status(provider) do
      :healthy -> "bg-emerald-500/10 border-emerald-500/30 text-emerald-400"
      :lagging -> "bg-sky-500/10 border-sky-500/30 text-sky-400"
      :recovering -> "bg-amber-500/10 border-amber-500/30 text-amber-400"
      :testing_recovery -> "bg-amber-500/10 border-amber-500/30 text-amber-400"
      :degraded -> "bg-orange-500/10 border-orange-500/30 text-orange-400"
      :rate_limited -> "bg-purple-500/10 border-purple-500/30 text-purple-400"
      :circuit_open -> "bg-red-500/10 border-red-500/30 text-red-400"
      :unknown -> "bg-gray-500/10 border-gray-500/30 text-gray-400"
    end
  end

  @doc "Check if provider status is considered critical"
  def status_indicator_class(status), do: status_color_scheme(status).dot

  def status_badge_class(status) do
    scheme = status_color_scheme(status)
    [scheme.text, scheme.bg_muted, scheme.border]
  end

  def critical_status?(provider) do
    determine_provider_status(provider) == :circuit_open
  end

  @doc "Check if provider status needs attention"
  def needs_attention?(provider) do
    determine_provider_status(provider) in [:circuit_open, :degraded, :rate_limited]
  end

  @doc "Get status priority for sorting (lower = more critical)"
  def status_priority(provider) do
    case determine_provider_status(provider) do
      :circuit_open -> 1
      :rate_limited -> 2
      :degraded -> 3
      :testing_recovery -> 4
      :recovering -> 5
      :lagging -> 6
      :healthy -> 7
      :unknown -> 8
    end
  end

  @doc "Get provider status breakdown for summary"
  def status_breakdown(providers) when is_list(providers) do
    providers
    |> Enum.group_by(&determine_provider_status/1)
    |> Map.new(fn {status, provider_list} -> {status, length(provider_list)} end)
  end

  @doc "Get severity text CSS class"
  def severity_text_class(:debug), do: "text-gray-400"
  def severity_text_class(:info), do: "text-sky-300"
  def severity_text_class(:warn), do: "text-yellow-300"
  def severity_text_class(:error), do: "text-red-400"
  def severity_text_class(_), do: "text-gray-400"
end
