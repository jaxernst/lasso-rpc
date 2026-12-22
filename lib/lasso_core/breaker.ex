defmodule LassoCore.Breaker do
  @moduledoc """
  A circuit breaker's transition rules: which failures count against it, what a success or a
  counted failure does in each phase, and how long it stays open. Delays are non-negative
  integer milliseconds. The breaker's clock, timers, jitter draws, leases and storage stay with
  its process.
  """

  @type phase :: :closed | :open | :half_open
  @type mode :: :shared | :dedicated
  @type admission :: :half_open | :closed | :unleased

  @probe_timeout_ms 5_000

  @doc "How long a health probe waits for an answer before it counts a timeout."
  @spec probe_timeout_ms() :: pos_integer()
  def probe_timeout_ms, do: @probe_timeout_ms

  @doc """
  Whether a half-open attempt that timed out after `ran_ms` shows a hang: it waited at least as
  long as a health probe would. A shorter one shows only that its own budget was short, so it
  decides nothing for the other profiles and methods that share the breaker.
  """
  @spec hang?(non_neg_integer()) :: boolean()
  def hang?(ran_ms), do: ran_ms >= @probe_timeout_ms

  @doc """
  Whether a retriable failure counts against a breaker, given how its attempt was admitted:
  under the half-open lease, while closed, or reported with no lease, as a WebSocket
  connection reports its own connects and drops. A breaker shared across profiles counts only
  provider-wide failures: a server or network error always, an authentication refusal never,
  and anything else as the error marks itself. A timeout counts only for a half-open attempt.
  Elsewhere it shows only that the provider was slower than one attempt's share of one
  request's budget; but the lease admits one attempt at a time, so a neutral half-open timeout
  would let callers wait on the same hanging provider one after another.
  """
  @spec counts?(mode(), admission(), atom(), boolean()) :: boolean()
  def counts?(:shared, :half_open, :timeout, _marked), do: true
  def counts?(:shared, _admission, :server_error, _marked), do: true
  def counts?(:shared, _admission, :network_error, _marked), do: true
  def counts?(:shared, _admission, :timeout, _marked), do: false
  def counts?(:shared, _admission, :auth_error, _marked), do: false
  def counts?(_mode, _admission, _category, marked), do: marked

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
  The upper bound of a delay's jitter draw: a twentieth of the delay, divided toward zero, and
  at least one. The draw is uniform over `1..bound` and is added to the delay.
  """
  @spec jitter_bound(non_neg_integer()) :: pos_integer()
  def jitter_bound(delay_ms), do: max(1, div(delay_ms, 20))
end
