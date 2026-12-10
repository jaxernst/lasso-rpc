defmodule Lasso.RPC.ProviderKnowledge.Stats.Bracket do
  @moduledoc "A bounded mergeable success/failure bracket for a numeric request dimension."

  @version 3
  @max_observations 128
  @max_bytes 16_384
  @slots [
    :recent_failure,
    :recent_failure,
    :age_failure,
    :age_failure,
    :large_age_failure,
    :large_age_failure,
    :height_failure,
    :height_failure,
    :age_success,
    :age_success,
    :deep_success,
    :covering_success
  ]

  @enforce_keys [:ttl_ms, :observations]
  defstruct @enforce_keys ++ [witnesses: nil]

  @type height :: {non_neg_integer(), non_neg_integer()} | nil
  @type observation ::
          {non_neg_integer(), :success | :failure, non_neg_integer() | nil, binary(), height()}
  @type t :: %__MODULE__{ttl_ms: pos_integer(), observations: map()}

  @spec new(pos_integer()) :: t()
  def new(ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0,
    do: %__MODULE__{ttl_ms: ttl_ms, observations: MapSet.new()}

  @spec observe(
          t(),
          :success | :failure,
          non_neg_integer() | nil,
          non_neg_integer(),
          binary(),
          height()
        ) :: t()
  def observe(state, kind, value, at_ms, observation_id, height \\ nil)

  def observe(%__MODULE__{} = state, kind, value, at_ms, observation_id, height)
      when kind in [:success, :failure] and (is_nil(value) or (is_integer(value) and value >= 0)) and
             is_integer(at_ms) and at_ms >= 0 and is_binary(observation_id) and
             byte_size(observation_id) in 1..64 do
    state = normalize(state)
    row = {at_ms, kind, value, observation_id, height}
    rows = state.observations

    cond do
      MapSet.member?(rows, row) ->
        state

      is_nil(state.witnesses) ->
        replace_rows(state, MapSet.put(rows, row))

      true ->
        {witnesses, recent} = insert(@slots, state.witnesses, row)
        protected = MapSet.new(witnesses)

        oldest =
          :maps.fold(
            fn item, _, oldest ->
              if item < oldest and not MapSet.member?(protected, item), do: item, else: oldest
            end,
            recent || %{},
            rows.map
          )

        %{
          state
          | observations: rows |> MapSet.put(row) |> MapSet.delete(oldest),
            witnesses: witnesses
        }
    end
  end

  @spec has_failure?(t()) :: boolean()
  def has_failure?(%__MODULE__{observations: rows}),
    do: Enum.any?(rows, &(elem(&1, 1) == :failure))

  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{ttl_ms: ttl_ms} = left, %__MODULE__{ttl_ms: ttl_ms} = right) do
    rows = MapSet.union(normalize(left).observations, normalize(right).observations)

    if MapSet.size(rows) <= @max_observations do
      replace_rows(left, rows)
    else
      witnesses = choose(@slots, rows)
      protected = MapSet.new(Enum.reject(witnesses, &is_nil/1))

      rows =
        rows
        |> MapSet.difference(protected)
        |> Enum.sort(:desc)
        |> Enum.take(@max_observations - MapSet.size(protected))
        |> Enum.into(protected)

      %{normalize(left) | observations: rows, witnesses: witnesses}
    end
  end

  @spec decay(t(), non_neg_integer()) :: t()
  def decay(%__MODULE__{} = state, now_ms) when is_integer(now_ms) and now_ms >= 0 do
    state = normalize(state)
    fresh? = fn {at_ms, _, _, _, _} -> at_ms <= now_ms and now_ms - at_ms < state.ttl_ms end

    if Enum.all?(state.observations, fresh?),
      do: state,
      else: replace_rows(state, MapSet.filter(state.observations, fresh?))
  end

  @spec bounds(t()) :: %{
          largest_success: non_neg_integer() | nil,
          smallest_failure: non_neg_integer() | nil
        }
  def bounds(%__MODULE__{} = state) do
    normalize(state).observations
    |> Enum.sort()
    |> Enum.reduce(%{largest_success: nil, smallest_failure: nil}, fn
      {_at, :success, value, _id, _height}, bounds when is_integer(value) ->
        failure = bounds.smallest_failure
        failure = if is_integer(failure) and value >= failure, do: nil, else: failure

        %{
          bounds
          | largest_success: max_optional(bounds.largest_success, value),
            smallest_failure: failure
        }

      {_at, :failure, value, _id, _height}, bounds when is_integer(value) ->
        success = bounds.largest_success
        success = if is_integer(success) and value <= success, do: nil, else: success

        %{
          bounds
          | largest_success: success,
            smallest_failure: min_optional(bounds.smallest_failure, value)
        }

      _observation, bounds ->
        bounds
    end)
  end

  @doc "Normalize older four-tuples before every observation union."
  @spec normalize(t()) :: t()
  def normalize(%__MODULE__{witnesses: _} = state), do: state

  def normalize(%__MODULE__{} = state) do
    replace_rows(state, normalize_rows(state.observations))
  end

  defp normalize_rows(rows) do
    MapSet.new(rows, fn
      {at, kind, value, id} -> {at, kind, value, id, nil}
      {_, _, _, _, _} = observation -> observation
    end)
  end

  @doc "Drop the derived slot assignments from the on-wire state."
  @spec checkpoint(t()) :: map()
  def checkpoint(%__MODULE__{} = state), do: Map.delete(state, :witnesses)

  @spec encode(t()) :: {:ok, binary()} | {:error, :too_large}
  def encode(%__MODULE__{} = state) do
    payload =
      :erlang.term_to_binary({@version, state.ttl_ms, Enum.sort(normalize(state).observations)})

    if byte_size(payload) <= @max_bytes, do: {:ok, payload}, else: {:error, :too_large}
  end

  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid}
  def decode(payload) when is_binary(payload) and byte_size(payload) <= @max_bytes do
    case :erlang.binary_to_term(payload, [:safe]) do
      {version, ttl_ms, observations}
      when version in [1, 2, @version] and is_integer(ttl_ms) and ttl_ms > 0 and
             is_list(observations) and
             length(observations) <= @max_observations ->
        state = replace_rows(new(ttl_ms), normalize_rows(observations))

        if Enum.all?(state.observations, &valid_observation?/1) do
          {:ok, state}
        else
          {:error, :invalid}
        end

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  end

  def decode(_), do: {:error, :invalid}

  defp replace_rows(state, rows) do
    witnesses = if MapSet.size(rows) >= @max_observations, do: choose(@slots, rows)
    state |> Map.put(:observations, rows) |> Map.put(:witnesses, witnesses)
  end

  # Visit fixed orders in slot order, giving each slot its best unassigned
  # row. Adding rows may bump a winner to a later slot. It cannot pull an
  # omitted row into a slot, so selecting before or after a union agrees.
  defp choose([], _rows), do: []

  defp choose([slot | rest], rows) do
    winner = Enum.max_by(rows, &priority(slot, &1), fn -> nil end)
    winner = if winner && priority(slot, winner) != :ineligible, do: winner
    [winner | choose(rest, MapSet.delete(rows, winner))]
  end

  # Insert by passing a displaced winner to the next slot. The final row
  # competes only on recency with the unreserved rows.
  defp insert([], [], row), do: {[], row}

  defp insert([slot | slots], [winner | winners], row) do
    if priority(slot, row) > priority(slot, winner) do
      if winner do
        {rest, recent} = insert(slots, winners, winner)
        {[row | rest], recent}
      else
        {[row | winners], nil}
      end
    else
      {rest, recent} = insert(slots, winners, row)
      {[winner | rest], recent}
    end
  end

  defp priority(:recent_failure, {_, :failure, _, _, _} = row), do: {row}

  defp priority(:age_failure, {_, :failure, age, _, _} = row) when is_integer(age),
    do: {-age, row}

  defp priority(:large_age_failure, {_, :failure, age, _, _} = row) when is_integer(age),
    do: {age, row}

  defp priority(:height_failure, {_, :failure, _, _, {lo, _}} = row), do: {lo, row}
  defp priority(:age_success, {_, :success, age, _, _} = row) when is_integer(age), do: {age, row}
  defp priority(:deep_success, {_, :success, _, _, {_, hi}} = row), do: {-hi, row}
  defp priority(:covering_success, {_, :success, _, _, {lo, hi}} = row), do: {hi - lo, row}
  defp priority(_, _), do: :ineligible

  defp valid_observation?({at_ms, kind, value, id, height}),
    do:
      is_integer(at_ms) and at_ms >= 0 and kind in [:success, :failure] and
        (is_nil(value) or (is_integer(value) and value >= 0)) and
        (not is_nil(value) or not is_nil(height)) and valid_height?(height) and is_binary(id) and
        byte_size(id) in 1..64

  defp valid_observation?(_), do: false

  @spec valid_height?(term()) :: boolean()
  def valid_height?(nil), do: true

  def valid_height?({lo, hi}),
    do:
      is_integer(lo) and lo >= 0 and is_integer(hi) and hi >= lo and
        hi <= 9_223_372_036_854_775_807

  def valid_height?(_), do: false

  defp max_optional(nil, value), do: value
  defp max_optional(current, value), do: max(current, value)
  defp min_optional(nil, value), do: value
  defp min_optional(current, value), do: min(current, value)
end
