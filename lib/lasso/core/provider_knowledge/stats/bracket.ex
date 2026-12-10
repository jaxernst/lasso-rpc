defmodule Lasso.RPC.ProviderKnowledge.Stats.Bracket do
  @moduledoc "A bounded mergeable success/failure bracket for a numeric request dimension."

  @version 3
  @max_observations 128
  @max_bytes 16_384
  @enforce_keys [:ttl_ms, :observations]
  defstruct @enforce_keys ++ [overflow_at_ms: nil]

  @type height :: {non_neg_integer(), non_neg_integer()} | nil
  @type observation ::
          {non_neg_integer(), :success | :failure, non_neg_integer() | nil, binary(), height()}
  @type t :: %__MODULE__{
          ttl_ms: pos_integer(),
          observations: map(),
          overflow_at_ms: integer() | nil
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
    rows = add(state.observations, row)

    if MapSet.size(rows) > @max_observations do
      oldest = Enum.min(rows)

      %{
        state
        | observations: MapSet.delete(rows, oldest),
          overflow_at_ms: max_optional(state.overflow_at_ms, elem(oldest, 0))
      }
    else
      %{state | observations: rows}
    end
  end

  @spec has_failure?(t()) :: boolean()
  def has_failure?(%__MODULE__{observations: rows}),
    do: Enum.any?(rows, &(elem(&1, 1) == :failure))

  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{ttl_ms: ttl_ms} = left, %__MODULE__{ttl_ms: ttl_ms} = right) do
    left = normalize(left)
    right = normalize(right)
    rows = Enum.reduce(right.observations, left.observations, &add(&2, &1))
    loss = max_optional(left.overflow_at_ms, right.overflow_at_ms)
    cap(%{left | overflow_at_ms: loss}, rows)
  end

  @spec decay(t(), non_neg_integer()) :: t()
  def decay(%__MODULE__{} = state, now_ms) when is_integer(now_ms) and now_ms >= 0 do
    state = normalize(state)
    fresh? = fn {at_ms, _, _, _, _} -> at_ms <= now_ms and now_ms - at_ms < state.ttl_ms end

    observations =
      if Enum.all?(state.observations, fresh?),
        do: state.observations,
        else: MapSet.filter(state.observations, fresh?)

    loss = if incomplete?(state, now_ms, state.ttl_ms), do: state.overflow_at_ms
    %{state | observations: observations, overflow_at_ms: loss}
  end

  @doc "Whether discarded rows can still affect a query over this time window."
  @spec incomplete?(t(), non_neg_integer(), pos_integer()) :: boolean()
  def incomplete?(%__MODULE__{overflow_at_ms: at}, now_ms, window_ms) when is_integer(at),
    do: now_ms - at < window_ms

  def incomplete?(%__MODULE__{}, _now_ms, _window_ms), do: false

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

  @doc "Normalize observations read from a checkpoint or a legacy bracket."
  @spec normalize(t()) :: t()
  def normalize(%__MODULE__{overflow_at_ms: _} = state), do: state

  def normalize(%__MODULE__{} = state), do: restore(state)

  @doc "Validate and compact observations at the encoding boundary."
  @spec restore(t()) :: t()
  def restore(%__MODULE__{ttl_ms: ttl_ms} = state) do
    overflow_at_ms = Map.get(state, :overflow_at_ms, Map.get(state, :observed_at_ms))
    true = is_nil(overflow_at_ms) or (is_integer(overflow_at_ms) and overflow_at_ms >= 0)
    rows = normalize_rows(state.observations)
    true = MapSet.size(rows) <= @max_observations and Enum.all?(rows, &valid_observation?/1)
    rows = Enum.reduce(rows, MapSet.new(), &add(&2, &1))
    %__MODULE__{ttl_ms: ttl_ms, observations: rows, overflow_at_ms: overflow_at_ms}
  end

  defp normalize_rows(rows) do
    MapSet.new(rows, fn
      {at, kind, value, id} -> {at, kind, value, id, nil}
      {_, _, _, _, _} = observation -> observation
    end)
  end

  @doc "Use cold evidence on the wire while overflow could affect a hint."
  @spec checkpoint(t()) :: map()
  def checkpoint(%__MODULE__{overflow_at_ms: at} = state) when is_integer(at) do
    # Older readers do not understand the marker. A single real observation
    # cannot establish a routing hint there, even if the checkpoint is restored.
    {rows, at} =
      case Enum.max(state.observations, fn -> nil end) do
        nil -> {state.observations, at}
        row -> {MapSet.new([row]), max(at, elem(row, 0))}
      end

    # Use an existing wire atom so safe decoding also works on older readers.
    state
    |> Map.delete(:overflow_at_ms)
    |> Map.put(:observed_at_ms, at)
    |> Map.put(:observations, rows)
  end

  def checkpoint(%__MODULE__{} = state), do: Map.delete(state, :overflow_at_ms)

  @spec encode(t()) :: {:ok, binary()} | {:error, :too_large}
  def encode(%__MODULE__{} = state) do
    state = normalize(state)
    rows = Enum.sort(state.observations)

    envelope =
      case state.overflow_at_ms do
        nil -> {@version, state.ttl_ms, rows}
        at -> {@version, state.ttl_ms, rows, at}
      end

    payload = :erlang.term_to_binary(envelope)
    if byte_size(payload) <= @max_bytes, do: {:ok, payload}, else: {:error, :too_large}
  end

  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid}
  def decode(payload) when is_binary(payload) and byte_size(payload) <= @max_bytes do
    case :erlang.binary_to_term(payload, [:safe]) do
      {version, ttl_ms, rows} when version in [1, 2, @version] ->
        decode_rows(ttl_ms, rows, nil)

      {@version, ttl_ms, rows, at} when is_integer(at) and at >= 0 ->
        decode_rows(ttl_ms, rows, at)

      _ ->
        {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  end

  def decode(_), do: {:error, :invalid}

  defp decode_rows(ttl_ms, rows, at)
       when is_integer(ttl_ms) and ttl_ms > 0 and is_list(rows) and
              length(rows) <= @max_observations do
    bracket = %__MODULE__{ttl_ms: ttl_ms, observations: MapSet.new(rows), overflow_at_ms: at}
    {:ok, restore(bracket)}
  end

  defp decode_rows(_, _, _), do: {:error, :invalid}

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

  defp cap(state, rows) do
    if MapSet.size(rows) <= @max_observations do
      %{state | observations: rows}
    else
      {retained, [newest_discarded | _]} =
        rows |> Enum.sort(:desc) |> Enum.split(@max_observations)

      %{
        state
        | observations: MapSet.new(retained),
          overflow_at_ms: max_optional(state.overflow_at_ms, elem(newest_discarded, 0))
      }
    end
  end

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
