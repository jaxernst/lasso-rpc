defmodule Lasso.Core.Transport.AttemptProtocol do
  @moduledoc false

  alias LassoCore.Attempt.Report

  @dispatch_context_key :lasso_attempt_dispatch_context
  @deadline_key :lasso_attempt_deadline_us
  @terminal_candidate_key :lasso_attempt_terminal_candidate

  @open_not_started 0
  @open_started 1
  @open_confirmed 2
  @closed_not_started 3
  @closed_started 4
  @closed_confirmed 5
  @timestamp_unset -9_223_372_036_854_775_808

  defmodule Context do
    @moduledoc false

    @enforce_keys [:owner, :attempt_ref, :deadline_us, :gate]
    defstruct @enforce_keys ++ [:outcome_progress]

    @type t :: %__MODULE__{
            owner: pid(),
            attempt_ref: reference(),
            deadline_us: integer(),
            gate: :atomics.atomics_ref(),
            outcome_progress: {:atomics.atomics_ref(), non_neg_integer(), non_neg_integer()} | nil
          }
  end

  @type context :: Context.t()
  @type certainty :: :not_dispatched | :indeterminate | :dispatched
  @type send_start_error :: :deadline_expired | :owner_down
  @type terminal_candidate ::
          {:ok, map()} | {:conflict, map()} | :missing

  @terminal_kinds [:predispatch_failure, :response, :invalid_response, :transport_failure]

  @doc "Creates the process-local dispatch gate for one attempt and strict cutoff."
  @spec new_context(
          pid(),
          reference(),
          integer(),
          {:atomics.atomics_ref(), non_neg_integer(), non_neg_integer()} | nil
        ) :: Context.t()
  def new_context(owner, attempt_ref, deadline_us, progress \\ nil)
      when is_pid(owner) and is_reference(attempt_ref) and is_integer(deadline_us) do
    gate = :atomics.new(3, signed: true)
    :atomics.put(gate, 1, @open_not_started)
    :atomics.put(gate, 2, @timestamp_unset)
    :atomics.put(gate, 3, @timestamp_unset)

    %Context{
      owner: owner,
      attempt_ref: attempt_ref,
      deadline_us: deadline_us,
      gate: gate,
      outcome_progress: progress
    }
  end

  @doc "Installs an attempt context in the current transport task."
  @spec install_context(context()) :: :ok
  def install_context(context) do
    Process.put(@dispatch_context_key, context)
    Process.put(@deadline_key, context_deadline(context))
    Process.delete(@terminal_candidate_key)
    :ok
  end

  @doc "Clears the current transport task's attempt context."
  @spec clear_context() :: :ok
  def clear_context do
    Process.delete(@dispatch_context_key)
    Process.delete(@deadline_key)
    Process.delete(@terminal_candidate_key)
    :ok
  end

  @doc "Takes the paired terminal candidate produced by the current transport task."
  @spec take_terminal_candidate(Context.t()) :: terminal_candidate()
  def take_terminal_candidate(%Context{}) do
    case Process.delete(@terminal_candidate_key) do
      {:candidate, candidate} -> {:ok, candidate}
      {:conflict, candidate} -> {:conflict, candidate}
      nil -> :missing
    end
  end

  @doc "Atomically closes dispatch authorization and returns its immutable proof snapshot."
  @spec close(Context.t()) :: map()
  def close(%Context{gate: gate}) do
    state = close_gate(gate)
    gate_snapshot(gate, state)
  end

  @doc "Reads dispatch evidence shared with the Finch checkout task without closing the gate."
  @spec dispatch_state(context() | nil) :: :not_started | :started | :confirmed
  def dispatch_state(nil), do: :not_started

  def dispatch_state(%Context{gate: gate}) do
    case :atomics.get(gate, 1) do
      state when state in [@open_confirmed, @closed_confirmed] -> :confirmed
      state when state in [@open_started, @closed_started] -> :started
      _state -> :not_started
    end
  end

  @spec context() :: context() | nil
  def context, do: Process.get(@dispatch_context_key)

  @spec deadline_us() :: integer() | nil
  def deadline_us, do: Process.get(@deadline_key)

  @spec authorized?(context() | nil, integer() | nil) :: boolean()
  def authorized?(nil, deadline_us), do: before_deadline?(deadline_us)

  def authorized?(%Context{owner: owner, gate: gate}, deadline_us),
    do: Process.alive?(owner) and gate_open?(gate) and before_deadline?(deadline_us)

  @spec send_started(context() | nil) :: :ok | {:error, send_start_error()}
  def send_started(context) do
    send_started_at(context, System.monotonic_time(:microsecond))
  end

  @doc "Records send authorization at an explicit source timestamp under the strict cutoff."
  @spec send_started_at(context() | nil, integer()) :: :ok | {:error, send_start_error()}
  def send_started_at(context, event_us) when is_integer(event_us) do
    with :ok <- validate_send_start(context, event_us),
         :ok <- record_dispatch_state(context, :ambiguous, event_us) do
      deliver_observation(context, :send_started, event_us, %{})
    end
  end

  @spec send_confirmed(context() | nil) :: :ok
  def send_confirmed(context), do: observe(context, :send_confirmed, %{})

  @spec predispatch_failure(context() | nil, atom()) :: :ok
  def predispatch_failure(context, reason) when is_atom(reason) do
    observe(context, :predispatch_failure, %{
      reason: Report.predispatch_reason(reason),
      elapsed_us: 0
    })
  end

  @spec terminal(context() | nil, atom(), map()) :: :ok
  def terminal(context, kind, fields) when kind in @terminal_kinds and is_map(fields) do
    terminal_at(context, kind, fields, System.monotonic_time(:microsecond))
  end

  @spec terminal_at(context() | nil, atom(), map(), integer()) :: :ok
  def terminal_at(context, kind, fields, event_us)
      when kind in @terminal_kinds and is_map(fields) and is_integer(event_us) do
    {kind, fields} = Report.terminal(kind, reported(kind, fields))
    observe_at(context, kind, event_us, fields)
  end

  # A transport failure names its reason; one without raises, as the reporter always has.
  defp reported(:transport_failure, fields), do: Map.update!(fields, :reason, & &1)
  defp reported(_kind, fields), do: fields

  @spec observe(context() | nil, atom(), map()) :: :ok | {:error, send_start_error()}
  def observe(context, kind, fields),
    do: observe_at(context, kind, System.monotonic_time(:microsecond), fields)

  @spec observe_at(context() | nil, atom(), integer(), map()) ::
          :ok | {:error, send_start_error()}
  def observe_at(context, :send_started, event_us, _fields),
    do: send_started_at(context, event_us)

  def observe_at(context, :send_confirmed, event_us, fields) do
    _result = record_dispatch_state(context, :dispatched, event_us)
    deliver_observation(context, :send_confirmed, event_us, fields)
    :ok
  end

  def observe_at(context, :predispatch_failure, event_us, fields) do
    _result = record_dispatch_state(context, :not_dispatched, event_us)
    deliver_terminal(context, :predispatch_failure, event_us, fields)
  end

  def observe_at(context, kind, event_us, fields)
      when kind in [:response, :invalid_response] do
    _result = record_dispatch_state(context, :dispatched, event_us)
    deliver_terminal(context, kind, event_us, fields)
  end

  def observe_at(context, :transport_failure, event_us, %{certainty: certainty} = fields) do
    _result = record_dispatch_state(context, Report.signal(certainty), event_us)
    deliver_terminal(context, :transport_failure, event_us, fields)
  end

  def observe_at(context, kind, event_us, fields),
    do: deliver_observation(context, kind, event_us, fields)

  defp deliver_terminal(%Context{}, kind, event_us, fields) do
    candidate = Report.observation(kind, event_us, fields)
    held = Process.get(@terminal_candidate_key, :none)
    Process.put(@terminal_candidate_key, Report.pair(held, candidate))
    :ok
  end

  defp deliver_terminal(nil, _kind, _event_us, _fields), do: :ok

  defp deliver_observation(nil, _kind, _event_us, _fields), do: :ok

  defp deliver_observation(%Context{}, _kind, _event_us, _fields), do: :ok

  defp validate_send_start(nil, _event_us), do: :ok

  defp validate_send_start(%Context{owner: owner, deadline_us: deadline_us}, event_us) do
    owner_status = if Process.alive?(owner), do: :alive, else: :down
    Report.send_start(owner_status, event_us, deadline_us)
  end

  defp record_dispatch_state(
         %Context{gate: gate, deadline_us: deadline_us} = context,
         certainty,
         event_us
       )
       when event_us < deadline_us do
    if System.monotonic_time(:microsecond) < deadline_us do
      result = transition_gate(gate, certainty, event_us)
      record_confirmed_progress(context, certainty)
      result
    else
      Report.late(certainty)
    end
  end

  defp record_dispatch_state(%Context{}, _certainty, _event_us), do: :ok

  defp record_dispatch_state(nil, _certainty, _event_us), do: :ok

  defp record_confirmed_progress(
         %Context{outcome_progress: {progress, count, retries}} = context,
         :dispatched
       ) do
    if dispatch_state(context) == :confirmed do
      :atomics.put(progress, 2, retries)
      :atomics.put(progress, 1, count)
    end
  end

  defp record_confirmed_progress(_context, _certainty), do: :ok

  defp transition_gate(gate, :ambiguous, event_us) do
    case :atomics.get(gate, 1) do
      @open_not_started ->
        put_timestamp_once(gate, 2, event_us)

        retry_gate(gate, @open_not_started, @open_started, fn gate ->
          transition_gate(gate, :ambiguous, event_us)
        end)

      state when state in [@open_started, @open_confirmed] ->
        :ok

      _closed ->
        {:error, :owner_down}
    end
  end

  defp transition_gate(gate, :dispatched, event_us) do
    if gate_open?(gate) do
      put_timestamp_once(gate, 3, event_us)
      promote_confirmed(gate)
    end

    :ok
  end

  defp transition_gate(gate, :not_dispatched, _event_us) do
    prove_not_dispatched(gate)
    :ok
  end

  defp promote_confirmed(gate) do
    case :atomics.get(gate, 1) do
      @open_confirmed ->
        :ok

      @open_not_started ->
        retry_gate(gate, @open_not_started, @open_confirmed, &promote_confirmed/1)

      @open_started ->
        retry_gate(gate, @open_started, @open_confirmed, &promote_confirmed/1)

      state when state in [@closed_not_started, @closed_started, @closed_confirmed] ->
        :ok
    end
  end

  defp prove_not_dispatched(gate) do
    case :atomics.get(gate, 1) do
      @open_started ->
        retry_gate(gate, @open_started, @open_not_started, &prove_not_dispatched/1)

      _state ->
        :ok
    end
  end

  defp close_gate(gate) do
    case :atomics.get(gate, 1) do
      state when state in [@closed_not_started, @closed_started, @closed_confirmed] ->
        state

      state ->
        case cas_gate(gate, state, state + 3) do
          :ok -> state + 3
          _raced -> close_gate(gate)
        end
    end
  end

  defp retry_gate(gate, expected, desired, retry) do
    case cas_gate(gate, expected, desired) do
      :ok -> :ok
      _raced -> retry.(gate)
    end
  end

  defp cas_gate(gate, expected, desired),
    do: :atomics.compare_exchange(gate, 1, expected, desired)

  defp put_timestamp_once(gate, index, event_us) do
    case :atomics.compare_exchange(gate, index, @timestamp_unset, event_us) do
      :ok -> :ok
      _existing -> :ok
    end
  end

  defp gate_open?(gate), do: :atomics.get(gate, 1) in [0, 1, 2]

  defp gate_snapshot(_gate, @closed_not_started),
    do: %{certainty: :not_dispatched, confirmed_at_us: nil, started_at_us: nil}

  defp gate_snapshot(gate, @closed_started),
    do: %{certainty: :indeterminate, confirmed_at_us: nil, started_at_us: gate_value(gate, 2)}

  defp gate_snapshot(gate, @closed_confirmed) do
    %{
      certainty: :dispatched,
      confirmed_at_us: gate_value(gate, 3),
      started_at_us: gate_value(gate, 2)
    }
  end

  defp gate_value(gate, index) do
    case :atomics.get(gate, index) do
      @timestamp_unset -> nil
      timestamp -> timestamp
    end
  end

  defp context_deadline(%Context{deadline_us: deadline_us}), do: deadline_us

  defp before_deadline?(nil), do: true
  defp before_deadline?(deadline_us), do: System.monotonic_time(:microsecond) < deadline_us
end
