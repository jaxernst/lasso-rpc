defmodule Lasso.RPC.ExecutionEnvelope do
  @moduledoc """
  Immutable bounds and safety policy for one logical JSON-RPC item.

  Callers replace the envelope with the value returned by admission and dispatch
  accounting functions. The absolute monotonic deadline is never extended. The rules live
  in `LassoCore.Budget`; this module supplies the clock, the method classification and the
  execution nonce where a caller leaves them out, keeps times absolute where the core counts
  them from the request's start, and carries the dispatched channels as a `MapSet`, which
  the core sees as a list.
  """

  alias Lasso.RPC.{BudgetView, MethodRegistry}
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
          dispatched_channels: MapSet.t({String.t(), :http | :ws}),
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
                dispatched_channels: MapSet.new(),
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

    budget =
      budget(
        method,
        Keyword.get(opts, :params, []),
        timeout_ms,
        started_at_us,
        Keyword.get(opts, :deadline_us)
      )

    BudgetView.envelope(request_id, started_at_us, budget)
  end

  @doc """
  The budget of a request for `method` started at `started_at_us`, counted from that start,
  with a fresh execution nonce and capped at the absolute `deadline_us` when one is given.
  """
  @spec budget(String.t(), term(), non_neg_integer(), integer(), integer() | nil) :: Budget.t()
  def budget(method, params, timeout_ms, started_at_us, deadline_us) do
    deadline =
      case deadline_us do
        value when is_integer(value) -> {:some, value - started_at_us}
        nil -> :none
        _ -> raise ArgumentError, "deadline_us must be an absolute monotonic integer"
      end

    nonce = Base.url_encode64(:erlang.term_to_binary(make_ref()), padding: false)
    Budget.new(timeout_ms, MethodRegistry.classify(method, params), deadline, nonce)
  end

  @spec classify(String.t()) :: execution_safety()
  def classify(method), do: method |> MethodRegistry.classify() |> elem(0)

  @spec remaining_ms(t(), integer()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{} = envelope, now_us \\ System.monotonic_time(:microsecond)),
    do: Budget.remaining_ms(budget(envelope), since_start(envelope, now_us))

  @doc false
  @spec cap_deadline(t(), integer() | nil) :: t()
  def cap_deadline(%__MODULE__{} = envelope, nil), do: envelope

  def cap_deadline(%__MODULE__{} = envelope, deadline_us) when is_integer(deadline_us),
    do:
      envelope(
        envelope,
        Budget.cap_deadline(budget(envelope), since_start(envelope, deadline_us))
      )

  @doc """
  Spends the request's one exploratory extra send, shared by the interventions
  that replace an answer already received: the claim audit's peer and the
  numeric-null recovery's alternate. Fallback phases never renew it, and the
  send still reserves within the deadline and dispatch limit.
  """
  @spec spend_extra_send(t()) :: {:ok, t()} | {:error, :extra_send_spent}
  def spend_extra_send(%__MODULE__{} = envelope) do
    with {:ok, budget} <- Budget.spend_extra_send(budget(envelope)),
         do: {:ok, envelope(envelope, budget)}
  end

  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%__MODULE__{} = envelope),
    do: envelope(envelope, Budget.enter_fallback_phase(budget(envelope)))

  @spec admit_candidate(t(), integer()) ::
          {:ok, t()} | {:error, :candidate_budget_exhausted | :deadline_exhausted}
  def admit_candidate(%__MODULE__{} = envelope, now_us \\ System.monotonic_time(:microsecond)) do
    with {:ok, budget} <-
           Budget.admit_candidate(budget(envelope), since_start(envelope, now_us)),
         do: {:ok, envelope(envelope, budget)}
  end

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
    with {:ok, budget, attempt_timeout_ms} <-
           Budget.reserve_dispatch(
             budget(envelope),
             instance_id,
             transport,
             since_start(envelope, now_us),
             fallback_available?
           ),
         do: {:ok, envelope(envelope, budget), attempt_timeout_ms}
  end

  @doc """
  The absolute cutoff for an attempt reserved at `reserved_at_us` with `attempt_timeout_ms`.
  """
  @spec attempt_deadline_us(t(), integer(), pos_integer()) :: integer()
  def attempt_deadline_us(%__MODULE__{} = envelope, reserved_at_us, attempt_timeout_ms),
    do:
      envelope.started_at_us +
        Budget.attempt_deadline_us(
          budget(envelope),
          since_start(envelope, reserved_at_us),
          attempt_timeout_ms
        )

  @spec release_dispatch(t(), String.t(), :http | :ws) :: t()
  def release_dispatch(%__MODULE__{} = envelope, instance_id, transport),
    do: envelope(envelope, Budget.release_dispatch(budget(envelope), instance_id, transport))

  @doc "Exclude a definitive refusal from the send budget, retaining dispatch evidence."
  @spec exclude_refused_dispatch(t()) :: t()
  def exclude_refused_dispatch(%__MODULE__{} = envelope),
    do: envelope(envelope, Budget.exclude_refused_dispatch(budget(envelope)))

  defp since_start(envelope, monotonic_us), do: monotonic_us - envelope.started_at_us

  defp budget(envelope), do: BudgetView.budget(envelope)
  defp envelope(envelope, budget), do: BudgetView.put_budget(envelope, budget)
end
