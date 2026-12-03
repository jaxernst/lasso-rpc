defmodule Lasso.RPC.ExecutionEnvelope do
  @moduledoc """
  Immutable bounds and safety policy for one logical JSON-RPC item.

  Callers replace the envelope with the value returned by admission and dispatch
  accounting functions. The absolute monotonic deadline is never extended.
  """

  alias Lasso.RPC.MethodRegistry

  @minimum_attempt_ms 25
  @max_candidate_admissions 16
  @max_replay_safe_dispatches 3

  @doc "Least time a request needs left to dispatch."
  @spec minimum_attempt_ms() :: pos_integer()
  def minimum_attempt_ms, do: @minimum_attempt_ms

  @doc "Most candidates, and so most dispatches, one request may admit."
  @spec max_candidate_admissions() :: pos_integer()
  def max_candidate_admissions, do: @max_candidate_admissions

  @type execution_safety ::
          :replay_safe
          | :raw_transaction_broadcast
          | :subscription
          | :unknown

  @type t :: %__MODULE__{
          request_id: String.t(),
          started_at_us: integer(),
          deadline_us: integer(),
          original_timeout_ms: non_neg_integer(),
          execution_safety: execution_safety(),
          execution_nonce: binary(),
          dispatch_limit: pos_integer(),
          dispatch_count: non_neg_integer(),
          candidate_admission_limit: pos_integer(),
          candidate_admission_count: non_neg_integer(),
          dispatched_channels: term(),
          extra_send: :available | :spent
        }

  @enforce_keys [
    :request_id,
    :started_at_us,
    :deadline_us,
    :original_timeout_ms,
    :execution_safety,
    :execution_nonce,
    :dispatch_limit
  ]
  defstruct @enforce_keys ++
              [
                classified_by: :default,
                dispatch_count: 0,
                candidate_admission_limit: @max_candidate_admissions,
                candidate_admission_count: 0,
                dispatched_channels: MapSet.new(),
                extra_send: :available
              ]

  @spec new(String.t(), String.t(), non_neg_integer(), keyword()) :: t()
  def new(request_id, method, timeout_ms, opts \\ [])
      when is_binary(request_id) and is_binary(method) and is_integer(timeout_ms) and
             timeout_ms >= 0 do
    started_at_us =
      case Keyword.get(opts, :started_at_us) do
        value when is_integer(value) -> value
        _ -> System.monotonic_time(:microsecond)
      end

    {safety, classified_by} = MethodRegistry.classify(method, Keyword.get(opts, :params, []))

    timeout_deadline_us = started_at_us + timeout_ms * 1_000

    deadline_us =
      case Keyword.get(opts, :deadline_us) do
        value when is_integer(value) -> min(timeout_deadline_us, value)
        nil -> timeout_deadline_us
        _ -> raise ArgumentError, "deadline_us must be an absolute monotonic integer"
      end

    %__MODULE__{
      request_id: request_id,
      started_at_us: started_at_us,
      deadline_us: deadline_us,
      original_timeout_ms: timeout_ms,
      execution_safety: safety,
      classified_by: classified_by,
      execution_nonce: Base.url_encode64(:erlang.term_to_binary(make_ref()), padding: false),
      dispatch_limit: dispatch_limit(safety, classified_by)
    }
  end

  @spec classify(String.t()) :: execution_safety()
  def classify(method), do: method |> MethodRegistry.classify() |> elem(0)

  @spec remaining_ms(t(), integer()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{} = envelope, now_us \\ System.monotonic_time(:microsecond)) do
    max(0, div(envelope.deadline_us - now_us, 1_000))
  end

  @doc false
  @spec cap_deadline(t(), integer() | nil) :: t()
  def cap_deadline(%__MODULE__{} = envelope, nil), do: envelope

  def cap_deadline(%__MODULE__{} = envelope, deadline_us) when is_integer(deadline_us) do
    %{envelope | deadline_us: min(envelope.deadline_us, deadline_us)}
  end

  @doc """
  Spends the request's one exploratory extra send, shared by the interventions
  that replace an answer already received: the claim audit's peer and the
  numeric-null recovery's alternate. Fallback phases never renew it, and the
  send still reserves within the deadline and dispatch limit.
  """
  @spec spend_extra_send(t()) :: {:ok, t()} | {:error, :extra_send_spent}
  def spend_extra_send(%__MODULE__{extra_send: :available} = envelope),
    do: {:ok, %{envelope | extra_send: :spent}}

  def spend_extra_send(%__MODULE__{}), do: {:error, :extra_send_spent}

  @doc "Allocates a bounded dispatch budget for the next routing fallback profile."
  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%__MODULE__{execution_safety: :replay_safe} = envelope) do
    limit =
      min(
        envelope.dispatch_count + @max_replay_safe_dispatches,
        @max_candidate_admissions
      )

    %{envelope | dispatch_limit: limit}
  end

  def enter_fallback_phase(%__MODULE__{} = envelope), do: envelope

  @spec admit_candidate(t(), integer()) ::
          {:ok, t()} | {:error, :candidate_budget_exhausted | :deadline_exhausted}
  def admit_candidate(envelope, now_us \\ System.monotonic_time(:microsecond))

  def admit_candidate(%__MODULE__{} = envelope, now_us) when now_us >= envelope.deadline_us,
    do: {:error, :deadline_exhausted}

  def admit_candidate(%__MODULE__{candidate_admission_count: count} = envelope, _now_us)
      when count < envelope.candidate_admission_limit do
    {:ok, %{envelope | candidate_admission_count: count + 1}}
  end

  def admit_candidate(%__MODULE__{}, _now_us), do: {:error, :candidate_budget_exhausted}

  @spec reserve_dispatch(t(), String.t(), :http | :ws, integer(), boolean()) ::
          {:ok, t(), pos_integer()}
          | {:error, :deadline_exhausted | :dispatch_budget_exhausted | :duplicate_dispatch}
  def reserve_dispatch(
        %__MODULE__{} = envelope,
        instance_id,
        transport,
        now_us \\ System.monotonic_time(:microsecond),
        fallback_available? \\ true
      ) do
    remaining_ms = remaining_ms(envelope, now_us)
    channel_key = {instance_id, transport}

    cond do
      remaining_ms < @minimum_attempt_ms ->
        {:error, :deadline_exhausted}

      envelope.dispatch_count >= envelope.dispatch_limit ->
        {:error, :dispatch_budget_exhausted}

      dispatched?(envelope, channel_key) ->
        {:error, :duplicate_dispatch}

      true ->
        updated = %{
          envelope
          | dispatch_count: envelope.dispatch_count + 1,
            dispatched_channels: MapSet.put(envelope.dispatched_channels, channel_key)
        }

        {:ok, updated, attempt_timeout_ms(updated, remaining_ms, fallback_available?)}
    end
  end

  @spec release_dispatch(t(), String.t(), :http | :ws) :: t()
  def release_dispatch(%__MODULE__{} = envelope, instance_id, transport) do
    channel_key = {instance_id, transport}

    if MapSet.member?(envelope.dispatched_channels, channel_key) do
      %{
        envelope
        | dispatch_count: envelope.dispatch_count - 1,
          dispatched_channels: MapSet.delete(envelope.dispatched_channels, channel_key)
      }
    else
      envelope
    end
  end

  @doc "Exclude a definitive refusal from the send budget, retaining dispatch evidence."
  @spec exclude_refused_dispatch(t()) :: t()
  def exclude_refused_dispatch(%__MODULE__{} = envelope) do
    %{envelope | dispatch_limit: min(envelope.dispatch_limit + 1, @max_candidate_admissions)}
  end

  defp dispatched?(%{execution_safety: safety} = envelope, {instance, _})
       when safety in [:raw_transaction_broadcast, :unknown, :subscription] do
    Enum.any?(envelope.dispatched_channels, fn {sent, _} -> sent == instance end)
  end

  defp dispatched?(envelope, key), do: MapSet.member?(envelope.dispatched_channels, key)

  # Only a registered send's contract makes rebroadcast safe; an unregistered
  # method carrying signed bytes may have other effects, so it executes once.
  defp dispatch_limit(:replay_safe, _classified_by), do: @max_replay_safe_dispatches
  defp dispatch_limit(:raw_transaction_broadcast, :registry), do: 3
  defp dispatch_limit(_safety, _classified_by), do: 1

  # Leave time for sequential alternatives and the final evidence lookup.
  defp attempt_timeout_ms(%{execution_safety: :raw_transaction_broadcast}, remaining_ms, _),
    do: max(@minimum_attempt_ms, div(remaining_ms * 60, 100))

  defp attempt_timeout_ms(
         %{execution_safety: :replay_safe, dispatch_count: 1},
         remaining_ms,
         true
       ),
       do: min(remaining_ms, max(@minimum_attempt_ms, div(remaining_ms * 60, 100)))

  defp attempt_timeout_ms(_envelope, remaining_ms, _fallback_available?), do: remaining_ms
end
