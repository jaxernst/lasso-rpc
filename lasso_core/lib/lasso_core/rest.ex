defmodule LassoCore.Rest do
  @moduledoc """
  The rest one provider instance keeps on one transport, by the rules in `docs/RESTS.md`. A
  rest is `nil` or `{from, until, k}` in whole milliseconds; an event is `{:refused,
  asked_ms}` or `:answered`, and `sent_ms` is the send time of the request it replies to.
  """

  @first_ms 250
  @longest_ms 600_000

  @type t :: nil | {integer(), integer(), non_neg_integer()}
  @type event :: {:refused, non_neg_integer() | nil} | :answered

  @spec next(t(), event(), integer(), integer()) :: t()
  def next({from, _until, _k}, :answered, sent_ms, _now_ms) when sent_ms > from, do: nil
  def next(rest, :answered, _sent_ms, _now_ms), do: rest

  def next(rest, {:refused, 0}, sent_ms, now_ms), do: next(rest, {:refused, nil}, sent_ms, now_ms)

  def next({_from, until, k}, {:refused, asked_ms}, _sent_ms, now_ms) when now_ms < until,
    do: {now_ms, max(until, now_ms + (asked_ms || 0)), k}

  def next(nil, {:refused, asked_ms}, _sent_ms, now_ms),
    do: {now_ms, now_ms + lasting(0, asked_ms), 1}

  def next({from, _until, k}, {:refused, asked_ms}, sent_ms, now_ms) when sent_ms <= from,
    do: {now_ms, now_ms + lasting(max(k - 1, 0), asked_ms), k}

  def next({_from, _until, k}, {:refused, asked_ms}, _sent_ms, now_ms),
    do: {now_ms, now_ms + lasting(k, asked_ms), k + 1}

  @doc "Whether a provider with this rest rests at `now_ms`."
  @spec resting?(t(), integer()) :: boolean()
  def resting?({_from, until, _k}, now_ms), do: now_ms < until
  def resting?(nil, _now_ms), do: false

  defp lasting(0, asked_ms), do: asked_ms || @first_ms
  defp lasting(step, asked_ms), do: max(asked_ms || 0, doubled(@first_ms, step))

  defp doubled(ms, step) when step == 0 or ms >= @longest_ms, do: min(ms, @longest_ms)
  defp doubled(ms, step), do: doubled(ms * 2, step - 1)
end
