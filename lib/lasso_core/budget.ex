defmodule LassoCore.Budget do
  @moduledoc """
  Immutable bounds and safety policy for one logical JSON-RPC item.

  Callers replace the budget with the value returned by admission and dispatch accounting
  functions. The deadline is never extended. Every time is an integer count of microseconds
  since the request started, read by the caller; callers keep times within 2^53 of zero, a
  range every target represents exactly.

  Every function takes and returns the plain map `new/4` builds.
  """

  @minimum_attempt_ms 25
  @max_candidate_admissions 16
  @max_replay_safe_dispatches 3

  @type execution_safety ::
          :replay_safe
          | :raw_transaction_broadcast
          | :subscription
          | :unknown

  @type classified_by :: :registry | :signed_bytes | :default

  @type transport :: :http | :ws
  @type endpoint_key :: {String.t(), transport()}
  @type fallback :: :fallback_available | :no_fallback
  @type dispatch_refusal :: :deadline_exhausted | :dispatch_budget_exhausted | :duplicate_dispatch

  @type t :: %{
          deadline_us: integer(),
          original_timeout_ms: non_neg_integer(),
          execution_safety: execution_safety(),
          classified_by: classified_by(),
          execution_nonce: binary(),
          dispatch_limit: pos_integer(),
          dispatch_count: non_neg_integer(),
          candidate_admission_limit: pos_integer(),
          candidate_admission_count: non_neg_integer(),
          dispatched_channels: [endpoint_key()],
          extra_send: :available | :spent
        }

  @doc "Least time a request needs left to dispatch."
  @spec minimum_attempt_ms() :: pos_integer()
  def minimum_attempt_ms, do: @minimum_attempt_ms

  @doc "Most candidates, and so most dispatches, one request may admit."
  @spec max_candidate_admissions() :: pos_integer()
  def max_candidate_admissions, do: @max_candidate_admissions

  @spec new(
          non_neg_integer(),
          {execution_safety(), classified_by()},
          {:some, integer()} | :none,
          binary()
        ) ::
          t()
  def new(timeout_ms, {safety, classified_by}, deadline, nonce)
      when is_integer(timeout_ms) and timeout_ms >= 0 and is_binary(nonce) do
    timeout_deadline_us = timeout_ms * 1_000

    deadline_us =
      case deadline do
        {:some, value} when is_integer(value) -> min(timeout_deadline_us, value)
        :none -> timeout_deadline_us
      end

    %{
      deadline_us: deadline_us,
      original_timeout_ms: timeout_ms,
      execution_safety: safety,
      classified_by: classified_by,
      execution_nonce: nonce,
      dispatch_limit: dispatch_limit(safety, classified_by),
      dispatch_count: 0,
      candidate_admission_limit: @max_candidate_admissions,
      candidate_admission_count: 0,
      dispatched_channels: [],
      extra_send: :available
    }
  end

  @spec remaining_ms(t(), integer()) :: non_neg_integer()
  def remaining_ms(%{deadline_us: deadline_us}, now_us),
    do: max(div(deadline_us - now_us, 1_000), 0)

  @spec cap_deadline(t(), integer()) :: t()
  def cap_deadline(%{deadline_us: current} = budget, deadline_us) when is_integer(deadline_us) do
    %{budget | deadline_us: min(current, deadline_us)}
  end

  @spec spend_extra_send(t()) :: {:ok, t()} | {:error, :extra_send_spent}
  defp spend_extra_send(%{extra_send: :available} = budget),
    do: {:ok, %{budget | extra_send: :spent}}

  defp spend_extra_send(_budget), do: {:error, :extra_send_spent}

  @type extra_send_check :: :before_clock | {:clock, integer()} | :reserve
  @type extra_send_refusal :: :dispatch_budget_denied | :deadline_denied | :extra_send_spent

  @doc """
  Checks the shared extra-send allowance at each point that can refuse the send.
  The claim path checks time before finding a peer and spends the allowance after
  finding one. Recovery spends it after checking time and keeps a return margin.
  """
  @spec extra_send(t(), :claim | :recovery, extra_send_check()) ::
          :ok | {:ok, t()} | {:error, extra_send_refusal()}
  def extra_send(%{extra_send: :spent}, :recovery, :before_clock),
    do: {:error, :extra_send_spent}

  def extra_send(%{dispatch_count: count, dispatch_limit: limit}, _purpose, :before_clock)
      when count >= limit,
      do: {:error, :dispatch_budget_denied}

  def extra_send(_budget, _purpose, :before_clock), do: :ok

  def extra_send(budget, :claim, {:clock, now_us}) do
    if remaining_ms(budget, now_us) < @minimum_attempt_ms,
      do: {:error, :deadline_denied},
      else: :ok
  end

  def extra_send(%{deadline_us: deadline_us} = budget, :recovery, {:clock, now_us}) do
    return_margin_ms = 25

    if remaining_ms(budget, now_us) < @minimum_attempt_ms + return_margin_ms do
      {:error, :deadline_denied}
    else
      {:ok, budget} = spend_extra_send(budget)
      {:ok, cap_deadline(budget, deadline_us - return_margin_ms * 1_000)}
    end
  end

  def extra_send(budget, :claim, :reserve), do: spend_extra_send(budget)

  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%{execution_safety: :replay_safe, dispatch_count: count} = budget) do
    limit = min(count + @max_replay_safe_dispatches, @max_candidate_admissions)

    %{budget | dispatch_limit: limit}
  end

  def enter_fallback_phase(budget), do: budget

  @spec admit_candidate(t(), integer()) ::
          {:ok, t()} | {:error, :candidate_budget_exhausted | :deadline_exhausted}
  def admit_candidate(%{deadline_us: deadline_us}, now_us) when now_us >= deadline_us,
    do: {:error, :deadline_exhausted}

  def admit_candidate(
        %{candidate_admission_count: count, candidate_admission_limit: limit} = budget,
        _now_us
      )
      when count < limit do
    {:ok, %{budget | candidate_admission_count: count + 1}}
  end

  def admit_candidate(_budget, _now_us), do: {:error, :candidate_budget_exhausted}

  @spec reserve_dispatch(t(), String.t(), transport(), integer(), fallback()) ::
          {:ok, t(), pos_integer()}
          | {:error, dispatch_refusal()}
  def reserve_dispatch(budget, instance_id, transport, now_us, fallback) do
    %{dispatch_count: count, dispatch_limit: limit, dispatched_channels: channels} = budget
    remaining_ms = remaining_ms(budget, now_us)
    channel_key = {instance_id, transport}

    cond do
      remaining_ms < @minimum_attempt_ms ->
        {:error, :deadline_exhausted}

      count >= limit ->
        {:error, :dispatch_budget_exhausted}

      dispatched?(budget, channel_key) ->
        {:error, :duplicate_dispatch}

      true ->
        updated = %{
          budget
          | dispatch_count: count + 1,
            dispatched_channels: [channel_key | channels]
        }

        {:ok, updated, attempt_timeout_ms(updated, remaining_ms, fallback)}
    end
  end

  @doc """
  Whole milliseconds an attempt waits for its upstream from `now_us` until its deadline
  `deadline_us`, both counted from the request's start: the time left rounded up, and at
  least 1.
  """
  @spec wait_ms(integer(), integer()) :: pos_integer()
  def wait_ms(deadline_us, now_us), do: max(div(deadline_us - now_us + 999, 1_000), 1)

  @doc """
  The cutoff for an attempt reserved at `reserved_at_us` with `attempt_timeout_ms`.
  A full remaining-time allocation keeps the request's exact deadline. Shorter attempt
  allocations preserve their reserved fallback share.
  """
  @spec attempt_deadline_us(t(), integer(), pos_integer()) :: integer()
  def attempt_deadline_us(
        %{deadline_us: deadline_us} = budget,
        reserved_at_us,
        attempt_timeout_ms
      ) do
    if attempt_timeout_ms == remaining_ms(budget, reserved_at_us),
      do: deadline_us,
      else: reserved_at_us + attempt_timeout_ms * 1_000
  end

  @spec release_dispatch(t(), String.t(), transport()) :: t()
  def release_dispatch(budget, instance_id, transport) do
    %{dispatch_count: count, dispatched_channels: channels} = budget
    channel_key = {instance_id, transport}

    if :lists.member(channel_key, channels) do
      %{
        budget
        | dispatch_count: count - 1,
          dispatched_channels: List.delete(channels, channel_key)
      }
    else
      budget
    end
  end

  @doc "Exclude a definitive refusal from the send budget, retaining dispatch evidence."
  @spec exclude_refused_dispatch(t()) :: t()
  def exclude_refused_dispatch(%{dispatch_limit: limit} = budget) do
    %{budget | dispatch_limit: min(limit + 1, @max_candidate_admissions)}
  end

  defp dispatched?(%{execution_safety: safety, dispatched_channels: channels}, {instance, _})
       when safety in [:raw_transaction_broadcast, :unknown, :subscription] do
    :lists.any(fn {sent, _} -> sent == instance end, channels)
  end

  defp dispatched?(%{dispatched_channels: channels}, key), do: :lists.member(key, channels)

  # Only a registered send's contract makes rebroadcast safe; an unregistered
  # method carrying signed bytes may have other effects, so it executes once.
  defp dispatch_limit(:replay_safe, _classified_by), do: @max_replay_safe_dispatches
  defp dispatch_limit(:raw_transaction_broadcast, :registry), do: 3
  defp dispatch_limit(_safety, _classified_by), do: 1

  # Leave time for sequential alternatives and the final evidence lookup.
  defp attempt_timeout_ms(%{execution_safety: :raw_transaction_broadcast}, remaining_ms, _),
    do: max(@minimum_attempt_ms, share(remaining_ms, 60))

  defp attempt_timeout_ms(
         %{execution_safety: :replay_safe, dispatch_count: 1},
         remaining_ms,
         :fallback_available
       ),
       do: min(remaining_ms, max(@minimum_attempt_ms, share(remaining_ms, 60)))

  defp attempt_timeout_ms(_budget, remaining_ms, _fallback), do: remaining_ms

  defp share(ms, percent), do: div(ms * percent, 100)
end
