defmodule LassoCore.Recovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by fresh evidence of
  the block on another physical instance in the current phase scope.

  Head evidence arrives as a list of route observations and the head band. A route is
  `{instance_id, transport}`. An answer is the kind of the attempt's result plus the one
  byte-level fact `answer_check/1` asks the shell to read.
  """

  require Record

  @null_methods ~w(eth_getBlockByNumber eth_getBlockReceipts eth_getBlockTransactionCountByNumber)
  @return_margin_ms 25
  @minimum_alternate_ms 25

  Record.defrecord(:observation, [:route, :fresh?, :height])
  Record.defrecord(:head, [:observations, :band])
  Record.defrecord(:answer, [:kind, checked?: false])

  @type route :: {binary(), atom()}
  @type observation ::
          record(:observation,
            route: route(),
            fresh?: boolean(),
            height: {:some, integer()} | :none
          )
  @type head :: record(:head, observations: [observation()], band: integer())
  @type answer ::
          record(:answer,
            kind: :success | :block_not_available | :other | :none,
            checked?: boolean()
          )

  @spec return_margin_ms() :: pos_integer()
  def return_margin_ms, do: @return_margin_ms

  @spec minimum_alternate_ms() :: pos_integer()
  def minimum_alternate_ms, do: @minimum_alternate_ms

  @doc """
  The byte-level fact a successful answer to `method` must be checked for: a null result for
  the numeric block methods, an empty array for log reads.
  """
  @spec answer_check(binary()) :: :null_result | :empty_array | :none
  def answer_check(method) when method in @null_methods, do: :null_result
  def answer_check("eth_getLogs"), do: :empty_array
  def answer_check(_method), do: :none

  @doc "Whether an answer reports a missing block, without head evidence."
  @spec missing?(binary(), answer()) :: boolean()
  def missing?(method, answer(kind: :success, checked?: null?)) when method in @null_methods,
    do: null?

  def missing?(_method, answer(kind: :block_not_available)), do: true
  def missing?(_method, _answer), do: false

  @doc """
  Whether an answer reports a missing block. Empty logs are missing only with fresh evidence
  of a propagation gap: the answering route is fresh below the range's upper block while
  another instance has reached it, or the answering route has no fresh head and no
  observation at that block while a fresh peer reached it within the head band of the peer's
  own head. An unobserved route's empty answer for a range that ended further back stands,
  so history reads keep one send.
  """
  @spec missing?(binary(), {:some, integer()} | :none, answer(), {:some, head()} | :none, route()) ::
          boolean()
  def missing?(
        "eth_getLogs",
        height,
        answer(kind: :success, checked?: empty?),
        {:some, head() = head},
        route
      ) do
    case {height, empty?} do
      {{:some, height}, true} -> gap_routes(head, route, height) != []
      _legitimate_empty -> false
    end
  end

  def missing?(method, _height, answer, _head, _route), do: missing?(method, answer)

  @doc """
  The peer routes whose evidence shows an empty log answer's propagation gap, and so the
  only routes its recovery may use.
  """
  @spec gap_routes(head(), route(), integer()) :: [route()]
  def gap_routes(head(observations: observations, band: band), {instance_id, _} = route, height) do
    peers =
      for observation(route: {instance, _} = peer, fresh?: true, height: {:some, observed}) <-
            observations,
          instance != instance_id and observed >= height,
          do: {peer, observed}

    case Enum.find(observations, &match?(observation(route: ^route), &1)) do
      observation(fresh?: true, height: {:some, observed}) when observed < height ->
        Enum.map(peers, &elem(&1, 0))

      observation(height: {:some, observed}) when observed >= height ->
        []

      _no_head_evidence ->
        for {peer, observed} <- peers, observed - height <= band, do: peer
    end
  end

  @doc """
  Whether a client's answer starts a recovery, is declined for lack of evidence, or stands.
  Recovery needs a client request with no head policy and no recovery already running.
  """
  @spec assess(
          atom(),
          boolean(),
          boolean(),
          binary(),
          {:some, integer()} | :none,
          answer(),
          {:some, head()} | :none,
          route()
        ) :: :ordinary | {:declined, :no_fresh_evidence} | {:recover, integer(), [route()]}
  def assess(:client, false, false, method, {:some, height}, answer, head, route) do
    if missing?(method, {:some, height}, answer, head, route) do
      case alternates(method, answer, head, height, route) do
        [] -> {:declined, :no_fresh_evidence}
        routes -> {:recover, height, routes}
      end
    else
      :ordinary
    end
  end

  def assess(_origin, _head_policy?, _recovering?, _method, _height, _answer, _head, _route),
    do: :ordinary

  @doc "Spends the extra send and keeps a return margin inside the request deadline."
  @spec reserve(map()) :: map()
  def reserve(budget) do
    {:ok, %{deadline_us: deadline_us} = budget} = LassoCore.Budget.spend_extra_send(budget)
    LassoCore.Budget.cap_deadline(budget, deadline_us - @return_margin_ms * 1_000)
  end

  defp alternates("eth_getLogs", answer(kind: :success), {:some, head() = head}, height, route),
    do: gap_routes(head, route, height)

  defp alternates(_method, _answer, {:some, head(observations: observations)}, height, route) do
    {instance_id, _transport} = route

    observations
    |> Enum.flat_map(fn
      observation(route: {instance, _} = peer, fresh?: true, height: {:some, observed})
      when instance != instance_id and observed >= height ->
        [peer]

      _other ->
        []
    end)
  end

  defp alternates(_method, _answer, :none, _height, _route), do: []
end
