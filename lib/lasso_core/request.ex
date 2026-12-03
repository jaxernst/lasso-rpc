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
          bypass_param_limits: boolean()
        }

  @typedoc "What the request does once an attempt has ended."
  @type attempt_verdict ::
          :indeterminate_send
          | :method_unavailable
          | :success_rejected
          | {:serve, :open | :caller_abandoned}
          | :peer_policy_rejected
          | :policy_retry
          | :alternate_failed
          | :peer_inconclusive
          | :capability_fallback
          | :claim
          | :range_fallback
          | :range_terminal
          | :fallback
          | :terminal

  @typedoc "Whether a claim audit may spend a send on a peer."
  @type claim_admission :: :dispatch_budget_denied | :deadline_denied | :admitted

  @typedoc "How a request whose fallback found no next candidate ends."
  @type exhausted_fallback ::
          :dispatch_budget_exhausted | :walk_on | :walk_on_recorded | :providers_exhausted

  @typedoc "How the candidate walk treats its next candidate."
  @type candidate_turn :: :admit_unchecked | :demote | :admit

  @typedoc "What the walk does once its candidates run out."
  @type no_candidate :: :retry_param_rejected | :exhausted

  @typedoc "What the walk does after a reservation was refused."
  @type dispatch_rejection :: :next_candidate | :profile_exhausted | {:bounded, atom()}

  @typedoc "A step the shell performs once an attempt has ended, before the request's verdict."
  @type attempt_step ::
          :retire_dispatched_error
          | :qualify
          | :breaker_report
          | :probe_request
          | :attempt_projection
          | :evidence_options
          | :sibling_mark
          | :knowledge_record
          | :shadow_observation
          | :learning_observation
          | :attempt_commit
          | :census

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
      bypass_param_limits: false
    }
  end

  @doc "Starts a fallback profile phase: its attempts are counted afresh."
  @spec enter_fallback_phase(t()) :: t()
  def enter_fallback_phase(%{budget: budget} = request) do
    %{
      request
      | phase_attempt_count: 0,
        bypass_param_limits: false,
        budget: Budget.enter_fallback_phase(budget)
    }
  end

  @doc "Counts one more candidate passed over or retried."
  @spec increment_retries(t()) :: t()
  def increment_retries(%{retries: retries} = request), do: %{request | retries: retries + 1}

  @doc "Counts one more failure of `category` across the request's upstreams."
  @spec track_error_category(t(), atom()) :: t()
  def track_error_category(%{repeated_error_categories: counts} = request, category) do
    %{request | repeated_error_categories: Map.put(counts, category, count(counts, category) + 1)}
  end

  @doc "How many of the request's upstreams failed with `category`."
  @spec error_category_count(t(), atom()) :: non_neg_integer()
  def error_category_count(%{repeated_error_categories: counts}, category),
    do: count(counts, category)

  @doc """
  Records an attempt on a route, `:none` when the upstream has no stable instance, counting it
  in the current phase.
  """
  @spec record_attempt(t(), {:some, route()} | :none, attempt()) :: t()
  def record_attempt(%{attempted_channels: attempts} = request, route, attempt) do
    %{mark_attempted(request, route) | attempted_channels: attempts ++ [attempt]}
  end

  @doc "Counts an attempt on a route in the current phase without recording its outcome."
  @spec mark_attempted(t(), {:some, route()} | :none) :: t()
  def mark_attempted(
        %{attempted_instance_transports: attempted, phase_attempt_count: count} = request,
        {:some, route}
      ) do
    %{
      request
      | attempted_instance_transports: Map.put(attempted, route, true),
        phase_attempt_count: count + 1
    }
  end

  def mark_attempted(%{phase_attempt_count: count} = request, :none),
    do: %{request | phase_attempt_count: count + 1}

  @doc "Whether the request already attempted the route."
  @spec attempted?(t(), route()) :: boolean()
  def attempted?(%{attempted_instance_transports: attempted}, route),
    do: Map.has_key?(attempted, route)

  @doc "Records a send that may have broadcast a signed transaction without saying so."
  @spec record_possible_broadcast(t(), route_identity()) :: t()
  def record_possible_broadcast(%{possible_broadcasts: sends} = request, identity),
    do: %{request | possible_broadcasts: sends ++ [identity]}

  @doc """
  What the request does once an attempt has ended with `ending`.

  Asks for its facts as `LassoCore.Facts` describes, in this order and only as the decision
  reaches them:

    * `:sync_send?`, whether the method is `eth_sendRawTransactionSync`, and `:timed_out?`,
      whether a transport failure was a timeout;
    * `:head_decision`, the head policy's disposition of a success: `:ok`, `:error` or
      `:retry`, or `:continue` when the attempt did not succeed;
    * for an accepted success, `:answer_held?`, whether an answer waits on a head policy, a
      recovery or a claim peer, then `:caller_open?`, whether its caller is still waiting and
      the owner is not shutting down. The deadline bounds the wait for an upstream, so an
      answer that has arrived is not withdrawn for the time the writes after it took;
    * `:recovering?` and `:claim_peer?`;
    * for an ordinary failure, first `:ordered_rest`, the rest with the siblings of vendors
      that refused the request ordered, a live read taken before any other the failure asks
      for, then `:claim_mode`, `:claim_assessment` when the mode is `:on`,
      `:range_translation` (`{:capability_refusal, error}`, `{:ok, range_error}` or
      `:not_range_limit`, the errors held whole),
      `:upstream_limit?` for a range error and `:fallback_eligible?` otherwise.
  """
  @spec after_attempt(t(), Ending.t(), Facts.t()) :: attempt_verdict() | {:read, atom()}
  def after_attempt(%{budget: budget}, ending, facts) do
    case indeterminate_send?(budget, ending, facts) do
      true -> :indeterminate_send
      false -> after_determinate(budget, ending, facts)
      asked -> asked
    end
  end

  defp indeterminate_send?(%{classified_by: :signed_bytes}, ending, facts) do
    case ambiguous_send?(ending) do
      true -> true
      false -> sync_timeout?(ending, facts)
    end
  end

  defp indeterminate_send?(_budget, ending, facts), do: sync_timeout?(ending, facts)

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

  defp sync_timeout?(ending, facts) do
    case Facts.read(facts, :sync_send?) do
      {:ok, true} -> sync_timeout_ending?(ending, facts)
      {:ok, false} -> false
      asked -> asked
    end
  end

  defp sync_timeout_ending?(Ending.deadline(dispatch_certainty: certainty), _facts),
    do: certainty != :not_dispatched

  defp sync_timeout_ending?(Ending.transport_failure(dispatch_certainty: certainty), facts) do
    case Facts.read(facts, :timed_out?) do
      {:ok, timed_out?} -> timed_out? and certainty != :not_dispatched
      asked -> asked
    end
  end

  defp sync_timeout_ending?(_ending, _facts), do: false

  defp after_determinate(
         %{classified_by: :default},
         Ending.response(kind: :application_error, error_code: {:some, -32_601}),
         _facts
       ),
       do: :method_unavailable

  defp after_determinate(_budget, _ending, facts) do
    case Facts.read(facts, :head_decision) do
      {:ok, :error} -> :success_rejected
      {:ok, :ok} -> serve(facts)
      {:ok, :retry} -> retried_success(facts)
      {:ok, :continue} -> after_failure(facts)
      asked -> asked
    end
  end

  defp serve(facts) do
    case Facts.read(facts, :answer_held?) do
      {:ok, true} -> open_serve(facts)
      {:ok, false} -> {:serve, :open}
      asked -> asked
    end
  end

  defp open_serve(facts) do
    case Facts.read(facts, :caller_open?) do
      {:ok, true} -> {:serve, :open}
      {:ok, false} -> {:serve, :caller_abandoned}
      asked -> asked
    end
  end

  defp retried_success(facts) do
    case Facts.read(facts, :claim_peer?) do
      {:ok, true} -> :peer_policy_rejected
      {:ok, false} -> :policy_retry
      asked -> asked
    end
  end

  defp after_failure(facts) do
    case Facts.read(facts, :recovering?) do
      {:ok, true} -> :alternate_failed
      {:ok, false} -> peer_failure(facts)
      asked -> asked
    end
  end

  defp peer_failure(facts) do
    case Facts.read(facts, :claim_peer?) do
      {:ok, true} -> :peer_inconclusive
      {:ok, false} -> ordinary_failure(facts)
      asked -> asked
    end
  end

  defp ordinary_failure(facts) do
    with {:ok, _ordered_rest} <- Facts.read(facts, :ordered_rest),
         {:ok, eligible?} <- claim_eligible(facts) do
      translated_failure(facts, eligible?)
    end
  end

  defp claim_eligible(facts) do
    case Facts.read(facts, :claim_mode) do
      {:ok, :on} -> eligible_assessment(facts)
      {:ok, _mode} -> {:ok, false}
      asked -> asked
    end
  end

  defp eligible_assessment(facts) do
    case Facts.read(facts, :claim_assessment) do
      {:ok, assessment} -> {:ok, assessment == :eligible_claim}
      asked -> asked
    end
  end

  defp translated_failure(facts, eligible?) do
    case Facts.read(facts, :range_translation) do
      {:ok, {:capability_refusal, _error}} -> :capability_fallback
      {:ok, translation} -> translated(translation, eligible?, facts)
      asked -> asked
    end
  end

  defp translated(_translation, true, _facts), do: :claim
  defp translated({:ok, _range_error}, false, facts), do: range_failure(facts)
  defp translated(:not_range_limit, false, facts), do: fallback_failure(facts)

  defp range_failure(facts) do
    case Facts.read(facts, :upstream_limit?) do
      {:ok, true} -> :range_fallback
      {:ok, false} -> :range_terminal
      asked -> asked
    end
  end

  defp fallback_failure(facts) do
    case Facts.read(facts, :fallback_eligible?) do
      {:ok, true} -> :fallback
      {:ok, false} -> :terminal
      asked -> asked
    end
  end

  @doc """
  Whether a claim audit may spend a send on a peer: not at the dispatch limit, and not with
  less than 25 ms left. Asks for `:now_us`, the time since the request's start, only once the
  dispatch limit allows the send.
  """
  @spec claim_admission(t(), Facts.t()) :: claim_admission() | {:read, :now_us}
  def claim_admission(%{budget: %{dispatch_count: count, dispatch_limit: limit}}, _facts)
      when count >= limit,
      do: :dispatch_budget_denied

  def claim_admission(%{budget: budget}, facts) do
    case Facts.read(facts, :now_us) do
      {:ok, now} ->
        case Budget.remaining_ms(budget, now) < 25 do
          true -> :deadline_denied
          false -> :admitted
        end

      asked ->
        asked
    end
  end

  @doc """
  How a request whose fallback found no next candidate ends after `ending`. Asks for
  `:mixed_method_not_found?`, whether the request's failures mix a missing method with
  other errors, only when the earlier rules leave it to decide.
  """
  @spec exhausted_fallback(t(), Ending.t(), Facts.t()) ::
          exhausted_fallback() | {:read, :mixed_method_not_found?}
  def exhausted_fallback(
        %{
          budget: %{
            execution_safety: :replay_safe,
            dispatch_count: count,
            dispatch_limit: limit
          }
        },
        _ending,
        _facts
      )
      when count >= limit,
      do: :dispatch_budget_exhausted

  def exhausted_fallback(_request, Ending.predispatch_failure(), _facts), do: :walk_on

  def exhausted_fallback(_request, _ending, facts) do
    case Facts.read(facts, :mixed_method_not_found?) do
      {:ok, true} -> :walk_on_recorded
      {:ok, false} -> :providers_exhausted
      asked -> asked
    end
  end

  @doc """
  How the candidate walk treats its next candidate. A request already past its parameter
  limits admits it without checking them. Otherwise a candidate whose upstream learned to
  refuse the method moves behind the rest when no provider is pinned and some of the rest
  does not refuse it.

  Asks, in this order and only as the decision reaches them, for `:listed_rest?`, whether the
  rest is a plain list, `:pinned?`, whether the request names its provider, `:refused?`,
  whether the candidate's upstream refuses the method, and `:rest_refused?`, whether every
  one of the rest does.
  """
  @spec candidate_turn(t(), Facts.t()) :: candidate_turn() | {:read, atom()}
  def candidate_turn(%{bypass_param_limits: true}, _facts), do: :admit_unchecked

  def candidate_turn(_request, facts) do
    case Facts.read(facts, :listed_rest?) do
      {:ok, true} -> unpinned_turn(facts)
      {:ok, false} -> :admit
      asked -> asked
    end
  end

  defp unpinned_turn(facts) do
    case Facts.read(facts, :pinned?) do
      {:ok, false} -> refused_turn(facts)
      {:ok, true} -> :admit
      asked -> asked
    end
  end

  defp refused_turn(facts) do
    case Facts.read(facts, :refused?) do
      {:ok, true} -> demoted_turn(facts)
      {:ok, false} -> :admit
      asked -> asked
    end
  end

  defp demoted_turn(facts) do
    case Facts.read(facts, :rest_refused?) do
      {:ok, false} -> :demote
      {:ok, true} -> :admit
      asked -> asked
    end
  end

  @doc """
  What the walk does once its candidates run out: candidates passed over only for their
  parameter limits, `:some`, are tried past those limits when the phase has attempted nothing.
  """
  @spec no_candidate(t(), :some | :none) :: no_candidate()
  def no_candidate(%{phase_attempt_count: 0}, :some), do: :retry_param_rejected
  def no_candidate(_request, _param_rejected), do: :exhausted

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

  @typedoc """
  What the shell observed performing the machine's last command. Performing a command that
  captures the route or prepares a valid payload also reads whether the request is still open;
  finding no reachable pinned provider also reads where that provider stands.
  """
  @type observation ::
          {:method, :allowed | :disallowed}
          | :head_initialized
          | {:route_captured, openness()}
          | {:payload, :ok, openness()}
          | {:payload, :invalid}
          | {:override, :ok}
          | {:override, :missing, pin_scope()}

  @typedoc """
  What the shell does next. `:admit` hands the prepared request to local publication and then
  the walk.
  """
  @type command ::
          :initialize_head
          | :capture_route
          | :prepare_payload
          | :check_override
          | :admit
          | :refuse_method
          | :refuse_payload
          | {:refuse_pin, pin_refusal()}
          | {:close, :caller_abandoned}
          | {:bounded, :deadline_exhausted}

  @typedoc """
  Where a pinned provider the captured route cannot reach stands: in a route that names its
  providers, a member of it or outside it; in a shared route, reserved for the routes that name
  it or open; or with no route captured.
  """
  @type pin_scope ::
          {:only_route, :member | :outside} | {:shared_route, :reserved | :open} | :uncaptured

  @type pin_refusal :: :outside_route | :reserved | :not_found

  @doc """
  The request machine: the request after `observation` and the commands the shell performs
  next, in order. It covers preparation, from the method check through head setup, route
  capture, the encoded payload and a pinned provider, with the request's openness checked after
  capture and again after the payload.
  """
  @spec step(t(), observation()) :: {t(), [command()]}
  def step(request, {:method, :allowed}), do: {request, [:initialize_head]}
  def step(request, {:method, :disallowed}), do: {request, [:refuse_method]}
  def step(request, :head_initialized), do: {request, [:capture_route]}
  def step(request, {:route_captured, :ok}), do: {request, [:prepare_payload]}
  def step(request, {:route_captured, closed}), do: {request, closed(closed)}
  def step(request, {:payload, :ok, :ok}), do: {request, [:check_override]}
  def step(request, {:payload, :ok, closed}), do: {request, closed(closed)}
  def step(request, {:payload, :invalid}), do: {request, [:refuse_payload]}
  def step(request, {:override, :ok}), do: {request, [:admit]}

  def step(request, {:override, :missing, scope}),
    do: {request, [{:refuse_pin, pin_refusal(scope)}]}

  defp closed(:caller_abandoned), do: [{:close, :caller_abandoned}]
  defp closed(:deadline_exhausted), do: [{:bounded, :deadline_exhausted}]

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

  @typedoc "What the shell tells the request's walk it found or did."
  @type walk_event ::
          {:selected, :some | :none}
          | :next
          | :popped
          | {:popped_none, :some | :none}
          | {:params, :ok | :rejected}
          | {:breaker, :admitted | :unidentified | {:rejected, breaker_refusal()}}
          | {:identity, :ok | :rejected}
          | {:reserved, :ok | {:error, atom()}}
          | {:activated, :ok | {:stale, route()}}
          | {:attempt_ended, Ending.t()}
          | {:fallback_none, Ending.t()}
          | {:missing, :ordinary | {:declined, atom()} | {:recover, integer(), term()}}
          | {:end_bounded, atom()}
          | :original_held
          | :missing_declined

  @typedoc """
  What the shell does next on the request's walk. `:pass_over` and `:walk_on` both move to the
  rest of the candidates; the first keeps the current one among those passed over for their
  parameters, the second forgets every candidate passed over so far.
  """
  @type walk_command ::
          :start_upstream
          | :no_channels
          | {:selection_bounded, :some | :none}
          | :pop
          | {:close, :caller_abandoned}
          | :retry_passed_over
          | :exhaust
          | :demote
          | :validate_params
          | :pass_over
          | :walk_on
          | :admit_breaker
          | :check_identity
          | :reserve
          | :activate
          | :send
          | :exhaust_dispatch
          | {:bounded, atom()}
          | {:follow, attempt_verdict() | {:range_terminal, term()}}
          | :claim_peer
          | {:claim_denied, :dispatch_budget_denied | :deadline_denied}
          | {:fallback, :plain | {:range_limit, term()} | {:capability_refusal, term()}}
          | {:fallback_ended, :recorded | :unrecorded, :exhaust_dispatch | :walk_on | :terminal}
          | :alternate_null
          | :alternate_replaced
          | :assess_missing
          | :serve_success
          | {:recover, integer(), term()}
          | {:decline_missing, atom()}
          | :finish_missing
          | {:missing_closed, :caller_abandoned | :deadline_exhausted}
          | {:return_original, :alternate_failed | :alternate_unavailable}
          | {:alternate_failed, :explained | :unexplained}
          | :serve_original
          | :abandon_original

  @type breaker_refusal ::
          :circuit_open | :half_open_busy | :admission_timeout | :admission_unavailable

  @doc """
  One turn of the request's walk, from the selection's first candidate through each attempt's
  verdict, its fallback or claim, and a served or recovered answer: the request after `event`
  and what the shell does next.

  Facts: `:request_open` (`:ok`, `:caller_abandoned` or `:deadline_exhausted`), the candidate
  turn's facts, `:now_us` when a candidate, claim or recovery is admitted against the budget,
  `:recovering?` when the request may end while it holds a missing answer, `:caller_open?`
  before that answer is returned, `:null_result?` for an alternate's served answer, and the
  facts of `after_attempt/3`, `exhausted_fallback/3` and `Recovery.denial/2`.
  """
  @spec step(t(), walk_event(), Facts.t()) :: {t(), walk_command()} | {:read, atom()}
  def step(request, {:selected, picked}, facts) do
    case Facts.read(facts, :request_open) do
      {:ok, :ok} -> selected(request, picked)
      {:ok, :caller_abandoned} -> {request, {:close, :caller_abandoned}}
      {:ok, :deadline_exhausted} -> {request, {:selection_bounded, picked}}
      asked -> asked
    end
  end

  def step(request, :next, facts) do
    case Facts.read(facts, :request_open) do
      {:ok, :ok} -> {request, :pop}
      {:ok, :caller_abandoned} -> {request, {:close, :caller_abandoned}}
      {:ok, :deadline_exhausted} -> bounded(request, :deadline_exhausted, facts)
      asked -> asked
    end
  end

  def step(request, {:popped_none, passed_over}, facts) do
    case no_candidate(request, passed_over) do
      :retry_param_rejected -> {%{request | bypass_param_limits: true}, :retry_passed_over}
      :exhausted -> exhausted(request, facts)
    end
  end

  def step(request, :popped, facts) do
    case candidate_turn(request, facts) do
      :admit_unchecked -> admit(request, :admit_breaker, facts)
      :admit -> admit(request, :validate_params, facts)
      :demote -> {request, :demote}
      asked -> asked
    end
  end

  def step(request, {:params, :ok}, _facts), do: {request, :admit_breaker}

  def step(request, {:params, :rejected}, _facts),
    do: {skip_candidate(request, :none), :pass_over}

  def step(request, {:breaker, :admitted}, _facts), do: {request, :check_identity}

  def step(request, {:breaker, :unidentified}, _facts),
    do: {skip_candidate(request, :none), :walk_on}

  def step(request, {:breaker, {:rejected, reason}}, _facts),
    do: {skip_candidate(request, {:some, breaker_rejection(reason)}), :walk_on}

  def step(request, {:identity, :ok}, _facts), do: {request, :reserve}

  def step(request, {:identity, :rejected}, _facts),
    do: {skip_candidate(request, {:some, :chain_identity_rejected}), :walk_on}

  def step(request, {:reserved, :ok}, _facts), do: {request, :activate}

  def step(request, {:reserved, {:error, reason}}, facts) do
    case dispatch_rejection(reason) do
      :next_candidate -> {request, :walk_on}
      :profile_exhausted -> {%{request | terminal_reason: reason}, :exhaust_dispatch}
      {:bounded, reason} -> bounded(%{request | terminal_reason: reason}, reason, facts)
    end
  end

  def step(request, {:activated, :ok}, _facts), do: {request, :send}

  def step(%{budget: budget} = request, {:activated, {:stale, {instance_id, transport}}}, _facts) do
    budget = Budget.release_dispatch(budget, instance_id, transport)
    {skip_candidate(%{request | budget: budget}, {:some, :breaker_receipt_stale}), :walk_on}
  end

  def step(request, {:attempt_ended, ending}, facts) do
    case after_attempt(request, ending, facts) do
      {:read, _key} = asked -> asked
      verdict -> follow(request, verdict, facts)
    end
  end

  def step(request, {:fallback_none, ending}, facts) do
    case exhausted_fallback(request, ending, facts) do
      :dispatch_budget_exhausted ->
        {%{request | terminal_reason: :dispatch_budget_exhausted},
         {:fallback_ended, :recorded, :exhaust_dispatch}}

      :walk_on ->
        {request, {:fallback_ended, :unrecorded, :walk_on}}

      :walk_on_recorded ->
        {request, {:fallback_ended, :recorded, :walk_on}}

      :providers_exhausted ->
        {%{request | terminal_reason: :providers_exhausted},
         {:fallback_ended, :unrecorded, :terminal}}

      asked ->
        asked
    end
  end

  def step(request, {:missing, :ordinary}, _facts), do: {request, :serve_success}

  def step(request, {:missing, {:declined, reason}}, _facts),
    do: {request, {:decline_missing, reason}}

  def step(%{budget: budget} = request, {:missing, {:recover, height, routes}}, facts) do
    case Recovery.denial(budget, facts) do
      :admitted -> {%{request | budget: Recovery.reserve(budget)}, {:recover, height, routes}}
      :extra_send_spent -> {request, {:decline_missing, :extra_send_spent}}
      :dispatch_budget_denied -> {request, {:decline_missing, :dispatch_budget_denied}}
      :deadline_denied -> {request, {:decline_missing, :deadline_denied}}
      asked -> asked
    end
  end

  def step(request, {:end_bounded, reason}, facts), do: bounded(request, reason, facts)

  def step(request, :original_held, facts) do
    case Facts.read(facts, :caller_open?) do
      {:ok, true} -> {request, :serve_original}
      {:ok, false} -> {request, :abandon_original}
      asked -> asked
    end
  end

  def step(request, :missing_declined, facts) do
    case Facts.read(facts, :request_open) do
      {:ok, :ok} -> {request, :finish_missing}
      {:ok, :caller_abandoned} -> {request, {:missing_closed, :caller_abandoned}}
      {:ok, :deadline_exhausted} -> {request, {:missing_closed, :deadline_exhausted}}
      asked -> asked
    end
  end

  defp follow(request, {:serve, :open}, facts) do
    case Facts.read(facts, :recovering?) do
      {:ok, true} -> alternate_served(request, facts)
      {:ok, false} -> {request, :assess_missing}
      asked -> asked
    end
  end

  defp follow(request, :alternate_failed, facts) do
    case claim_eligible(facts) do
      {:ok, true} -> {request, {:alternate_failed, :explained}}
      {:ok, false} -> {request, {:alternate_failed, :unexplained}}
      asked -> asked
    end
  end

  defp follow(request, :claim, facts) do
    case claim_admission(request, facts) do
      :admitted -> {request, :claim_peer}
      :dispatch_budget_denied -> {request, {:claim_denied, :dispatch_budget_denied}}
      :deadline_denied -> {request, {:claim_denied, :deadline_denied}}
      asked -> asked
    end
  end

  defp follow(request, :range_terminal, %{range_translation: {:ok, range_error}}),
    do: {request, {:follow, {:range_terminal, range_error}}}

  defp follow(request, :range_fallback, %{range_translation: {:ok, range_error}}),
    do: {request, {:fallback, {:range_limit, range_error}}}

  defp follow(request, :capability_fallback, %{range_translation: {:capability_refusal, error}}),
    do: {request, {:fallback, {:capability_refusal, error}}}

  defp follow(request, :fallback, _facts), do: {request, {:fallback, :plain}}
  defp follow(request, verdict, _facts), do: {request, {:follow, verdict}}

  defp alternate_served(request, facts) do
    case Facts.read(facts, :null_result?) do
      {:ok, true} -> {request, :alternate_null}
      {:ok, false} -> {request, :alternate_replaced}
      asked -> asked
    end
  end

  defp selected(request, :some), do: {request, :start_upstream}
  defp selected(request, :none), do: {request, :no_channels}

  defp admit(%{budget: budget} = request, next, facts) do
    case Facts.read(facts, :now_us) do
      {:ok, now_us} -> admitted(request, Budget.admit_candidate(budget, now_us), next, facts)
      asked -> asked
    end
  end

  defp admitted(request, {:ok, budget}, next, _facts), do: {%{request | budget: budget}, next}
  defp admitted(request, {:error, reason}, _next, facts), do: bounded(request, reason, facts)

  # A request holding a missing answer returns it rather than ending on its own failure: the
  # alternate's deadline sits inside the request's, so the original is still on time.
  defp bounded(request, reason, facts) do
    case Facts.read(facts, :recovering?) do
      {:ok, true} -> {request, {:return_original, :alternate_failed}}
      {:ok, false} -> {request, {:bounded, reason}}
      asked -> asked
    end
  end

  defp exhausted(request, facts) do
    case Facts.read(facts, :recovering?) do
      {:ok, true} -> {request, {:return_original, :alternate_unavailable}}
      {:ok, false} -> {request, :exhaust}
      asked -> asked
    end
  end

  @doc """
  The steps the shell performs once an attempt has ended, in order: retire an error a send's
  routing policy kept, qualify the answer, report it to the breaker, request a probe, project
  the attempt, read the evidence options the knowledge writers share, then mark siblings,
  record knowledge, shadow and learning observations, commit the attempt to the request and
  take the census. The request's verdict on the attempt comes after the last.
  """
  @spec attempt_steps() :: [attempt_step()]
  def attempt_steps,
    do: [
      :retire_dispatched_error,
      :qualify,
      :breaker_report,
      :probe_request,
      :attempt_projection,
      :evidence_options,
      :sibling_mark,
      :knowledge_record,
      :shadow_observation,
      :learning_observation,
      :attempt_commit,
      :census
    ]

  @doc """
  Whether an attempt retires the error a send's routing policy kept from an earlier dispatch:
  it does when the request holds one and the attempt may have reached its upstream.
  """
  @spec retires_dispatched_error?(boolean(), Ending.t()) :: boolean()
  def retires_dispatched_error?(true, ending),
    do: not Ending.authoritative_not_dispatched?(ending)

  def retires_dispatched_error?(false, _ending), do: false

  @doc """
  How an attempt's answer counts as evidence, from the head policy's disposition of it: an
  answer the policy rejected or retried counts as policy-rejected.
  """
  @spec qualification(:ok | :error | :retry | :continue) :: :accepted | :policy_rejected
  def qualification(:error), do: :policy_rejected
  def qualification(:retry), do: :policy_rejected
  def qualification(_disposition), do: :accepted

  @doc """
  Whether an attempt asks for a probe of its upstream: a timed-out attempt whose projection
  counts as a breaker failure does, because a shared circuit ignores request timeouts. Asks
  for `:timed_out?` when a transport failure leaves it to decide.
  """
  @spec probe?(Ending.t(), atom(), Facts.t()) :: boolean() | {:read, :timed_out?}
  def probe?(Ending.deadline(), :failure, _facts), do: true

  def probe?(Ending.transport_failure(), :failure, facts) do
    case Facts.read(facts, :timed_out?) do
      {:ok, timed_out?} -> timed_out?
      asked -> asked
    end
  end

  def probe?(_ending, _breaker_effect, _facts), do: false

  defp count(counts, category), do: Map.get(counts, category, 0)
end
