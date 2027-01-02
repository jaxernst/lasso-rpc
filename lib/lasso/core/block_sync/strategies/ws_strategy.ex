defmodule Lasso.BlockSync.Strategies.WsStrategy do
  @moduledoc """
  WebSocket subscription strategy for block sync.

  Subscribes to `newHeads` via InstanceSubscriptionManager and reports:
  - Block heights with rich metadata (hash, timestamp)
  - Status changes (active, stale, failed)

  ## Staleness Detection

  If no newHeads events are received within `staleness_threshold_ms`, the
  strategy reports itself as stale. The Worker can then continue HTTP fallback.

  ## Events received

  Events come via InstanceSubscriptionRegistry dispatch:
  - `{:instance_subscription_event, instance_id, {:newHeads}, payload, received_at}`
  - `{:instance_subscription_invalidated, instance_id, {:newHeads}, reason}`
  """

  @behaviour Lasso.BlockSync.Strategy

  require Logger

  alias Lasso.BlockSync.HeldHeaders
  alias Lasso.Core.Streaming.{InstanceSubscriptionManager, InstanceSubscriptionRegistry}
  alias Lasso.Observations.HeadObservation

  @default_staleness_threshold_ms 35_000

  defstruct [
    :instance_id,
    :chain_id,
    :parent,
    :staleness_threshold_ms,
    :staleness_timer_ref,
    :status,
    :last_block_time,
    :last_height,
    :subscription_status
  ]

  @type t :: %__MODULE__{
          instance_id: String.t(),
          chain_id: pos_integer(),
          parent: pid(),
          staleness_threshold_ms: non_neg_integer(),
          staleness_timer_ref: reference() | nil,
          status: atom(),
          last_block_time: integer() | nil,
          last_height: non_neg_integer() | nil,
          subscription_status: atom()
        }

  ## Strategy Callbacks

  @impl true
  def start(chain_id, instance_id, opts) do
    parent = Keyword.get(opts, :parent, self())

    staleness_threshold =
      Keyword.get(opts, :staleness_threshold_ms, @default_staleness_threshold_ms)

    state = %__MODULE__{
      instance_id: instance_id,
      chain_id: chain_id,
      parent: parent,
      staleness_threshold_ms: staleness_threshold,
      staleness_timer_ref: nil,
      status: :connecting,
      last_block_time: nil,
      last_height: nil,
      subscription_status: :pending
    }

    case do_subscribe(state) do
      {:ok, new_state} ->
        new_state = schedule_staleness_check(new_state)
        {:ok, new_state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def stop(%__MODULE__{
        staleness_timer_ref: ref,
        instance_id: instance_id
      }) do
    if ref, do: Process.cancel_timer(ref)

    InstanceSubscriptionManager.release(instance_id, {:newHeads})
    InstanceSubscriptionRegistry.unregister_consumer(instance_id, {:newHeads})

    :ok
  end

  @impl true
  def healthy?(%__MODULE__{status: status}) do
    status == :active
  end

  @impl true
  def source, do: :ws

  @impl true
  def get_status(%__MODULE__{} = state) do
    %{
      status: state.status,
      subscription_status: state.subscription_status,
      last_height: state.last_height,
      last_block_time: state.last_block_time,
      staleness_threshold_ms: state.staleness_threshold_ms
    }
  end

  @impl true
  def handle_message(:check_staleness, state) do
    new_state = check_staleness(state)
    new_state = schedule_staleness_check(new_state)
    {:ok, new_state}
  end

  def handle_message(_other, state) do
    {:ok, state}
  end

  ## Public API (for Worker)

  @spec handle_new_head(t(), map()) :: t()
  def handle_new_head(%__MODULE__{} = state, payload) do
    handle_new_head(state, payload, System.monotonic_time(:millisecond))
  end

  @spec handle_new_head(t(), map(), integer()) :: t()
  def handle_new_head(%__MODULE__{} = state, payload, received_at_ms)
      when is_integer(received_at_ms) do
    process_new_head(state, payload, received_at_ms)
  end

  @spec handle_invalidation(t(), term()) :: t()
  def handle_invalidation(%__MODULE__{} = state, reason) do
    InstanceSubscriptionManager.release(state.instance_id, {:newHeads})

    Logger.debug("WS subscription invalidated",
      chain_id: state.chain_id,
      instance_id: state.instance_id,
      reason: inspect(reason)
    )

    new_state = %{state | status: :failed, subscription_status: :invalidated}
    send(state.parent, {:status, state.instance_id, :ws, :failed})

    new_state
  end

  @spec resubscribe(t()) :: {:ok, t()} | {:error, term()}
  def resubscribe(%__MODULE__{} = state) do
    case do_subscribe(state) do
      {:ok, new_state} ->
        {:ok, schedule_staleness_check(new_state)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  ## Private Functions

  defp do_subscribe(state) do
    # Register in InstanceSubscriptionRegistry so Worker receives events
    InstanceSubscriptionRegistry.register_consumer(state.instance_id, {:newHeads})

    case InstanceSubscriptionManager.acquire(state.instance_id, {:newHeads}) do
      {:ok, status} ->
        Logger.debug("WS newHeads subscription registered",
          chain_id: state.chain_id,
          instance_id: state.instance_id,
          status: status
        )

        new_state = %{state | status: :connecting, subscription_status: status}
        {:ok, new_state}

      {:error, reason} ->
        Logger.debug("WS subscription failed",
          chain_id: state.chain_id,
          instance_id: state.instance_id,
          reason: inspect(reason)
        )

        InstanceSubscriptionManager.release(state.instance_id, {:newHeads})
        InstanceSubscriptionRegistry.unregister_consumer(state.instance_id, {:newHeads})
        send(state.parent, {:status, state.instance_id, :ws, :failed})
        {:error, reason}
    end
  end

  defp process_new_head(state, payload, received_at_ms) do
    now = System.system_time(:millisecond)
    # Two clock readings, each rounded, can date a newer head 1 ms before the last one, and
    # the registry then refuses it. The offset moves only when the VM corrects its clock.
    observed_at_ms = received_at_ms + System.time_offset(:millisecond)

    case HeadObservation.new_head(state.chain_id, state.instance_id, payload, observed_at_ms) do
      {:ok, observation} ->
        send(state.parent, {:head_observation, observation})
        HeldHeaders.put(state.chain_id, state.instance_id, payload)

        first_block = state.last_block_time == nil

        new_state = %{
          state
          | status: :active,
            last_block_time: now,
            last_height: observation.height
        }

        cond do
          first_block ->
            Logger.debug("WS subscription active (first block received)",
              chain_id: state.chain_id,
              instance_id: state.instance_id,
              height: observation.height
            )

            send(state.parent, {:status, state.instance_id, :ws, :active})

          state.status == :stale ->
            Logger.debug("WS subscription recovered from stale",
              chain_id: state.chain_id,
              instance_id: state.instance_id,
              height: observation.height
            )

            send(state.parent, {:status, state.instance_id, :ws, :active})

          true ->
            :ok
        end

        new_state

      {:error, reason} ->
        Logger.warning("Ignoring malformed newHeads payload",
          chain_id: state.chain_id,
          instance_id: state.instance_id,
          reason: inspect(reason)
        )

        :telemetry.execute(
          [:lasso, :block_sync, :observation, :invalid],
          %{count: 1},
          %{chain_id: state.chain_id, instance_id: state.instance_id, transport: :ws}
        )

        state
    end
  end

  defp check_staleness(state) do
    case state.last_block_time do
      nil ->
        if state.status == :active do
          mark_stale(state)
        else
          state
        end

      last_time ->
        age = System.system_time(:millisecond) - last_time

        if age > state.staleness_threshold_ms and state.status == :active do
          mark_stale(state)
        else
          state
        end
    end
  end

  defp mark_stale(state) do
    Logger.warning("WS subscription stale (no events)",
      chain_id: state.chain_id,
      instance_id: state.instance_id,
      threshold_ms: state.staleness_threshold_ms
    )

    send(state.parent, {:status, state.instance_id, :ws, :stale})

    %{state | status: :stale}
  end

  defp schedule_staleness_check(state) do
    if state.staleness_timer_ref do
      Process.cancel_timer(state.staleness_timer_ref)
    end

    check_interval = div(state.staleness_threshold_ms, 2)

    ref =
      Process.send_after(
        state.parent,
        {:ws_strategy, :check_staleness, state.instance_id},
        check_interval
      )

    %{state | staleness_timer_ref: ref}
  end
end
