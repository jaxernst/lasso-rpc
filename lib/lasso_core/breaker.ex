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
  @type origin :: :client | :system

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
  What a success does, given whether a client request has failed since the last success of a
  system request: a closed breaker forgets its failures, and an open or half-open one closes.
  A system request's success, such as a head poll's, leaves a closed breaker's failures in place
  while a client failure is that recent, since answering a poll says little about serving reads.
  Every success clears the flag, so a second poll with no failed read between clears what earlier
  reads left. One success closes because the half-open lease admits one attempt at a time for
  every profile sharing the breaker: requiring a second success in a row lets any caller whose
  attempt cannot fit the provider's latency reset the count, so a recovered but slow provider
  could stay out of service while short-budget callers keep arriving.
  """
  @spec success(phase(), origin(), boolean()) :: :clear_failures | :keep_failures | :close
  def success(:closed, :system, true), do: :keep_failures
  def success(:closed, _origin, _client_failed?), do: :clear_failures
  def success(_phase, _origin, _client_failed?), do: :close

  @doc "Whether a client request has failed since the last system success, after a counted failure."
  @spec client_failed?(origin(), boolean()) :: boolean()
  def client_failed?(:client, _client_failed?), do: true
  def client_failed?(:system, client_failed?), do: client_failed?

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
