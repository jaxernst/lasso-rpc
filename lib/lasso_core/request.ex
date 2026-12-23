defmodule LassoCore.Request do
  @moduledoc """
  The accounting of one logical JSON-RPC item, its budget and what its attempts have
  established, and the request-level decisions the shell makes from it.

  Callers replace the accounting with the value each function returns. Every time is counted
  from the request's start, as `LassoCore.Budget` describes; `budget_retry_at_ms` counts whole
  milliseconds from a start the caller fixes once per request. A route is an upstream instance
  and its transport.
  """

  alias LassoCore.{Budget, Ending}
  alias LassoCore.Request.ErrorChoice
  require LassoCore.Ending

  @type route_identity :: %{
          profile: String.t(),
          provider_id: String.t(),
          instance_id: String.t() | nil,
          transport: Budget.transport(),
          route_generation: non_neg_integer()
        }

  @type attempt :: %{
          optional(:exhaustion_category) => atom(),
          channel: route_identity(),
          outcome: :success | :error,
          category: atom() | nil,
          code: integer() | nil
        }

  @type refusal :: %{
          provider_id: String.t(),
          transport: Budget.transport(),
          reason: :upstream_request_budget_exhausted,
          retry_after_ms: non_neg_integer()
        }

  @type t :: %{
          budget: Budget.t(),
          attempted_instance_transports: %{optional(Budget.endpoint_key()) => true},
          retries: non_neg_integer(),
          attempted_channels: [attempt()],
          possible_broadcasts: [route_identity()],
          budget_refusals: [refusal()],
          budget_retry_at_ms: integer() | nil,
          refused_vendor_groups: [atom()],
          terminal_reason: Ending.stop_reason() | nil,
          request_dispatch_certainty: Ending.dispatch_certainty(),
          log_read: boolean()
        }

  @typedoc """
  An error as the shell received it: a typed error's category, its code when that is an
  integer and the constraint its resolution claims; a bare reason; or anything else.
  """
  @type error_report ::
          {:typed, atom() | nil, {:some, integer()} | :none, {:some, atom()} | :none}
          | {:untyped, atom()}
          | :opaque

  @typedoc "The head policy's disposition of an attempt's answer."
  @type disposition :: :ok | :error | :retry | :continue

  @type range_error :: :none | :error | {:typed, atom()}

  @doc "The accounting of a request for `method` that has attempted nothing yet."
  @spec new(Budget.t(), String.t()) :: t()
  def new(budget, method) do
    %{
      budget: budget,
      attempted_instance_transports: %{},
      retries: 0,
      attempted_channels: [],
      possible_broadcasts: [],
      budget_refusals: [],
      budget_retry_at_ms: nil,
      refused_vendor_groups: [],
      terminal_reason: nil,
      request_dispatch_certainty: :not_dispatched,
      log_read: method == "eth_getLogs"
    }
  end

  @doc """
  Whether a finish past the deadline rewrites its error as deadline advice: every error but a
  cancellation does.
  """
  @spec deadline_advice?(Ending.stop_reason() | nil, atom() | nil) :: boolean()
  def deadline_advice?(:deadline_exhausted, :cancelled), do: false
  def deadline_advice?(:deadline_exhausted, _category), do: true
  def deadline_advice?(_terminal_reason, _category), do: false

  @doc """
  How the head policy's disposition of an answer qualifies the attempt's projection: an answer
  it rejects or retries is policy-rejected, any other is accepted.
  """
  @spec qualification(disposition()) :: :accepted | :policy_rejected
  def qualification(:error), do: :policy_rejected
  def qualification(:retry), do: :policy_rejected
  def qualification(_disposition), do: :accepted

  @doc """
  Whether an error the request is about to return still has its caller. Without a caller
  guard it renders as chosen. With one, a request that ended for its caller or an error that
  is a cancellation closes for the caller, and otherwise the request's openness decides.

  `:ask` leaves it to whether the request is still open.
  """
  @spec error_openness(:unchecked | :checked, t(), atom() | nil) ::
          {t(), :render | {:close, :caller_abandoned} | :ask}
  def error_openness(:unchecked, request, _category), do: {request, :render}

  def error_openness(:checked, %{terminal_reason: reason} = request, category)
      when reason == :caller_abandoned or category == :cancelled,
      do: {%{request | terminal_reason: :caller_abandoned}, {:close, :caller_abandoned}}

  def error_openness(:checked, request, _category), do: {request, :ask}

  @doc "Chooses an error after the caller and cutoff observation."
  @spec completion_guard(t(), :gone | {:waiting, integer()}) ::
          {t(), :render | {:close, :caller_abandoned | :deadline_exhausted}}
  def completion_guard(request, :gone), do: guard_closed(request, :caller_abandoned)

  def completion_guard(%{budget: %{deadline_us: deadline}} = request, {:waiting, now})
      when now >= deadline,
      do: guard_closed(request, :deadline_exhausted)

  def completion_guard(request, {:waiting, _now}), do: {request, :render}

  defp guard_closed(request, reason), do: {%{request | terminal_reason: reason}, {:close, reason}}

  @doc """
  Whether a routed signed-transaction request keeps its last dispatched error as the answer
  when routing is exhausted.
  """
  @spec policy_dispatched_error?(boolean(), Budget.execution_safety(), boolean()) :: boolean()
  def policy_dispatched_error?(captured_route?, execution_safety, last_error?),
    do: captured_route? and execution_safety == :raw_transaction_broadcast and last_error?

  @typedoc "A logs read's range ends, each a block number, `:latest` or `:unbounded`; `:any` for other reads."
  @type hedge_range :: {term(), term()} | :any

  @typedoc """
  A logs hedge's span on its route: the route's span limit and each end of the range resolved
  against its head; `:any` for other reads.
  """
  @type hedge_span ::
          {{:some, non_neg_integer()} | :none, {:ok, integer()} | :error,
           {:ok, integer()} | :error}
          | :any

  @doc """
  Whether a finished read may claim the stale hedge window for the stale route its ranking
  left: a client read, replay safe, in the basic, state, logs or transaction family, that did
  not try the route, whose route declares no request budget, and whose logs range can be
  bounded. The claim itself is the shell's to take.
  """
  @spec hedge_claim?(:client | :system, atom(), atom(), boolean(), boolean(), hedge_range()) ::
          boolean()
  def hedge_claim?(:client, :replay_safe, family, false, false, range),
    do: hedged?(family) and bounded_range?(range)

  def hedge_claim?(_origin, _safety, _family, _attempted, _small_budget, _range), do: false

  @doc """
  How long a client read's first attempt waits before one side request goes to the next
  upstream: four times the first route's mean latency for the read's family, and at least
  200 ms. Reads that are not replay safe, routes with no mean, and families other than basic,
  state and transaction reads send none.
  """
  @spec side_after_ms(:client | :system, atom(), atom(), non_neg_integer() | nil) ::
          {:some, pos_integer()} | :none
  def side_after_ms(:client, :replay_safe, family, mean_ms)
      when family in [:basic, :state, :transaction] and is_integer(mean_ms),
      do: {:some, max(200, mean_ms * 4)}

  def side_after_ms(_origin, _safety, _family, _mean_ms), do: :none

  @doc """
  Whether a side request at the moving head may go to a candidate, from the head evidence of
  the first route and the candidate's. The candidate needs a fresh head and a fresh round lag.
  In the first route's latest round it may trail the round's mark by no more than the first
  route does. Once the first route's head is stale or has missed the candidate's round, the
  candidate's head must be at least the first route's last known head. Unknown heads send none.
  """
  @spec side_head_reaches?(map() | nil, map() | nil) :: boolean()
  def side_head_reaches?(
        %{round_lag: %{round: round, lag: lag}},
        %{fresh?: true, round_lag: %{round: round, lag: own}}
      ),
      do: own <= lag

  def side_head_reaches?(
        %{height: height} = first,
        %{fresh?: true, round_lag: %{round: round}, height: own}
      ),
      do: own >= height and missed_round?(first, round)

  def side_head_reaches?(_first, _candidate), do: false

  defp missed_round?(%{fresh?: true, round_lag: %{round: first_round}}, round),
    do: first_round < round

  defp missed_round?(_first, _round), do: true

  @doc """
  Whether a detached logs hedge's range runs forward within its route's known span; other
  reads have no span to check. A hedge that is not sent, or whose send never reaches an
  upstream, hands the window back.
  """
  @spec hedge_within_span?(hedge_span()) :: boolean()
  def hedge_within_span?(:any), do: true

  def hedge_within_span?({{:some, limit}, {:ok, from}, {:ok, to}}),
    do: to >= from and limit >= to - from

  def hedge_within_span?(_span), do: false

  # `latest` is resolved against the head once the hedge runs, and as an atom it compares above
  # any block number; a range of two block numbers must run forward.
  defp bounded_range?(:any), do: true

  defp bounded_range?({from, to}),
    do: from != :unbounded and to != :unbounded and (from == :latest or to >= from)

  defp hedged?(:basic), do: true
  defp hedged?(:state), do: true
  defp hedged?(:logs), do: true
  defp hedged?(:transaction), do: true
  defp hedged?(_family), do: false

  @doc "The category and integer code an attempt's error is recorded under."
  @spec attempt_error_summary(error_report()) :: {atom() | nil, integer() | nil}
  def attempt_error_summary({:typed, category, {:some, code}, _claim}), do: {category, code}
  def attempt_error_summary({:untyped, reason}), do: {reason, nil}
  def attempt_error_summary(_error), do: {:unknown, nil}

  @typedoc """
  Where a request's channels come from: the channel a system request captured, a ranked
  selection, or a pinned provider, alone or followed by a selection that excludes it.
  """
  @type source :: :captured | :selection | {:pinned, :with_failover | :alone}

  @doc """
  Chooses a request's channel source from its origin, whether it captured a channel, whether it
  pins a provider and whether a pin fails over. A captured channel serves only system requests.
  """
  @spec source(:client | :system, :some | :none, :some | :none, boolean()) :: source()
  def source(:system, :some, _pinned, _failover), do: :captured
  def source(_origin, _captured, :none, _failover), do: :selection
  def source(_origin, _captured, :some, true), do: {:pinned, :with_failover}
  def source(_origin, _captured, :some, false), do: {:pinned, :alone}

  @doc "Chooses the error from the owner's ending."
  @spec owner_terminal(boolean(), Ending.t()) :: atom()
  def owner_terminal(true, _ending), do: :indeterminate_dispatch
  def owner_terminal(false, Ending.deadline()), do: :attempt_timeout
  def owner_terminal(false, Ending.cancelled()), do: :cancelled
  def owner_terminal(false, Ending.invalid_response()), do: :invalid_response
  def owner_terminal(false, _ending), do: :from_reason

  @doc "Applies held range advice to the selected error."
  @spec error_advice(%{log_read: boolean()}, range_error(), ErrorChoice.choice()) ::
          ErrorChoice.choice()
  def error_advice(%{log_read: log_read}, range, choice),
    do: ErrorChoice.advice(%{log_range_advice?: log_read and match?({:typed, _}, range)}, choice)
end
