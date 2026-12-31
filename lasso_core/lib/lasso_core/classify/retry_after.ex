defmodule LassoCore.Classify.RetryAfter do
  @moduledoc """
  Retry delays read from an upstream error's data, payload, headers or wording, in
  milliseconds and capped at ten minutes. A hint that is missing or malformed reads as nil
  so callers keep their default cooldown.
  """

  alias LassoCore.Classify

  @doc "The first wait above zero in an error's data or wording, else zero if one states zero."
  @spec from_body(term()) :: non_neg_integer() | nil
  def from_body(%{error_data: data, error_message: message}) do
    milliseconds = if is_map(data), do: Map.get(data, "retry_after_ms")
    seconds = if is_map(data), do: Map.get(data, "retry_after")

    first_wait([
      bounded(milliseconds),
      body_retry_after_seconds(seconds),
      parse_retry_from_message(message)
    ])
  end

  def from_body(_error), do: nil

  defp body_retry_after_seconds(seconds) when is_integer(seconds),
    do: seconds_to_ms(seconds)

  defp body_retry_after_seconds(value) when is_binary(value) do
    value |> bounded_digits(600) |> seconds_to_ms()
  end

  defp body_retry_after_seconds(_value), do: nil

  defp first_wait([]), do: nil
  defp first_wait([none | rest]) when none in [nil, 0], do: first_wait(rest) || none
  defp first_wait([wait | _rest]), do: wait

  @spent_rest_ms 3_600_000

  @doc """
  The rest a capacity refusal asks for, for a read, a signed send, a head check or a probe on
  any transport: a header's wait, else the body's, each capped at ten minutes, else an hour
  when the allowance is spent. A wait of zero is no wait. Other categories ask for none.
  """
  @spec asked_rest(atom(), non_neg_integer() | nil, term(), term(), term()) ::
          pos_integer() | nil
  def asked_rest(category, header_wait_ms, status, data, message)
      when category in [:rate_limit, :quota] do
    from_body = from_body(%{error_data: data, error_message: message})

    case first_wait([bounded(header_wait_ms), from_body]) do
      none when none in [nil, 0] ->
        if Classify.plan_spent?(status) or Classify.plan_spent?(message), do: @spent_rest_ms

      wait ->
        wait
    end
  end

  def asked_rest(_category, _header_wait_ms, _status, _data, _message), do: nil

  @spec bounded(term()) :: non_neg_integer() | nil
  def bounded(delay) when is_integer(delay) and delay >= 0,
    do: min(delay, 600_000)

  def bounded(_delay), do: nil

  @spec from_payload(term()) :: non_neg_integer() | nil
  defp from_payload(error_data) when is_map(error_data) do
    cond do
      is_integer(Map.get(error_data, :retry_after_ms)) and
          Map.get(error_data, :retry_after_ms) >= 0 ->
        min(Map.get(error_data, :retry_after_ms), 600_000)

      # Standard Retry-After header (atom key)
      Map.has_key?(error_data, :retry_after) ->
        header_value(Map.get(error_data, :retry_after))

      # Standard Retry-After header (string key)
      Map.has_key?(error_data, "retry_after") ->
        header_value(Map.get(error_data, "retry_after"))

      # Provider-specific message parsing (e.g., "Try again in 60 seconds")
      is_binary(Map.get(error_data, :body)) ->
        parse_retry_from_message(Map.get(error_data, :body))

      is_binary(Map.get(error_data, "body")) ->
        parse_retry_from_message(Map.get(error_data, "body"))

      true ->
        nil
    end
  end

  defp from_payload(_), do: nil

  # Parse retry-after value from header (seconds → milliseconds)
  @spec header_value(term()) :: non_neg_integer() | nil
  defp header_value(value) when is_integer(value), do: seconds_to_ms(value)

  defp header_value(value) when is_binary(value) do
    case Regex.run(~r/\A[+-]?\d+/, value) do
      [digits] -> digits |> bounded_digits(600) |> seconds_to_ms()
      nil -> nil
    end
  end

  defp header_value(_), do: nil

  @spec websocket_data(term()) :: %{retry_after_ms: non_neg_integer()} | nil
  def websocket_data(headers) when is_list(headers) do
    retry_after = first_retry_after(headers)
    if is_integer(retry_after), do: %{retry_after_ms: retry_after}, else: nil
  end

  def websocket_data(_headers), do: nil

  # The first header that names retry-after with a usable value, as a find over the list.
  defp first_retry_after([]), do: nil

  defp first_retry_after([header | rest]) do
    case retry_after_header(header) do
      nil -> first_retry_after(rest)
      value -> value
    end
  end

  defp retry_after_header({name, value}) when is_binary(name) do
    if String.downcase(name) == "retry-after", do: header_value(value)
  end

  defp retry_after_header(_other), do: nil

  defp seconds_to_ms(seconds) when is_number(seconds) and seconds >= 0,
    do: trunc(min(seconds, 600) * 1_000)

  defp seconds_to_ms(_seconds), do: nil

  defp bounded_digits(value, cap) do
    case Regex.run(~r/\A([+-]?)([0-9]+)\z/, value, capture: :all_but_first) do
      [sign, digits] ->
        significant = String.trim_leading(digits, "0")

        cond do
          significant == "" -> 0
          sign == "-" -> nil
          byte_size(significant) > byte_size(Integer.to_string(cap)) -> cap
          true -> min(String.to_integer(significant), cap)
        end

      nil ->
        nil
    end
  end

  # Shared by decoded HTTP errors and legacy raw-body normalization.
  defp parse_retry_from_message(message) when is_binary(message) do
    cond do
      match =
          Regex.run(~r/try again in (\d+)(?:\.(\d+))? second/i, message, capture: :all_but_first) ->
        [whole | fraction] = match
        seconds = bounded_digits(whole, 600)

        milliseconds =
          case fraction do
            [] ->
              0

            [digits] ->
              digits |> String.slice(0, 3) |> String.pad_trailing(3, "0") |> bounded_digits(999)
          end

        min(seconds_to_ms(seconds) + milliseconds, 600_000)

      match = Regex.run(~r/try again in (\d+) minute/i, message) ->
        [_, value] = match
        bounded_digits(value, 10) * 60_000

      true ->
        nil
    end
  end

  defp parse_retry_from_message(_), do: nil

  # Add retry-after hint to data map if present
  @spec put(term(), term()) :: term()
  def put(data, payload) do
    case from_payload(payload) do
      nil ->
        data

      retry_ms ->
        base = if is_map(data), do: data, else: %{}
        Map.put(base, :retry_after_ms, retry_ms)
    end
  end
end
