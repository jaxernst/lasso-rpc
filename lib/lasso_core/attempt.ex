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

  @type certainty :: :not_dispatched | :indeterminate | :dispatched
  @type observation :: %{
          required(:id) => integer() | binary(),
          required(:kind) => atom(),
          required(:event_us) => integer(),
          optional(atom()) => term()
        }

  @type t :: %{
          started_us: integer(),
          deadline_us: integer(),
          dispatch_certainty: certainty(),
          terminal: atom() | nil,
          terminal_at_us: integer() | nil,
          terminal_event: observation() | nil,
          committed: boolean(),
          seen: %{optional(integer() | binary()) => observation()},
          observations: %{optional(atom()) => observation()},
          observation_keys: %{optional(atom()) => binary()},
          late_observations: [observation()],
          protocol_violations: [map()],
          sticky_violations: [map()]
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
  @spec deadline_elapsed_us(t()) :: non_neg_integer()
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

  defp fresh(%{committed: true} = state, observation, _key, _event_us),
    do: {:unchanged, late(state, observation)}

  defp fresh(%{deadline_us: deadline_us} = state, observation, _key, event_us)
       when event_us >= deadline_us,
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

    observations
    |> Map.values()
    |> in_fold_order([])
    |> fold_all(start)
  end

  defp fold_all([], state), do: state
  defp fold_all([observation | rest], state), do: fold_all(rest, fold(state, observation))

  defp in_fold_order([], sorted), do: sorted

  defp in_fold_order([observation | rest], sorted),
    do: in_fold_order(rest, insert(observation, sorted))

  defp insert(observation, []), do: [observation]

  defp insert(observation, [first | rest] = sorted) do
    case folds_before?(first, observation) do
      true -> [first | insert(observation, rest)]
      false -> [observation | sorted]
    end
  end

  # Observations fold by stamp, then by kind in `fold_order/1`; an attempt holds one
  # observation of each kind, so no two compare equal.
  defp folds_before?(%{event_us: a_us, kind: a_kind}, %{event_us: b_us, kind: b_kind}),
    do: a_us < b_us or (a_us == b_us and fold_order(a_kind) < fold_order(b_kind))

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
        |> terminal(
          kind,
          event_us,
          censored(state, %{resolved_observation | certainty: resolved})
        )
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

  defp fold_order(:send_started), do: 0
  defp fold_order(:send_confirmed), do: 1
  defp fold_order(:not_dispatched), do: 2
  defp fold_order(:predispatch_failure), do: 3
  defp fold_order(:task_exit), do: 4
  defp fold_order(:transport_failure), do: 5
  defp fold_order(:cancelled), do: 6
  defp fold_order(:invalid_response), do: 7
  defp fold_order(:response), do: 8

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
    %{started_us: started_us} = state

    case unresolved_send?(state, event_us) do
      true ->
        {:indeterminate,
         %{
           observation
           | certainty: :indeterminate,
             censoring_boundary_us: max(event_us - started_us, 1)
         }}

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
end
