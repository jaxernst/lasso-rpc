defmodule Lasso.RPC.ProviderKnowledge.Learners.SpanBracket do
  @moduledoc "Outcome bracket for numeric eth_getLogs spans on one connection."
  @behaviour Lasso.RPC.ProviderKnowledge.Learner

  alias Lasso.RPC.ProviderKnowledge.Evidence
  alias Lasso.RPC.ProviderKnowledge.Stats.Bracket

  @version 2
  @ttl_ms 86_400_000
  @freshness_ms :timer.minutes(30)
  @max_state_bytes 16_384
  @frontier_cap 128

  @enforce_keys [:key, :epoch, :bracket]
  defstruct @enforce_keys ++ [:observed_at_ms, :latest_span, extras: []]

  @type t :: %__MODULE__{}

  @impl true
  def bounds, do: %{max_keys: 4_096, max_state_bytes: @max_state_bytes, version: @version}

  @impl true
  def key(
        %Evidence{method: "eth_getLogs", shape: {:logs_span, :number, _}, shape_value: span} =
          evidence
      )
      when is_integer(span) and span >= 0 do
    if observation_kind(evidence) == :skip,
      do: :skip,
      else: {evidence.subject, evidence.partition, :logs}
  end

  def key(_), do: :skip

  @impl true
  def init(key), do: %__MODULE__{key: key, epoch: 0, bracket: Bracket.new(@ttl_ms)}

  @impl true
  def observe(%__MODULE__{} = state, %Evidence{} = evidence) do
    cond do
      evidence.epoch < state.epoch ->
        state

      evidence.epoch > state.epoch ->
        observe(%{init(state.key) | epoch: evidence.epoch}, evidence)

      true ->
        case observation_kind(evidence) do
          :skip ->
            state

          kind ->
            observe_span(state, kind, evidence)
        end
    end
  end

  defp observe_span(state, kind, evidence) do
    at = evidence.observed_at_ms
    now_ms = max_optional(state.observed_at_ms, at)
    minimum = now_ms - @ttl_ms + 1

    if at >= minimum do
      value = evidence.shape_value
      id = observation_id(evidence)

      {bracket, outside} =
        Bracket.observe_window(state.bracket, kind, value, at, id, nil, minimum)

      row = {at, kind, value, id, nil}

      latest =
        if outside == row or MapSet.member?(state.bracket.observations, row),
          do: state.latest_span,
          else: latest_span(row, state.latest_span)

      # If the whole prior window aged out, a new observation starts a new frontier.
      extras =
        case state.extras do
          nil when is_integer(state.observed_at_ms) and state.observed_at_ms < minimum -> []
          extras -> prune_extras(extras, now_ms)
        end

      %{state | extras: extras}
      |> retain_on_observe(bracket, row, outside)
      |> Map.put(:latest_span, latest)
      |> Map.put(:observed_at_ms, now_ms)
    else
      state
    end
  end

  @impl true
  def decay(%__MODULE__{} = state, now_ms) do
    state = prune(state, now_ms)
    if MapSet.size(state.bracket.observations) == 0, do: :expired, else: state
  end

  defp prune(state, nil), do: state

  defp prune(state, now_ms) do
    bracket = Bracket.decay(state.bracket, now_ms)
    latest = if bracket == state.bracket, do: state.latest_span, else: latest_span(bracket)

    extras =
      if MapSet.size(bracket.observations) == 0,
        do: [],
        else: prune_extras(state.extras, now_ms)

    %{state | bracket: bracket, extras: extras, latest_span: latest}
  end

  defp prune_extras(nil, _now_ms), do: nil

  defp prune_extras(extras, now_ms),
    do: Enum.filter(extras, &(elem(&1, 0) > now_ms - @ttl_ms and elem(&1, 0) <= now_ms))

  @impl true
  def merge(%__MODULE__{epoch: left_epoch} = left, %__MODULE__{
        epoch: right_epoch
      })
      when left_epoch > right_epoch,
      do: left

  def merge(
        %__MODULE__{epoch: left_epoch},
        %__MODULE__{epoch: right_epoch} = right
      )
      when left_epoch < right_epoch,
      do: right

  def merge(%__MODULE__{key: key} = left, %__MODULE__{key: key} = right) do
    now_ms = max_optional(left.observed_at_ms, right.observed_at_ms)
    left = prune(left, now_ms)
    right = prune(right, now_ms)
    raw = Bracket.merge(left.bracket, right.bracket)

    extras =
      if left.extras && right.extras,
        do: frontier_extras(raw, Enum.concat(visible(left), visible(right)))

    %{
      left
      | bracket: raw,
        extras: extras,
        latest_span: latest_span(raw),
        observed_at_ms: now_ms
    }
  end

  @impl true
  def hints(%__MODULE__{key: {_subject, _partition, :logs}} = state, {:span_limit, :logs}) do
    if Enum.any?(visible(state), &(elem(&1, 1) == :failure)), do: span_hints(state), else: []
  end

  def hints(_, _), do: []

  defp span_hints(state) do
    now_ms = System.system_time(:millisecond)

    fresh = %{state.bracket | observations: visible(state)} |> Bracket.decay(now_ms)

    if witness = supported_failure(fresh.observations, now_ms) do
      [
        %{
          kind: :span_limit,
          dimension: :logs,
          value: witness.value,
          support: %{
            largest_success: Bracket.bounds(fresh).largest_success,
            smallest_failure: witness.value,
            observations: MapSet.size(fresh.observations)
          },
          learner: __MODULE__,
          version: @version,
          observed_at_ms: witness.latest_at_ms,
          expires_at_ms: witness.earliest_at_ms + @freshness_ms
        }
      ]
    else
      []
    end
  end

  @impl true
  def publication(%__MODULE__{} = state) do
    hints = hints(state, {:span_limit, :logs})

    {{Enum.sort(visible(state)),
      Enum.map(hints, &Map.take(&1, [:value, :observed_at_ms, :expires_at_ms]))},
     if(hints != [], do: :timer.minutes(15))}
  end

  @impl true
  def encoded_size_upper_bound(%__MODULE__{} = state),
    do: :erlang.external_size({@version, checkpoint(state)}, compressed: 6)

  @impl true
  def encode(%__MODULE__{} = state) do
    payload = :erlang.term_to_binary({@version, checkpoint(state)}, compressed: 6)

    if byte_size(payload) <= @max_state_bytes, do: {:ok, payload}, else: {:error, :too_large}
  end

  defp checkpoint(state), do: Map.drop(state, [:extras, :latest_span])

  @impl true
  def decode(payload) when is_binary(payload) and byte_size(payload) <= @max_state_bytes do
    case :erlang.binary_to_term(payload, [:safe]) do
      {@version, %__MODULE__{} = state} ->
        normalize_state(state)

      {1, %__MODULE__{}} ->
        {:error, {:unsupported_version, 1}}

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  end

  def decode(_), do: {:error, :invalid}

  defp normalize_state(
         %__MODULE__{
           key: {subject, partition, :logs},
           epoch: epoch,
           observed_at_ms: observed,
           bracket: %Bracket{ttl_ms: @ttl_ms, observations: %MapSet{} = rows} = bracket
         } = state
       ) do
    with true <- is_binary(subject) and byte_size(subject) in 1..128,
         true <- partition in Lasso.RPC.RoutingEvidence.Workload.partitions(),
         true <- is_integer(epoch) and epoch >= 0,
         true <-
           is_integer(observed) and observed >= 0 and
             observed <= System.system_time(:millisecond),
         true <- MapSet.size(rows) in 1..128,
         {:ok, payload} <- Bracket.encode(bracket),
         {:ok, normalized} <- Bracket.decode(payload),
         true <-
           Enum.all?(normalized.observations, fn {at, _, value, _, height} ->
             at <= observed and is_integer(value) and value >= 0 and
               value <= 9_223_372_036_854_775_807 and is_nil(height)
           end) do
      state = struct(__MODULE__, Map.from_struct(state))
      {:ok, %{state | bracket: normalized, extras: [], latest_span: latest_span(normalized)}}
    else
      _ -> {:error, :invalid}
    end
  end

  defp normalize_state(_), do: {:error, :invalid}

  defp observation_kind(%Evidence{outcome: :success, qualification: :accepted}), do: :success

  defp observation_kind(%Evidence{outcome: :application_error, constraint_kind: :block_range}),
    do: :failure

  defp observation_kind(_), do: :skip

  defp supported_failure(rows, now_ms) do
    successes = Enum.filter(rows, &(elem(&1, 1) == :success))

    failures =
      Enum.filter(rows, fn
        {at, :failure, span, <<"request:", _hash::binary-size(43)>>, _} ->
          now_ms - at < @freshness_ms and
            not Enum.any?(successes, fn {s_at, _, s_span, _, _} ->
              s_at >= at and s_span >= span
            end)

        _ ->
          false
      end)

    candidate =
      failures
      |> Enum.sort_by(&elem(&1, 2))
      |> Enum.uniq_by(&elem(&1, 3))
      |> Enum.at(1)

    with {_, _, value, _, _} <- candidate do
      times =
        failures
        |> Enum.filter(&(elem(&1, 2) <= value))
        |> Enum.reduce(%{}, fn {at, _, _, request, _}, witnesses ->
          Map.update(witnesses, request, at, &max(&1, at))
        end)
        |> Map.values()
        |> Enum.sort(:desc)
        |> Enum.take(2)

      %{value: value, earliest_at_ms: List.last(times), latest_at_ms: hd(times)}
    end
  end

  defp visible(%{bracket: %{observations: rows}, extras: extras}) when extras in [nil, []],
    do: rows

  defp visible(%{bracket: %{observations: rows}, extras: extras}), do: Enum.into(extras, rows)

  defp retain_on_observe(%{extras: nil} = state, raw, _row, _outside), do: %{state | bracket: raw}
  defp retain_on_observe(%{extras: []} = state, raw, _row, nil), do: %{state | bracket: raw}

  defp retain_on_observe(
         state,
         raw,
         {at, :success, value, _, _} = row,
         {_, :success, old_value, _, _} = outside
       )
       when row > outside and value >= old_value do
    case {state.extras, state.latest_span} do
      {[], _} ->
        %{state | bracket: raw}

      {extras, {previous_at, :success, previous_value}}
      when at > previous_at and value >= previous_value ->
        # The unique latest success belonged to the frontier; replacing it cannot grow that frontier.
        extras =
          Enum.reject(extras, fn
            {_, :success, old, _, _} -> old <= value
            _ -> false
          end)

        %{state | bracket: raw, extras: extras}

      _ ->
        rebuild_extras(state, raw, outside)
    end
  end

  defp retain_on_observe(state, raw, _row, outside), do: rebuild_extras(state, raw, outside)

  defp rebuild_extras(state, raw, outside) do
    previous = if outside, do: [outside | state.extras], else: state.extras
    %{state | bracket: raw, extras: frontier_extras(raw, Enum.into(previous, raw.observations))}
  end

  defp frontier_extras(raw, candidates) do
    ordered = Enum.sort(candidates, :desc)

    {frontier, _, _} =
      Enum.reduce(ordered, {[], nil, %{}}, fn
        {_, :success, value, _, _} = row, {keep, best, failures} ->
          if is_nil(best) or value > best,
            do: {[row | keep], value, failures},
            else: {keep, best, failures}

        {_, :failure, value, nonce, _} = row, {keep, best, failures} ->
          ids = Map.get(failures, value, [])

          if length(ids) < 2 and nonce not in ids,
            do: {[row | keep], best, Map.put(failures, value, [nonce | ids])},
            else: {keep, best, failures}
      end)

    if length(frontier) <= @frontier_cap,
      do: Enum.reject(frontier, &MapSet.member?(raw.observations, &1))
  end

  defp latest_span(%{observations: rows}), do: Enum.reduce(rows, nil, &latest_span/2)
  defp latest_span({at, kind, value, _, _}, nil), do: {at, kind, value}

  defp latest_span({at, kind, value, _, _}, {previous, _, _}) when at > previous,
    do: {at, kind, value}

  defp latest_span({at, _, _, _, _}, {at, _, _}), do: {at, :tie, nil}
  defp latest_span(_, current), do: current

  defp observation_id(evidence) do
    hash = :crypto.hash(:sha256, evidence.request_nonce) |> Base.url_encode64(padding: false)
    "request:" <> hash
  end

  defp max_optional(nil, value), do: value
  defp max_optional(value, nil), do: value
  defp max_optional(left, right), do: max(left, right)
end
