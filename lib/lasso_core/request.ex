defmodule LassoCore.Request do
  @moduledoc """
  The decision state of one logical JSON-RPC item: its budget and what its attempts have
  established so far.

  Callers replace the state with the value each function returns. Every time is counted from
  the request's start, as `LassoCore.Budget` describes; `budget_retry_at_ms` counts whole
  milliseconds from a start the caller fixes once per request. A route is an upstream instance
  and its transport. The shell measures, renders and stores everything else about the request.
  """

  alias LassoCore.{Budget, Facts, Recovery}
  require LassoCore.Ending
  alias LassoCore.Ending

  @type route :: {String.t(), :http | :ws}

  @type route_identity :: %{
          profile: String.t(),
          provider_id: String.t(),
          instance_id: String.t() | nil,
          transport: :http | :ws,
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
          transport: :http | :ws,
          reason: :upstream_request_budget_exhausted,
          retry_after_ms: non_neg_integer()
        }

  @type t :: %{
          budget: Budget.t(),
          attempted_instance_transports: %{optional(route()) => true},
          phase_attempt_count: non_neg_integer(),
          retries: non_neg_integer(),
          repeated_error_categories: %{optional(atom()) => pos_integer()},
          attempted_channels: [attempt()],
          possible_broadcasts: [route_identity()],
          budget_refusals: [refusal()],
          budget_retry_at_ms: integer() | nil,
          non_budget_attempts: non_neg_integer(),
          refused_vendor_groups: [atom()],
          terminal_reason: atom() | nil,
          request_dispatch_certainty: :not_dispatched | :indeterminate | :dispatched,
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
          certainty: :not_dispatched | :indeterminate | :dispatched,
          timed_out: boolean(),
          fallback_eligible: boolean(),
          identity: route_identity(),
          route: {:some, route()} | :none,
          error: error_report(),
          rejection: error_report() | :none,
          exhaustion: :default | :log_range_limit,
          disposition: disposition(),
          held: boolean(),
          claim_peer: boolean(),
          claim_eligible: boolean(),
          budget_effect: :keep | :release | :exclude,
          refusal: budget_refusal()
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

  @typedoc """
  What the commit learns of a budget refusal: an answered attempt, a refusal with the delay
  it advised and the request's elapsed milliseconds when read, or another error.
  """
  @type budget_refusal :: :answered | {:refused, non_neg_integer(), integer()} | :other

  @typedoc "Whether the request names the provider it is sent to."
  @type pin :: :pinned | :unpinned

  @typedoc "What the walk does after a reservation was refused."
  @type dispatch_rejection :: :next_candidate | :profile_exhausted | {:bounded, atom()}

  @doc "A request that has attempted nothing yet."
  @spec new(Budget.t()) :: t()
  def new(budget) do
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
      pin: :unpinned,
      recovering: false,
      transaction: :none,
      log_read: false,
      attempt: :none,
      awaiting: :start
    }
  end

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
  @spec attempted?(t(), route()) :: boolean()
  def attempted?(%{attempted_instance_transports: attempted}, route),
    do: Map.has_key?(attempted, route)

  @doc "Records `reason` as why the request ended, unless an earlier reason stands."
  @spec end_with(t(), atom()) :: t()
  def end_with(%{terminal_reason: nil} = request, reason),
    do: %{request | terminal_reason: reason}

  def end_with(request, _reason), do: request

  @doc """
  Which caller guard an unchecked finish answers to: a claim audit still pending or checking a
  peer lends its own guard; otherwise the finish keeps the one it was given.
  """
  @spec finish_guard(:unchecked | :given, :pending | :peer | :none | atom()) :: :audit | :given
  def finish_guard(:unchecked, :pending), do: :audit
  def finish_guard(:unchecked, :peer), do: :audit
  def finish_guard(_guard, _audit), do: :given

  @doc """
  What becomes of the last attempt's error when the request moves on. A raw transaction
  broadcast through a captured route keeps it whole when a retry starts. Otherwise an error the
  claim audit (`:claim_holds`) or null recovery (`:recovery_holds`) holds as the original is
  summarized, and any other is discarded with its lease. An untyped error stays as it is.
  """
  @spec retirement(
          :captured | :uncaptured,
          :broadcast | :other,
          :typed | :untyped,
          atom(),
          Facts.t()
        ) :: :keep | :summarize | :discard | {:read, atom()}
  def retirement(_route, _safety, :untyped, _reason, _facts), do: :keep
  def retirement(:captured, :broadcast, :typed, :retry_started, _facts), do: :keep

  def retirement(_route, _safety, :typed, _reason, facts) do
    case Facts.read(facts, :claim_holds) do
      {:ok, true} -> :summarize
      {:ok, false} -> recovery_holds(facts)
      asked -> asked
    end
  end

  @doc """
  Whether a finish past the deadline rewrites its error as deadline advice: every error but a
  cancellation does.
  """
  @spec deadline_advice?(atom() | nil, atom() | nil) :: boolean()
  def deadline_advice?(:deadline_exhausted, :cancelled), do: false
  def deadline_advice?(:deadline_exhausted, _category), do: true
  def deadline_advice?(_terminal_reason, _category), do: false

  @doc """
  Whether an error the request is about to return still has its caller. Without a caller
  guard it renders as chosen. With one, a request that ended for its caller or an error that
  is a cancellation closes for the caller, and otherwise the request's openness decides.

  Facts: `:request_open` (`:ok`, `:caller_abandoned` or `:deadline_exhausted`).
  """
  @spec error_openness(:unchecked | :checked, atom() | nil, atom() | nil, Facts.t()) ::
          :render | {:close, :caller_abandoned | :deadline_exhausted} | {:read, atom()}
  def error_openness(:unchecked, _terminal_reason, _category, _facts), do: :render

  def error_openness(:checked, :caller_abandoned, _category, _facts),
    do: {:close, :caller_abandoned}

  def error_openness(:checked, _terminal_reason, :cancelled, _facts),
    do: {:close, :caller_abandoned}

  def error_openness(:checked, _terminal_reason, _category, facts) do
    case Facts.read(facts, :request_open) do
      {:ok, :ok} -> :render
      {:ok, :caller_abandoned} -> {:close, :caller_abandoned}
      {:ok, :deadline_exhausted} -> {:close, :deadline_exhausted}
      asked -> asked
    end
  end

  @doc "Passes over a candidate, recording why the walk moved on when it says."
  @spec skip_candidate(t(), {:some, atom()} | :none) :: t()
  def skip_candidate(request, {:some, reason}),
    do: %{increment_retries(request) | terminal_reason: reason}

  def skip_candidate(request, :none), do: increment_retries(request)

  @doc "Why the walk passes over a candidate whose circuit breaker refused it."
  @spec breaker_rejection(
          :circuit_open
          | :half_open_busy
          | :admission_timeout
          | :admission_unavailable
        ) :: atom()
  def breaker_rejection(:circuit_open), do: :circuit_open
  def breaker_rejection(:half_open_busy), do: :circuit_open
  def breaker_rejection(:admission_timeout), do: :breaker_admission_timeout
  def breaker_rejection(:admission_unavailable), do: :breaker_unavailable

  @doc "What the walk does after the budget refused to reserve a send for `reason`."
  @spec dispatch_rejection(atom()) :: dispatch_rejection()
  def dispatch_rejection(:duplicate_dispatch), do: :next_candidate
  def dispatch_rejection(:dispatch_budget_exhausted), do: :profile_exhausted
  def dispatch_rejection(reason), do: {:bounded, reason}

  @typedoc "Whether the request may go on, or who closed it."
  @type openness :: :ok | :caller_abandoned | :deadline_exhausted

  @typedoc "Who closed a request that may not go on."
  @type closed :: :caller_abandoned | :deadline_exhausted

  @typedoc """
  What a selection or a pop found: a candidate, none, or none because the routing
  configuration the cursor was built from changed.
  """
  @type found :: :some | :none | :stale

  @typedoc """
  What the shell observed performing the machine's last command. Observing a step that may
  have taken time also reads whether the request is still open. An attempt that timed out in
  its transport is indeterminate: a timeout never leaves a send unsent, and one past the
  dispatch cutoff ends on the deadline instead. A settled claim peer's answer is always held.
  """
  @type observation ::
          {:method, :allowed, String.t()}
          | {:method, :disallowed}
          | :head_initialized
          | {:route_captured, openness()}
          | {:payload, :ok, openness()}
          | {:payload, :invalid}
          | {:override, :ok, pin()}
          | {:override, :missing, pin_scope()}
          | {:declared, :serves | declared_refusal()}
          | {:local, :continue | :served, openness()}
          | {:local, :closed, closed()}
          | {:local, :error}
          | {:selected, found(), openness()}
          | {:next, openness()}
          | {:popped, :listed | :cursor}
          | {:popped_none, :some | :none, :done | :stale}
          | {:refused, boolean()}
          | {:rest_refused, boolean()}
          | {:admission_clock, integer()}
          | {:params, :ok | {:rejected, :declared | :observed}}
          | {:breaker, :admitted | :unidentified | {:rejected, breaker_refusal()}}
          | {:identity, :ok | :rejected}
          | {:reservation, route(), integer(), boolean()}
          | {:activated, :ok | {:stale, route()}}
          | {:attempted, Ending.t(), :indeterminate, boolean(), boolean(), boolean(),
             route_identity(), {:some, route()} | :none, error_report()}
          | {:attempted, Ending.t(), :not_dispatched | :dispatched, false, boolean(), boolean(),
             route_identity(), {:some, route()} | :none, error_report()}
          | {:qualified, :ok | :error | :continue}
          | {:qualified, :retry, error_report()}
          | {:projected, atom()}
          | {:siblings_marked, [atom()]}
          | {:commit_facts, boolean(), budget_refusal()}
          | {:pruned, boolean()}
          | {:rejection, {:some, atom()} | :none}
          | {:settled, true, boolean()}
          | {:settled, false, false}
          | {:caller, boolean()}
          | :rest_ordered
          | {:claim_mode, atom()}
          | {:claim_assessment, atom()}
          | {:range, {:capability_refusal, error_report()} | :range_limit | :not_range_limit}
          | {:upstream_limit, boolean()}
          | {:clock, :claim | :recovery, integer()}
          | {:peer, :some | :none}
          | {:null_result, boolean()}
          | {:missing, :ordinary | {:declined, atom()} | :recover}
          | {:missing_declined, openness()}
          | {:original_held, boolean()}
          | :fallback_none
          | {:mixed_not_found, boolean()}

  @typedoc """
  What the shell does next. `:check_declared` asks whether declarations rule out every
  provider the request may reach; `:check_local` whether a locally published block answers
  the request; `:select` ranks its candidates. `:pass_over`, `:drop_candidate` and `:walk_on`
  all move to the rest of the candidates: the first keeps the current one among those passed
  over for probe-observed limits, the second leaves it out of them, the third forgets every
  candidate passed over so far. `:abandon_receipt` gives back the current candidate's breaker
  admission. `{:activate, deadline_us}` carries the attempt's cutoff, counted from the
  request's start.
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
          | :qualify
          | {:qualify_projection, :accepted | :policy_rejected}
          | :report_breaker
          | :request_probe
          | :project_attempt
          | :gather_evidence
          | :mark_siblings
          | :record_knowledge
          | :observe_shadow
          | :observe_learning
          | :read_commit_facts
          | :check_pruned
          | :read_rejection
          | :commit_attempt
          | :observe_credential_success
          | :census
          | :check_missing
          | :check_caller
          | :order_rest
          | :read_claim_mode
          | :assess_claim
          | :translate_range
          | :check_upstream_limit
          | {:read_clock, :claim | :recovery}
          | :check_null
          | {:follow, verdict()}
          | :find_peer
          | :claim_peer
          | {:claim_denied,
             :dispatch_budget_denied | :deadline_denied | :no_peer | :extra_send_spent}
          | {:fallback, :plain | :range_limit | :capability_refusal}
          | :check_mixed_not_found
          | {:fallback_ended, :recorded, :exhaust_dispatch | :walk_on}
          | {:fallback_ended, :unrecorded, :walk_on | :terminal}
          | {:alternate_failed, :explained | :unexplained}
          | :alternate_null
          | :alternate_replaced
          | :assess_missing
          | :serve_success
          | :recover
          | {:decline_missing, atom()}
          | :finish_missing
          | {:missing_closed, closed()}
          | :serve_original
          | :abandon_original
          | :exhaust_dispatch
          | {:close, :caller_abandoned}
          | {:bounded, atom()}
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
        {request, commands} = advance(answered(request, awaiting, observation), observation)
        command = awaited(commands)
        {%{issued(request, command) | awaiting: command}, commands}

      false ->
        :erlang.error({:unanswered, awaiting, observation})
    end
  end

  defp advance(request, {:method, :allowed, method}),
    do:
      {%{request | transaction: transaction(method), log_read: log_read(method)},
       [:initialize_head]}

  defp advance(request, {:method, :disallowed}), do: {request, [:refuse_method]}
  defp advance(request, :head_initialized), do: {request, [:capture_route]}
  defp advance(request, {:route_captured, :ok}), do: {request, [:prepare_payload]}
  defp advance(request, {:route_captured, closed}), do: {request, closed(closed)}
  defp advance(request, {:payload, :ok, :ok}), do: {request, [:check_override]}
  defp advance(request, {:payload, :ok, closed}), do: {request, closed(closed)}
  defp advance(request, {:payload, :invalid}), do: {request, [:refuse_payload]}
  defp advance(request, {:override, :ok, pin}), do: {%{request | pin: pin}, [:check_declared]}
  defp advance(request, {:declared, :serves}), do: {request, [:check_local]}

  defp advance(request, {:declared, refusal}),
    do: {%{request | terminal_reason: :no_candidates}, [{:refuse_declared, refusal}]}

  defp advance(request, {:override, :missing, scope}),
    do: {request, [{:refuse_pin, pin_refusal(scope)}]}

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

  defp advance(request, {:next, :ok}), do: {request, [:pop]}
  defp advance(request, {:next, :caller_abandoned}), do: {request, closed(:caller_abandoned)}
  defp advance(request, {:next, :deadline_exhausted}), do: bounded(request, :deadline_exhausted)

  defp advance(%{pin: :unpinned} = request, {:popped, :listed}), do: {request, [:check_refusal]}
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
         {:reservation, {instance_id, transport}, now_us, fallback_available?}
       ) do
    case Budget.reserve_dispatch(budget, instance_id, transport, now_us, fallback_available?) do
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

  defp advance(
         request,
         {:attempted, ending, certainty, timed_out, fallback_eligible, held_error, identity,
          route, error}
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
      refusal: :answered
    }

    {%{request | attempt: attempt}, retirement(held_error, ending)}
  end

  defp advance(%{attempt: attempt} = request, {:qualified, disposition}) do
    {%{request | attempt: %{attempt | disposition: disposition}},
     [{:qualify_projection, qualification(disposition)}]}
  end

  defp advance(%{attempt: attempt} = request, {:qualified, :retry, rejection}) do
    {%{request | attempt: %{attempt | disposition: :retry, rejection: rejection}},
     [{:qualify_projection, :policy_rejected}]}
  end

  defp advance(
         %{attempt: %{ending: ending, timed_out: timed_out}} = request,
         {:projected, effect}
       ),
       do: {request, [:report_breaker | probe(ending, effect, timed_out)]}

  defp advance(request, {:siblings_marked, groups}),
    do:
      {%{request | refused_vendor_groups: groups},
       [:record_knowledge, :observe_shadow, :observe_learning, :read_commit_facts]}

  defp advance(%{attempt: attempt} = request, {:commit_facts, historical, refusal}) do
    case budget_effect(request, historical) do
      :pruned ->
        {%{request | attempt: %{attempt | refusal: refusal}}, [:check_pruned]}

      effect ->
        broadcast(%{request | attempt: %{attempt | budget_effect: effect}}, refusal)
    end
  end

  defp advance(%{attempt: %{refusal: refusal} = attempt} = request, {:pruned, true}),
    do: broadcast(%{request | attempt: %{attempt | budget_effect: :exclude}}, refusal)

  defp advance(%{attempt: %{refusal: refusal}} = request, {:pruned, false}),
    do: broadcast(request, refusal)

  defp advance(%{attempt: %{ending: ending, refusal: refusal}} = request, {:rejection, rejection}) do
    case Ending.possible_broadcast?(ending, %{rejection: rejection}) do
      true -> commit(possible_broadcast(request), refusal)
      false -> commit(request, refusal)
    end
  end

  defp advance(%{attempt: attempt} = request, {:settled, held, claim_peer}),
    do: verdict(%{request | attempt: %{attempt | held: held, claim_peer: claim_peer}})

  defp advance(request, {:caller, true}), do: follow(request, {:serve, :open})
  defp advance(request, {:caller, false}), do: follow(request, {:serve, :caller_abandoned})
  defp advance(request, :rest_ordered), do: {request, [:read_claim_mode]}

  defp advance(%{recovering: true} = request, {:claim_mode, :on}), do: {request, [:assess_claim]}

  defp advance(%{recovering: true} = request, {:claim_mode, _mode}),
    do: {request, [{:alternate_failed, :unexplained}]}

  defp advance(%{recovering: true} = request, {:claim_assessment, :eligible_claim}),
    do: {request, [{:alternate_failed, :explained}]}

  defp advance(%{recovering: true} = request, {:claim_assessment, _assessment}),
    do: {request, [{:alternate_failed, :unexplained}]}

  defp advance(request, {:claim_mode, :on}), do: {request, [:assess_claim]}
  defp advance(request, {:claim_mode, _mode}), do: translate(request, false)

  defp advance(request, {:claim_assessment, assessment}),
    do: translate(request, assessment == :eligible_claim)

  defp advance(%{attempt: attempt} = request, {:range, {:capability_refusal, refusal}}),
    do: {%{request | attempt: %{attempt | error: refusal}}, [{:fallback, :capability_refusal}]}

  defp advance(%{attempt: %{claim_eligible: true}} = request, {:range, _translation}),
    do: follow(request, :claim)

  defp advance(request, {:range, :range_limit}), do: {request, [:check_upstream_limit]}

  defp advance(%{attempt: %{fallback_eligible: true}} = request, {:range, :not_range_limit}),
    do: {request, [{:fallback, :plain}]}

  defp advance(request, {:range, :not_range_limit}), do: follow(request, :terminal)

  defp advance(%{attempt: attempt} = request, {:upstream_limit, true}),
    do:
      {%{request | attempt: %{attempt | exhaustion: :log_range_limit}},
       [{:fallback, :range_limit}]}

  defp advance(request, {:upstream_limit, false}), do: follow(request, :range_terminal)

  defp advance(%{budget: budget} = request, {:clock, :claim, now_us}) do
    case Budget.remaining_ms(budget, now_us) < 25 do
      true -> {request, [{:claim_denied, :deadline_denied}]}
      false -> {request, [:find_peer]}
    end
  end

  defp advance(request, {:peer, :none}), do: {request, [{:claim_denied, :no_peer}]}

  defp advance(%{budget: %{extra_send: :spent}} = request, {:peer, :some}),
    do: {request, [{:claim_denied, :extra_send_spent}]}

  defp advance(request, {:peer, :some}), do: {request, [:claim_peer]}

  defp advance(request, {:null_result, true}), do: {request, [:alternate_null]}
  defp advance(request, {:null_result, false}), do: {request, [:alternate_replaced]}
  defp advance(request, {:missing, :ordinary}), do: {request, [:serve_success]}

  defp advance(request, {:missing, {:declined, reason}}),
    do: {request, [{:decline_missing, reason}]}

  defp advance(%{budget: %{extra_send: :spent}} = request, {:missing, :recover}),
    do: {request, [{:decline_missing, :extra_send_spent}]}

  defp advance(
         %{budget: %{dispatch_count: count, dispatch_limit: limit}} = request,
         {:missing, :recover}
       )
       when count >= limit,
       do: {request, [{:decline_missing, :dispatch_budget_denied}]}

  defp advance(request, {:missing, :recover}), do: {request, [{:read_clock, :recovery}]}

  defp advance(%{budget: budget} = request, {:clock, :recovery, now_us}) do
    case Recovery.deadline_denied?(budget, now_us) do
      true -> {request, [{:decline_missing, :deadline_denied}]}
      false -> {%{request | budget: Recovery.reserve(budget), recovering: true}, [:recover]}
    end
  end

  defp advance(request, {:missing_declined, :ok}), do: {request, [:finish_missing]}
  defp advance(request, {:missing_declined, closed}), do: {request, [{:missing_closed, closed}]}
  defp advance(request, {:original_held, true}), do: {request, [:serve_original]}
  defp advance(request, {:original_held, false}), do: {request, [:abandon_original]}

  defp advance(
         %{
           budget: %{execution_safety: :replay_safe, dispatch_count: count, dispatch_limit: limit}
         } =
           request,
         :fallback_none
       )
       when count >= limit,
       do:
         {%{request | terminal_reason: :dispatch_budget_exhausted},
          [{:fallback_ended, :recorded, :exhaust_dispatch}]}

  defp advance(%{attempt: %{ending: Ending.predispatch_failure()}} = request, :fallback_none),
    do: {request, [{:fallback_ended, :unrecorded, :walk_on}]}

  defp advance(request, :fallback_none), do: {request, [:check_mixed_not_found]}

  defp advance(request, {:mixed_not_found, true}),
    do: {request, [{:fallback_ended, :recorded, :walk_on}]}

  defp advance(request, {:mixed_not_found, false}),
    do:
      {%{request | terminal_reason: :providers_exhausted},
       [{:fallback_ended, :unrecorded, :terminal}]}

  defp transaction("eth_sendRawTransaction"), do: :raw
  defp transaction("eth_sendRawTransactionSync"), do: :sync
  defp transaction(_method), do: :none

  # An error a send's routing policy kept from an earlier dispatch is retired once a later
  # attempt may have reached its upstream.
  defp retirement(true, ending) do
    case Ending.authoritative_not_dispatched?(ending) do
      true -> [:qualify]
      false -> [:retire_dispatched_error, :qualify]
    end
  end

  defp retirement(false, _ending), do: [:qualify]

  defp log_read("eth_getLogs"), do: true
  defp log_read(_method), do: false

  defp qualification(:error), do: :policy_rejected
  defp qualification(_disposition), do: :accepted

  # What an answer adds to the request's record of its attempts once the shell took the next
  # candidate: a fallback counts the failure it moves past, and a recovery its alternate.
  defp answered(
         %{attempt: %{exhaustion: exhaustion, error: error}} = request,
         {:fallback, _kind},
         {:next, _openness}
       ),
       do:
         request
         |> record_failure(exhaustion)
         |> increment_retries()
         |> track_error_category(tracked(error))

  defp answered(request, :recover, {:next, _openness}), do: increment_retries(request)
  defp answered(request, _awaiting, _observation), do: request

  # What a command records of the attempt it acts on before the shell performs it.
  defp issued(request, {:follow, :success_rejected}), do: record_success(request)
  defp issued(request, {:follow, {:serve, :caller_abandoned}}), do: record_success(request)
  defp issued(request, {:follow, :policy_retry}), do: rejected(request)
  defp issued(request, {:follow, :peer_policy_rejected}), do: rejected(request)
  defp issued(request, {:follow, _verdict}), do: record_failure(request, :default)
  defp issued(request, {:claim_denied, _reason}), do: record_failure(request, :default)

  defp issued(%{budget: budget} = request, :claim_peer) do
    {:ok, budget} = Budget.spend_extra_send(budget)
    increment_retries(%{record_failure(request, :default) | budget: budget})
  end

  defp issued(
         %{attempt: %{exhaustion: exhaustion}} = request,
         {:fallback_ended, :recorded, _next}
       ),
       do: record_failure(request, exhaustion)

  defp issued(request, {:fallback_ended, :unrecorded, :terminal}),
    do: record_failure(request, :default)

  defp issued(request, {:alternate_failed, _explained}), do: record_failure(request, :default)
  defp issued(request, :alternate_null), do: record_success(request)
  defp issued(request, :alternate_replaced), do: record_success(request)
  defp issued(request, :serve_success), do: record_success(request)
  defp issued(request, :finish_missing), do: record_success(request)
  defp issued(request, :recover), do: record_success(request)
  defp issued(request, _command), do: request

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

  @evidence [:project_attempt, :gather_evidence, :mark_siblings]

  # A shared circuit ignores request timeouts, because one says only that a provider was slower
  # than this attempt's share of one request's budget. A timed-out attempt whose projection
  # counts as a breaker failure asks for a probe instead.
  defp probe(Ending.deadline(), :failure, _timed_out), do: [:request_probe | @evidence]
  defp probe(Ending.transport_failure(), :failure, true), do: [:request_probe | @evidence]
  defp probe(_ending, _effect, _timed_out), do: @evidence

  # What the attempt does to the dispatch budget: a send proven never dispatched returns its
  # reservation; a refusal that executed nothing is not counted against the limit. A replay-safe
  # historical read answered with pruned state is asked about last.
  defp budget_effect(%{attempt: %{ending: ending}} = request, historical) do
    cond do
      Ending.authoritative_not_dispatched?(ending) -> :release
      refused_method?(request) -> :exclude
      quota_refusal?(request) -> :exclude
      true -> pruned(request, historical)
    end
  end

  defp pruned(%{budget: %{execution_safety: safety}}, historical) do
    case Ending.pruned_state_refusal?(%{execution_safety: safety, historical_read?: historical}) do
      {:read, :pruned_state?} -> :pruned
      false -> :keep
    end
  end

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
  defp broadcast(%{transaction: :raw, attempt: %{ending: ending} = attempt} = request, refusal) do
    case Ending.possible_broadcast?(ending, %{}) do
      false ->
        commit(request, refusal)

      {:read, :rejection} ->
        {%{request | attempt: %{attempt | refusal: refusal}}, [:read_rejection]}
    end
  end

  defp broadcast(request, refusal), do: commit(request, refusal)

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

    {request, [:commit_attempt | credential(ending, [:census, :check_missing])]}
  end

  defp spend(:release, budget, instance_id, transport),
    do: Budget.release_dispatch(budget, instance_id, transport)

  defp spend(:exclude, budget, _instance_id, _transport),
    do: Budget.exclude_refused_dispatch(budget)

  defp spend(:keep, budget, _instance_id, _transport), do: budget

  defp credential(Ending.response(kind: :success), commands),
    do: [:observe_credential_success | commands]

  defp credential(_ending, commands), do: commands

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

  defp determinate(request), do: {request, [:order_rest]}

  defp translate(%{attempt: attempt} = request, eligible),
    do: {%{request | attempt: %{attempt | claim_eligible: eligible}}, [:translate_range]}

  defp follow(%{recovering: true} = request, {:serve, :open}), do: {request, [:check_null]}
  defp follow(request, {:serve, :open}), do: {request, [:assess_missing]}

  defp follow(%{budget: %{dispatch_count: count, dispatch_limit: limit}} = request, :claim)
       when count >= limit,
       do: {request, [{:claim_denied, :dispatch_budget_denied}]}

  defp follow(request, :claim), do: {request, [{:read_clock, :claim}]}
  defp follow(request, verdict), do: {request, [{:follow, verdict}]}

  # The command a request waits on is the last one it returned; a command that ends the request
  # waits on nothing.
  defp awaited([command]), do: command
  defp awaited([_effect | commands]), do: awaited(commands)

  @doc "Whether the request has ended: the command it last returned waits on no observation."
  @spec ended?(t()) :: boolean()
  def ended?(%{awaiting: awaiting}), do: none?(expects(awaiting))

  defp none?([]), do: true
  defp none?(_tags), do: false

  defp answers?({:read_clock, purpose}, {:clock, purpose, _now_us}), do: true
  defp answers?({:read_clock, _purpose}, _observation), do: false
  defp answers?(awaiting, observation), do: member?(tag(observation), expects(awaiting))

  defp tag(:head_initialized), do: :head_initialized
  defp tag(:rest_ordered), do: :rest_ordered
  defp tag(:fallback_none), do: :fallback_none
  defp tag(observation), do: elem(observation, 0)

  defp member?(_tag, []), do: false
  defp member?(tag, [tag | _tags]), do: true
  defp member?(tag, [_other | tags]), do: member?(tag, tags)

  # The observations that answer each command, by tag. The first observation of a request, or
  # of a fallback phase's selection, answers the start of that phase.
  defp expects(:start), do: [:method]
  defp expects(:select), do: [:selected]
  defp expects(:initialize_head), do: [:head_initialized]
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
  defp expects(:qualify), do: [:qualified]
  defp expects({:qualify_projection, _qualification}), do: [:projected]
  defp expects(:mark_siblings), do: [:siblings_marked]
  defp expects(:read_commit_facts), do: [:commit_facts]
  defp expects(:check_pruned), do: [:pruned]
  defp expects(:read_rejection), do: [:rejection]
  defp expects(:check_missing), do: [:settled]
  defp expects(:check_caller), do: [:caller]
  defp expects(:order_rest), do: [:rest_ordered]
  defp expects(:read_claim_mode), do: [:claim_mode]
  defp expects(:assess_claim), do: [:claim_assessment]
  defp expects(:translate_range), do: [:range]
  defp expects(:check_upstream_limit), do: [:upstream_limit]
  defp expects({:read_clock, _purpose}), do: [:clock]
  defp expects(:check_null), do: [:null_result]
  defp expects(:check_mixed_not_found), do: [:mixed_not_found]
  defp expects(:assess_missing), do: [:missing]
  defp expects({:decline_missing, _reason}), do: [:missing_declined]
  defp expects({:fallback, _kind}), do: [:fallback_none, :next]
  defp expects(:recover), do: [:next, :original_held]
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

  @doc "Why a pinned provider the captured route cannot reach is refused."
  @spec pin_refusal(pin_scope()) :: pin_refusal()
  def pin_refusal({:only_route, :outside}), do: :outside_route
  def pin_refusal({:only_route, :member}), do: :not_found
  def pin_refusal({:shared_route, :reserved}), do: :reserved
  def pin_refusal({:shared_route, :open}), do: :not_found
  def pin_refusal(:uncaptured), do: :not_found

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

  defp recovery_holds(facts) do
    case Facts.read(facts, :recovery_holds) do
      {:ok, true} -> :summarize
      {:ok, false} -> :discard
      asked -> asked
    end
  end

  defp count(counts, category), do: Map.get(counts, category, 0)
end
