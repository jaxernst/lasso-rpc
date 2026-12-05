defmodule LassoCore.Request do
  @moduledoc """
  The decision state of one logical JSON-RPC item: its budget and what its attempts have
  established so far.

  Callers replace the state with the value each function returns. Every time is counted from
  the request's start, as `LassoCore.Budget` describes; `budget_retry_at_ms` counts whole
  milliseconds from a start the caller fixes once per request. A route is an upstream instance
  and its transport. The shell measures, renders and stores everything else about the request.
  """

  alias LassoCore.{Budget, Classify, MethodKind}
  alias LassoCore.Classify.Transaction
  alias LassoCore.Request.{Claim, ErrorChoice, Recovery}
  require LassoCore.Ending
  alias LassoCore.Ending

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
          phase_attempt_count: non_neg_integer(),
          retries: non_neg_integer(),
          repeated_error_categories: %{optional(atom()) => pos_integer()},
          attempted_channels: [attempt()],
          possible_broadcasts: [route_identity()],
          budget_refusals: [refusal()],
          budget_retry_at_ms: integer() | nil,
          non_budget_attempts: non_neg_integer(),
          refused_vendor_groups: [atom()],
          terminal_reason: Ending.stop_reason() | nil,
          request_dispatch_certainty: Ending.dispatch_certainty(),
          bypass_observed_limits: boolean(),
          pin: pin(),
          recovering: boolean(),
          transaction: transaction(),
          log_read: boolean(),
          attempt: attempt_state() | :none,
          awaiting: :start | :select | command()
        }

  @typedoc "Whether the method sends a signed transaction, and whether it waits for its receipt."
  @type transaction :: :raw | :sync | :none

  @typedoc """
  What the request knows of its latest attempt: how it ended, the route it was sent on, and
  what the shell has reported of it since.
  """
  @type attempt_state :: %{
          ending: Ending.t(),
          certainty: Ending.dispatch_certainty(),
          timed_out: boolean(),
          fallback_eligible: boolean(),
          identity: route_identity(),
          route: {:some, Budget.endpoint_key()} | :none,
          error: error_report(),
          rejection: error_report() | :none,
          exhaustion: :default | :log_range_limit,
          disposition: disposition(),
          held: boolean(),
          claim_peer: boolean(),
          claim_eligible: boolean(),
          budget_effect: :keep | :release | :exclude,
          details: error_details() | :none,
          answer: {:success, :null | :empty_array | :other | nil} | :other,
          claim: {:prepared | :unprepared, boolean()},
          recovery: Recovery.evidence() | :none,
          missing: {non_neg_integer(), [Budget.endpoint_key()]} | :none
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

  @type error_details :: %{
          required(:code) => integer(),
          required(:message) => binary(),
          required(:category) => atom() | nil,
          required(:http_status) => integer() | nil,
          required(:resolution) =>
            %{
              optional(:classification_path) => atom(),
              optional(:baseline_path) => atom(),
              optional(:category) => atom(),
              optional(:constraint_claim) => :block_span | :result_volume | :unknown,
              optional(atom()) => term()
            }
            | nil,
          optional(atom()) => term()
        }

  @typedoc """
  What the commit learns of a budget refusal: an answered attempt, a refusal with the delay
  it advised and the request's elapsed milliseconds when read, or another error.
  """
  @type budget_refusal :: :answered | {:refused, non_neg_integer(), integer()} | :other

  @typedoc "Whether the request names the provider it is sent to."
  @type pin :: :pinned | :unpinned

  @typedoc "What the walk does after a reservation was refused."
  @type dispatch_rejection ::
          :next_candidate | :profile_exhausted | {:bounded, Ending.stop_reason()}

  @doc "A request for `method` that has attempted nothing yet; `pin` says whether it names its provider."
  @spec new(Budget.t(), String.t(), pin()) :: t()
  def new(budget, method, pin) do
    %{
      budget: budget,
      attempted_instance_transports: %{},
      phase_attempt_count: 0,
      retries: 0,
      repeated_error_categories: %{},
      attempted_channels: [],
      possible_broadcasts: [],
      budget_refusals: [],
      budget_retry_at_ms: nil,
      non_budget_attempts: 0,
      refused_vendor_groups: [],
      terminal_reason: nil,
      request_dispatch_certainty: :not_dispatched,
      bypass_observed_limits: false,
      pin: pin,
      recovering: false,
      transaction: transaction(method),
      log_read: log_read(method),
      attempt: :none,
      awaiting: :start
    }
  end

  @doc "Drops attempt inputs before returning the request context."
  @spec release_attempt_inputs(t()) :: t()
  def release_attempt_inputs(
        %{attempt: %{details: details, recovery: recovery} = attempt} = request
      )
      when details != :none or recovery != :none,
      do: %{request | attempt: %{attempt | details: :none, recovery: :none, missing: :none}}

  def release_attempt_inputs(request), do: request

  @doc "Starts a fallback profile phase: its attempts are counted afresh."
  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%{budget: budget} = request) do
    %{
      request
      | phase_attempt_count: 0,
        bypass_observed_limits: false,
        budget: Budget.enter_fallback_phase(budget),
        awaiting: :select
    }
  end

  @doc "Whether the request already attempted the route."
  @spec attempted?(t(), Budget.endpoint_key()) :: boolean()
  def attempted?(%{attempted_instance_transports: attempted}, route),
    do: Map.has_key?(attempted, route)

  @doc "Records `reason` as why the request ended, unless an earlier reason stands."
  @spec end_with(t(), Ending.stop_reason()) :: t()
  def end_with(%{terminal_reason: nil} = request, reason),
    do: %{request | terminal_reason: reason}

  def end_with(request, _reason), do: request

  @doc """
  Which caller guard an unchecked finish answers to: a claim audit still pending or checking a
  peer lends its own guard; otherwise the finish keeps the one it was given.
  """
  @spec finish_guard(:unchecked | :given, :pending | :peer | :done | :none) :: :audit | :given
  def finish_guard(:unchecked, :pending), do: :audit
  def finish_guard(:unchecked, :peer), do: :audit
  def finish_guard(_guard, _audit), do: :given

  @doc """
  What becomes of the last attempt's error when the request moves on. A raw transaction
  broadcast through a captured route keeps it whole when a retry starts. Otherwise an error the
  claim audit or null recovery holds as the original is summarized, and any other is discarded
  with its lease. An untyped error stays as it is.
  """
  @spec retirement(
          :captured | :uncaptured,
          :broadcast | :other,
          :typed | :untyped,
          atom(),
          boolean()
        ) ::
          :keep | :summarize | :discard
  def retirement(_route, _safety, :untyped, _reason, _held), do: :keep
  def retirement(:captured, :broadcast, :typed, :retry_started, _held), do: :keep
  def retirement(_route, _safety, :typed, _reason, true), do: :summarize
  def retirement(_route, _safety, :typed, _reason, false), do: :discard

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
  @spec error_openness(:unchecked | :checked, Ending.stop_reason() | nil, atom() | nil) ::
          :render | {:close, :caller_abandoned} | :ask
  def error_openness(:unchecked, _terminal_reason, _category), do: :render
  def error_openness(:checked, :caller_abandoned, _category), do: {:close, :caller_abandoned}
  def error_openness(:checked, _terminal_reason, :cancelled), do: {:close, :caller_abandoned}
  def error_openness(:checked, _terminal_reason, _category), do: :ask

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

  # Passes over a candidate, recording why the walk moved on when it says.
  @spec skip_candidate(t(), {:some, Ending.stop_reason()} | :none) :: t()
  defp skip_candidate(request, {:some, reason}),
    do: %{increment_retries(request) | terminal_reason: reason}

  defp skip_candidate(request, :none), do: increment_retries(request)

  # Why the walk passes over a candidate whose circuit breaker refused it.
  @spec breaker_rejection(
          :circuit_open
          | :half_open_busy
          | :admission_timeout
          | :admission_unavailable
        ) :: atom()
  defp breaker_rejection(:circuit_open), do: :circuit_open
  defp breaker_rejection(:half_open_busy), do: :circuit_open
  defp breaker_rejection(:admission_timeout), do: :breaker_admission_timeout
  defp breaker_rejection(:admission_unavailable), do: :breaker_unavailable

  # What the walk does after the budget refused to reserve a send for `reason`.
  @spec dispatch_rejection(Budget.dispatch_refusal()) :: dispatch_rejection()
  defp dispatch_rejection(:duplicate_dispatch), do: :next_candidate
  defp dispatch_rejection(:dispatch_budget_exhausted), do: :profile_exhausted
  defp dispatch_rejection(reason), do: {:bounded, reason}

  @typedoc "Whether the request may go on, or who closed it."
  @type openness :: :ok | Ending.closure()

  @type caller_status :: :waiting | :gone

  @typedoc """
  What a selection or a pop found: a candidate, none, or none because the routing
  configuration the cursor was built from changed.
  """
  @type found :: :some | :none | :stale

  @typedoc """
  What the shell observed performing the machine's last command. The facts are grouped by the
  six points where the shell crosses into the machine: admitting the request, taking a
  candidate, dispatching to it, the attempt's end, what reporting the attempt found, and the
  reads that follow a verdict. Each fact is tagged by its first element, and the command the
  request awaits names the tags that answer it.
  """
  @type observation ::
          admission()
          | candidate()
          | dispatch()
          | {:attempted, attempted()}
          | reported()
          | follow_up()

  @typedoc """
  Preparation and selection. The route is captured, then the payload encoded, then the pin
  checked, each read only while the request is still open and the reads before it allow.
  """
  @type admission ::
          {:method, binary()}
          | {:route_captured, openness()}
          | {:payload, :ok, openness()}
          | {:payload, :invalid}
          | {:override, :ok}
          | {:override, :missing, pin_scope()}
          | {:declared, :serves | declared_refusal()}
          | {:local, :continue | :served, openness()}
          | {:local, :closed, Ending.closure()}
          | {:local, :error}
          | {:selected, found(), openness()}

  @typedoc "The walk over the candidates, up to admitting one."
  @type candidate ::
          {:next, openness()}
          | {:popped, :listed | :cursor}
          | {:popped_none, :some | :none, :done | :stale}
          | {:refused, boolean()}
          | {:rest_refused, boolean()}
          | {:admission_clock, integer()}
          | {:params, :ok | {:rejected, :declared | :observed}}

  @typedoc """
  The live gate before a send. A reservation reads the route a send would reserve, the time, and
  whether another candidate could follow it.
  """
  @type dispatch ::
          {:breaker, :admitted | :unidentified | {:rejected, breaker_refusal()}}
          | {:identity, :ok | :rejected}
          | {:reservation, Budget.endpoint_key(), integer(), Budget.fallback()}
          | {:activated, :ok | {:stale, Budget.endpoint_key()}}

  @typedoc """
  How an attempt ended. A timeout in its transport is indeterminate: a timeout never leaves a
  send unsent, and one past the dispatch cutoff ends on the deadline instead. `breaker_effect`
  is the attempt's effect on its circuit before the head policy qualifies it; `held_error` says
  whether the request holds an error its routing policy kept from an earlier dispatch.
  """
  @type attempted :: %{
          ending: Ending.t(),
          certainty: Ending.dispatch_certainty(),
          timed_out: boolean(),
          fallback_eligible: boolean(),
          breaker_effect: :success | :failure | :none,
          held_error: boolean(),
          identity: route_identity(),
          route: {:some, Budget.endpoint_key()} | :none,
          error: error_report()
        }

  @typedoc """
  What reporting an attempt found before the machine accounts for it: the head policy's
  disposition of its answer and the error a retry rejects it with, the vendor groups its
  siblings refuse, whether it read historical state, and what it says of a budget refusal. The
  report carries the typed error and the qualified answer shape.
  `:settled` follows the commit and says whether the request holds the attempt's answer for a
  check; a settled claim peer's answer is always held.
  """
  @type reported ::
          {:reported,
           %{
             disposition: disposition(),
             rejection: error_report() | :none,
             refused_vendor_groups: [atom()],
             historical: boolean(),
             details: error_details() | :none,
             answer: {:success, :null | :empty_array | :other | nil} | :other,
             claim: {:prepared | :unprepared, boolean()},
             refusal: budget_refusal()
           }}
          | {:settled, :claim_peer | :held | :unheld, Recovery.evidence() | :none}

  @typedoc "The reads that follow an attempt's verdict."
  @type follow_up ::
          {:caller, caller_status()}
          | {:claim_mode, :on | :off}
          | {:range,
             {:capability_refusal, error_report()}
             | {:range_limit, :local | :upstream}
             | :not_range_limit}
          | {:clock, :claim | :recovery, integer()}
          | {:peer, :some | :none}
          | {:missing_declined, openness()}
          | {:original_held, caller_status()}
          | :fallback_none

  @typedoc """
  What the shell does next. `:capture_route`, `:prepare_payload` and `:check_override` set up
  the request's route, payload and pin; `:check_declared` asks whether declarations rule out every provider the request may reach;
  `:check_local` whether a locally published block answers the request; `:select` ranks its
  candidates. `:pass_over`, `:drop_candidate` and `:walk_on` all move to the rest of the
  candidates: the first keeps the current one among those passed over for probe-observed limits,
  the second leaves it out of them, the third forgets every candidate passed over so far.
  `:abandon_receipt` gives back the current candidate's breaker admission. `{:activate,
  deadline_us}` carries the attempt's cutoff, counted from the request's start.
  `{:report, probe}` reports the attempt everywhere it is recorded, asking for a probe when it
  says so, and reads what the machine's accounting needs. `{:commit, credential}` commits the
  accounted attempt, noting a credential that answered when it says so; `:check_missing` then
  reads whether the answer is a missing block and whether the request holds it.
  """
  @type command ::
          :initialize_head
          | :capture_route
          | :prepare_payload
          | :check_override
          | :check_declared
          | :check_local
          | :refuse_method
          | :refuse_payload
          | {:refuse_pin, pin_refusal()}
          | {:refuse_declared, declared_refusal()}
          | :serve_local
          | :return_local_error
          | :select
          | :start_upstream
          | :no_channels
          | {:selection_bounded, :some | :none}
          | :pop
          | :check_refusal
          | :check_rest_refusal
          | :demote
          | :admit_candidate
          | :retry_passed_over
          | :exhaust
          | :validate_params
          | :pass_over
          | :drop_candidate
          | :walk_on
          | :admit_breaker
          | :check_identity
          | :reserve
          | :abandon_receipt
          | :log_identity_rejection
          | {:activate, integer()}
          | :send
          | :retire_dispatched_error
          | {:report, :probe | :no_probe}
          | {:commit, :credential_answered | :no_credential_answer}
          | :check_missing
          | :check_caller
          | :order_rest
          | :read_claim_mode
          | :translate_range
          | {:read_clock, :claim | :recovery}
          | {:follow, verdict()}
          | :find_peer
          | :claim_peer
          | {:claim_denied,
             :dispatch_budget_denied | :deadline_denied | :no_peer | :extra_send_spent}
          | {:fallback, :plain | :range_limit | :capability_refusal}
          | {:fallback_ended, :recorded, :exhaust_dispatch | :walk_on}
          | {:fallback_ended, :unrecorded, :walk_on | :terminal}
          | {:alternate_failed, :explained | :unexplained}
          | :alternate_null
          | :alternate_replaced
          | :serve_success
          | {:recover, non_neg_integer(), [Budget.endpoint_key()]}
          | {:decline_missing,
             :no_fresh_evidence | :extra_send_spent | :dispatch_budget_denied | :deadline_denied}
          | :finish_missing
          | {:missing_closed, Ending.closure()}
          | :serve_original
          | :abandon_original
          | :exhaust_dispatch
          | {:close, :caller_abandoned}
          | {:bounded, Ending.stop_reason()}
          | {:return_original, :alternate_failed | :alternate_unavailable}

  @typedoc "How an attempt the shell follows without a further reading ends."
  @type verdict ::
          :indeterminate_send
          | :method_unavailable
          | :success_rejected
          | {:serve, :caller_abandoned}
          | :peer_policy_rejected
          | :policy_retry
          | :peer_inconclusive
          | :range_terminal
          | :terminal

  @typedoc """
  Where a pinned provider the captured route cannot reach stands: in a route that names its
  providers, a member of it or outside it; in a shared route, reserved for the routes that name
  it or open; or with no route captured.
  """
  @type pin_scope ::
          {:only_route, :member | :outside} | {:shared_route, :reserved | :open} | :uncaptured

  @type pin_refusal :: :outside_route | :reserved | :not_found

  @typedoc """
  How declarations rule out every provider a request may reach: none supports the method, or
  each that does declares a limit the request exceeds.
  """
  @type declared_refusal :: :unsupported_method | :declared_limit

  @type breaker_refusal ::
          :circuit_open | :half_open_busy | :admission_timeout | :admission_unavailable

  @doc """
  The request machine: the request after `observation` and the commands the shell performs
  next, in order.

  It covers preparation, from the method check through head setup, route capture, the encoded
  payload and a pinned provider; a locally published answer; and the walk over the selection's
  candidates up to each send. A candidate whose upstream learned to refuse the method moves
  behind the rest when the request pins no provider, its rest is a plain list and some of the
  rest does not refuse it; a request already past its parameter limits admits every candidate
  without checking them. Candidates passed over only for their parameter limits are tried past
  those limits when the walk runs out before the phase has attempted anything. A request
  recovering a missing answer returns that answer rather than ending on its own failure: the
  alternate's deadline sits inside the request's, so the original is still on time.
  """
  @spec step(t(), observation()) :: {t(), [command()]}
  def step(%{awaiting: awaiting} = request, observation) do
    case answers?(awaiting, observation) do
      true ->
        {request, commands} = advance(request, observation)
        {%{request | awaiting: awaited(commands)}, commands}

      false ->
        :erlang.error({:unanswered, awaiting, observation})
    end
  end

  # Admit: the method, preparation, declarations, a local answer and selection.
  defp advance(request, {:method, method}) do
    if MethodKind.disallowed?(method),
      do: {request, [:refuse_method]},
      else: {request, [:initialize_head, :capture_route]}
  end

  defp advance(request, {:route_captured, :ok}), do: {request, [:prepare_payload]}
  defp advance(request, {:route_captured, closed}), do: {request, closed(closed)}
  defp advance(request, {:payload, :ok, :ok}), do: {request, [:check_override]}
  defp advance(request, {:payload, :ok, closed}), do: {request, closed(closed)}
  defp advance(request, {:payload, :invalid}), do: {request, [:refuse_payload]}
  defp advance(request, {:override, :ok}), do: {request, [:check_declared]}

  defp advance(request, {:override, :missing, scope}),
    do: {request, [{:refuse_pin, pin_refusal(scope)}]}

  defp advance(request, {:declared, :serves}), do: {request, [:check_local]}

  defp advance(request, {:declared, refusal}),
    do: {%{request | terminal_reason: :no_candidates}, [{:refuse_declared, refusal}]}

  defp advance(request, {:local, :continue, :ok}), do: {request, [:select]}
  defp advance(request, {:local, :served, :ok}), do: {request, [:serve_local]}
  defp advance(request, {:local, :error}), do: {request, [:return_local_error]}
  defp advance(request, {:local, _outcome, closed}), do: {request, closed(closed)}

  defp advance(request, {:selected, :stale, openness}),
    do:
      advance(
        %{request | terminal_reason: :routing_configuration_changed},
        {:selected, :none, openness}
      )

  defp advance(request, {:selected, :some, :ok}), do: {request, [:start_upstream]}
  defp advance(request, {:selected, :none, :ok}), do: {request, [:no_channels]}

  defp advance(request, {:selected, _found, :caller_abandoned}),
    do: {request, closed(:caller_abandoned)}

  defp advance(request, {:selected, found, :deadline_exhausted}),
    do: {request, [{:selection_bounded, found}]}

  # Candidate: the walk over the candidates, up to admitting one.
  defp advance(request, {:next, openness}), do: next(moved_on(request), openness)

  defp advance(%{pin: :unpinned} = request, {:popped, :listed}),
    do: {request, [:check_refusal]}

  defp advance(request, {:popped, _rest}), do: {request, [:admit_candidate]}
  defp advance(request, {:refused, true}), do: {request, [:check_rest_refusal]}
  defp advance(request, {:refused, false}), do: {request, [:admit_candidate]}
  defp advance(request, {:rest_refused, true}), do: {request, [:admit_candidate]}
  defp advance(request, {:rest_refused, false}), do: {request, [:demote]}

  defp advance(request, {:popped_none, passed_over, :stale}),
    do:
      advance(
        %{request | terminal_reason: :routing_configuration_changed},
        {:popped_none, passed_over, :done}
      )

  defp advance(%{phase_attempt_count: 0} = request, {:popped_none, :some, :done}),
    do: {%{request | bypass_observed_limits: true}, [:retry_passed_over]}

  defp advance(%{recovering: true} = request, {:popped_none, _passed_over, :done}),
    do: {request, [{:return_original, :alternate_unavailable}]}

  defp advance(request, {:popped_none, _passed_over, :done}), do: {request, [:exhaust]}

  defp advance(%{budget: budget} = request, {:admission_clock, now_us}) do
    case Budget.admit_candidate(budget, now_us) do
      {:ok, budget} -> {%{request | budget: budget}, [validation(request)]}
      {:error, reason} -> bounded(request, reason)
    end
  end

  defp advance(request, {:params, :ok}), do: {request, [:admit_breaker]}

  defp advance(request, {:params, {:rejected, :observed}}),
    do: {skip_candidate(request, :none), [:pass_over]}

  defp advance(request, {:params, {:rejected, :declared}}),
    do: {skip_candidate(request, :none), [:drop_candidate]}

  # Dispatch: the live gate before a send.
  defp advance(request, {:breaker, :admitted}), do: {request, [:check_identity]}

  defp advance(request, {:breaker, :unidentified}),
    do: {skip_candidate(request, :none), [:walk_on]}

  defp advance(request, {:breaker, {:rejected, reason}}),
    do: {skip_candidate(request, {:some, breaker_rejection(reason)}), [:walk_on]}

  defp advance(request, {:identity, :ok}), do: {request, [:reserve]}

  defp advance(request, {:identity, :rejected}),
    do:
      {skip_candidate(request, {:some, :chain_identity_rejected}),
       [:abandon_receipt, :log_identity_rejection, :walk_on]}

  defp advance(
         %{budget: budget} = request,
         {:reservation, {instance_id, transport}, now_us, fallback}
       ) do
    case Budget.reserve_dispatch(budget, instance_id, transport, now_us, fallback) do
      {:ok, budget, timeout_ms} ->
        {%{request | budget: budget},
         [{:activate, Budget.attempt_deadline_us(budget, now_us, timeout_ms)}]}

      {:error, reason} ->
        {request, commands} = refused_dispatch(request, dispatch_rejection(reason), reason)
        {request, [:abandon_receipt | commands]}
    end
  end

  defp advance(request, {:activated, :ok}), do: {request, [:send]}

  defp advance(%{budget: budget} = request, {:activated, {:stale, {instance_id, transport}}}) do
    budget = Budget.release_dispatch(budget, instance_id, transport)

    {skip_candidate(%{request | budget: budget}, {:some, :breaker_receipt_stale}),
     [:abandon_receipt, :walk_on]}
  end

  # Attempted: how the attempt ended, and the report it asks for.
  defp advance(
         request,
         {:attempted,
          %{
            ending: ending,
            certainty: certainty,
            timed_out: timed_out,
            fallback_eligible: fallback_eligible,
            breaker_effect: effect,
            held_error: held_error,
            identity: identity,
            route: route,
            error: error
          }}
       ) do
    attempt = %{
      ending: ending,
      certainty: certainty,
      timed_out: timed_out,
      fallback_eligible: fallback_eligible,
      identity: identity,
      route: route,
      error: error,
      rejection: :none,
      exhaustion: :default,
      disposition: :continue,
      held: false,
      claim_peer: false,
      claim_eligible: false,
      budget_effect: :keep,
      details: :none,
      answer: :other,
      claim: {:unprepared, false},
      recovery: :none,
      missing: :none
    }

    {%{request | attempt: attempt},
     retirement(held_error, ending, {:report, probe(ending, effect, timed_out)})}
  end

  # Reported: what reporting the attempt found, its accounting, and the verdict.
  defp advance(
         %{attempt: attempt} = request,
         {:reported,
          %{
            disposition: disposition,
            rejection: rejection,
            refused_vendor_groups: groups,
            historical: historical,
            details: details,
            answer: answer,
            claim: claim,
            refusal: refusal
          }}
       ) do
    attempt = %{
      attempt
      | disposition: disposition,
        rejection: rejection,
        details: details,
        answer: answer,
        claim: claim,
        budget_effect: budget_effect(request, historical, details)
    }

    broadcast(%{request | refused_vendor_groups: groups, attempt: attempt}, refusal)
  end

  defp advance(%{attempt: attempt} = request, {:settled, answer, recovery}),
    do:
      verdict(%{
        request
        | attempt: %{
            attempt
            | held: answer != :unheld,
              claim_peer: answer == :claim_peer,
              recovery: recovery
          }
      })

  # Follow-up: the reads that follow a verdict.
  defp advance(request, {:caller, :waiting}), do: follow(request, {:serve, :open})
  defp advance(request, {:caller, :gone}), do: follow(request, {:serve, :caller_abandoned})

  defp advance(%{recovering: true} = request, {:claim_mode, mode}) do
    if mode == :on and eligible_claim?(request),
      do: alternate_failed(request, :explained),
      else: alternate_failed(request, :unexplained)
  end

  defp advance(request, {:claim_mode, mode}),
    do: translate(request, mode == :on and eligible_claim?(request))

  defp advance(%{attempt: attempt} = request, {:range, {:capability_refusal, refusal}}),
    do: {%{request | attempt: %{attempt | error: refusal}}, [{:fallback, :capability_refusal}]}

  defp advance(%{attempt: %{claim_eligible: true}} = request, {:range, _translation}),
    do: follow(request, :claim)

  defp advance(%{attempt: %{fallback_eligible: true}} = request, {:range, :not_range_limit}),
    do: {request, [{:fallback, :plain}]}

  defp advance(request, {:range, :not_range_limit}), do: follow(request, :terminal)

  defp advance(%{attempt: attempt} = request, {:range, {:range_limit, :upstream}}),
    do:
      {%{request | attempt: %{attempt | exhaustion: :log_range_limit}},
       [{:fallback, :range_limit}]}

  defp advance(request, {:range, {:range_limit, :local}}), do: follow(request, :range_terminal)

  defp advance(%{budget: budget} = request, {:clock, :claim, now_us}) do
    case Budget.remaining_ms(budget, now_us) < 25 do
      true -> claim_denied(request, :deadline_denied)
      false -> {request, [:find_peer]}
    end
  end

  defp advance(request, {:peer, :none}), do: claim_denied(request, :no_peer)

  defp advance(%{budget: %{extra_send: :spent}} = request, {:peer, :some}),
    do: claim_denied(request, :extra_send_spent)

  defp advance(%{budget: budget} = request, {:peer, :some}) do
    {:ok, budget} = Budget.spend_extra_send(budget)
    {increment_retries(%{record_failure(request, :default) | budget: budget}), [:claim_peer]}
  end

  defp advance(
         %{budget: budget, attempt: %{missing: {height, routes}}} = request,
         {:clock, :recovery, now_us}
       ) do
    case Recovery.deadline_denied?(budget, now_us) do
      true ->
        {request, [{:decline_missing, :deadline_denied}]}

      false ->
        {record_success(%{request | budget: Recovery.reserve(budget), recovering: true}),
         [{:recover, height, routes}]}
    end
  end

  defp advance(request, {:missing_declined, :ok}),
    do: {record_success(request), [:finish_missing]}

  defp advance(request, {:missing_declined, closed}),
    do: {request, [{:missing_closed, closed}]}

  defp advance(request, {:original_held, :waiting}), do: {request, [:serve_original]}
  defp advance(request, {:original_held, :gone}), do: {request, [:abandon_original]}

  defp advance(
         %{
           budget: %{execution_safety: :replay_safe, dispatch_count: count, dispatch_limit: limit}
         } =
           request,
         :fallback_none
       )
       when count >= limit,
       do:
         {recorded(%{request | terminal_reason: :dispatch_budget_exhausted}),
          [{:fallback_ended, :recorded, :exhaust_dispatch}]}

  defp advance(%{attempt: %{ending: Ending.predispatch_failure()}} = request, :fallback_none),
    do: {request, [{:fallback_ended, :unrecorded, :walk_on}]}

  defp advance(request, :fallback_none) do
    case mixed_method_not_found?(request) do
      true ->
        {recorded(request), [{:fallback_ended, :recorded, :walk_on}]}

      false ->
        {record_failure(%{request | terminal_reason: :providers_exhausted}, :default),
         [{:fallback_ended, :unrecorded, :terminal}]}
    end
  end

  defp mixed_method_not_found?(%{
         attempted_channels: attempts,
         attempt: %{error: {:typed, category, _code, _claim}}
       }),
       do: ErrorChoice.mixed_method_not_found?(attempts, category)

  defp mixed_method_not_found?(_request), do: false

  defp log_read("eth_getLogs"), do: true
  defp log_read(_method), do: false

  defp transaction("eth_sendRawTransaction"), do: :raw
  defp transaction("eth_sendRawTransactionSync"), do: :sync
  defp transaction(_method), do: :none

  # An error a send's routing policy kept from an earlier dispatch is retired once a later
  # attempt may have reached its upstream.
  defp retirement(true, ending, report) do
    case Ending.authoritative_not_dispatched?(ending) do
      true -> [report]
      false -> [:retire_dispatched_error, report]
    end
  end

  defp retirement(false, _ending, report), do: [report]

  defp rejected(%{attempt: %{rejection: rejection}} = request),
    do: increment_retries(record_error(request, rejection, :default))

  # A failure proven never dispatched leaves no attempt to record.
  defp record_failure(%{attempt: %{ending: ending, error: error}} = request, exhaustion) do
    case Ending.authoritative_not_dispatched?(ending) do
      true -> request
      false -> record_error(request, error, exhaustion)
    end
  end

  defp record_error(%{attempt: %{identity: identity, route: route}} = request, error, exhaustion) do
    {category, code} = classified(error)

    record_attempt(request, route, %{
      channel: identity,
      outcome: :error,
      category: category,
      code: code,
      exhaustion_category: exhausted(request, error, exhaustion, category)
    })
  end

  defp record_success(%{attempt: %{identity: identity, route: route}} = request),
    do:
      record_attempt(request, route, %{
        channel: identity,
        outcome: :success,
        category: nil,
        code: nil
      })

  defp record_attempt(
         %{
           attempted_channels: attempts,
           attempted_instance_transports: attempted,
           phase_attempt_count: count
         } = request,
         route,
         attempt
       ) do
    %{
      request
      | attempted_channels: attempts ++ [attempt],
        attempted_instance_transports: mark(attempted, route),
        phase_attempt_count: count + 1
    }
  end

  defp mark(attempted, {:some, route}), do: Map.put(attempted, route, true)
  defp mark(attempted, :none), do: attempted

  defp increment_retries(%{retries: retries} = request), do: %{request | retries: retries + 1}

  defp track_error_category(%{repeated_error_categories: counts} = request, category),
    do: %{
      request
      | repeated_error_categories: Map.put(counts, category, count(counts, category) + 1)
    }

  defp classified({:typed, category, {:some, code}, _claim}), do: {category, code}
  defp classified({:untyped, reason}), do: {reason, nil}
  defp classified(_error), do: {:unknown, nil}

  defp tracked({:typed, nil, _code, _claim}), do: :unknown
  defp tracked({:typed, category, _code, _claim}), do: category
  defp tracked({:untyped, :circuit_open}), do: :circuit_open
  defp tracked(_error), do: :unknown

  # A log read refused for its block span or result volume exhausts on the range limit,
  # whichever category its error carries.
  defp exhausted(_request, _error, :log_range_limit, _category), do: :log_range_limit

  defp exhausted(
         %{log_read: true},
         {:typed, _category, _code, {:some, :block_span}},
         :default,
         _
       ),
       do: :log_range_limit

  defp exhausted(
         %{log_read: true},
         {:typed, _category, _code, {:some, :result_volume}},
         :default,
         _
       ),
       do: :log_range_limit

  defp exhausted(_request, _error, :default, category), do: category

  # A shared circuit ignores request timeouts, because one says only that a provider was slower
  # than this attempt's share of one request's budget. A timed-out attempt whose projection
  # counts as a breaker failure asks for a probe instead.
  defp probe(Ending.deadline(), :failure, _timed_out), do: :probe
  defp probe(Ending.transport_failure(), :failure, true), do: :probe
  defp probe(_ending, _effect, _timed_out), do: :no_probe

  # What the attempt does to the dispatch budget: a send proven never dispatched returns its
  # reservation; a refusal that executed nothing is not counted against the limit. A replay-safe
  # historical read answered with pruned state is checked last.
  defp budget_effect(%{attempt: %{ending: ending}} = request, historical, details) do
    cond do
      Ending.authoritative_not_dispatched?(ending) -> :release
      refused_method?(request) -> :exclude
      quota_refusal?(request) -> :exclude
      true -> pruned_effect(request, historical, details)
    end
  end

  defp pruned_effect(
         %{
           budget: %{execution_safety: :replay_safe},
           attempt: %{ending: Ending.response(kind: :application_error)}
         },
         true,
         %{} = error
       ) do
    if Classify.constraint_kind(error) == :archival, do: :exclude, else: :keep
  end

  defp pruned_effect(_request, _historical, _details), do: :keep

  defp refused_method?(%{
         transaction: :raw,
         attempt: %{
           ending: Ending.response(kind: :application_error, error_code: {:some, -32_601})
         }
       }),
       do: true

  defp refused_method?(_request), do: false

  defp quota_refusal?(%{
         budget: %{execution_safety: :raw_transaction_broadcast, classified_by: :registry},
         attempt: %{
           ending: Ending.response(kind: :application_error, error_category: {:some, :quota})
         }
       }),
       do: true

  defp quota_refusal?(_request), do: false

  # A raw transaction send with no recognized answer may have broadcast it; whether it did is
  # left to the rejection its error matched.
  defp broadcast(
         %{transaction: :raw, attempt: %{ending: ending, details: details}} = request,
         refusal
       ) do
    if Ending.rejection_decides?(ending) and Ending.unrecognized_rejection?(rejection(details)),
      do: commit(possible_broadcast(request), refusal),
      else: commit(request, refusal)
  end

  defp broadcast(request, refusal), do: commit(request, refusal)

  defp rejection(:none), do: :none
  defp rejection(error), do: {:some, Transaction.reason(error)}

  defp possible_broadcast(
         %{possible_broadcasts: sends, attempt: %{identity: identity}} = request
       ),
       do: %{request | possible_broadcasts: sends ++ [identity]}

  defp commit(
         %{
           budget: budget,
           request_dispatch_certainty: held,
           attempt: %{
             identity: %{instance_id: instance_id, transport: transport},
             budget_effect: effect,
             certainty: certainty,
             ending: ending
           }
         } = request,
         refusal
       ) do
    request = %{
      budget_outcome(request, refusal)
      | budget: spend(effect, budget, instance_id, transport),
        request_dispatch_certainty: strongest(held, certainty),
        terminal_reason: nil
    }

    {request, [{:commit, credential_answer(ending)}, :check_missing]}
  end

  defp spend(:release, budget, instance_id, transport),
    do: Budget.release_dispatch(budget, instance_id, transport)

  defp spend(:exclude, budget, _instance_id, _transport),
    do: Budget.exclude_refused_dispatch(budget)

  defp spend(:keep, budget, _instance_id, _transport), do: budget

  defp credential_answer(Ending.response(kind: :success)), do: :credential_answered
  defp credential_answer(_ending), do: :no_credential_answer

  defp budget_outcome(request, :answered), do: request

  defp budget_outcome(
         %{
           attempt: %{identity: %{provider_id: provider_id, transport: transport}},
           budget_refusals: refusals,
           budget_retry_at_ms: retry_at_ms
         } = request,
         {:refused, delay, elapsed_ms}
       ) do
    refusal = %{
      provider_id: provider_id,
      transport: transport,
      reason: :upstream_request_budget_exhausted,
      retry_after_ms: delay
    }

    retry_at = elapsed_ms + delay

    %{
      request
      | budget_refusals: refusals ++ [refusal],
        budget_retry_at_ms: min(retry_at_ms || retry_at, retry_at)
    }
  end

  defp budget_outcome(%{non_budget_attempts: count} = request, :other),
    do: %{request | non_budget_attempts: count + 1}

  defp strongest(left, right) do
    case certainty_rank(right) > certainty_rank(left) do
      true -> right
      false -> left
    end
  end

  defp certainty_rank(:not_dispatched), do: 0
  defp certainty_rank(:indeterminate), do: 1
  defp certainty_rank(:dispatched), do: 2

  defp verdict(request) do
    case indeterminate_send?(request) do
      true -> follow(request, :indeterminate_send)
      false -> determinate(request)
    end
  end

  # A send that may not run again ends indeterminate once its attempt may have reached the
  # upstream: a sync send that timed out, or any ambiguous failure of a send classified only by
  # its signed bytes.
  defp indeterminate_send?(
         %{budget: %{classified_by: :signed_bytes}, attempt: %{ending: ending}} = request
       ),
       do: ambiguous_send?(ending) or sync_timeout?(request)

  defp indeterminate_send?(request), do: sync_timeout?(request)

  defp ambiguous_send?(Ending.invalid_response()), do: true

  defp ambiguous_send?(
         Ending.response(kind: :application_error, error_category: {:some, :ambiguous})
       ),
       do: true

  defp ambiguous_send?(Ending.deadline(dispatch_certainty: certainty)),
    do: certainty != :not_dispatched

  defp ambiguous_send?(Ending.transport_failure(dispatch_certainty: certainty)),
    do: certainty != :not_dispatched

  defp ambiguous_send?(_ending), do: false

  defp sync_timeout?(%{
         transaction: :sync,
         attempt: %{ending: Ending.deadline(dispatch_certainty: certainty)}
       }),
       do: certainty != :not_dispatched

  defp sync_timeout?(%{
         transaction: :sync,
         attempt: %{
           ending: Ending.transport_failure(dispatch_certainty: certainty),
           timed_out: timed_out
         }
       }),
       do: timed_out and certainty != :not_dispatched

  defp sync_timeout?(_request), do: false

  defp determinate(
         %{
           budget: %{classified_by: :default},
           attempt: %{
             ending: Ending.response(kind: :application_error, error_code: {:some, -32_601})
           }
         } = request
       ),
       do: follow(request, :method_unavailable)

  defp determinate(%{attempt: %{disposition: :error}} = request),
    do: follow(request, :success_rejected)

  defp determinate(%{attempt: %{disposition: :ok, held: true}} = request),
    do: {request, [:check_caller]}

  defp determinate(%{attempt: %{disposition: :ok}} = request),
    do: follow(request, {:serve, :open})

  defp determinate(%{attempt: %{disposition: :retry, claim_peer: true}} = request),
    do: follow(request, :peer_policy_rejected)

  defp determinate(%{attempt: %{disposition: :retry}} = request),
    do: follow(request, :policy_retry)

  defp determinate(%{recovering: true} = request), do: {request, [:read_claim_mode]}

  defp determinate(%{attempt: %{claim_peer: true}} = request),
    do: follow(request, :peer_inconclusive)

  defp determinate(request), do: {request, [:order_rest, :read_claim_mode]}

  defp eligible_claim?(%{attempt: %{ending: ending, details: error, claim: inputs}}),
    do: Claim.assess(ending, error, inputs) == :eligible_claim

  defp translate(
         %{log_read: true, attempt: %{details: details} = attempt} = request,
         eligible
       ) do
    request = %{request | attempt: %{attempt | claim_eligible: eligible}}

    case details do
      %{category: category}
      when category not in [
             :local_capacity_rejection,
             :capability_violation,
             :invalid_params,
             :client_error
           ] ->
        advance(request, {:range, :not_range_limit})

      _ ->
        {request, [:translate_range]}
    end
  end

  defp translate(request, true), do: follow(request, :claim)
  defp translate(request, false), do: advance(request, {:range, :not_range_limit})

  defp follow(
         %{recovering: true, attempt: %{answer: {:success, :null}}} = request,
         {:serve, :open}
       ),
       do: {record_success(request), [:alternate_null]}

  defp follow(%{recovering: true} = request, {:serve, :open}),
    do: {record_success(request), [:alternate_replaced]}

  defp follow(%{attempt: %{answer: answer, recovery: evidence}} = request, {:serve, :open}),
    do: missing(request, Recovery.assess_answer(answer, evidence))

  defp follow(%{budget: %{dispatch_count: count, dispatch_limit: limit}} = request, :claim)
       when count >= limit,
       do: claim_denied(request, :dispatch_budget_denied)

  defp follow(request, :claim), do: {request, [{:read_clock, :claim}]}
  defp follow(request, verdict), do: {followed(request, verdict), [{:follow, verdict}]}

  defp missing(request, :ordinary), do: {record_success(request), [:serve_success]}

  defp missing(request, {:declined, reason}), do: {request, [{:decline_missing, reason}]}

  defp missing(%{budget: %{extra_send: :spent}} = request, {:recover, _, _}),
    do: {request, [{:decline_missing, :extra_send_spent}]}

  defp missing(
         %{budget: %{dispatch_count: count, dispatch_limit: limit}} = request,
         {:recover, _, _}
       )
       when count >= limit,
       do: {request, [{:decline_missing, :dispatch_budget_denied}]}

  defp missing(%{attempt: attempt} = request, {:recover, height, routes}),
    do: {%{request | attempt: %{attempt | missing: {height, routes}}}, [{:read_clock, :recovery}]}

  # What following a verdict records of the attempt it ends.
  defp followed(request, :success_rejected), do: record_success(request)
  defp followed(request, {:serve, :caller_abandoned}), do: record_success(request)
  defp followed(request, :policy_retry), do: rejected(request)
  defp followed(request, :peer_policy_rejected), do: rejected(request)
  defp followed(request, _verdict), do: record_failure(request, :default)

  defp claim_denied(request, reason),
    do: {record_failure(request, :default), [{:claim_denied, reason}]}

  defp alternate_failed(request, explained),
    do: {record_failure(request, :default), [{:alternate_failed, explained}]}

  defp recorded(%{attempt: %{exhaustion: exhaustion}} = request),
    do: record_failure(request, exhaustion)

  # The shell took the next candidate: a fallback counts the failure it moves past, and a
  # recovery its alternate.
  defp moved_on(
         %{awaiting: {:fallback, _kind}, attempt: %{exhaustion: exhaustion, error: error}} =
           request
       ),
       do:
         request
         |> record_failure(exhaustion)
         |> increment_retries()
         |> track_error_category(tracked(error))

  defp moved_on(%{awaiting: {:recover, _height, _routes}} = request),
    do: increment_retries(request)

  defp moved_on(request), do: request

  defp next(request, :ok), do: {request, [:pop]}
  defp next(request, :caller_abandoned), do: {request, closed(:caller_abandoned)}
  defp next(request, :deadline_exhausted), do: bounded(request, :deadline_exhausted)

  # The command a request waits on is the last one it returned; a command that ends the request
  # waits on nothing.
  defp awaited([command]), do: command
  defp awaited([_effect | commands]), do: awaited(commands)

  defp answers?({:read_clock, purpose}, {:clock, purpose, _now_us}), do: true

  defp answers?(awaiting, :fallback_none), do: :lists.member(:fallback_none, expects(awaiting))

  defp answers?(awaiting, observation), do: :lists.member(elem(observation, 0), expects(awaiting))

  # The observations that answer each command, by tag. The first observation
  # of a request, or of a fallback phase's selection, answers the start of that phase.
  defp expects(:start), do: [:method]
  defp expects(:select), do: [:selected]
  defp expects(:capture_route), do: [:route_captured]
  defp expects(:prepare_payload), do: [:payload]
  defp expects(:check_override), do: [:override]
  defp expects(:check_declared), do: [:declared]
  defp expects(:check_local), do: [:local]
  defp expects(:pop), do: [:popped, :popped_none]
  defp expects(:check_refusal), do: [:refused]
  defp expects(:check_rest_refusal), do: [:rest_refused]
  defp expects(:admit_candidate), do: [:admission_clock]
  defp expects(:validate_params), do: [:params]
  defp expects(:admit_breaker), do: [:breaker]
  defp expects(:check_identity), do: [:identity]
  defp expects(:reserve), do: [:reservation]
  defp expects({:activate, _deadline_us}), do: [:activated]
  defp expects(:send), do: [:attempted]
  defp expects({:report, _probe}), do: [:reported]
  defp expects(:check_missing), do: [:settled]
  defp expects(:check_caller), do: [:caller]
  defp expects(:read_claim_mode), do: [:claim_mode]
  defp expects(:translate_range), do: [:range]
  defp expects({:decline_missing, _reason}), do: [:missing_declined]
  defp expects({:fallback, _kind}), do: [:fallback_none, :next]
  defp expects({:recover, _height, _routes}), do: [:next, :original_held]
  defp expects(:find_peer), do: [:peer]
  defp expects(command), do: walks_on(command) ++ returns_original(command)

  # Commands after which the shell takes the next candidate.
  defp walks_on(:start_upstream), do: [:next]
  defp walks_on(:demote), do: [:next]
  defp walks_on(:pass_over), do: [:next]
  defp walks_on(:drop_candidate), do: [:next]
  defp walks_on(:walk_on), do: [:next]
  defp walks_on(:retry_passed_over), do: [:next]
  defp walks_on(:claim_peer), do: [:next]
  defp walks_on({:follow, :policy_retry}), do: [:next]
  defp walks_on({:fallback_ended, _recorded, :walk_on}), do: [:next]
  defp walks_on(_command), do: []

  # Commands after which the shell returns a held original answer.
  defp returns_original({:return_original, _reason}), do: [:original_held]
  defp returns_original({:alternate_failed, _explained}), do: [:original_held]
  defp returns_original(:alternate_null), do: [:original_held]
  defp returns_original(_command), do: []

  defp closed(:caller_abandoned), do: [{:close, :caller_abandoned}]
  defp closed(:deadline_exhausted), do: [{:bounded, :deadline_exhausted}]

  defp validation(%{bypass_observed_limits: true}), do: :admit_breaker
  defp validation(_request), do: :validate_params

  defp refused_dispatch(request, :next_candidate, _reason), do: {request, [:walk_on]}

  defp refused_dispatch(request, :profile_exhausted, reason),
    do: {%{request | terminal_reason: reason}, [:exhaust_dispatch]}

  defp refused_dispatch(request, {:bounded, reason}, _reason),
    do: bounded(%{request | terminal_reason: reason}, reason)

  defp bounded(%{recovering: true} = request, _reason),
    do: {request, [{:return_original, :alternate_failed}]}

  defp bounded(request, reason), do: {request, [{:bounded, reason}]}

  # Why a pinned provider the captured route cannot reach is refused.
  @spec pin_refusal(pin_scope()) :: pin_refusal()
  defp pin_refusal({:only_route, :outside}), do: :outside_route
  defp pin_refusal({:only_route, :member}), do: :not_found
  defp pin_refusal({:shared_route, :reserved}), do: :reserved
  defp pin_refusal({:shared_route, :open}), do: :not_found
  defp pin_refusal(:uncaptured), do: :not_found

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

  defp count(counts, category), do: Map.get(counts, category, 0)
end
