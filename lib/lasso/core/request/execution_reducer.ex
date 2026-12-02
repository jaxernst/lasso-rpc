defmodule Lasso.RPC.ExecutionReducer do
  @moduledoc """
  Pure logical-clock reducer for one authorized attempt.

  Event timestamps are authoritative. An event is eligible only when its stamp
  is strictly before the decision deadline.
  """

  alias Lasso.RPC.{AttemptIdentity, AttemptTerminal}
  alias LassoCore.Attempt

  @observation_kinds [
    :send_started,
    :send_confirmed,
    :not_dispatched,
    :response,
    :invalid_response,
    :transport_failure,
    :predispatch_failure,
    :cancelled,
    :task_exit
  ]

  @enforce_keys [:identity, :started_us, :deadline_us]
  defstruct @enforce_keys ++
              [
                dispatch_certainty: :not_dispatched,
                terminal: nil,
                terminal_at_us: nil,
                terminal_event: nil,
                committed: false,
                seen: %{},
                observations: %{},
                late_observations: [],
                protocol_violations: [],
                sticky_violations: []
              ]

  @type t :: %__MODULE__{}
  @type event :: %{
          required(:id) => term(),
          required(:kind) => atom(),
          required(:event_us) => integer(),
          optional(atom()) => term()
        }

  @spec new(AttemptIdentity.t(), integer(), integer()) :: t()
  def new(%AttemptIdentity{} = identity, started_us, deadline_us)
      when is_integer(started_us) and is_integer(deadline_us) and deadline_us >= started_us do
    %__MODULE__{identity: identity, started_us: started_us, deadline_us: deadline_us}
  end

  @spec observe(t(), event()) :: t()
  def observe(%__MODULE__{} = state, event), do: observe_many(state, [event])

  @doc "Reduces a bounded observation batch with one normalization/sort pass."
  @spec observe_many(t(), [event()]) :: t()
  def observe_many(%__MODULE__{} = state, events) when is_list(events) do
    staged = Enum.map(events, &stage/1)
    state |> core() |> Attempt.observe(staged) |> restore(state)
  end

  @spec close_deadline(t()) :: t()
  def close_deadline(%__MODULE__{} = state),
    do: state |> core() |> Attempt.close_deadline() |> restore(state)

  @spec close_deadline(t(), :not_dispatched | :indeterminate | :dispatched) :: t()
  def close_deadline(%__MODULE__{terminal: nil}, certainty)
      when certainty not in [:not_dispatched, :indeterminate, :dispatched],
      do: raise(ArgumentError, "invalid dispatch certainty: #{inspect(certainty)}")

  def close_deadline(%__MODULE__{} = state, certainty),
    do: state |> core() |> Attempt.close_deadline(certainty) |> restore(state)

  @spec commit(t()) :: t()
  def commit(%__MODULE__{terminal: nil}),
    do: raise(ArgumentError, "cannot commit without a terminal")

  def commit(%__MODULE__{} = state), do: state |> core() |> Attempt.commit() |> restore(state)

  @spec eligible?(t(), integer()) :: boolean()
  def eligible?(%__MODULE__{} = state, event_us), do: Attempt.eligible?(core(state), event_us)

  @spec terminal_fact(t()) :: AttemptTerminal.t()
  def terminal_fact(%__MODULE__{terminal: :response, terminal_event: event, identity: identity}) do
    opts =
      []
      |> maybe_option(:error_code, event)
      |> maybe_option(:error_category, event)
      |> maybe_option(:retry_after_ms, event)

    AttemptTerminal.Response.new(identity, event.response_kind, event.io_duration_us, opts)
  end

  def terminal_fact(%__MODULE__{
        terminal: :invalid_response,
        terminal_event: event,
        identity: identity
      }),
      do: AttemptTerminal.InvalidResponse.new(identity, event.reason, event.io_duration_us)

  def terminal_fact(%__MODULE__{
        terminal: :predispatch_failure,
        terminal_event: event,
        identity: identity
      }),
      do: AttemptTerminal.PredispatchFailure.new(identity, event.reason, event.elapsed_us)

  def terminal_fact(%__MODULE__{
        terminal: :transport_failure,
        terminal_event: %{kind: :task_exit},
        identity: identity,
        dispatch_certainty: certainty
      }),
      do: AttemptTerminal.TransportFailure.new(identity, :unknown, certainty)

  def terminal_fact(%__MODULE__{
        terminal: :transport_failure,
        terminal_event: event,
        identity: identity,
        dispatch_certainty: certainty
      }) do
    opts = maybe_option([], :io_duration_us, event)
    AttemptTerminal.TransportFailure.new(identity, event.reason, certainty, opts)
  end

  def terminal_fact(%__MODULE__{terminal: :cancelled, terminal_event: event, identity: identity}),
    do:
      AttemptTerminal.Cancelled.new(
        identity,
        event.reason,
        event.certainty,
        event.censoring_boundary_us
      )

  def terminal_fact(%__MODULE__{
        terminal: :deadline,
        identity: identity,
        dispatch_certainty: certainty,
        started_us: started_us,
        deadline_us: deadline_us
      }),
      do:
        AttemptTerminal.Deadline.new(
          identity,
          certainty,
          Attempt.deadline_elapsed_us(%{
            dispatch_certainty: certainty,
            started_us: started_us,
            deadline_us: deadline_us
          })
        )

  def terminal_fact(%__MODULE__{}),
    do: raise(ArgumentError, "cannot materialize without a terminal")

  defp maybe_option(options, key, event) do
    case Map.fetch(event, key) do
      {:ok, value} -> Keyword.put(options, key, value)
      :error -> options
    end
  end

  defp core(%__MODULE__{observations: observations} = state) do
    state
    |> Map.from_struct()
    |> Map.delete(:identity)
    |> Map.put(
      :observation_keys,
      Map.new(observations, fn {kind, event} -> {kind, order_key(event)} end)
    )
  end

  defp restore(core, state), do: struct(state, Map.delete(core, :observation_keys))

  defp order_key(event), do: :erlang.term_to_binary(event)

  defp stage(%{id: _id, kind: kind, event_us: event_us} = event)
       when kind in @observation_kinds and is_integer(event_us) do
    normalized = normalize(event)
    {normalized, order_key(normalized)}
  end

  defp stage(event), do: raise(ArgumentError, "invalid observation: #{inspect(event)}")

  defp normalize(%{id: id, kind: kind, event_us: event_us} = event) do
    base = %{id: bounded_id(id), kind: kind, event_us: bounded_integer(event_us, :event_us)}

    normalized =
      Enum.reduce(
        [
          :certainty,
          :reason,
          :response_kind,
          :error_code,
          :error_category,
          :retry_after_ms,
          :io_duration_us,
          :elapsed_us,
          :censoring_boundary_us
        ],
        base,
        fn key, acc ->
          case Map.fetch(event, key) do
            {:ok, value} -> Map.put(acc, key, bounded_metadata(key, value))
            :error -> acc
          end
        end
      )

    validate_observation!(normalized)
  end

  defp bounded_id(id) when is_integer(id), do: bounded_integer(id, :id)
  defp bounded_id(id) when is_binary(id), do: Lasso.RPC.BoundedIdentifier.encode(id)
  defp bounded_id(_id), do: raise(ArgumentError, "observation id must be an integer or string")

  defp bounded_integer(value, _field)
       when is_integer(value) and value >= -9_223_372_036_854_775_808 and
              value <= 9_223_372_036_854_775_807,
       do: value

  defp bounded_integer(_value, field), do: raise(ArgumentError, "invalid #{field}")

  defp bounded_metadata(:certainty, value)
       when value in [:not_dispatched, :indeterminate, :dispatched],
       do: value

  defp bounded_metadata(:error_code, value)
       when is_integer(value) and value in -2_147_483_648..2_147_483_647,
       do: value

  defp bounded_metadata(key, value)
       when key in [:io_duration_us, :elapsed_us, :censoring_boundary_us, :retry_after_ms] do
    value = bounded_integer(value, key)
    if value < 0, do: raise(ArgumentError, "invalid #{key}"), else: value
  end

  defp bounded_metadata(_key, value) when is_atom(value), do: value

  defp bounded_metadata(key, value) when is_binary(value),
    do: Lasso.RPC.ExecutionFact.bounded!(value, key)

  defp bounded_metadata(key, _value), do: raise(ArgumentError, "invalid #{key}")

  defp validate_observation!(%{kind: :response, response_kind: kind, io_duration_us: _} = event)
       when kind in [:success, :application_error],
       do: event

  defp validate_observation!(
         %{kind: :invalid_response, reason: reason, io_duration_us: _} = event
       )
       when reason in [
              :invalid_json,
              :invalid_envelope,
              :unsupported_version,
              :id_mismatch,
              :unexpected_notification,
              :unexpected_batch
            ],
       do: event

  defp validate_observation!(%{kind: :predispatch_failure, reason: reason, elapsed_us: _} = event)
       when reason in [
              :encode,
              :request_build,
              :connect_failure,
              :pool_unavailable,
              :not_connected,
              :invalid_frame,
              :local
            ],
       do: event

  defp validate_observation!(
         %{kind: :transport_failure, reason: reason, certainty: certainty} = event
       )
       when reason in [
              :connection,
              :closed,
              :timeout,
              :protocol,
              :tls,
              :dns,
              :local_capacity,
              :unknown
            ] and certainty in [:indeterminate, :dispatched],
       do: event

  defp validate_observation!(
         %{kind: :cancelled, reason: reason, certainty: certainty, censoring_boundary_us: _} =
           event
       )
       when reason in [:caller_abandoned, :socket_closed, :owner_shutdown, :superseded] and
              certainty in [:not_dispatched, :indeterminate, :dispatched],
       do: event

  defp validate_observation!(%{kind: kind} = event)
       when kind in [:send_started, :send_confirmed, :not_dispatched, :task_exit],
       do: event

  defp validate_observation!(event),
    do: raise(ArgumentError, "observation lacks legal metadata: #{inspect(event)}")
end
