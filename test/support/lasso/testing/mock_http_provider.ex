defmodule Lasso.Testing.MockHTTPProvider do
  @moduledoc """
  Behavior-based mock HTTP provider for integration testing.

  Integrates with MockProviderBehavior to simulate rich failure scenarios
  like degraded performance, intermittent failures, rate limiting, etc.

  ## Features

  - ✅ Behavior-based responses (healthy, failing, degraded, etc.)
  - ✅ Stateful behaviors (call counting, time-based transitions)
  - ✅ Integrates with Catalog and CircuitBreaker
  - ✅ Automatic cleanup on test exit

  ## Usage

      test "circuit breaker failover" do
        setup_providers([
          %{id: "primary", behavior: :healthy},
          %{id: "backup", behavior: :always_fail}
        ])

        # Requests are routed to mock providers based on behavior
        {:ok, result, _ctx} = RequestPipeline.execute_via_channels(
          chain, "eth_blockNumber", []
        )
      end
  """

  use GenServer
  require Logger

  alias Lasso.Testing.{MockProviderBehavior, ChainHelper}

  @doc """
  Starts a mock HTTP provider and registers it with the chain.

  Options:
  - `:id` (required) - Provider identifier
  - `:profile` - Profile to register provider with (default: "public")
  - `:behavior` - Behavior specification (default: :healthy)
  - `:priority` - Provider priority (default: 100)
  """
  def start_mock(chain, spec) when is_map(spec) do
    provider_id = Map.get(spec, :id) || raise "Mock HTTP provider requires :id field"
    profile = Map.get(spec, :profile, "public")

    # Start the GenServer
    {:ok, pid} =
      GenServer.start_link(
        __MODULE__,
        {chain, spec},
        name:
          {:via, Registry,
           {Lasso.Registry, {:http_provider, provider_id}, Map.get(spec, :predispatch_failure)}}
      )

    # Create provider config
    provider_config = %{
      id: provider_id,
      name: "Mock HTTP Provider #{provider_id}",
      url: "http://mock-#{provider_id}.test",
      type: "test",
      priority: Map.get(spec, :priority, 100),
      archival: Map.get(spec, :archival, true),
      capabilities: Map.get(spec, :capabilities),
      background_observations: Map.get(spec, :background_observations, true),
      # Mark as mock for routing
      __mock__: true
    }

    with :ok <- ChainHelper.ensure_chain_exists(chain, profile: profile),
         :ok <-
           Lasso.Config.ConfigStore.register_provider_runtime(profile, chain, provider_config),
         :ok <- Lasso.RPC.ChainSupervisor.ensure_provider(profile, chain, provider_config),
         instance_id when is_binary(instance_id) <-
           Lasso.Providers.Catalog.lookup_instance_id(profile, chain, provider_id),
         :ok <- GenServer.call(pid, {:own_instance, instance_id}),
         {:ok, _channel} <-
           Lasso.RPC.TransportRegistry.get_channel(profile, chain, provider_id, :http) do
      ensure_circuit_breaker(instance_id, :http)

      :ets.insert(:lasso_instance_state, {
        {:health_probe, instance_id},
        %{
          status: :healthy,
          http_status: :healthy,
          consecutive_failures: 0,
          last_error: nil,
          last_health_check: System.system_time(:millisecond)
        }
      })

      setup_cleanup(profile, chain, provider_id, instance_id)

      Logger.debug("Started mock HTTP provider #{provider_id} for #{chain}")
      {:ok, provider_id}
    else
      error ->
        rollback_start(profile, chain, provider_id, pid)
        {:error, {:registration_failed, error}}
    end
  end

  @doc """
  Executes an RPC request against a mock provider using its configured behavior.

  This is called by the test HTTP client to route requests to the mock.
  """
  def execute_request(provider_id, method, params) do
    case Registry.lookup(Lasso.Registry, {:http_provider, provider_id}) do
      [{pid, _}] ->
        GenServer.call(pid, {:execute_request, method, params}, 60_000)

      [] ->
        {:error, :provider_not_found}
    end
  end

  @doc "The pre-dispatch failure reason this mock was configured with, or nil."
  def predispatch_failure(provider_id) do
    case Registry.lookup(Lasso.Registry, {:http_provider, provider_id}) do
      [{_pid, reason}] -> reason
      [] -> nil
    end
  end

  @doc """
  Stops a mock HTTP provider.
  """
  def stop_mock(chain, provider_id), do: stop_mock("public", chain, provider_id)

  def stop_mock(profile, chain, provider_id) do
    case Registry.lookup(Lasso.Registry, {:http_provider, provider_id}) do
      [{pid, _}] ->
        if Process.alive?(pid) do
          try do
            GenServer.stop(pid)
          catch
            _, _ -> :ok
          end
        else
          :ok
        end

      [] ->
        :ok
    end

    Lasso.Providers.remove_provider(profile, chain, provider_id)
  end

  defp ensure_circuit_breaker(instance_id, transport) do
    breaker_id = {instance_id, transport}

    try do
      case Lasso.Core.Support.CircuitBreaker.get_state(breaker_id) do
        %{} -> :ok
        _ -> start_circuit_breaker(breaker_id)
      end
    catch
      :exit, _ -> start_circuit_breaker(breaker_id)
    end
  end

  defp start_circuit_breaker(breaker_id) do
    case Lasso.Core.Support.CircuitBreaker.start_link({breaker_id, %{}}) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      _ -> :ok
    end
  end

  # GenServer callbacks

  @impl true
  def init({_chain, spec}) do
    behavior = Map.get(spec, :behavior, :healthy)
    provider_id = Map.get(spec, :id)

    state = %{
      provider_id: provider_id,
      behavior: behavior,
      call_count: 0,
      start_time: System.monotonic_time(:millisecond)
    }

    {:ok, state}
  end

  @impl true
  def terminate(_reason, %{provider_id: provider_id}) do
    Registry.unregister(Lasso.Registry, {:http_provider, provider_id})
    :ok
  end

  @impl true
  def handle_call({:own_instance, instance_id}, _from, state) do
    # Profile publication must leave the mock’s breaker under test ownership.
    {:ok, _} = Registry.register(Lasso.Registry, {:instance_supervisor, instance_id}, nil)
    {:reply, :ok, state}
  end

  def handle_call({:execute_request, method, params}, _from, state) do
    # Increment call count
    state = %{state | call_count: state.call_count + 1}

    # Execute the behavior
    request_state = %{
      call_count: state.call_count,
      start_time: state.start_time
    }

    Logger.debug(
      "MockHTTPProvider[#{state.provider_id}]: executing behavior #{inspect(state.behavior)} for #{method}"
    )

    result =
      MockProviderBehavior.execute_behavior(
        state.behavior,
        method,
        params,
        request_state
      )

    Logger.debug("MockHTTPProvider[#{state.provider_id}]: behavior result: #{inspect(result)}")

    # Convert to JSONRPC response format
    response =
      case result do
        {:ok, unwrapped_result} ->
          # MockProviderBehavior returns unwrapped values (e.g., "0x1", [], %{...})
          # BehaviorHttpClient will wrap these in JSONRPC format
          {:ok, unwrapped_result}

        {:error, %Lasso.JSONRPC.Error{} = error} ->
          # Return as error tuple for the client to handle
          {:error, error}

        {:error, other} ->
          # Convert other errors to JSONRPC errors
          {:error,
           %Lasso.JSONRPC.Error{
             code: -32_000,
             message: "Mock provider error: #{inspect(other)}",
             category: :provider_error,
             retriable?: true
           }}
      end

    {:reply, response, state}
  end

  defp rollback_start(profile, chain, provider_id, pid) do
    Lasso.Providers.remove_provider(profile, chain, provider_id)
    if Process.alive?(pid), do: GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp setup_cleanup(profile, chain, provider_id, instance_id) do
    ExUnit.Callbacks.on_exit({:cleanup_mock_http, provider_id}, fn ->
      Logger.debug("Test cleanup: stopping mock HTTP provider #{provider_id}")
      stop_mock(profile, chain, provider_id)

      if instance_id do
        for transport <- [:http, :ws] do
          try do
            Lasso.Core.Support.CircuitBreaker.close({instance_id, transport})
          catch
            :exit, _ -> :ok
          end
        end

        :ets.delete(:lasso_instance_state, {:health_probe, instance_id})
        :ets.delete(:lasso_instance_state, {:health_block_sync, instance_id})
        :ets.delete(:lasso_instance_state, {:health_routing, instance_id})
      end
    end)
  end
end
