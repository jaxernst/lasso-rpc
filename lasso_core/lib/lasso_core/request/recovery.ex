defmodule LassoCore.Request.Recovery do
  @moduledoc """
  A missing numeric answer can use one extra send, and so can a null for the `latest` block on
  a chain that asks for it. A missing-block error can reorder ordinary failover. All use fresh
  head evidence from the current phase.

  Head evidence arrives as a list of route observations and the head band, with the answering
  route; a route is `{instance_id, transport}`. Of an answer the rules see its kind
  (`:success`, `:block_not_available` or `:other`) and whether it passed the one byte-level
  check `answer_check/1` names.
  """

  require Record
  alias LassoCore.Budget

  @null_methods ~w(eth_getBlockByNumber eth_getBlockReceipts eth_getBlockTransactionCountByNumber)
  @fixed_state_methods ~w(eth_getBalance eth_getCode eth_getStorageAt eth_getTransactionCount
    eth_getProof eth_call)

  Record.defrecord(:observation, [:route, :fresh?, :height])
  Record.defrecord(:head, [:observations, :band])

  @type observation ::
          record(:observation,
            route: Budget.endpoint_key(),
            fresh?: boolean(),
            height: {:some, integer()} | :none
          )
  @type head :: record(:head, observations: [observation()], band: integer())

  @typedoc """
  The block a request names: a numeric height, `latest` with whether the chain retries a null
  for it, or nothing recovery uses.
  """
  @type selector :: {:some, integer()} | {:latest, boolean()} | :none

  @type steer_evidence :: :below_height | :reached_height | :unknown
  @type steer_decision :: {:proposed, boolean()} | {:no_fresh_evidence, :none}

  @doc """
  On a fixed-height state read, moves only candidates known to be below the block, keeping
  both groups in source order. A method that can answer without the block keeps its order.
  If no candidate is known to have reached the block, the original order stands.
  """
  @spec steer(binary(), [{steer_evidence(), non_neg_integer()}]) ::
          {[non_neg_integer()], steer_decision()}
  def steer(method, evidence) do
    if :lists.any(fn {head, _index} -> head == :reached_height end, evidence) do
      may_defer? = method in @fixed_state_methods
      ready = :lists.filter(fn {head, _index} -> not defer?(may_defer?, head) end, evidence)
      lagging = :lists.filter(fn {head, _index} -> defer?(may_defer?, head) end, evidence)
      [{_, first} | _] = ready
      {:lists.map(&elem(&1, 1), ready ++ lagging), {:proposed, first == 0}}
    else
      {[], {:no_fresh_evidence, :none}}
    end
  end

  defp defer?(true, :below_height), do: true
  defp defer?(_may_defer, _head), do: false

  @doc """
  The byte-level fact a successful answer to `method` must be checked for: a null result for
  the numeric block methods, an empty array for log reads.
  """
  @spec answer_check(binary()) :: :null_result | :empty_array | :none
  def answer_check(method) when method in @null_methods, do: :null_result
  def answer_check("eth_getLogs"), do: :empty_array
  def answer_check(_method), do: :none

  @doc """
  Whether an answer reports a missing block. A null result reports one for the numeric block
  methods and a block-not-available error for any method. Empty logs are missing only with
  fresh evidence of a propagation gap: the answering route is fresh below the range's upper
  block while another instance has reached it, or the answering route has no fresh head and no
  observation at that block while a fresh peer reached it within the head band of the peer's
  own head. An unobserved route's empty answer for a range that ended further back stands, so
  history reads keep one send.

  `height` is the request's numeric height as an option, and `head` the captured head evidence
  with the answering route, or `:none`.
  """
  @spec missing(
          atom(),
          binary(),
          {:some, integer()} | :none,
          boolean(),
          {:some, {head(), Budget.endpoint_key()}} | :none
        ) ::
          boolean()
  def missing(:block_not_available, _method, _height, _checked?, _head), do: true

  def missing(:success, "eth_getLogs", {:some, height}, true, {:some, {head, route}}),
    do: gap_routes(head, route, height) != []

  def missing(:success, method, _height, checked?, _head) when method in @null_methods,
    do: checked?

  def missing(_kind, _method, _height, _checked?, _head), do: false

  # The peer routes whose evidence shows an empty log answer's propagation gap, and so the
  # only routes its recovery may use.
  @spec gap_routes(head(), Budget.endpoint_key(), integer()) :: [Budget.endpoint_key()]
  defp gap_routes(head(observations: observations, band: band), {instance_id, _} = route, height) do
    peers = reached_peers(observations, instance_id, height)

    case :lists.search(&match?(observation(route: ^route), &1), observations) do
      {:value, observation(fresh?: true, height: {:some, observed})} when observed < height ->
        :lists.map(&elem(&1, 0), peers)

      {:value, observation(height: {:some, observed})} when observed >= height ->
        []

      _no_head_evidence ->
        :lists.flatmap(&in_band(&1, height, band), peers)
    end
  end

  @doc """
  Whether a client's answer starts a recovery, is declined for lack of evidence, or stands.
  Recovery needs a client request with no head policy and no recovery already running, a
  numeric height and a missing answer; it may use another instance whose fresh head reached
  the height, or for empty logs only the peers that showed the gap. A null block for `latest`
  may instead use another instance whose fresh head is within the band of the highest one, when
  the chain retries it. The answer and evidence are as `missing/5` reads them.
  """
  @spec assess(
          :client | :system,
          boolean(),
          boolean(),
          atom(),
          binary(),
          selector(),
          boolean(),
          {:some, {head(), Budget.endpoint_key()}} | :none
        ) ::
          :ordinary
          | {:declined, :no_fresh_evidence}
          | {:recover, integer(), [Budget.endpoint_key()]}
  def assess(:client, false, false, kind, method, {:some, height} = known, checked?, head) do
    case missing(kind, method, known, checked?, head) do
      true -> recovery(height, alternates(kind, method, head, height))
      false -> :ordinary
    end
  end

  def assess(:client, false, false, :success, method, {:latest, true}, true, head)
      when method in @null_methods,
      do: recover_latest(head)

  def assess(_origin, _head_policy?, _recovering?, _kind, _method, _selector, _checked?, _head),
    do: :ordinary

  @type evidence ::
          {binary(), :client | :system, boolean(), selector(),
           {:some, {head(), Budget.endpoint_key()}} | :none}

  @doc "Assesses a qualified success using its shape and captured head evidence."
  @spec assess_answer(term(), evidence() | :none) ::
          :ordinary
          | {:declined, :no_fresh_evidence}
          | {:recover, integer(), [Budget.endpoint_key()]}
  def assess_answer({:success, shape}, {method, origin, head_policy?, height, head}) do
    checked? = answer_check(method) == shape_check(shape)
    assess(origin, head_policy?, false, :success, method, height, checked?, head)
  end

  def assess_answer(_answer, _evidence), do: :ordinary

  defp shape_check(:null), do: :null_result
  defp shape_check(:empty_array), do: :empty_array
  defp shape_check(_shape), do: :other

  # A provider counts as current when its fresh head is within the band of the highest.
  defp recover_latest({:some, {head(observations: observations, band: band) = head, route}}) do
    case :lists.foldl(&highest_fresh/2, :none, observations) do
      {:some, highest} -> recovery(highest - band, fresh_peers(head, route, highest - band))
      :none -> {:declined, :no_fresh_evidence}
    end
  end

  defp recover_latest(:none), do: {:declined, :no_fresh_evidence}

  defp highest_fresh(observation(fresh?: true, height: {:some, height}), {:some, highest}),
    do: {:some, max(height, highest)}

  defp highest_fresh(observation(fresh?: true, height: {:some, height}), :none),
    do: {:some, height}

  defp highest_fresh(_observation, highest), do: highest

  defp recovery(_height, []), do: {:declined, :no_fresh_evidence}
  defp recovery(height, routes), do: {:recover, height, routes}

  defp alternates(_kind, _method, :none, _height), do: []

  defp alternates(:success, "eth_getLogs", {:some, {head, route}}, height),
    do: gap_routes(head, route, height)

  defp alternates(_kind, _method, {:some, {head, route}}, height),
    do: fresh_peers(head, route, height)

  defp fresh_peers(head(observations: observations), {instance_id, _transport}, height),
    do: :lists.map(&elem(&1, 0), reached_peers(observations, instance_id, height))

  # Each other instance's fresh route whose head reached the height, with that head.
  defp reached_peers(observations, instance_id, height),
    do: :lists.flatmap(&reached_peer(&1, instance_id, height), observations)

  defp reached_peer(
         observation(route: {instance, _} = peer, fresh?: true, height: {:some, observed}),
         instance_id,
         height
       )
       when instance != instance_id and observed >= height,
       do: [{peer, observed}]

  defp reached_peer(_observation, _instance_id, _height), do: []

  defp in_band({peer, observed}, height, band),
    do: if(observed - height <= band, do: [peer], else: [])
end
