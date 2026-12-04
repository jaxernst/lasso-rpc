defmodule LassoCore.Attempt do
  @moduledoc """
  What one authorized attempt has established from its observations, in logical time.

  Times are integer microseconds on the attempt's monotonic clock, between its start and its
  deadline. An observation counts only when its stamp is strictly before the deadline; a later
  one, or one after the attempt committed, is kept as late evidence. Observations arrive
  normalized, their identifiers and texts already bounded and their metadata checked, each
  with the bytes that order two observations of one kind stamped in the same microsecond. The
  attempt keeps at most one observation of each kind, the earliest, and folds them in stamp
  order to its dispatch certainty and terminal.
  """

  @max_observations 16

  # Observations at one stamp fold in this order of kinds.
  @kinds [
    :send_started,
    :send_confirmed,
    :not_dispatched,
    :predispatch_failure,
    :task_exit,
    :transport_failure,
    :cancelled,
    :invalid_response,
    :response
  ]

  @type certainty :: :not_dispatched | :indeterminate | :dispatched
  @type observation :: %{
          required(:id) => integer() | binary(),
          required(:kind) => atom(),
          required(:event_us) => integer(),
          optional(atom()) => term()
        }

  # The shell's state may carry fields of its own beside these.
  @type t :: %{
          required(:started_us) => integer(),
          required(:deadline_us) => integer(),
          required(:dispatch_certainty) => certainty(),
          required(:terminal) => atom() | nil,
          required(:terminal_at_us) => integer() | nil,
          required(:terminal_event) => observation() | nil,
          required(:committed) => boolean(),
          required(:seen) => %{optional(integer() | binary()) => observation()},
          required(:observations) => %{optional(atom()) => observation()},
          required(:observation_keys) => %{optional(atom()) => binary()},
          required(:late_observations) => [observation()],
          required(:protocol_violations) => [map()],
          required(:sticky_violations) => [map()],
          optional(atom()) => term()
        }

  @type window :: %{
          required(:started_us) => integer(),
          required(:deadline_us) => integer(),
          required(:dispatch_certainty) => certainty(),
          optional(atom()) => term()
        }

  @doc "An attempt that has observed nothing."
  @spec new(integer(), integer()) :: t()
  def new(started_us, deadline_us) do
    %{
      started_us: started_us,
      deadline_us: deadline_us,
      dispatch_certainty: :not_dispatched,
      terminal: nil,
      terminal_at_us: nil,
      terminal_event: nil,
      committed: false,
      seen: %{},
      observations: %{},
      observation_keys: %{},
      late_observations: [],
      protocol_violations: [],
      sticky_violations: []
    }
  end

  @doc """
  Stages a batch of observations, each with its ordering bytes, and refolds the attempt once
  when any was accepted.
  """
  @spec observe(t(), [{observation(), binary()}]) :: t()
  def observe(state, observations), do: observe(state, observations, :unchanged)

  defp observe(state, [], :accepted), do: refold(state)
  defp observe(state, [], :unchanged), do: state

  defp observe(state, [{observation, key} | rest], staged) do
    case stage(state, observation, key) do
      {:accepted, next} -> observe(next, rest, :accepted)
      {:unchanged, next} -> observe(next, rest, staged)
    end
  end

  @doc """
  Closes an attempt with no terminal at its deadline, committed. A send that started without
  proof it never left makes the attempt indeterminate. An attempt with a terminal commits it.
  """
  @spec close_deadline(t()) :: t()
  def close_deadline(%{terminal: nil, deadline_us: deadline_us} = state) do
    state =
      case unresolved_send?(state, deadline_us) do
        true -> promote(state, :indeterminate)
        false -> state
      end

    deadline(state)
  end

  def close_deadline(state), do: commit(state)

  @doc "As `close_deadline/1`, raising the attempt to at least `certainty`."
  @spec close_deadline(t(), certainty()) :: t()
  def close_deadline(%{terminal: nil} = state, certainty),
    do: state |> promote(certainty) |> deadline()

  def close_deadline(state, _certainty), do: commit(state)

  @doc "Commits an attempt that has a terminal."
  @spec commit(t()) :: t()
  def commit(state), do: %{state | committed: true}

  @doc "Whether an observation stamped at `event_us` is before the deadline."
  @spec eligible?(t(), integer()) :: boolean()
  def eligible?(%{deadline_us: deadline_us}, event_us), do: event_us < deadline_us

  @doc "How long a deadline terminal says the attempt ran: nothing when it never left."
  @spec deadline_elapsed_us(window()) :: integer()
  def deadline_elapsed_us(%{dispatch_certainty: :not_dispatched}), do: 0

  def deadline_elapsed_us(%{started_us: started_us, deadline_us: deadline_us}),
    do: deadline_us - started_us

  defp deadline(%{deadline_us: deadline_us} = state),
    do: %{state | terminal: :deadline, terminal_at_us: deadline_us, committed: true}

  defp stage(state, %{id: id, event_us: event_us} = observation, key) do
    case existing(state, id) do
      {:some, existing} -> {:unchanged, reused(state, existing, observation)}
      :none -> fresh(state, observation, key, event_us)
    end
  end

  defp fresh(
         %{committed: committed, deadline_us: deadline_us} = state,
         observation,
         _key,
         event_us
       )
       when committed or event_us >= deadline_us,
       do: {:unchanged, late(state, observation)}

  defp fresh(state, observation, key, _event_us),
    do: {:accepted, state |> put_seen(observation) |> keep_earliest(observation, key)}

  defp existing(%{seen: seen, observations: observations}, id) do
    case seen do
      %{^id => observation} -> {:some, observation}
      _unseen -> stored(Map.values(observations), id)
    end
  end

  defp stored(observations, id) do
    case :lists.search(fn %{id: stored_id} -> stored_id == id end, observations) do
      {:value, observation} -> {:some, observation}
      false -> :none
    end
  end

  defp reused(state, existing, observation) do
    case existing == observation do
      true -> state
      false -> bounded_violation(state, observation, :observation_id_reused)
    end
  end

  defp late(%{seen: seen, late_observations: late} = state, %{id: id} = observation) do
    case room?(Map.values(seen)) do
      true ->
        %{
          state
          | late_observations: append_bounded(late, observation),
            seen: Map.put(seen, id, observation)
        }

      false ->
        bounded_violation(state, observation, :observation_limit_exceeded)
    end
  end

  defp put_seen(%{seen: seen} = state, %{id: id} = observation) do
    case room?(Map.values(seen)) do
      true -> %{state | seen: Map.put(seen, id, observation)}
      false -> state
    end
  end

  defp keep_earliest(state, %{kind: kind, event_us: event_us} = observation, key) do
    %{observations: observations, observation_keys: keys} = state

    case {observations, keys} do
      {%{^kind => %{event_us: current_us}}, %{^kind => current_key}} ->
        case precedes?({event_us, key}, {current_us, current_key}) do
          true -> store(state, observation, key)
          false -> state
        end

      _absent ->
        store(state, observation, key)
    end
  end

  # Two observations of one kind order by stamp, then by their ordering bytes compared
  # bytewise.
  defp precedes?({a_us, a_key}, {b_us, b_key}),
    do: a_us < b_us or (a_us == b_us and a_key < b_key)

  defp store(%{observations: observations, observation_keys: keys} = state, observation, key) do
    %{kind: kind} = observation

    %{
      state
      | observations: Map.put(observations, kind, observation),
        observation_keys: Map.put(keys, kind, key)
    }
  end

  defp refold(%{observations: observations, sticky_violations: sticky} = state) do
    start = %{
      state
      | dispatch_certainty: :not_dispatched,
        terminal: nil,
        terminal_at_us: nil,
        terminal_event: nil,
        protocol_violations: sticky
    }

    @kinds
    |> in_kind_order(observations)
    |> by_stamp([])
    |> fold_all(start)
  end

  defp fold_all([], state), do: state
  defp fold_all([observation | rest], state), do: fold_all(rest, fold(state, observation))

  defp in_kind_order([], _observations), do: []

  defp in_kind_order([kind | kinds], observations) do
    case observations do
      %{^kind => observation} -> [observation | in_kind_order(kinds, observations)]
      _absent -> in_kind_order(kinds, observations)
    end
  end

  # A stable sort by stamp, so observations at one stamp keep their order of kinds.
  defp by_stamp([], sorted), do: sorted
  defp by_stamp([observation | rest], sorted), do: by_stamp(rest, insert(observation, sorted))

  defp insert(observation, []), do: [observation]

  defp insert(
         %{event_us: event_us} = observation,
         [%{event_us: first_us} = first | rest] = sorted
       ) do
    case first_us <= event_us do
      true -> [first | insert(observation, rest)]
      false -> [observation | sorted]
    end
  end

  defp fold(%{terminal: nil} = state, observation), do: fold_open(state, observation)
  defp fold(state, observation), do: fold_after_terminal(state, observation)

  defp fold_after_terminal(state, %{kind: kind, event_us: event_us} = observation)
       when kind in [:response, :invalid_response] do
    state
    |> promote(:dispatched)
    |> terminal(kind, event_us, observation)
    |> violation(observation, :observation_after_terminal)
  end

  defp fold_after_terminal(state, observation) do
    state =
      case observed_certainty(observation) do
        {:some, certainty} -> promote(state, certainty)
        :none -> state
      end

    violation(state, observation, :observation_after_terminal)
  end

  defp fold_open(state, %{kind: :send_started}), do: state
  defp fold_open(state, %{kind: :send_confirmed}), do: promote(state, :dispatched)

  defp fold_open(%{dispatch_certainty: :not_dispatched} = state, %{kind: :not_dispatched}),
    do: state

  defp fold_open(state, %{kind: :not_dispatched} = observation),
    do: violation(state, observation, :certainty_regression)

  defp fold_open(state, %{kind: kind, event_us: event_us} = observation)
       when kind in [:response, :invalid_response],
       do: state |> promote(:dispatched) |> terminal(kind, event_us, observation)

  defp fold_open(
         %{dispatch_certainty: :not_dispatched} = state,
         %{kind: :predispatch_failure, event_us: event_us} = observation
       ),
       do: terminal(state, :predispatch_failure, event_us, observation)

  defp fold_open(state, %{kind: :predispatch_failure} = observation),
    do: violation(state, observation, :predispatch_after_send)

  defp fold_open(state, %{kind: kind, event_us: event_us, certainty: certainty} = observation)
       when kind in [:transport_failure, :cancelled] do
    %{dispatch_certainty: current} = state
    {resolved, resolved_observation} = resolve_certainty(state, observation, certainty)

    case rank(resolved) < rank(current) do
      true ->
        state
        |> promote(current)
        |> terminal(kind, event_us, censored(state, %{resolved_observation | certainty: current}))
        |> violation(observation, :certainty_regression)

      false ->
        state
        |> promote(resolved)
        |> terminal(kind, event_us, censored(state, resolved_observation))
    end
  end

  defp fold_open(state, %{kind: :task_exit, event_us: event_us} = observation),
    do: state |> promote(:indeterminate) |> terminal(:transport_failure, event_us, observation)

  defp promote(%{dispatch_certainty: current} = state, certainty) do
    case rank(certainty) > rank(current) do
      true -> %{state | dispatch_certainty: certainty}
      false -> state
    end
  end

  defp rank(:not_dispatched), do: 0
  defp rank(:indeterminate), do: 1
  defp rank(:dispatched), do: 2

  defp terminal(state, kind, event_us, observation),
    do: %{state | terminal: kind, terminal_at_us: event_us, terminal_event: observation}

  defp violation(%{protocol_violations: violations} = state, observation, reason),
    do: %{state | protocol_violations: violations ++ [%{reason: reason, event: observation}]}

  defp bounded_violation(state, observation, reason) do
    %{sticky_violations: sticky, protocol_violations: violations} = state
    sticky = append_bounded(sticky, %{reason: reason, event: observation})

    %{
      state
      | sticky_violations: sticky,
        protocol_violations: take(sticky ++ violations, @max_observations)
    }
  end

  defp append_bounded(items, item) do
    case room?(items) do
      true -> [item | items]
      false -> items
    end
  end

  defp room?(items), do: count(items, 0) < @max_observations

  defp count([], counted), do: counted
  defp count([_item | rest], counted), do: count(rest, counted + 1)

  defp take(_items, 0), do: []
  defp take([], _left), do: []
  defp take([item | rest], left), do: [item | take(rest, left - 1)]

  defp observed_certainty(%{kind: kind})
       when kind in [:response, :invalid_response, :send_confirmed],
       do: {:some, :dispatched}

  defp observed_certainty(%{certainty: certainty}), do: {:some, certainty}
  defp observed_certainty(_observation), do: :none

  # A cancellation that claims no send while a started send has no proof it never left is
  # indeterminate, censored at the cancellation.
  defp resolve_certainty(
         state,
         %{kind: :cancelled, event_us: event_us} = observation,
         :not_dispatched
       ) do
    case unresolved_send?(state, event_us) do
      true ->
        {:indeterminate, %{observation | certainty: :indeterminate}}

      false ->
        {:not_dispatched, observation}
    end
  end

  defp resolve_certainty(_state, observation, certainty), do: {certainty, observation}

  defp censored(
         %{started_us: started_us},
         %{kind: :cancelled, certainty: certainty, event_us: event_us} = observation
       )
       when certainty in [:indeterminate, :dispatched],
       do: %{observation | censoring_boundary_us: max(event_us - started_us, 1)}

  defp censored(_state, observation), do: observation

  defp unresolved_send?(%{observations: observations}, boundary_us) do
    case observations do
      %{send_started: %{event_us: started_us}} when started_us <= boundary_us ->
        unproven_send?(observations, started_us, boundary_us)

      _no_send ->
        false
    end
  end

  defp unproven_send?(%{not_dispatched: %{event_us: proof_us}}, started_us, boundary_us),
    do: proof_us < started_us or proof_us > boundary_us

  defp unproven_send?(_observations, _started_us, _boundary_us), do: true

  @type gate :: %{
          certainty: certainty(),
          started_at_us: integer() | nil,
          confirmed_at_us: integer() | nil
        }
  @type ending :: {:commit, term(), [observation()]} | :deadline
  @type completion ::
          {:commit, observation()}
          | {:fail, atom()}
          | {:deadline, {:some, observation()} | :none}

  @doc """
  Why an attempt ends before its transport starts: a caller already gone, then a shutdown
  already asked for.
  """
  @spec abandonment(:alive | :down, boolean()) :: {:abandon, atom()} | :proceed
  def abandonment(:down, _shutdown_requested), do: {:abandon, :caller_abandoned}
  def abandonment(:alive, true), do: {:abandon, :owner_shutdown}
  def abandonment(:alive, false), do: :proceed

  @doc """
  The cancellation an abandoned attempt records at its start, with the closed gate's
  certainty and no censoring.
  """
  @spec abandoned(integer(), atom(), certainty()) :: observation()
  def abandoned(started_us, reason, certainty) do
    %{
      id: -7,
      kind: :cancelled,
      event_us: started_us,
      reason: reason,
      certainty: certainty,
      censoring_boundary_us: 0
    }
  end

  @doc """
  What a transport task's completion settles. A terminal stamped at or after the deadline
  closes the attempt at its deadline with that terminal's evidence of the send, and a
  completion at or after the deadline closes it without. Before the deadline, the
  completion's terminal commits when it was stamped no later than the completion and agrees
  with the result's shape; a missing, conflicting, later or disagreeing terminal fails the
  attempt's protocol.
  """
  @spec completion(integer(), term(), integer(), :success | :error | :unknown) :: completion()
  def completion(deadline_us, {:ok, %{event_us: event_us} = terminal}, _completed_at_us, _result)
      when event_us >= deadline_us,
      do: {:deadline, {:some, terminal}}

  def completion(deadline_us, _candidate, completed_at_us, _result)
      when completed_at_us >= deadline_us,
      do: {:deadline, :none}

  def completion(_deadline_us, candidate, completed_at_us, result),
    do: validate(candidate, completed_at_us, result)

  defp validate({:ok, %{event_us: event_us}}, completed_at_us, _result)
       when event_us > completed_at_us,
       do: {:fail, :terminal_after_completion}

  defp validate({:ok, terminal}, _completed_at_us, result) do
    case agrees?(result, terminal) do
      true -> {:commit, terminal}
      false -> {:fail, :terminal_result_mismatch}
    end
  end

  defp validate(:missing, _completed_at_us, _result), do: {:fail, :missing_terminal}

  defp validate({:conflict, _terminal}, _completed_at_us, _result),
    do: {:fail, :conflicting_terminal}

  @doc "The shape of a transport result: a success, an error or neither."
  @spec result_kind(term()) :: :success | :error | :unknown
  def result_kind({:ok, _value}), do: :success
  def result_kind({:ok, _value, _elapsed}), do: :success
  def result_kind({:error, _reason}), do: :error
  def result_kind({:error, _reason, _elapsed}), do: :error
  def result_kind(_result), do: :unknown

  defp agrees?(result, %{kind: :response, response_kind: :success}), do: result == :success

  defp agrees?(result, %{kind: :response, response_kind: :application_error}),
    do: result == :error

  defp agrees?(result, %{kind: kind})
       when kind in [:predispatch_failure, :invalid_response, :transport_failure],
       do: result == :error

  defp agrees?(_result, _terminal), do: false

  @doc """
  How an attempt ends at `event_us` for a cause the transport did not report: before the
  deadline it commits the cause's result and observation, otherwise it closes at the deadline.
  A protocol failure and a task exit commit a task exit; a cancellation commits the closed
  gate's certainty, censored from the attempt's start unless nothing was sent.
  """
  @spec ending(integer(), integer(), tuple()) :: ending()
  def ending(deadline_us, event_us, _cause) when event_us >= deadline_us, do: :deadline

  def ending(_deadline_us, event_us, {:protocol, reason}),
    do:
      {:commit, {:error, {:attempt_protocol, protocol_reason(reason)}},
       [%{id: -3, kind: :task_exit, event_us: event_us}]}

  def ending(_deadline_us, event_us, {:exit, reason}),
    do:
      {:commit, {:error, {:transport_task_exit, exit_reason(reason)}},
       [%{id: -4, kind: :task_exit, event_us: event_us}]}

  def ending(_deadline_us, event_us, {:cancel, reason, certainty, started_us}) do
    {:commit, {:error, :caller_abandoned},
     [
       %{
         id: -5,
         kind: :cancelled,
         event_us: event_us,
         reason: reason,
         certainty: certainty,
         censoring_boundary_us: censoring(certainty, event_us, started_us)
       }
     ]}
  end

  defp censoring(:not_dispatched, _event_us, _started_us), do: 0
  defp censoring(_certainty, event_us, started_us), do: max(event_us - started_us, 1)

  defp protocol_reason(reason)
       when reason in [
              :conflicting_terminal,
              :missing_completion,
              :missing_terminal,
              :invalid_terminal,
              :terminal_after_completion,
              :terminal_result_mismatch
            ],
       do: reason

  defp protocol_reason(_reason), do: :invalid_completion

  defp exit_reason(reason) when reason in [:killed, :normal, :noproc, :shutdown], do: reason
  defp exit_reason({:shutdown, _detail}), do: :shutdown
  defp exit_reason(_reason), do: :transport_crashed

  @doc """
  The certainty a deadline close records: the closed gate's, raised to dispatched by a late
  response or a late failure that proved the send, and to indeterminate by a late failure
  that could not tell when the gate saw no send.
  """
  @spec deadline_certainty(certainty(), {:some, observation()} | :none) :: certainty()
  def deadline_certainty(gate, late_terminal) do
    case terminal_certainty(late_terminal) do
      {:some, :dispatched} -> :dispatched
      {:some, :indeterminate} -> raise_unsent(gate)
      _certainty -> gate
    end
  end

  defp raise_unsent(:not_dispatched), do: :indeterminate
  defp raise_unsent(gate), do: gate

  defp terminal_certainty({:some, %{kind: kind}}) when kind in [:response, :invalid_response],
    do: {:some, :dispatched}

  defp terminal_certainty({:some, %{kind: :transport_failure, certainty: certainty}})
       when certainty in [:indeterminate, :dispatched],
       do: {:some, certainty}

  defp terminal_certainty(_terminal), do: :none

  @doc """
  The observations a commit folds: the transport's terminal with what the closed gate saw of
  the send. A response stands alone. A failure before dispatch stands when the gate saw no
  send and otherwise becomes a transport failure of unknown reason at the gate's certainty.
  """
  @spec terminal_observations([observation()], gate()) :: [observation()]
  def terminal_observations([%{kind: kind} = terminal], _gate)
      when kind in [:response, :invalid_response],
      do: [terminal]

  def terminal_observations([%{kind: :predispatch_failure, event_us: event_us}], %{
        certainty: certainty
      })
      when certainty in [:indeterminate, :dispatched] do
    [
      %{
        id: -13,
        kind: :transport_failure,
        event_us: event_us,
        reason: :unknown,
        certainty: certainty
      }
    ]
  end

  def terminal_observations(observations, gate), do: gate_observations(observations, gate)

  @doc """
  Adds what the closed gate saw of the send to an attempt's observations: its start when the
  send may have left, and its confirmation when it did, each when the gate stamped it and the
  attempt has not already observed it.
  """
  @spec gate_observations([observation()], gate()) :: [observation()]
  def gate_observations(observations, gate),
    do: observations |> gate_started(gate) |> gate_confirmed(gate)

  defp gate_started(observations, %{certainty: certainty, started_at_us: started_us})
       when certainty in [:indeterminate, :dispatched] and is_integer(started_us) do
    case observed?(observations, :send_started) do
      true -> observations
      false -> [%{id: -1, kind: :send_started, event_us: started_us} | observations]
    end
  end

  defp gate_started(observations, _gate), do: observations

  defp gate_confirmed(observations, %{certainty: :dispatched, confirmed_at_us: confirmed_us})
       when is_integer(confirmed_us) do
    case observed?(observations, :send_confirmed) do
      true -> observations
      false -> [%{id: -2, kind: :send_confirmed, event_us: confirmed_us} | observations]
    end
  end

  defp gate_confirmed(observations, _gate), do: observations

  defp observed?(observations, kind),
    do: :lists.any(fn %{kind: observed} -> observed == kind end, observations)
end
