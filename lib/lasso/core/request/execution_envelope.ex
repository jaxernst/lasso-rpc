defmodule Lasso.RPC.ExecutionEnvelope do
  @moduledoc """
  Immutable bounds and safety policy for one logical JSON-RPC item.

  Callers replace the envelope with the value returned by admission and dispatch
  accounting functions. The absolute monotonic deadline is never extended. The rules live
  in `LassoCore.Budget`; this module supplies the clock, the method classification and the
  execution nonce where a caller leaves them out.
  """

  alias Lasso.RPC.MethodRegistry
  alias LassoCore.Budget

  @type execution_safety :: Budget.execution_safety()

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
                candidate_admission_limit: Budget.max_candidate_admissions(),
                candidate_admission_count: 0,
                dispatched_channels: [],
                extra_send: :available
              ]

  @doc "Least time a request needs left to dispatch."
  defdelegate minimum_attempt_ms, to: Budget

  @doc "Most candidates, and so most dispatches, one request may admit."
  @spec max_candidate_admissions() :: pos_integer()
  defdelegate max_candidate_admissions, to: Budget

  @spec new(String.t(), String.t(), non_neg_integer(), keyword()) :: t()
  def new(request_id, method, timeout_ms, opts \\ [])
      when is_binary(request_id) and is_binary(method) and is_integer(timeout_ms) and
             timeout_ms >= 0 do
    started_at_us =
      case Keyword.get(opts, :started_at_us) do
        value when is_integer(value) -> value
        _ -> System.monotonic_time(:microsecond)
      end

    classification = MethodRegistry.classify(method, Keyword.get(opts, :params, []))

    deadline =
      case Keyword.get(opts, :deadline_us) do
        value when is_integer(value) -> {:some, value}
        nil -> :none
        _ -> raise ArgumentError, "deadline_us must be an absolute monotonic integer"
      end

    nonce = Base.url_encode64(:erlang.term_to_binary(make_ref()), padding: false)

    struct!(
      __MODULE__,
      Budget.new(request_id, timeout_ms, classification, started_at_us, deadline, nonce)
    )
  end

  @spec classify(String.t()) :: execution_safety()
  def classify(method), do: method |> MethodRegistry.classify() |> elem(0)

  @spec remaining_ms(t(), integer()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{} = envelope, now_us \\ System.monotonic_time(:microsecond)),
    do: Budget.remaining_ms(envelope, now_us)

  @doc false
  @spec cap_deadline(t(), integer() | nil) :: t()
  def cap_deadline(%__MODULE__{} = envelope, nil), do: envelope

  def cap_deadline(%__MODULE__{} = envelope, deadline_us) when is_integer(deadline_us),
    do: Budget.cap_deadline(envelope, deadline_us)

  @doc """
  Spends the request's one exploratory extra send, shared by the interventions
  that replace an answer already received: the claim audit's peer and the
  numeric-null recovery's alternate. Fallback phases never renew it, and the
  send still reserves within the deadline and dispatch limit.
  """
  @spec spend_extra_send(t()) :: {:ok, t()} | {:error, :extra_send_spent}
  def spend_extra_send(%__MODULE__{} = envelope), do: Budget.spend_extra_send(envelope)

  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%__MODULE__{} = envelope), do: Budget.enter_fallback_phase(envelope)

  @spec admit_candidate(t(), integer()) ::
          {:ok, t()} | {:error, :candidate_budget_exhausted | :deadline_exhausted}
  def admit_candidate(%__MODULE__{} = envelope, now_us \\ System.monotonic_time(:microsecond)),
    do: Budget.admit_candidate(envelope, now_us)

  @spec reserve_dispatch(t(), String.t(), :http | :ws, integer(), boolean()) ::
          {:ok, t(), pos_integer()}
          | {:error, :deadline_exhausted | :dispatch_budget_exhausted | :duplicate_dispatch}
  def reserve_dispatch(
        %__MODULE__{} = envelope,
        instance_id,
        transport,
        now_us \\ System.monotonic_time(:microsecond),
        fallback_available? \\ true
      ),
      do: Budget.reserve_dispatch(envelope, instance_id, transport, now_us, fallback_available?)

  @spec release_dispatch(t(), String.t(), :http | :ws) :: t()
  def release_dispatch(%__MODULE__{} = envelope, instance_id, transport),
    do: Budget.release_dispatch(envelope, instance_id, transport)

  @doc "Exclude a definitive refusal from the send budget, retaining dispatch evidence."
  @spec exclude_refused_dispatch(t()) :: t()
  def exclude_refused_dispatch(%__MODULE__{} = envelope),
    do: Budget.exclude_refused_dispatch(envelope)
end
