defmodule Lasso.Discovery do
  @moduledoc """
  Unified RPC provider discovery and capability probing.

  Orchestrates multiple probe modules to comprehensively analyze
  an RPC provider's capabilities, limits, and features.

  ## Usage

      # Full probe (all probes)
      Lasso.Discovery.probe("https://eth.example.com")

      # Selective probing
      Lasso.Discovery.probe("https://eth.example.com",
        probes: [:methods, :limits],
        method_level: :standard
      )

      # WebSocket-only probe
      Lasso.Discovery.probe("wss://eth.example.com/ws",
        probes: [:websocket],
        subscription_wait: 30_000
      )

  ## Probe Modules

    * `:methods` - HTTP method support detection
    * `:limits` - Provider limits (block range, batch size, etc.)
    * `:websocket` - WebSocket connection and subscription support
  """

  alias Lasso.Discovery.Probes.{Limits, MethodSupport, WebSocket}
  alias Lasso.Discovery.Response
  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.ProviderHeaders
  alias Lasso.RPC.ProviderCapacity

  @available_probes [:methods, :limits, :websocket]

  @type denial :: {:deny, pos_integer(), atom()}

  @type probe_results :: %{
          url: String.t(),
          probes_run: [atom()],
          timestamp: DateTime.t(),
          methods: [map()] | {:aborted, atom()} | nil,
          limits: map() | nil,
          websocket: map() | nil
        }

  @doc """
  Probes an RPC provider URL for capabilities.

  ## Options

    * `:probes` - List of probes to run (default: all)
    * `:timeout` - Request timeout in ms (default: 10000)
    * `:chain` - Legacy label accepted for compatibility; archive depth uses the live head
    * `:method_level` - Method probe level: :critical, :standard, :full (default: :standard)
    * `:concurrent` - Max concurrent requests (default: 5)
    * `:subscription_wait` - Time to wait for WS subscription events (default: 15000)

  ## Returns

  Map with results from each probe module, or `{:deny, retry_after_ms, reason}`
  when the host refuses the run before probing.
  """
  @spec probe(String.t(), keyword()) :: probe_results() | denial()
  def probe(url, opts \\ []), do: with_run(url, fn -> run_probes(url, opts) end)

  defp run_probes(url, opts) do
    probes = Keyword.get(opts, :probes, @available_probes)
    timestamp = DateTime.utc_now()

    results =
      probes
      |> Enum.filter(&(&1 in @available_probes))
      |> Task.async_stream(
        fn probe -> {probe, run_probe(probe, url, opts)} end,
        timeout: :infinity,
        ordered: false
      )
      |> Enum.reduce(%{}, fn {:ok, {probe, result}}, acc ->
        Map.put(acc, probe, result)
      end)

    Map.merge(results, %{
      url: elem(ProviderHeaders.split_url(url), 0),
      probes_run: probes,
      timestamp: timestamp
    })
  end

  @doc """
  Probes only HTTP method support.

  Shorthand for `probe(url, probes: [:methods], ...)`.
  """
  @spec probe_methods(String.t(), keyword()) :: [map()] | {:aborted, atom()} | denial()
  def probe_methods(url, opts \\ []) do
    level = Keyword.get(opts, :level, :standard)
    timeout = Keyword.get(opts, :timeout, 8_000)
    concurrent = Keyword.get(opts, :concurrent, 3)

    with_run(url, fn ->
      MethodSupport.probe(url, level: level, timeout: timeout, concurrent: concurrent)
    end)
  end

  @doc """
  Probes only provider limits.

  Shorthand for `probe(url, probes: [:limits], ...)`.
  """
  @spec probe_limits(String.t(), keyword()) :: map() | denial()
  def probe_limits(url, opts \\ []), do: with_run(url, fn -> probe_http_limits(url, opts) end)

  defp probe_http_limits(url, opts) do
    timeout = Keyword.get(opts, :timeout, 10_000)

    case Response.request_decoded(%{url: ensure_http_url(url)}, "eth_chainId", [],
           timeout: timeout
         ) do
      {:ok, %{"result" => value}} ->
        case Quantity.decode(value) do
          {:ok, chain_id} when chain_id > 0 -> Limits.probe(ensure_http_url(url), opts)
          _ -> identity_error()
        end

      _ ->
        identity_error()
    end
  end

  defp identity_error do
    %{
      identity: %{
        status: :error,
        recommendation: "Chain identity unavailable; limit probes were not run"
      }
    }
  end

  @doc """
  Probes only WebSocket capabilities.

  Shorthand for `probe(url, probes: [:websocket], ...)`.
  """
  @spec probe_websocket(String.t(), keyword()) :: map() | denial()
  def probe_websocket(url, opts \\ []),
    do: with_run(url, fn -> run_probe(:websocket, url, opts) end)

  defp with_run(url, work) do
    ProviderCapacity.with_lease(
      :discovery,
      fn ->
        {endpoint, _headers} = ProviderHeaders.split_url(url)
        transport = if String.starts_with?(endpoint, ["ws://", "wss://"]), do: :ws, else: :http
        %{target: {:endpoint, endpoint, transport}}
      end,
      work
    )
  end

  @doc """
  Returns the list of available probe types.
  """
  @spec available_probes() :: [atom()]
  def available_probes, do: @available_probes

  @doc """
  Generates capabilities configuration recommendations based on probe results.

  Returns a map suitable for use in provider capabilities configuration.
  """
  @spec generate_capabilities_config(probe_results() | denial()) :: map()
  def generate_capabilities_config({:deny, _, _}), do: %{}

  def generate_capabilities_config(results) do
    config = %{}

    config =
      if results[:limits] do
        limits = results.limits

        config
        |> maybe_add_limit(limits, :block_range, :max_block_range)
        |> maybe_add_limit(limits, :address_count, :max_addresses)
        |> maybe_add_limit(limits, :batch_requests, :max_batch_size)
        |> maybe_add_archive_config(limits)
      else
        config
      end

    config =
      if is_list(results[:methods]) do
        blocked = MethodSupport.find_blocked_categories(results.methods)
        unsupported = MethodSupport.find_unsupported_methods(results.methods, blocked)

        config
        |> Map.put(:unsupported_categories, blocked)
        |> Map.put(:unsupported_methods, unsupported)
      else
        config
      end

    config =
      if results[:websocket] do
        ws = results.websocket

        config
        |> Map.put(:websocket_supported, ws.connected)
        |> maybe_add_subscription_config(ws)
      else
        config
      end

    config
  end

  # Individual probe runners

  defp run_probe(:methods, url, opts) do
    # Methods probe requires HTTP URL
    http_url = ensure_http_url(url)
    level = Keyword.get(opts, :method_level, :standard)
    timeout = Keyword.get(opts, :timeout, 8_000)
    concurrent = Keyword.get(opts, :concurrent, 3)

    MethodSupport.probe(http_url, level: level, timeout: timeout, concurrent: concurrent)
  end

  defp run_probe(:limits, url, opts) do
    probe_http_limits(url, opts)
  end

  defp run_probe(:websocket, url, opts) do
    timeout = Keyword.get(opts, :timeout, 10_000)
    subscription_wait = Keyword.get(opts, :subscription_wait, 15_000)

    WebSocket.probe(url,
      timeout: timeout,
      subscription_wait: subscription_wait,
      chain_id: Keyword.get(opts, :chain_id),
      provider_capabilities: Keyword.get(opts, :provider_capabilities, %{})
    )
  end

  # URL conversion helpers

  defp ensure_http_url("wss://" <> rest), do: "https://" <> rest
  defp ensure_http_url("ws://" <> rest), do: "http://" <> rest
  defp ensure_http_url(url), do: url

  # Helpers for adapter config generation

  defp maybe_add_limit(config, limits, test_key, config_key) do
    case Map.get(limits, test_key) do
      %{status: :limited, value: value} when is_integer(value) ->
        Map.put(config, config_key, value)

      _ ->
        config
    end
  end

  defp maybe_add_archive_config(config, limits) do
    case Map.get(limits, :archive_support) do
      %{status: :supported, value: :full_archive} ->
        Map.put(config, :archive_node, true)

      %{status: :supported, value: :partial_archive} ->
        Map.put(config, :archive_node, :partial)

      %{status: :supported, value: value}
      when value in [:archive_state_only, :archive_logs_only] ->
        Map.put(config, :archive_node, :partial)

      _ ->
        config
    end
  end

  defp maybe_add_subscription_config(config, ws) do
    if ws.connected and ws.subscriptions do
      supported =
        ws.subscriptions
        |> Enum.filter(fn {_type, result} -> result.status == :supported end)
        |> Enum.map(fn {type, _} -> type end)

      Map.put(config, :supported_subscriptions, supported)
    else
      config
    end
  end
end
