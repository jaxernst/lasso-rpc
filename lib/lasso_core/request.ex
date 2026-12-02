defmodule LassoCore.Request do
  @moduledoc """
  The decision state of one logical JSON-RPC item: its budget and what its attempts have
  established so far.

  Callers replace the state with the value each function returns. Every time is counted from
  the request's start, as `LassoCore.Budget` describes; `budget_retry_at_ms` counts whole
  milliseconds from a start the caller fixes once per request. A route is an upstream instance
  and its transport. The shell measures, renders and stores everything else about the request.
  """

  alias LassoCore.Budget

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

  defp count(counts, category), do: Map.get(counts, category, 0)
end
