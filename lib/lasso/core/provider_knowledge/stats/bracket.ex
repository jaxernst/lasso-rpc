defmodule Lasso.RPC.ProviderKnowledge.Stats.Bracket do
  @moduledoc "A bounded mergeable success/failure bracket for a numeric request dimension."

  @version 3
  @max_observations 128
  @max_bytes 16_384
  @enforce_keys [:ttl_ms, :observations]
  defstruct @enforce_keys ++ [extras: %MapSet{}, latest: nil]

  @type height :: {non_neg_integer(), non_neg_integer()} | nil
  @type observation ::
          {non_neg_integer(), :success | :failure, non_neg_integer() | nil, binary(), height()}
  @type t :: %__MODULE__{
          ttl_ms: pos_integer(),
          observations: map(),
          extras: MapSet.t() | nil,
          latest: term()
        }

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

    if MapSet.size(rows) < @max_observations do
      state |> insert_window(row) |> retain_extras(state.extras)
    else
      oldest = Enum.min(rows)

      cond do
        MapSet.member?(rows, row) ->
          state

        row <= oldest ->
          retain_extra(state, row)

        true ->
          state
          |> Map.put(:observations, MapSet.delete(rows, oldest))
          |> insert_window(row)
          |> record_eviction(state.latest, row, oldest)
      end
    end
  end

  @doc "The newest window plus any additional frontier witnesses."
  @spec visible(t()) :: MapSet.t()
  def visible(%__MODULE__{observations: rows, extras: %MapSet{} = extras}) do
    if MapSet.size(extras) == 0, do: rows, else: MapSet.union(rows, extras)
  end

  def visible(%__MODULE__{observations: rows}), do: rows

  @spec has_failure?(t()) :: boolean()
  def has_failure?(%__MODULE__{} = state),
    do: Enum.any?(visible(state), &(elem(&1, 1) == :failure))

  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{ttl_ms: ttl_ms} = left, %__MODULE__{ttl_ms: ttl_ms} = right) do
    left = normalize(left)
    right = normalize(right)
    union = MapSet.union(left.observations, right.observations)
    window = if MapSet.size(union) > @max_observations, do: newest(union), else: union

    if is_nil(left.extras) or is_nil(right.extras) do
      %{left | observations: window, extras: nil, latest: nil}
    else
      candidates = MapSet.union(left.extras, right.extras) |> MapSet.union(union)
      left |> replace_window(window) |> retain_extras(candidates)
    end
  end

  @spec decay(t(), non_neg_integer()) :: t()
  def decay(%__MODULE__{} = state, now_ms) when is_integer(now_ms) and now_ms >= 0 do
    state = normalize(state)
    fresh? = fn {at_ms, _, _, _, _} -> at_ms <= now_ms and now_ms - at_ms < state.ttl_ms end

    rows =
      if Enum.all?(state.observations, fresh?),
        do: state.observations,
        else: MapSet.filter(state.observations, fresh?)

    case state.extras do
      nil when map_size(rows.map) == 0 ->
        replace_window(%{state | extras: MapSet.new()}, rows)

      nil ->
        %{state | observations: rows}

      extras ->
        extras = if MapSet.size(extras) == 0, do: extras, else: MapSet.filter(extras, fresh?)
        state = if rows == state.observations, do: state, else: replace_window(state, rows)
        %{state | extras: extras}
    end
  end

  @spec bounds(t()) :: %{
          largest_success: non_neg_integer() | nil,
          smallest_failure: non_neg_integer() | nil
        }
  def bounds(%__MODULE__{} = state) do
    state
    |> normalize()
    |> visible()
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
  def normalize(%__MODULE__{extras: _} = state), do: state

  def normalize(%__MODULE__{} = state) do
    replace_window(new(state.ttl_ms), MapSet.new(state.observations, &normalize_row/1))
  end

  defp normalize_row({at, kind, value, id}), do: {at, kind, value, id, nil}
  defp normalize_row({_, _, _, _, _} = row), do: row

  @doc "Only the newest window goes on the wire."
  @spec checkpoint(t()) :: map()
  def checkpoint(%__MODULE__{} = state),
    do: Map.drop(state, [:extras, :latest])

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
             is_list(observations) and length(observations) <= @max_observations ->
        rows = MapSet.new(observations, &normalize_row/1)
        state = replace_window(new(ttl_ms), rows)

        if Enum.all?(state.observations, &valid_observation?/1),
          do: {:ok, state},
          else: {:error, :invalid}

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  end

  def decode(_), do: {:error, :invalid}

  defp newest(rows) do
    rows |> Enum.sort(:desc) |> Enum.take(@max_observations) |> MapSet.new()
  end

  defp insert_window(%{observations: rows, extras: nil} = state, row),
    do: %{state | observations: MapSet.put(rows, row)}

  defp insert_window(state, row) do
    if MapSet.member?(state.observations, row) do
      state
    else
      %{
        state
        | observations: MapSet.put(state.observations, row),
          latest: latest(row, state.latest)
      }
    end
  end

  defp replace_window(state, rows),
    do: %{state | observations: rows, latest: Enum.reduce(rows, nil, &latest/2)}

  # Track only the newest row's coordinates, not a second copy of the row.
  # Ties avoid the shortcut because either row might be redundant.
  defp latest({at, kind, value, _, height}, nil), do: {at, kind, value, height}

  defp latest({at, kind, value, _, height}, {prior, _, _, _}) when at > prior,
    do: {at, kind, value, height}

  defp latest({at, _, _, _, _}, {at, _, _, _}), do: {at, :tie, nil, nil}
  defp latest(_, current), do: current

  defp record_eviction(%{extras: nil} = state, _latest, _row, _oldest), do: state

  defp record_eviction(
         state,
         latest,
         {at, :success, _, _, _} = row,
         {_, :success, _, _, _} = oldest
       ) do
    case {MapSet.size(state.extras), latest} do
      {0, _} ->
        if covers?(row, oldest), do: state, else: retain_extra(state, oldest)

      {_, {previous, :success, age, height}} when at > previous ->
        if covers?(row, oldest) and covers?(row, {previous, :success, age, nil, height}) do
          # This replaces a known frontier success, so capacity cannot grow.
          extras =
            MapSet.reject(state.extras, fn
              {_, :success, _, _, _} = extra -> covers?(row, extra)
              _ -> false
            end)

          %{state | extras: extras}
        else
          retain_extra(state, oldest)
        end

      _ ->
        retain_extra(state, oldest)
    end
  end

  defp record_eviction(state, _latest, _row, oldest), do: retain_extra(state, oldest)

  defp retain_extra(%{extras: nil} = state, _row), do: state
  defp retain_extra(state, row), do: retain_extras(state, MapSet.put(state.extras, row))

  defp retain_extras(state, nil), do: state

  defp retain_extras(state, candidates) do
    if MapSet.size(candidates) == 0 do
      %{state | extras: candidates}
    else
      frontier =
        MapSet.union(state.observations, candidates)
        |> Enum.reduce(MapSet.new(), &add(&2, &1))

      if MapSet.size(frontier) <= @max_observations do
        %{state | extras: MapSet.difference(frontier, state.observations)}
      else
        # Keep the untouched newest window. Once a frontier is discarded,
        # this state and its merges use the window until the bracket expires.
        %{state | extras: nil, latest: nil}
      end
    end
  end

  defp add(rows, {at, :success, age, _, height} = row) do
    :maps.fold(
      fn
        {prior_at, :success, prior_age, _, prior_height} = prior, _, retained
        when prior_at < at and is_nil(age) == is_nil(prior_age) and age >= prior_age ->
          if covers_height?(height, prior_height),
            do: MapSet.delete(retained, prior),
            else: retained

        {prior_at, :success, prior_age, _, prior_height}, _, retained
        when prior_at > at and is_nil(age) == is_nil(prior_age) and prior_age >= age ->
          if covers_height?(prior_height, height), do: throw(:dominated), else: retained

        {^at, :success, _, _, _} = prior, _, retained ->
          if dominates?(prior, row), do: throw(:dominated)
          if dominates?(row, prior), do: MapSet.delete(retained, prior), else: retained

        _, _, retained ->
          retained
      end,
      rows,
      rows.map
    )
    |> MapSet.put(row)
  catch
    :dominated -> rows
  end

  defp add(rows, {_, :failure, value, _, height} = row) do
    same_shape =
      Enum.filter(rows, fn
        {_, :failure, ^value, _, ^height} -> true
        _ -> false
      end)

    # For one shape, freshness and later refutations leave a suffix by
    # timestamp. Two newest distinct requests preserve the threshold for
    # every suffix, including when one request was observed twice.
    witnesses =
      [row | same_shape]
      |> Enum.sort(:desc)
      |> Enum.uniq_by(&elem(&1, 3))
      |> Enum.take(2)

    Enum.into(witnesses, MapSet.difference(rows, MapSet.new(same_shape)))
  end

  # Missing coordinates matter to HistoricalDepth's monotonicity checks.
  # Only successes with the same known coordinates can replace one another.
  defp dominates?({_, _, age, _, height} = row, {_, _, other_age, _, other_height} = other) do
    (age != other_age or height != other_height or row >= other) and covers?(row, other)
  end

  defp covers?({_, _, age, _, height}, {_, _, other_age, _, other_height}) do
    covers_age?(age, other_age) and covers_height?(height, other_height)
  end

  defp covers_age?(nil, nil), do: true
  defp covers_age?(age, other) when is_integer(age) and is_integer(other), do: age >= other
  defp covers_age?(_, _), do: false

  defp covers_height?(nil, nil), do: true
  defp covers_height?({lo, hi}, {other_lo, other_hi}), do: lo <= other_lo and hi >= other_hi
  defp covers_height?(_, _), do: false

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
