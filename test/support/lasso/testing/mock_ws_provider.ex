defmodule Lasso.Testing.MockWSProvider do
  @moduledoc """
  Mock WebSocket provider for testing subscription functionality.

  Creates a GenServer that simulates a WebSocket connection and responds to
  eth_subscribe/eth_unsubscribe requests. Integrates with the provider
  infrastructure via Registry.

  ## Features

  - ✅ Responds to eth_subscribe with subscription confirmations
  - ✅ Sends mock subscription events (newHeads, logs)
  - ✅ Handles eth_unsubscribe
  - ✅ Integrates with Catalog and InstanceSubscriptionManager
  - ✅ Automatic cleanup on test exit

  ## Usage

      test "websocket subscriptions" do
        # Start mock WS provider
        {:ok, "mock_ws"} = MockWSProvider.start_mock("test_chain", %{
          id: "mock_ws",
          auto_confirm: true  # Auto-confirm subscriptions
        })

        # Subscribe via UpstreamSubscriptionPool
        {:ok, sub_id} = UpstreamSubscriptionPool.subscribe_client(
          "test_chain", self(), {:newHeads}
        )

        # Send a mock block
        MockWSProvider.send_block("test_chain", "mock_ws", %{
          "number" => "0x100",
          "hash" => "0xabc..."
        })

        # Client receives the event
        assert_receive {:subscription_event, ^sub_id, block}
      end
  """

  use GenServer
  require Logger
  alias Lasso.RPC.Response
  alias Lasso.Core.Support.CircuitBreaker.Snapshot
  alias Lasso.Testing.ChainHelper

  @test_profile "public"

  @doc """
  Starts a mock WebSocket provider and registers it with the chain.

  Options:
  - `:id` (required) - Provider identifier
  - `:profile` - Profile to register provider with (default: "public")
  - `:auto_confirm` - Automatically confirm subscriptions (default: true)
  - `:confirm_delay` - Delay before confirming subscriptions in ms (default: 0)
  - `:priority` - Provider priority (default: 100)
  """
  def start_mock(chain_id, spec) when is_integer(chain_id) and chain_id > 0 and is_map(spec) do
    provider_id = Map.get(spec, :id) || raise "Mock WS provider requires :id field"
    profile = Map.get(spec, :profile, @test_profile)

    provider_config = %{
      id: provider_id,
      name: "Mock WS Provider #{provider_id}",
      url: "http://mock-#{provider_id}.test",
      ws_url: "ws://mock-#{provider_id}.test",
      type: "test",
      priority: Map.get(spec, :priority, 100),
      capabilities: Map.get(spec, :capabilities),
      background_observations: Map.get(spec, :background_observations, false)
    }

    instance_id = Lasso.Providers.InstanceId.derive(chain_id, provider_config)

    with :ok <- ChainHelper.ensure_chain_exists(chain_id, profile: profile),
         {:ok, mock_pid} <-
           GenServer.start_link(
             __MODULE__,
             {chain_id, spec, instance_id},
             name: {:via, Registry, {Lasso.Registry, ws_instance_key(instance_id)}}
           ) do
      Enum.each([:http, :ws], fn transport ->
        Snapshot.put(%Snapshot{
          breaker_id: {instance_id, transport},
          state: :closed,
          generation: 1,
          epoch: System.unique_integer([:positive, :monotonic]),
          owner_pid: mock_pid,
          ready?: true,
          recovery_deadline_us: nil,
          half_open_capacity: 1,
          half_open_inflight: 0,
          control_health: :healthy
        })
      end)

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

      :ets.insert(:lasso_instance_state, {{:ws_status, instance_id}, %{status: :connected}})

      case Lasso.Config.ConfigStore.register_provider_runtime(profile, chain_id, provider_config) do
        :ok ->
          start_instance_subscription_manager(chain_id, instance_id)
          announce_mock_connection(profile, chain_id, provider_id, instance_id)
          setup_cleanup(profile, chain_id, provider_id)
          {:ok, provider_id}

        {:error, reason} ->
          GenServer.stop(mock_pid)
          Lasso.Providers.InstanceState.clear(instance_id)
          {:error, {:registration_failed, reason}}
      end
    else
      {:error, reason} ->
        {:error, {:registration_failed, reason}}
    end
  end

  defp announce_mock_connection(profile, chain_id, provider_id, instance_id) do
    connection_id = "conn_mock_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))

    Lasso.Core.Streaming.InstanceEventBus.broadcast(
      Lasso.Topics.ws_connection(profile, chain_id),
      {:ws_connected, provider_id, connection_id}
    )

    Lasso.Core.Streaming.InstanceEventBus.broadcast(
      Lasso.Topics.ws_conn_instance(instance_id),
      {:ws_connected, instance_id, connection_id}
    )
  end

  @doc """
  Sends a subscription request to the mock provider.
  Used internally by WSConnection.
  """
  def send_message(profile \\ @test_profile, chain_id, provider_id, message) do
    case Registry.lookup(
           Lasso.Registry,
           ws_instance_key(instance_id_for(profile, chain_id, provider_id))
         ) do
      [{pid, _}] -> GenServer.cast(pid, {:send_message, message})
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Sends a mock newHeads block to all subscribers.
  """
  def send_block(chain_id, provider_id, block_header, opts \\ []) when is_map(block_header) do
    profile = Keyword.get(opts, :profile, @test_profile)

    case Registry.lookup(
           Lasso.Registry,
           ws_instance_key(instance_id_for(profile, chain_id, provider_id))
         ) do
      [{pid, _}] -> GenServer.cast(pid, {:broadcast_block, chain_id, block_header})
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Sends a sequence of blocks to all subscribers.

  Useful for testing ordered delivery and backfill scenarios.
  """
  def send_block_sequence(chain_id, provider_id, start_block, count, opts \\ []) do
    delay_ms = Keyword.get(opts, :delay_ms, 10)
    profile = Keyword.get(opts, :profile, @test_profile)

    Enum.each(start_block..(start_block + count - 1), fn block_num ->
      send_block(
        chain_id,
        provider_id,
        %{
          "number" => "0x" <> String.downcase(Integer.to_string(block_num, 16)),
          "hash" => "0x" <> String.downcase(Integer.to_string(block_num * 1000, 16)),
          "timestamp" => "0x" <> String.downcase(Integer.to_string(:os.system_time(:second), 16))
        },
        profile: profile
      )

      if delay_ms > 0 do
        Process.sleep(delay_ms)
      end
    end)

    :ok
  end

  @doc """
  Simulates a disconnect by stopping the mock provider.
  """
  def simulate_disconnect(chain_id, provider_id, opts \\ []) do
    stop_mock(chain_id, provider_id, opts)
  end

  @doc """
  Simulates a provider failure by emitting WSDisconnected event.

  This triggers the failover mechanism in UpstreamSubscriptionPool
  and StreamCoordinator, matching what happens when a real WebSocket
  connection fails.

  Use this in tests instead of directly killing the GenServer, as it
  allows the production failover code to execute and be tested.

  ## Example

      # Send blocks from primary
      MockWSProvider.send_block_sequence(chain, "primary", 1000, 5)

      # Simulate primary failure - triggers failover
      MockWSProvider.simulate_provider_failure(chain, "primary")

      # Wait for failover completion
      assert_receive {:telemetry, [:lasso, :subs, :failover, :completed], _, _}

      # Send blocks from backup
      MockWSProvider.send_block_sequence(chain, "backup", 1005, 5)
  """
  def simulate_provider_failure(
        chain_id,
        provider_id,
        reason \\ :test_failure,
        profile \\ "public"
      )
      when is_integer(chain_id) and chain_id > 0 do
    event = %Lasso.Events.Provider.WSDisconnected{
      ts: System.system_time(:millisecond),
      chain_id: chain_id,
      provider_id: provider_id,
      reason: reason
    }

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      Lasso.Topics.provider_event(profile, chain_id),
      event
    )

    Logger.debug(
      "Simulated provider failure: #{provider_id} on chain_id #{chain_id} (reason: #{inspect(reason)})"
    )

    :ok
  end

  @doc """
  Sends a mock log event to all log subscribers.
  """
  def send_log(chain_id, provider_id, log, opts \\ []) when is_map(log) do
    profile = Keyword.get(opts, :profile, @test_profile)

    case Registry.lookup(
           Lasso.Registry,
           ws_instance_key(instance_id_for(profile, chain_id, provider_id))
         ) do
      [{pid, _}] -> GenServer.cast(pid, {:broadcast_log, chain_id, log})
      [] -> {:error, :not_found}
    end
  end

  @doc """
  Stops a mock WebSocket provider.
  """
  def stop_mock(chain_id, provider_id, opts \\ []) do
    profile = Keyword.get(opts, :profile, @test_profile)
    instance_id = instance_id_for(profile, chain_id, provider_id)

    Lasso.Config.ConfigStore.unregister_provider_runtime(profile, chain_id, provider_id)

    # Stop the InstanceSubscriptionManager if running
    case Registry.lookup(Lasso.Registry, {:instance_sub_manager, instance_id}) do
      [{pid, _}] ->
        if Process.alive?(pid),
          do:
            (try do
               GenServer.stop(pid)
             catch
               _, _ -> :ok
             end)

      [] ->
        :ok
    end

    # Stop the mock WS GenServer
    case Registry.lookup(Lasso.Registry, ws_instance_key(instance_id)) do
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

    :ok
  end

  # GenServer callbacks

  @impl true
  def init({chain, spec, instance_id}) do
    # The mock owns this instance's runtime, including its breaker snapshots.
    # Recovery must find that owner instead of starting production breakers.
    {:ok, _} = Registry.register(Lasso.Registry, {:instance_supervisor, instance_id}, nil)

    state = %{
      chain: chain,
      provider_id: Map.get(spec, :id),
      profile: Map.get(spec, :profile, @test_profile),
      subscriptions: %{},
      auto_confirm: Map.get(spec, :auto_confirm, true),
      confirm_delay: Map.get(spec, :confirm_delay, 0),
      next_sub_id: 1
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_profile, _from, state) do
    {:reply, state.profile, state}
  end

  @impl true
  def handle_call({:send_message, message}, _from, state) do
    # Support WSConnection.send_message/2 compatibility (synchronous)
    new_state = handle_rpc_request(message, state)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:request, _instance, method, params, _timeout_ms, provided_id}, _from, state) do
    # Support WSConnection.request/5 compatibility used by Transport.WebSocket.request/3
    request_id = provided_id || :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    message = %{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "method" => method,
      "params" => params || []
    }

    # Handle eth_subscribe specially to return subscription ID synchronously
    case method do
      "eth_subscribe" ->
        if state.confirm_delay > 0, do: Process.sleep(state.confirm_delay)

        # Generate subscription ID first
        sub_id = generate_sub_id(state)

        # Process the subscription and update state
        new_state = handle_rpc_request(message, state)

        # Broadcast confirmation immediately
        send_response(state.chain, state.provider_id, request_id, sub_id)

        # Return subscription ID wrapped in Response.Success (matches real WSConnection behavior)
        raw_bytes = Jason.encode!(%{"jsonrpc" => "2.0", "id" => request_id, "result" => sub_id})
        response = %Response.Success{id: request_id, jsonrpc: "2.0", raw_bytes: raw_bytes}
        {:reply, {:ok, response}, new_state}

      _ ->
        # For other methods, process normally
        new_state = handle_rpc_request(message, state)
        # Mock response wrapped in Response.Success (matches real WSConnection behavior)
        result = %{"mock" => true}
        raw_bytes = Jason.encode!(%{"jsonrpc" => "2.0", "id" => request_id, "result" => result})
        response = %Response.Success{id: request_id, jsonrpc: "2.0", raw_bytes: raw_bytes}
        {:reply, {:ok, response}, new_state}
    end
  end

  @impl true
  def handle_call({:subscribe, _topic}, _from, state) do
    # Minimal compatibility: acknowledge subscription API
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    # Health/status endpoint used by Transport.WebSocket.healthy?/1
    status = %{
      connected: true,
      endpoint_id: state.provider_id,
      reconnect_attempts: 0
    }

    {:reply, status, state}
  end

  @impl true
  def handle_cast({:send_message, message}, state) do
    # Handle incoming JSON-RPC requests
    new_state = handle_rpc_request(message, state)
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:broadcast_block, chain, block_header}, state) do
    # Send block to all newHeads subscribers
    state.subscriptions
    |> Enum.filter(fn {_sub_id, sub} -> sub.type == :newHeads end)
    |> Enum.each(fn {sub_id, _sub} ->
      send_subscription_event(state.profile, chain, state.provider_id, sub_id, block_header)
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:broadcast_log, chain, log}, state) do
    # Send log to all logs subscribers (with filter matching)
    state.subscriptions
    |> Enum.filter(fn {_sub_id, sub} -> sub.type == :logs end)
    |> Enum.each(fn {sub_id, _sub} ->
      send_subscription_event(state.profile, chain, state.provider_id, sub_id, log)
    end)

    {:noreply, state}
  end

  # Private functions

  defp handle_rpc_request(
         %{"method" => "eth_subscribe", "params" => params, "id" => request_id},
         state
       ) do
    [subscription_type | rest] = params

    case subscription_type do
      "newHeads" ->
        handle_new_heads_subscribe(request_id, state)

      "logs" ->
        [filter | _] = rest
        handle_logs_subscribe(request_id, filter, state)

      _ ->
        send_error_response(state.chain, state.provider_id, request_id, %{
          "code" => -32_601,
          "message" => "Subscription type not supported"
        })

        state
    end
  end

  defp handle_rpc_request(
         %{"method" => "eth_unsubscribe", "params" => [sub_id], "id" => request_id},
         state
       ) do
    new_subscriptions = Map.delete(state.subscriptions, sub_id)

    # Send confirmation
    send_response(state.chain, state.provider_id, request_id, true)

    %{state | subscriptions: new_subscriptions}
  end

  defp handle_rpc_request(_message, state) do
    # Ignore unknown messages
    state
  end

  defp handle_new_heads_subscribe(request_id, state) do
    sub_id = generate_sub_id(state)

    subscription = %{
      type: :newHeads,
      filter: nil,
      request_id: request_id
    }

    new_state = %{
      state
      | subscriptions: Map.put(state.subscriptions, sub_id, subscription),
        next_sub_id: state.next_sub_id + 1
    }

    # Auto-confirm if enabled
    if state.auto_confirm do
      if state.confirm_delay > 0 do
        Process.send_after(
          self(),
          {:confirm_subscription, request_id, sub_id},
          state.confirm_delay
        )
      else
        send_response(new_state.chain, new_state.provider_id, request_id, sub_id)
      end
    end

    new_state
  end

  defp handle_logs_subscribe(request_id, filter, state) do
    sub_id = generate_sub_id(state)

    subscription = %{
      type: :logs,
      filter: filter,
      request_id: request_id
    }

    new_state = %{
      state
      | subscriptions: Map.put(state.subscriptions, sub_id, subscription),
        next_sub_id: state.next_sub_id + 1
    }

    # Auto-confirm if enabled
    if state.auto_confirm do
      if state.confirm_delay > 0 do
        Process.send_after(
          self(),
          {:confirm_subscription, request_id, sub_id},
          state.confirm_delay
        )
      else
        send_response(new_state.chain, new_state.provider_id, request_id, sub_id)
      end
    end

    new_state
  end

  @impl true
  def handle_info({:confirm_subscription, request_id, sub_id}, state) do
    send_response(state.chain, state.provider_id, request_id, sub_id)
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp send_response(chain, provider_id, request_id, result) do
    message = %{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "result" => result
    }

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "raw_messages:#{chain}",
      {:raw_message, provider_id, message, System.monotonic_time(:millisecond)}
    )
  end

  defp send_error_response(chain, provider_id, request_id, error) do
    message = %{
      "jsonrpc" => "2.0",
      "id" => request_id,
      "error" => error
    }

    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "raw_messages:#{chain}",
      {:raw_message, provider_id, message, System.monotonic_time(:millisecond)}
    )
  end

  defp send_subscription_event(profile, chain, provider_id, subscription_id, payload) do
    received_at = System.monotonic_time(:millisecond)
    instance_id = instance_id_for(profile, chain, provider_id)

    # Broadcast instance-scoped subscription event
    Phoenix.PubSub.broadcast(
      Lasso.PubSub,
      "ws:subs:instance:#{instance_id}",
      {:subscription_event, instance_id, subscription_id, payload, received_at}
    )
  end

  defp generate_sub_id(state) do
    "0x" <> Integer.to_string(state.next_sub_id, 16)
  end

  defp setup_cleanup(profile, chain_id, provider_id) do
    instance_id = instance_id_for(profile, chain_id, provider_id)

    ExUnit.Callbacks.on_exit({:cleanup_mock_ws, provider_id}, fn ->
      Logger.debug("Test cleanup: stopping mock WS provider #{provider_id}")
      stop_mock(chain_id, provider_id, profile: profile)

      if instance_id do
        for transport <- [:http, :ws] do
          try do
            Lasso.Core.Support.CircuitBreaker.close({instance_id, transport})
          catch
            :exit, _ -> :ok
          end
        end

        :ets.delete(:lasso_instance_state, {:ws_status, instance_id})
        :ets.delete(:lasso_instance_state, {:health_probe, instance_id})
        :ets.delete(:lasso_instance_state, {:health_block_sync, instance_id})
        :ets.delete(:lasso_instance_state, {:health_routing, instance_id})
      end
    end)
  end

  defp start_instance_subscription_manager(chain_id, instance_id) do
    case Registry.lookup(Lasso.Registry, {:instance_sub_manager, instance_id}) do
      [{_pid, _}] ->
        :ok

      [] ->
        case Lasso.Core.Streaming.InstanceSubscriptionManager.start_link({chain_id, instance_id}) do
          {:ok, _pid} ->
            :ok

          {:error, {:already_started, _pid}} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Failed to start InstanceSubscriptionManager for #{instance_id}: #{inspect(reason)}"
            )

            :ok
        end
    end
  end

  defp ws_instance_key(instance_id), do: {:ws_conn_instance, instance_id}

  defp instance_id_for(profile, chain_id, provider_id) do
    Lasso.Providers.Catalog.lookup_instance_id(profile, chain_id, provider_id) ||
      "#{chain_id}:#{provider_id}"
  end
end
