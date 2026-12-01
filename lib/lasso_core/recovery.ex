defmodule LassoCore.Recovery do
  @moduledoc """
  One extra send for a client's missing numeric block, authorized only by fresh evidence of
  the block on another physical instance in the current phase scope.

  Head evidence arrives as a list of route observations and the head band. A route is
  `{instance_id, transport}`. Of an answer the rules see its kind and the one byte-level fact
  `answer_check/1` asks the shell to read.
  """

  require Record

  @null_methods ~w(eth_getBlockByNumber eth_getBlockReceipts eth_getBlockTransactionCountByNumber)
  @return_margin_ms 25
  @minimum_alternate_ms 25

  Record.defrecord(:observation, [:route, :fresh?, :height])
  Record.defrecord(:head, [:observations, :band])

  @type route :: {binary(), atom()}
  @type observation ::
          record(:observation,
            route: route(),
            fresh?: boolean(),
            height: {:some, integer()} | :none
          )
  @type head :: record(:head, observations: [observation()], band: integer())
  @type facts :: %{optional(atom()) => term()}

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

  @doc """
  Whether an answer reports a missing block. A null result reports one for the numeric block
  methods and a block-not-available error for any method. Empty logs are missing only with
  fresh evidence of a propagation gap: the answering route is fresh below the range's upper
  block while another instance has reached it, or the answering route has no fresh head and no
  observation at that block while a fresh peer reached it within the head band of the peer's
  own head. An unobserved route's empty answer for a range that ended further back stands, so
  history reads keep one send.

  The rule asks for each fact as it reaches it: while it needs one `facts` lacks, it answers
  `{:read, key}`, and the shell adds that fact and asks again, so a fact the rule never reaches
  is never read. Keys: `:kind` (`:success`, `:block_not_available` or `:other`), `:method`,
  `:head?` (whether head evidence was captured), `:height` (`{:some, height}` or `:none`),
  `:checked?` (the `answer_check/1` fact of a success), `:head` and `:route`.
  """
  @spec missing(facts()) :: boolean() | {:read, atom()}
  def missing(facts) do
    case read(facts, :kind) do
      {:ok, :success} -> success_missing(facts)
      {:ok, :block_not_available} -> true
      {:ok, _other} -> false
      asked -> asked
    end
  end

  defp success_missing(facts) do
    with {:ok, method} <- read(facts, :method),
         {:ok, head?} <- read(facts, :head?) do
      cond do
        method == "eth_getLogs" and head? -> log_gap?(facts)
        method in @null_methods -> checked?(facts)
        true -> false
      end
    end
  end

  defp log_gap?(facts) do
    with {:ok, {:some, height}} <- read(facts, :height),
         {:ok, true} <- read(facts, :checked?),
         {:ok, head} <- read(facts, :head),
         {:ok, route} <- read(facts, :route) do
      gap_routes(head, route, height) != []
    else
      {:read, key} -> {:read, key}
      _legitimate_empty -> false
    end
  end

  defp checked?(facts) do
    with {:ok, checked?} <- read(facts, :checked?), do: checked?
  end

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
  Recovery needs a client request with no head policy and no recovery already running, a
  numeric height and a missing answer; it may use another instance whose fresh head reached
  the height, or for empty logs only the peers that showed the gap.

  Asks for facts as `missing/1` does, adding `:origin`, `:head_policy?` and `:recovering?`.
  """
  @spec assess(facts()) ::
          :ordinary
          | {:declined, :no_fresh_evidence}
          | {:recover, integer(), [route()]}
          | {:read, atom()}
  def assess(facts) do
    with {:ok, :client} <- read(facts, :origin),
         {:ok, false} <- read(facts, :head_policy?),
         {:ok, false} <- read(facts, :recovering?),
         {:ok, {:some, height}} <- read(facts, :height),
         true <- missing(facts),
         routes when is_list(routes) <- alternates(facts, height) do
      if routes == [], do: {:declined, :no_fresh_evidence}, else: {:recover, height, routes}
    else
      {:read, key} -> {:read, key}
      _ordinary -> :ordinary
    end
  end

  defp alternates(facts, height) do
    with {:ok, kind} <- read(facts, :kind),
         {:ok, log_answer?} <- log_answer?(facts, kind),
         {:ok, true} <- read(facts, :head?),
         {:ok, head} <- read(facts, :head),
         {:ok, route} <- read(facts, :route) do
      if log_answer?,
        do: gap_routes(head, route, height),
        else: fresh_peers(head, route, height)
    else
      {:read, key} -> {:read, key}
      {:ok, false} -> []
    end
  end

  defp log_answer?(facts, :success) do
    with {:ok, method} <- read(facts, :method), do: {:ok, method == "eth_getLogs"}
  end

  defp log_answer?(_facts, _kind), do: {:ok, false}

  defp fresh_peers(head(observations: observations), {instance_id, _transport}, height) do
    for observation(route: {instance, _} = peer, fresh?: true, height: {:some, observed}) <-
          observations,
        instance != instance_id and observed >= height,
        do: peer
  end

  defp read(facts, key) do
    case facts do
      %{^key => value} -> {:ok, value}
      _missing -> {:read, key}
    end
  end
end
