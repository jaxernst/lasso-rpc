defmodule LassoCore.Breaker do
  @moduledoc """
  A circuit breaker's transition rules: which failures count against it, what a success or a
  counted failure does in each phase, and how long it stays open. Delays are non-negative
  integer milliseconds. The breaker's clock, timers, jitter draws, leases and storage stay with
  its process.
  """

  @type phase :: :closed | :open | :half_open
  @type mode :: :shared | :dedicated
  @type retry_hint :: {:some, non_neg_integer()} | :none

  @doc """
  Whether a retriable failure counts against the breaker. A breaker shared across profiles
  counts only provider-wide failures: a server or network error always, a timeout or an
  authentication refusal never, and anything else as the error marks itself.
  """
  @spec counts?(mode(), atom(), boolean()) :: boolean()
  def counts?(:shared, :server_error, _marked), do: true
  def counts?(:shared, :network_error, _marked), do: true
  def counts?(:shared, :timeout, _marked), do: false
  def counts?(:shared, :auth_error, _marked), do: false
  def counts?(_mode, _category, marked), do: marked

  @doc """
  How many successes close the breaker: one after an opening by a rate limit or a failed
  connect, otherwise the configured count.
  """
  @spec success_threshold(atom() | nil, pos_integer()) :: pos_integer()
  def success_threshold(opened_by, _configured) when opened_by in [:rate_limit, :connect_failure],
    do: 1

  def success_threshold(_opened_by, configured), do: configured

  @doc """
  What a success does: a closed breaker forgets its failures; an open one starts probing, or
  closes at once when one success is enough; a probing one counts toward the threshold and
  closes on reaching it.
  """
  @spec success(phase(), non_neg_integer(), pos_integer()) ::
          :clear_failures | :probe | {:count, pos_integer()} | :close
  def success(:closed, _successes, _threshold), do: :clear_failures
  def success(:open, _successes, threshold) when 1 >= threshold, do: :close
  def success(:open, _successes, _threshold), do: :probe

  def success(:half_open, successes, threshold) when successes + 1 >= threshold, do: :close
  def success(:half_open, successes, _threshold), do: {:count, successes + 1}

  @doc "How many counted failures open a closed breaker: the category's own count, or the default."
  @spec failure_threshold(%{optional(atom()) => pos_integer()}, atom(), pos_integer()) ::
          pos_integer()
  def failure_threshold(thresholds, category, configured),
    do: Map.get(thresholds, category, configured)

  @doc """
  What a counted failure does: a closed breaker opens on reaching its threshold, a probing one
  reopens, and otherwise the failure is only counted.
  """
  @spec failure(phase(), non_neg_integer(), pos_integer()) ::
          {:open | :reopen | :count, pos_integer()}
  def failure(:closed, failures, threshold) when failures + 1 >= threshold,
    do: {:open, failures + 1}

  def failure(:half_open, failures, _threshold), do: {:reopen, failures + 1}
  def failure(_phase, failures, _threshold), do: {:count, failures + 1}

  @doc """
  How long a closed breaker opens for: a rate limit waits for its retry hint, or the base
  without one; any other category waits its own recovery time, or the base.
  """
  @spec open_delay(atom(), retry_hint(), %{optional(atom()) => non_neg_integer()}, pos_integer()) ::
          non_neg_integer()
  def open_delay(:rate_limit, {:some, retry_after_ms}, _timeouts, _base), do: retry_after_ms
  def open_delay(:rate_limit, :none, _timeouts, base), do: base
  def open_delay(category, _retry_hint, timeouts, base), do: Map.get(timeouts, category, base)

  @doc """
  How long a probing breaker reopens for after its `opens`th consecutive opening: a failed
  connect doubles its category's recovery time at most twice, capped at four seconds; a rate
  limit's retry hint is capped at the maximum; anything else doubles the base at most four
  times, capped at the maximum.
  """
  @spec reopen_delay(
          atom(),
          retry_hint(),
          pos_integer(),
          %{optional(atom()) => non_neg_integer()},
          pos_integer(),
          pos_integer()
        ) :: non_neg_integer()
  def reopen_delay(:connect_failure, _retry_hint, opens, timeouts, _base, _max),
    do: min(Map.fetch!(timeouts, :connect_failure) * doubling(min(opens, 2)), 4_000)

  def reopen_delay(:rate_limit, {:some, retry_after_ms}, _opens, _timeouts, _base, max),
    do: min(retry_after_ms, max)

  def reopen_delay(_category, _retry_hint, opens, _timeouts, base, max),
    do: min(base * doubling(min(opens, 4)), max)

  @doc """
  The upper bound of a delay's jitter draw: a twentieth of the delay, divided toward zero, and
  at least one. The draw is uniform over `1..bound` and is added to the delay.
  """
  @spec jitter_bound(non_neg_integer()) :: pos_integer()
  def jitter_bound(delay_ms), do: max(1, div(delay_ms, 20))

  defp doubling(0), do: 1
  defp doubling(times), do: 2 * doubling(times - 1)
end
