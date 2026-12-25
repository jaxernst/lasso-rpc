defmodule LassoCore.Reconnect do
  @moduledoc """
  How long a WebSocket waits before its next reconnect. Delays are non-negative integer
  milliseconds; the random draw arrives as an input, so the socket's process keeps the
  randomness and the rule stays data.
  """

  @cap_ms 10_000

  @doc """
  The backoff before the next reconnect: none for the first after a drop, then the interval
  times the reconnects already tried, at most ten seconds.
  """
  @spec delay(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def delay(_interval_ms, 0), do: 0
  def delay(interval_ms, attempts), do: min(interval_ms * attempts, @cap_ms)

  @doc """
  The wait for a delay and a draw uniform over `0..delay`: the delay less two fifths of the
  draw, so between three fifths of the delay and the delay, and never longer than the delay.
  At the cap that is 6 to 10 seconds, at most 10 reconnects a minute while connections keep
  failing or dropping before the socket's stability mark. A connection that outlasts that
  mark resets the count, so the reconnect after its drop has no wait: an upstream that closes
  each connection just after a 5-second mark sees up to 12 reconnects a minute.
  """
  @spec wait(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def wait(delay_ms, draw), do: delay_ms - div(min(draw, delay_ms) * 2, 5)
end
