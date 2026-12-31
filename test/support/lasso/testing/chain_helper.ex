defmodule Lasso.Testing.ChainHelper do
  @moduledoc """
  Helper utilities for managing test chains and their supervisors.

  Consolidates chain creation and supervisor management logic used by
  mock providers during integration testing.
  """

  require Logger

  alias Lasso.Config.{ChainConfig, ConfigStore, HistoryCompatibility}
  alias Lasso.Config.ChainConfig.{Provider, Routing}
  alias Lasso.Fleet.{Document, SystemView}
  alias LassoWeb.Dashboard.ProviderConnection

  @test_profile "public"

  @doc """
  Ensures a chain exists for the given profile and its supervisors are running.

  If the chain doesn't exist, creates it with default test configuration.
  If the chain exists but supervisors aren't running, starts them.

  ## Options
  - `:profile` - Profile to use (default: "public")
  """
  @spec ensure_chain_exists(pos_integer(), keyword()) :: :ok | {:error, term()}
  def ensure_chain_exists(chain_id, opts \\ []) when is_integer(chain_id) and chain_id > 0 do
    profile = Keyword.get(opts, :profile, @test_profile)

    case Lasso.Config.ConfigStore.get_chain(profile, chain_id) do
      {:ok, _chain_config} ->
        ensure_chain_supervisors_running(profile, chain_id)

      {:error, :not_found} ->
        Logger.info("Chain #{chain_id} not found, creating for mock provider")

        put_chain(profile, chain_id, default_chain_config(chain_id))
    end
  end

  @doc """
  Returns default chain configuration for test chains.
  """
  @spec default_chain_config(pos_integer()) :: map()
  def default_chain_config(chain_id) when is_integer(chain_id) and chain_id > 0 do
    %{
      chain_id: chain_id,
      display_name: "Chain #{chain_id}",
      providers: [],
      connection: %{
        heartbeat_interval: 30_000,
        reconnect_interval: 5_000,
        max_reconnect_attempts: 5
      },
      failover: %{
        enabled: false,
        max_backfill_blocks: 100,
        backfill_timeout: 30_000
      }
    }
  end

  @doc """
  Checks if the chain supervisor is running for a given profile and chain.
  """
  @spec chain_supervisor_running?(String.t(), pos_integer()) :: boolean()
  def chain_supervisor_running?(profile, chain_id) when is_integer(chain_id) do
    Lasso.ProfileChainSupervisor.running?(profile, chain_id)
  end

  @doc "Publishes a test chain through its profile document."
  def put_chain(profile, name, %{chain_id: chain_id} = attrs) when is_binary(name) do
    attrs = Map.update(attrs, :url_aliases, [name], &[name | &1])
    put_chain(profile, chain_id, attrs)
  end

  def put_chain(profile, chain_id, attrs) when is_integer(chain_id) do
    document = profile_document(profile)

    name =
      Enum.find_value(document.chains, Integer.to_string(chain_id), fn {name, chain} ->
        if chain.chain_id == chain_id, do: name
      end)

    data = Document.stringify(attrs)
    providers = Enum.map(Map.get(attrs, :providers, []), &provider(&1, attrs[:selection]))

    with {:ok, routing} <- Routing.from_chain(Map.put_new(data, "providers", []), providers) do
      display_name = data["display_name"] || data["name"]

      chain = %ChainConfig{
        chain_id: chain_id,
        display_name: display_name,
        name: display_name,
        url_aliases: data["url_aliases"] || [],
        head_policy: data["head_policy"] || "off",
        verify_logs: Map.get(data, "verify_logs", "off"),
        retry_null_latest: Map.get(data, "retry_null_latest", false),
        verify_logs_sample: Map.get(data, "verify_logs_sample", 1),
        verify_logs_defer_s: Map.get(data, "verify_logs_defer_s", 0),
        block_time_ms: data["block_time_ms"],
        providers: providers,
        routing: routing,
        timeouts: data["timeouts"] || %{},
        websocket: Document.websocket(data["websocket"], data),
        monitoring: Document.monitoring(data["monitoring"] || %{}, data["block_time_ms"])
      }

      publish(document, Map.put(document.chains, name, chain))
    end
  end

  @doc "Adds a test provider through the published chain's profile document."
  def add_provider(profile, chain_id, attrs) do
    document = profile_document(profile)
    {name, chain} = Enum.find(document.chains, fn {_, chain} -> chain.chain_id == chain_id end)
    provider = provider(attrs, nil)
    chain = %{chain | providers: chain.providers ++ [provider]}
    publish(document, Map.put(document.chains, name, chain))
  end

  @doc "Removes a test chain through its profile document."
  def remove_chain(profile, chain_id) do
    with {:ok, chain} <- ConfigStore.get_chain(profile, chain_id) do
      document = profile_document(profile)

      chains =
        Map.reject(document.chains, fn {_, config} -> config.chain_id == chain.chain_id end)

      if chains == %{} and Map.get(document, :test_fixture?) do
        ConfigStore.remove_profile(profile)
      else
        publish(document, chains)
      end
    end
  end

  defp profile_document(profile) do
    Enum.find(ConfigStore.published_fleet().documents, &(&1.profile_id == profile)) ||
      %{
        profile_id: profile,
        scope: :system,
        slug: profile,
        name: profile,
        rps_limit: 100,
        burst_limit: 500,
        test_fixture?: true,
        chains: %{}
      }
  end

  defp publish(document, chains) do
    spec = %{document | chains: chains}

    case ConfigStore.get_profile(document.profile_id) do
      {:ok, _} -> ConfigStore.update_profile(spec)
      {:error, :not_found} -> ConfigStore.inject_profile(spec)
    end
  end

  defp provider(%Provider{} = provider, _selection), do: provider

  defp provider(attrs, selection) do
    data = HistoryCompatibility.provider(attrs, selection)
    capabilities = Map.get(data, :capabilities, Map.get(data, "capabilities"))
    data |> Document.stringify() |> Map.put("capabilities", capabilities) |> Document.provider()
  end

  defp ensure_chain_supervisors_running(profile, chain_id) do
    case Lasso.ProfileChainSupervisor.running?(profile, chain_id) do
      true ->
        :ok

      false ->
        case Lasso.Config.ConfigStore.get_chain(profile, chain_id) do
          {:ok, chain_config} ->
            start_chain_supervisors(profile, chain_id, chain_config)

          {:error, _} = error ->
            error
        end
    end
  end

  defp start_chain_supervisors(profile, chain_id, chain_config) do
    case Lasso.ProfileChainSupervisor.start_profile_chain(profile, chain_id, chain_config) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reads lag from the same projected connection data as the standalone dashboard."
  def dashboard_head_lag(chain_id, instance_id, profile_id) do
    SystemView.current()
    |> SystemView.entry(profile_id)
    |> ProviderConnection.fetch_connections()
    |> Enum.find_value(:unavailable, fn connection ->
      if connection.chain_id == chain_id and connection.instance_id == instance_id,
        do: connection.head_lag
    end)
  end
end
