defmodule Lasso.RPC.Selection.HeadSuitability do
  @moduledoc """
  Whether fresh, attributed head evidence shows a route can serve a request's
  block requirement.

  A selection phase captures its evidence once from the scope's head snapshot,
  which carries every scope transport's latest observation and is refreshed when
  observations are written: the observations, the round lags for a moving head,
  the band and the chain's cadence. `assess/2` is pure over that capture.

  A route is judged by its own fresh observation, or else by its instance's
  fresh observation from the other transport, so a WebSocket route whose feed
  went quiet or never ran takes the evidence its HTTP polls keep. Stale
  observations are never borrowed. For a fixed height, neither is one below the
  route's own last height, which most likely describes another backend, and for
  a fixed request height, a route whose own observation of any age reached the
  height borrows nothing and stays `:unknown`. The verdict is:

  - `:against` needs a fresh observation at the qualified reference height
    with a different block hash, or:
  - for a moving head, only the chain's head round (`Lasso.BlockSync.Round`)
    judges a route. A round with at least two of the scope's head-observing
    upstreams measures each one's lag behind the round's mark, and both of an
    upstream's routes take the lag its upstream last measured. A lag counts
    while it was measured no longer ago than the judged observation's
    freshness window: above the band it is `:against`, otherwise `:supports`.
    Routes no round measured, such as routes whose profile turns background
    observations off, are `:unknown`. Passive observations never change a
    moving-head verdict;
  - for a fixed height, `:supports` needs fresh evidence at or above it, and
    `:against` needs fresh evidence that stays short of it even when credited
    with the blocks the chain could have produced since it was observed, at
    twice the rate of its configured block time; without a block time, an exact
    request height uses the observed height while a recovery height remains
    unknown. A request height
    above a route's observation gets no credit while its upstream's round lag,
    as above, exceeds the band and the observation stays more than the band
    below the height that round says it should have reached: such a route is
    `:against`;
  - everything else is `:unknown`.

  Initial selection orders by verdict inside each availability tier. Missing-block failover
  can defer a known laggard across tiers within its lookahead window.
  """

  alias Lasso.BlockSync.{Observation, Registry}
  alias Lasso.Observations.{HeadCadence, HeadComparison, HeadSnapshot}
  alias Lasso.Providers.{Catalog, InstanceId}
  alias Lasso.RPC.{ExecutionEnvelope, RoutingPlan}

  # Methods whose omitted block parameter clients resolve to the moving head.
  # Required-selector omissions keep no requirement. Client sources:
  # docs/ROUTING.md#head-freshness
  @optional_head_methods ~w(
    eth_estimateGas eth_call eth_getBalance eth_getCode eth_getTransactionCount
    eth_getProof eth_getStorageValues eth_getStorageAt eth_createAccessList eth_simulateV1
    debug_traceCall trace_call trace_callMany
  )

  @enforce_keys [:requirement, :band, :cadence, :captured_at_ms, :evidence]
  defstruct @enforce_keys

  @typedoc """
  A request height comes from the request's own block facts; a recovery height
  comes from block continuity. They are never merged into one height.
  """
  @type requirement ::
          {:request_height, non_neg_integer()}
          | {:recovery_height, non_neg_integer()}
          | :at_head

  @type verdict :: :supports | :unknown | :against
  @type reason ::
          :at_or_above_height
          | :within_band
          | :below_height
          | :branch_conflict
          | :behind_mark
          | :within_credit
          | :unmeasured
          | :cadence_unknown
          | :observation_stale
          | :no_observation

  @type route :: LassoCore.Budget.endpoint_key()

  @typedoc "Ordering class within an availability tier: 0 precedes 1, and 2 is deferred."
  @type class :: 0 | 1 | 2

  @type evidence :: %{
          height: non_neg_integer(),
          observed_at_ms: integer(),
          block_hash: String.t() | nil,
          fresh?: boolean(),
          branch_conflict?: boolean(),
          round_lag: Registry.head_lag() | nil
        }

  @type t :: %__MODULE__{
          requirement: requirement(),
          band: non_neg_integer(),
          cadence: HeadCadence.t(),
          captured_at_ms: integer(),
          evidence: %{route() => evidence()}
        }

  @doc """
  The selection phase's requirement. A recovery height, when present, is the
  phase's only requirement. A range uses its upper bound, and an omitted upper
  bound means `latest`; a single selector uses its block. An omitted optional
  block parameter means `latest`; an omitted required one carries none. Hash
  selectors, `earliest`, `safe`, `finalized`, `pending` and unusable selectors
  carry none. A replay-safe read with no block parameter, such as a lookup by
  transaction hash, needs the moving head; writes and subscriptions carry none.
  """
  @spec requirement(String.t(), LassoCore.Analysis.block_facts(), non_neg_integer() | nil) ::
          requirement() | nil
  def requirement(_method, _facts, recovery_height) when is_integer(recovery_height),
    do: {:recovery_height, recovery_height}

  def requirement(_method, %{range: {_from, :omitted}}, nil), do: :at_head
  def requirement(_method, %{range: {_from, to}}, nil), do: selector_requirement(to)

  def requirement(method, %{block: :omitted}, nil) when method in @optional_head_methods,
    do: :at_head

  def requirement(_method, %{block: block}, nil), do: selector_requirement(block)

  def requirement(method, nil, nil) do
    if ExecutionEnvelope.classify(method) == :replay_safe, do: :at_head
  end

  defp selector_requirement({:number, height}), do: {:request_height, height}
  defp selector_requirement({:tag, :latest, nil}), do: :at_head
  defp selector_requirement(_selector), do: nil

  @doc """
  Captures one selection phase's evidence from the scope's head snapshot, or
  returns `nil` when the request has no requirement. Cadence is a precomputed
  scalar carried by the same snapshot; selection reads no cadence sample table.
  """
  @spec capture(
          RoutingPlan.t(),
          String.t(),
          LassoCore.Analysis.block_facts(),
          non_neg_integer() | nil,
          HeadSnapshot.t() | :unavailable,
          integer()
        ) :: t() | nil
  def capture(
        %RoutingPlan{} = plan,
        method,
        block_facts,
        recovery_height,
        head_snapshot,
        now_ms \\ System.system_time(:millisecond)
      ) do
    case requirement(method, block_facts, recovery_height) do
      nil -> nil
      requirement -> build(plan, requirement, head_snapshot, now_ms)
    end
  end

  defp build(plan, requirement, head_snapshot, now_ms) do
    reference_hash = qualified_reference_hash(head_snapshot, now_ms)
    band = HeadComparison.agreement_blocks(plan.head_scope.policy)

    lags =
      case requirement do
        {:recovery_height, _height} -> %{}
        _judged_by_lag -> Registry.get_head_lags(plan.head_scope)
      end

    evidence =
      Map.new(route_heads(plan, lags, now_ms), fn {route, head} ->
        {route, Map.put(head, :branch_conflict?, branch_conflict?(head, reference_hash))}
      end)

    %__MODULE__{
      requirement: requirement,
      band: band,
      cadence: HeadCadence.with_seed(nil, plan.head_scope.policy.block_time_ms, now_ms),
      captured_at_ms: now_ms,
      evidence: evidence
    }
  end

  @doc """
  Each route with a fresh head observation, with the round lag its moving-head reads are
  judged by, or nil while no fresh round lag covers it. Routes without one are left out.
  """
  @spec fresh_lags(RoutingPlan.t(), integer()) :: %{route() => non_neg_integer() | nil}
  def fresh_lags(%RoutingPlan{} = plan, now_ms) do
    for {route, %{fresh?: true, round_lag: round_lag}} <-
          route_heads(plan, Registry.get_head_lags(plan.head_scope), now_ms),
        into: %{},
        do: {route, round_lag && round_lag.lag}
  end

  # Freshness is the observation layer's verdict, which honours an
  # observation's own longer window such as a slow HTTP poll interval. A
  # route's round lag expires on the same window.
  defp route_heads(plan, lags, now_ms) do
    for provider <- plan.providers,
        transport <- provider.transports,
        {fresh?, observation} <- [read_head(plan.chain_id, provider, transport, now_ms)],
        into: %{} do
      {{provider.instance_id, transport},
       %{
         height: observation.height,
         observed_at_ms: observation.observed_at_ms,
         block_hash: normalize_hash(observation.metadata[:hash]),
         fresh?: fresh?,
         round_lag: round_lag(lags[provider.instance_id], observation, now_ms)
       }}
    end
  end

  defp round_lag(%{measured_at_ms: measured_at_ms} = lag, observation, now_ms)
       when now_ms - measured_at_ms <= observation.stale_after_ms,
       do: lag

  defp round_lag(_unmeasured, _observation, _now_ms), do: nil

  defp read_head(chain_id, provider, transport, now_ms) do
    case Observation.read_transport(
           chain_id,
           provider.instance_id,
           transport,
           now_ms,
           Map.fetch!(provider.head_freshness_ms, transport)
         ) do
      {:ok, observation} -> {true, observation}
      {:error, {:stale, observation}} -> {false, observation}
      {:error, :not_found} -> nil
    end
  end

  defp normalize_hash(hash) when is_binary(hash) and hash != "", do: String.downcase(hash)
  defp normalize_hash(_unknown), do: nil

  @doc "Returns the evidence for an above-bound refusal when no fresh peer corroborates it."
  @spec reference_refusal(
          HeadSnapshot.t(),
          HeadComparison.Policy.t(),
          non_neg_integer(),
          integer(),
          String.t()
        ) :: map() | nil
  def reference_refusal(
        %HeadSnapshot{valid_through_ms: valid_through_ms},
        _policy,
        _height,
        observed_at_ms,
        _instance
      )
      when observed_at_ms > valid_through_ms,
      do: nil

  def reference_refusal(snapshot, policy, height, observed_at_ms, instance) do
    band = HeadComparison.agreement_blocks(policy)
    cadence = HeadCadence.with_seed(nil, policy.block_time_ms, observed_at_ms)

    credit = fn reported_at_ms ->
      HeadCadence.credit_blocks(cadence, max(observed_at_ms - reported_at_ms, 0))
    end

    reference_credit = credit.(snapshot.reference_observed_at_ms)
    reference_limit = snapshot.reference_height + reference_credit

    if height > reference_limit + band do
      band = response_band(snapshot, policy, band, observed_at_ms)

      above? = fn reported_height, reported_at_ms ->
        height > reported_height + band + credit.(reported_at_ms)
      end

      if height > reference_limit + band and
           not corroborated?(snapshot.route_heads, observed_at_ms, instance, above?) do
        %{
          answered_height: height,
          reference_height: snapshot.reference_height,
          reference_observed_at_ms: snapshot.reference_observed_at_ms,
          band: band,
          reference_credit: reference_credit
        }
      end
    end
  end

  # Only the response band can widen. A fast window from a syncing upstream
  # needs two other owners whose windows agree before it changes that band.
  defp response_band(snapshot, policy, configured_band, now_ms) do
    candidates =
      for {{instance, _transport} = route, sample} <- Map.get(snapshot, :cadence_samples, %{}),
          %{voter: voter, fresh_through_ms: fresh_through_ms} <- [snapshot.route_heads[route]],
          now_ms <= fresh_through_ms and now_ms - sample.at_ms <= policy.reference_freshness_ms do
        {div(sample.elapsed_ms + sample.blocks - 1, sample.blocks), instance, voter}
      end

    owners =
      candidates
      |> Enum.sort(:desc)
      |> Enum.uniq_by(fn {_, instance, _} -> instance end)
      |> Enum.uniq_by(fn {_, _, voter} -> voter end)
      |> Enum.map(fn {rate, instance, _} -> {rate, endpoints(instance)} end)
      |> Enum.reject(fn {_, owner} -> Enum.empty?(owner) end)

    case agreeing_rate(owners) do
      nil ->
        configured_band

      rate ->
        max(configured_band, HeadComparison.agreement_blocks(%{policy | block_time_ms: rate}))
    end
  end

  defp agreeing_rate([{slowest, owner} | rest]) do
    peers =
      for {_rate, peer} <- Enum.take_while(rest, fn {rate, _} -> rate * 2 >= slowest end),
          MapSet.disjoint?(owner, peer),
          do: peer

    if Enum.any?(peers, fn peer -> Enum.any?(peers, &MapSet.disjoint?(peer, &1)) end),
      do: slowest,
      else: agreeing_rate(rest)
  end

  defp agreeing_rate([]), do: nil

  defp corroborated?(heads, observed_at_ms, instance, above?) do
    endpoints = endpoints(instance)

    reporters =
      for {{^instance, _transport}, head} <- heads, into: MapSet.new([instance]), do: head.voter

    not Enum.empty?(endpoints) and
      Enum.any?(heads, fn {{candidate, _transport}, head} ->
        head.observed_at_ms <= observed_at_ms and observed_at_ms <= head.fresh_through_ms and
          not above?.(head.height, head.observed_at_ms) and
          candidate != instance and not MapSet.member?(reporters, head.voter) and
          independent_endpoints?(endpoints, endpoints(candidate))
      end)
  end

  defp independent_endpoints?(answering, candidate),
    do: not Enum.empty?(candidate) and MapSet.disjoint?(answering, candidate)

  defp endpoints(instance) do
    case Catalog.get_instance(instance) do
      {:ok, config} ->
        for url <- [config.url, config.ws_url],
            endpoint = InstanceId.optional_normalize_url(url),
            into: MapSet.new(),
            do: endpoint

      {:error, :not_found} ->
        MapSet.new()
    end
  end

  # The qualified reference's height and hash; a fresh route at that height on
  # another hash is on a branch the scope's majority does not report.
  defp qualified_reference_hash(
         %HeadSnapshot{qualification: :qualified, reference_block_hash: hash} = snapshot,
         now_ms
       )
       when is_binary(hash) and now_ms <= snapshot.valid_through_ms,
       do: {snapshot.reference_height, hash}

  defp qualified_reference_hash(_snapshot, _now_ms), do: nil

  defp branch_conflict?(%{height: height, block_hash: hash}, {height, reference_hash})
       when is_binary(hash),
       do: hash != reference_hash

  defp branch_conflict?(_head, _reference), do: false

  @doc "The verdict and its reason for one route under the captured evidence."
  @spec assess(t(), route()) :: {verdict(), reason()}
  def assess(%__MODULE__{evidence: evidence} = capture, route) do
    case judged_observation(capture, route) do
      {_transport, %{branch_conflict?: true}} -> {:against, :branch_conflict}
      {_transport, observation} -> judge(capture, observation)
      nil when is_map_key(evidence, route) -> {:unknown, :observation_stale}
      nil -> {:unknown, :no_observation}
    end
  end

  @doc """
  The transport and fresh observation a route is judged by, or nil when it has
  none to use.
  """
  @spec judged_observation(t(), route()) :: {:http | :ws, evidence()} | nil
  def judged_observation(%__MODULE__{evidence: evidence} = capture, {instance, transport} = route) do
    case {Map.get(evidence, route), capture.requirement} do
      {%{fresh?: true} = own, _requirement} ->
        {transport, own}

      {%{height: observed}, {:request_height, height}} when observed >= height ->
        nil

      {own, requirement} ->
        borrow(
          Map.get(evidence, {instance, sibling(transport)}),
          own,
          requirement,
          sibling(transport)
        )
    end
  end

  # A moving head is judged by the upstream's shared round lag. A fixed height judges the
  # borrowed height itself, so a sibling below the route's own last height, most likely another
  # backend's head, is not borrowed for one.
  defp borrow(%{fresh?: true, height: height}, %{height: own}, requirement, _transport)
       when requirement != :at_head and height < own,
       do: nil

  defp borrow(%{fresh?: true} = observation, _own, _requirement, transport),
    do: {transport, observation}

  defp borrow(_stale_or_missing, _own, _requirement, _transport), do: nil

  defp sibling(:http), do: :ws
  defp sibling(:ws), do: :http

  defp judge(%__MODULE__{requirement: :at_head, band: band}, observation) do
    case observation.round_lag do
      nil -> {:unknown, :unmeasured}
      %{lag: lag} when lag > band -> {:against, :behind_mark}
      _within_band -> {:supports, :within_band}
    end
  end

  defp judge(capture, observation) do
    target = target_height(capture)
    age_ms = max(capture.captured_at_ms - observation.observed_at_ms, 0)

    cond do
      observation.height >= target ->
        {:supports, :at_or_above_height}

      is_nil(capture.cadence.credit_block_time_ms) ->
        without_cadence(capture.requirement)

      observation.height + HeadCadence.credit_blocks(capture.cadence, age_ms) < target ->
        {:against, :below_height}

      behind_mark?(observation, capture.band) ->
        {:against, :behind_mark}

      true ->
        {:unknown, :within_credit}
    end
  end

  # Credit counts blocks the chain made since an observation as blocks the route may have
  # gained. A route whose round measured it more than the band behind the mark, and whose
  # newest observation is still more than the band short of the height that round says it
  # should have reached, gains no credit. A newer head within the band of that height outdates
  # the lag; a round that put the upstream within the band or above the mark defers nothing.
  defp behind_mark?(%{height: height, round_lag: %{lag: lag, reach: reach}}, band),
    do: lag > band and reach - height > band

  defp behind_mark?(_unmeasured, _band), do: false

  defp without_cadence({:request_height, _height}), do: {:against, :below_height}
  defp without_cadence({:recovery_height, _height}), do: {:unknown, :cadence_unknown}

  @doc "The height a fixed requirement needs. A moving head has none: rounds judge it by lag."
  @spec target_height(t()) :: non_neg_integer() | nil
  def target_height(%__MODULE__{requirement: {_source, height}}), do: height
  def target_height(%__MODULE__{requirement: :at_head}), do: nil

  @doc """
  The route's ordering class with its verdict and reason. Only evidence against
  a route defers it. Supporting and unknown routes keep strategy order for every
  read until head observations cover routes often enough to compare them: an
  unobserved route is not known to lag. A recovery height keeps its two-class
  preference and defers nothing.
  """
  @spec classify(t() | nil, route()) :: {class(), verdict() | nil, reason() | nil}
  def classify(nil, _route), do: {0, nil, nil}

  def classify(%__MODULE__{} = capture, route) do
    {verdict, reason} = assess(capture, route)
    {verdict_class(capture.requirement, verdict), verdict, reason}
  end

  @spec class(t() | nil, route()) :: class()
  def class(capture, route), do: capture |> classify(route) |> elem(0)

  defp verdict_class(_requirement, :supports), do: 0
  defp verdict_class({:recovery_height, _height}, _verdict), do: 1
  defp verdict_class(_requirement, :against), do: 2
  defp verdict_class(_requirement, :unknown), do: 0

  @doc """
  Whether the route's current observation shows it reached the target, for
  explanation only. For an exact height this counts an observation of any age:
  a fixed block does not disappear from a provider that reported a height past
  it. It reads the latest observation retained for this upstream identity and
  transport, so a newer lower observation or a new credential ends it. It never
  orders routes, admits historical depth, qualifies learning, establishes
  canonicality, or grants a recovery or extra send.
  """
  @spec reached?(t(), route()) :: boolean()
  def reached?(%__MODULE__{requirement: {:request_height, height}} = capture, route) do
    match?({:ok, %{height: observed}} when observed >= height, Map.fetch(capture.evidence, route))
  end

  def reached?(%__MODULE__{} = capture, route), do: match?({:supports, _}, assess(capture, route))
end
