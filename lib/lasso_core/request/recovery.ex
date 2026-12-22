defmodule LassoCore.Request.Recovery do
  @moduledoc """
  A missing numeric answer can use one extra send. A missing-block error can reorder
  ordinary failover. Both use fresh head evidence from the current phase.

  Head evidence arrives as a list of route observations and the head band, with the answering
  route; a route is `{instance_id, transport}`. An observation has `measured_credit?` when
  selection placed its route on the blocks the measured cadence says the chain could have made
  since its fresh head, which was below the request's height, and the configured rate alone
  would have judged it short of that height. Of an answer the rules see its kind
  (`:success`, `:block_not_available` or `:other`) and whether it passed the one byte-level
  check `answer_check/1` names.
  """

  require Record
  alias LassoCore.Budget

  @null_methods ~w(eth_getBlockByNumber eth_getBlockReceipts eth_getBlockTransactionCountByNumber)
  @fixed_state_methods ~w(eth_getBalance eth_getCode eth_getStorageAt eth_getTransactionCount
    eth_getProof eth_call)

  Record.defrecord(:observation, [:route, :fresh?, :height, measured_credit?: false])
  Record.defrecord(:head, [:observations, :band])

  @type observation ::
          record(:observation,
            route: Budget.endpoint_key(),
            fresh?: boolean(),
            height: {:some, integer()} | :none,
            measured_credit?: boolean()
          )
  @type head :: record(:head, observations: [observation()], band: integer())

  @typedoc """
  The routes a recovery may send to: the listed routes with evidence, or the next candidate of
  any other instance.
  """
  @type target :: [Budget.endpoint_key()] | {:other_than, term()}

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
  own head. Empty logs from a route with measured credit whose head is still below the range's
  upper block are missing too: nothing showed it had that block. An unobserved route's empty
  answer for a range that ended further back stands, so history reads keep one send.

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
    do: measured_credit?(head, route, height) or gap_routes(head, route, height) != []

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
  the height, or for empty logs only the peers that showed the gap. When no route has that
  evidence and the answering route has measured credit and is still below the height, it may
  use the next candidate of any other instance: the configured rate would have ranked that route
  behind the block, and a route ranked on credit alone never showed it had the block, so its
  missing answer is no evidence that the block is missing. The answer and evidence are as
  `missing/5` reads them.
  """
  @spec assess(
          :client | :system,
          boolean(),
          boolean(),
          atom(),
          binary(),
          {:some, integer()} | :none,
          boolean(),
          {:some, {head(), Budget.endpoint_key()}} | :none
        ) ::
          :ordinary
          | {:declined, :no_fresh_evidence}
          | {:recover, integer(), target()}
  def assess(:client, false, false, kind, method, {:some, height} = known, checked?, head) do
    case missing(kind, method, known, checked?, head) do
      true -> recovery(height, alternates(kind, method, head, height))
      false -> :ordinary
    end
  end

  def assess(_origin, _head_policy?, _recovering?, _kind, _method, _height, _checked?, _head),
    do: :ordinary

  @type evidence ::
          {binary(), :client | :system, boolean(), {:some, non_neg_integer()} | :none,
           {:some, {head(), Budget.endpoint_key()}} | :none}

  @doc "Assesses a qualified success using its shape and captured head evidence."
  @spec assess_answer(term(), evidence() | :none) ::
          :ordinary
          | {:declined, :no_fresh_evidence}
          | {:recover, integer(), target()}
  def assess_answer({:success, shape}, {method, origin, head_policy?, height, head}) do
    checked? = answer_check(method) == shape_check(shape)
    assess(origin, head_policy?, false, :success, method, height, checked?, head)
  end

  def assess_answer(_answer, _evidence), do: :ordinary

  defp shape_check(:null), do: :null_result
  defp shape_check(:empty_array), do: :empty_array
  defp shape_check(_shape), do: :other

  defp recovery(_height, []), do: {:declined, :no_fresh_evidence}
  defp recovery(height, target), do: {:recover, height, target}

  defp alternates(_kind, _method, :none, _height), do: []

  defp alternates(kind, method, {:some, {head, {instance_id, _} = route}}, height) do
    case {evidenced(kind, method, head, route, height), measured_credit?(head, route, height)} do
      {[], true} -> {:other_than, instance_id}
      {routes, _measured_credit?} -> routes
    end
  end

  defp evidenced(:success, "eth_getLogs", head, route, height),
    do: gap_routes(head, route, height)

  defp evidenced(_kind, _method, head, route, height), do: fresh_peers(head, route, height)

  # The answering route has measured credit and its head is still short of the height.
  defp measured_credit?(head(observations: observations), route, height),
    do: :lists.any(&credited_below?(&1, route, height), observations)

  defp credited_below?(
         observation(route: route, measured_credit?: true, height: {:some, observed}),
         route,
         height
       )
       when observed < height,
       do: true

  defp credited_below?(_observation, _route, _height), do: false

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
