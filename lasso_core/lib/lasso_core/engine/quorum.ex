defmodule LassoCore.Engine.Quorum do
  @moduledoc """
  Settlement of an `eth_getLogs` numeric range that two distinct operators answer.

  `LassoCore.Engine` runs the request: the lane (its ordinary serial walk with failover and
  error choice) and one peer that repeats the client's request, the peer's send reservation,
  the proof dispatch, the timer, cancellation and the only finish. This module keeps the facts
  settlement needs (the held answers' attempt IDs and digests, the comparison and the proof
  results) and decides at each step whether to hold, ask for a proof or finish with a reply.

  Agreement is agreement about the returned logs. `LassoCore.LogCompare` reads both answers
  block by block, so an empty block has no returned hash to agree on, and equal heights can
  straddle a reorg. The lane is side `:a` and the peer side `:b` in the
  `{:log_proof, [{number, kind}]}` wire spec.

  An unavailable comparison is told apart from a confirmed disagreement. The peer may be late,
  refused before sending, failed or without an answer; either answer may be too large to read
  (`:too_large` in place of its digests); the peer's answer, or both, may be unreadable or
  unchecked; or an operator may be unknown or the one that answered the lane. Then the lane's
  answer is served. Only the lane's being unreadable beside a peer's that reads is a dispute,
  since the peer may show what the lane hides. An operator of `nil` or `:unknown` is unknown:
  such a lane gets no peer, and its accepted answer is served at once. A lane error the lane
  alone would return at once ends the request at once with that error and cancels the peer;
  after any other lane failure the peer's answer is awaited until its deadline and served. Waits
  and proofs end 50 ms before the request deadline.

  One whole answer must win every known difference. Both answers name the same block there, and
  that block's receipts match the winner and disprove the other answer. Nothing is stitched from
  two answers. An `:unread` block is no known difference, since only its timestamp doesn't read,
  but an answer that wins elsewhere must be matched there too. When every difference is unread
  and the proof disproves neither answer, the lane is served: `:settled` when a finished proof
  matched both answers everywhere, `{:unavailable, :unread}` otherwise.

  Any other known difference ends the request in the retryable dispute error: answers that name
  different blocks or none that reads, blocks only one answer has rows in, wins split between
  the answers, a difference left unproven or past the proof's cap, and a proof that failed, was
  cut at its deadline or was handed over at or after it. A peer compared at or after the end of
  its wait gets no proof. A header cannot settle these: an empty answer names no block, and in a
  reorg every lagging provider names the same abandoned one. A dispute that no proof can settle
  reads nothing.

  One exception keeps the lane's rows. A peer whose only difference is a missing tail, from block
  `from` on, is behind rather than in dispute when its tracked head, fresh when its attempt was
  sent, is below `from`, its own provider answered a finished proof that it has no block `from`,
  and nothing the proof read says otherwise: no receipts that disprove the lane, no header the
  peer's provider returned at or above `from`, and none of the lane's own provider that names
  another block than the lane's rows. The lane's answer is then served unverified, as
  `{:unavailable, {:behind, from}}`: a peer that has not reached the tail cannot show that the
  lane's blocks are canonical. A null header without the lower head shows no lag, since a block
  can also be missing from a branch.

  Verdicts: `:agreed`; `:settled`; `:other_disproven`;
  `{:disputed, :both_disproven | :unsettled | :proof_late | :header_gap}`, the last for a missing
  tail where the peer's own header was null but its head isn't known to be lower;
  `{:unavailable, reason}`; and `:none` when there is no answer to settle.
  """

  alias LassoCore.LogCompare

  @margin_us 50_000

  @type settings :: %{
          wait_us: pos_integer(),
          proof_us: pos_integer(),
          prove_max: pos_integer()
        }
  @type answer ::
          {:answer, pos_integer(), LogCompare.blocks() | :too_large, term(), integer() | :unknown}
  @type failed ::
          {:failed,
           %{reply: term(), cancel: atom(), ending: term(), sent: boolean(), terminal: boolean()}}
  @type peer :: :pending | answer() | {:failed, pos_integer()} | {:unavailable, term()}
  @type action ::
          :hold
          | {:hold, integer()}
          | {:prove, [{non_neg_integer(), LogCompare.kind()}], integer()}
          | {:finish, term(), atom(), term(), term()}

  @spec new(settings()) :: map()
  def new(%{wait_us: wait, proof_us: proof, prove_max: most} = settings)
      when is_integer(wait) and wait > 0 and is_integer(proof) and proof > 0 and
             is_integer(most) and most > 0 do
    %{
      settings: settings,
      range: :none,
      lane: :open,
      peer: {:unavailable, :not_sent},
      wait_until_us: :none,
      compared: :none,
      proof: :none,
      ending: :winner
    }
  end

  @doc """
  Whether a candidate may be the peer of the lane's first candidate: another provider, run by
  a known operator other than the lane's, over HTTP, and without a declared request budget,
  whose sends are too scarce to spend on a comparison.
  """
  @spec eligible?(map(), map()) :: boolean()
  def eligible?(%{provider: lane_provider, operator: lane_operator}, %{
        provider: provider,
        operator: operator,
        transport: transport,
        budget: budget
      }),
      do:
        transport == :http and budget == :none and known?(lane_operator) and known?(operator) and
          provider != lane_provider and operator != lane_operator

  defp known?(operator), do: operator not in [nil, :unknown]

  @spec start(map(), {non_neg_integer(), non_neg_integer()}) :: map()
  def start(quorum, range), do: %{quorum | range: range}

  @doc """
  The lane's accepted answer, with the ending serving it would have alone, or its chosen error.
  A held answer starts the peer's wait.
  """
  @spec lane(map(), answer() | failed(), term(), integer(), integer()) :: map()
  def lane(
        %{settings: %{wait_us: wait}} = quorum,
        {:answer, _, _, _, _} = answer,
        ending,
        now_us,
        deadline_us
      ),
      do: %{
        quorum
        | lane: answer,
          ending: ending,
          wait_until_us: min(now_us + wait, deadline_us - @margin_us)
      }

  def lane(quorum, {:failed, _} = failed, _ending, _now_us, _deadline_us),
    do: %{quorum | lane: failed}

  @spec peer(map(), peer()) :: map()
  def peer(quorum, peer), do: %{quorum | peer: peer}

  @doc """
  Per proven block and side, `:matched`, `:contradicted` or `:unproven`, and per side the blocks
  whose own header read found no block (`facts.missing`), a header (`facts.reached`) or a header
  naming another block than the side's rows (`facts.forked`); a failed read proves neither. A proof
  is unfinished when `facts.cut` says it ran to its deadline with a read not back in time, when it
  is handed over at or after that deadline, or when `facts.failed` says it broke, as any other
  result does.
  """
  @spec proven(map(), term(), integer()) :: map()
  def proven(%{proof: {:pending, blocks, until}} = quorum, result, now_us) do
    {lane, peer, facts} = verdicts(result, blocks)
    unfinished = if now_us >= until, do: :cut, else: unfinished(facts)
    sides = %{a: side_facts(facts, :lane), b: side_facts(facts, :peer), unfinished: unfinished}
    %{quorum | proof: {:done, blocks, lane, peer, sides}}
  end

  defp verdicts({:log_proof, %{lane: lane, peer: peer} = proof}, blocks)
       when length(lane) == length(blocks) and length(peer) == length(blocks),
       do: {lane, peer, Map.get(proof, :facts, %{})}

  defp verdicts(_result, blocks) do
    unproven = :lists.map(fn _block -> :unproven end, blocks)
    {unproven, unproven, %{failed: true}}
  end

  defp unfinished(%{failed: true}), do: :failed
  defp unfinished(%{cut: true}), do: :cut
  defp unfinished(_facts), do: :no

  defp side_facts(facts, side),
    do: %{
      missing: numbers(facts, :missing, side),
      reached: numbers(facts, :reached, side),
      forked: numbers(facts, :forked, side)
    }

  defp numbers(facts, key, side) do
    case facts do
      %{^key => %{^side => numbers}} when is_list(numbers) -> numbers
      _none -> []
    end
  end

  @doc """
  The differing blocks, each with what the proof said about the lane's and the peer's answer
  there, or `:unasked` for a block no proof covered.
  """
  @spec report(map()) :: [{non_neg_integer(), LogCompare.kind(), {atom(), atom()}}]
  def report(%{compared: compared, proof: proof}) do
    proven = by_block(proof, %{})

    :lists.map(
      fn {number, kind} -> {number, kind, Map.get(proven, number, {:unasked, :unasked})} end,
      differences(compared)
    )
  end

  defp differences({:differ, blocks, _cut}), do: blocks
  defp differences(_compared), do: []

  defp by_block({:done, chosen, lane, peer, _sides}, acc), do: by_block(chosen, lane, peer, acc)
  defp by_block(_proof, acc), do: acc

  defp by_block([{number, _} | chosen], [lane | lanes], [peer | peers], acc),
    do: by_block(chosen, lanes, peers, Map.put(acc, number, {lane, peer}))

  defp by_block(_chosen, _lane, _peer, acc), do: acc

  @doc "What the Engine does next."
  @spec decide(map(), integer(), integer()) :: {map(), action()}
  def decide(%{lane: :open} = quorum, _now_us, _deadline_us), do: {quorum, :hold}

  def decide(%{lane: {:failed, %{terminal: true, cancel: cancel}}} = quorum, _now_us, _dl),
    do: {quorum, own(quorum, cancel, {:unavailable, :lane_failed})}

  def decide(%{lane: {:failed, lane}, peer: peer} = quorum, now_us, deadline_us) do
    %{cancel: cancel, ending: ending, sent: sent} = lane

    case peer do
      {:answer, id, _, _, _} when ending == :deadline ->
        {quorum, {:finish, {:attempt, id}, cancel, :deadline, {:unavailable, :deadline}}}

      {:answer, id, _, _, _} ->
        {quorum, {:finish, {:attempt, id}, cancel, :winner, {:unavailable, :lane_failed}}}

      :pending when ending != :deadline and now_us < deadline_us ->
        {quorum, :hold}

      :pending ->
        {quorum, own(quorum, :deadline, :none)}

      {:failed, id} when not sent ->
        {quorum, {:finish, {:held, id, :as_is}, cancel, :winner, :none}}

      _unavailable ->
        {quorum, own(quorum, cancel, :none)}
    end
  end

  def decide(%{lane: {:answer, _, _, operator, _}} = quorum, _now_us, _deadline_us)
      when operator in [nil, :unknown],
      do: {quorum, own(quorum, :winner, {:unavailable, :operator_unknown})}

  def decide(%{lane: {:answer, _, :too_large, _, _}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, :too_large})}

  def decide(%{peer: {:answer, _, :too_large, _, _}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, :too_large})}

  def decide(%{peer: :pending, wait_until_us: until} = quorum, now_us, _deadline_us) do
    if now_us >= until,
      do: {quorum, own(quorum, :winner, {:unavailable, :peer_late})},
      else: {quorum, {:hold, until}}
  end

  def decide(%{peer: {:failed, _}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, :peer_failed})}

  def decide(%{peer: {:unavailable, reason}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, reason})}

  # Only answers from two known, distinct operators are compared.
  def decide(
        %{lane: {:answer, _, _, lane, _}, peer: {:answer, _, _, peer, _}} = quorum,
        _now,
        _dl
      )
      when lane in [nil, :unknown] or peer in [nil, :unknown],
      do: {quorum, own(quorum, :winner, {:unavailable, :operator_unknown})}

  def decide(
        %{lane: {:answer, _, _, operator, _}, peer: {:answer, _, _, operator, _}} = quorum,
        _now_us,
        _deadline_us
      ),
      do: {quorum, own(quorum, :winner, {:unavailable, :same_operator})}

  def decide(
        %{
          lane: {:answer, _, lane, _, _},
          peer: {:answer, _, peer, _, _},
          compared: :none,
          range: range
        } =
          quorum,
        now_us,
        deadline_us
      ) do
    compared = LogCompare.compare(lane, peer, range)
    decide(%{quorum | compared: compared}, now_us, deadline_us)
  end

  def decide(%{compared: :agree} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, :agreed)}

  def decide(%{compared: {:unreadable, [:a]}} = quorum, _now_us, _deadline_us),
    do: {quorum, refuse(:unsettled)}

  def decide(%{compared: {:unreadable, _}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, :unreadable})}

  def decide(%{compared: {:differ, blocks, cut}, proof: :none} = quorum, now_us, deadline_us) do
    %{settings: %{proof_us: proof, prove_max: most}, wait_until_us: wait_until} = quorum
    until = min(now_us + proof, deadline_us - @margin_us)

    cond do
      not provable?(blocks, cut, most) ->
        {quorum, refuse(:unsettled)}

      now_us >= wait_until ->
        {quorum, late(quorum, blocks)}

      true ->
        chosen = choose(blocks, most)
        {%{quorum | proof: {:pending, chosen, until}}, {:prove, chosen, until}}
    end
  end

  def decide(%{compared: {:differ, blocks, _}, proof: {:pending, _, until}} = quorum, now, _) do
    if now >= until,
      do: {quorum, late(quorum, blocks)},
      else: {quorum, {:hold, until}}
  end

  def decide(%{compared: {:differ, blocks, _}, proof: {:done, _, _, _, _}} = quorum, _, _),
    do: {quorum, settle(quorum, blocks)}

  # Whether a proof can settle these differences: none is known, the peer may only be behind, or
  # one answer can win them all within the proof's cap.
  defp provable?(blocks, cut, most) do
    unread?(blocks) or (cut == :b and lane_tail?(blocks)) or
      (winnable?(blocks) and length(blocks) <= most)
  end

  defp winnable?(blocks),
    do: :lists.all(fn {_number, kind} -> kind in [:content, :unread] end, blocks)

  defp lane_tail?(blocks),
    do: :lists.all(fn {_number, kind} -> kind == {:only, :a} end, blocks)

  defp unread?(blocks), do: :lists.all(&unknown?/1, blocks)

  defp unknown?({_number, kind}), do: kind == :unread

  # Known differences go before unread blocks.
  defp choose(blocks, most) do
    known = :lists.filter(fn block -> not unknown?(block) end, blocks)
    :lists.sublist(known ++ :lists.filter(&unknown?/1, blocks), most)
  end

  # A check that never came back clears no known conflict. Unread blocks are none.
  defp late(quorum, blocks) do
    if unread?(blocks),
      do: own(quorum, :winner, {:unavailable, :unread}),
      else: refuse(:proof_late)
  end

  # The one decision over every differing block.
  defp settle(%{proof: {:done, _chosen, lane, peer, sides}} = quorum, blocks) do
    %{unfinished: unfinished} = sides
    lane_wrong? = :lists.member(:contradicted, lane)
    peer_wrong? = :lists.member(:contradicted, peer)

    cond do
      lane_wrong? and peer_wrong? -> refuse(:both_disproven)
      unread?(blocks) and not lane_wrong? and not peer_wrong? -> unread(quorum, blocks)
      unfinished == :cut -> refuse(:proof_late)
      unfinished == :failed -> refuse(:unsettled)
      lane_wrong? or peer_wrong? -> winner(quorum, blocks)
      true -> tail(quorum, blocks)
    end
  end

  defp unread(%{proof: {:done, chosen, lane, peer, %{unfinished: unfinished}}} = quorum, blocks) do
    whole? = unfinished == :no and length(chosen) == length(blocks)

    if whole? and matched?(lane) and matched?(peer),
      do: own(quorum, :winner, :settled),
      else: own(quorum, :winner, {:unavailable, :unread})
  end

  defp winner(%{peer: {:answer, peer_id, _, _, _}, proof: proof} = quorum, blocks) do
    {:done, chosen, lane, peer, _sides} = proof
    whole? = winnable?(blocks) and length(chosen) == length(blocks)

    cond do
      whole? and wins?(chosen, lane, peer) ->
        own(quorum, :winner, :other_disproven)

      whole? and wins?(chosen, peer, lane) ->
        {:finish, {:attempt, peer_id}, :winner, :winner, :other_disproven}

      true ->
        refuse(:unsettled)
    end
  end

  # Whether receipts match one answer at every differing block and disprove the other at every
  # known difference.
  defp wins?([{_number, kind} | chosen], [:matched | winner], [verdict | loser]),
    do: (kind == :unread or verdict == :contradicted) and wins?(chosen, winner, loser)

  defp wins?(chosen, _winner, _loser), do: chosen == []

  defp matched?(verdicts), do: :lists.all(fn verdict -> verdict == :matched end, verdicts)

  # Nothing is disproven and a known difference is left: the lane is served only beside a peer
  # shown to be behind.
  defp tail(%{proof: {:done, _, _, _, sides}, peer: {:answer, _, _, _, head}} = quorum, blocks) do
    [{from, _kind} | _] = blocks

    cond do
      not (lane_tail?(blocks) and absent?(sides, from)) -> refuse(:unsettled)
      is_integer(head) and head < from -> own(quorum, :winner, {:unavailable, {:behind, from}})
      true -> refuse(:header_gap)
    end
  end

  # Whether the peer's provider has no block `from` and no header the proof read says otherwise.
  defp absent?(%{a: %{forked: forked}, b: %{missing: missing, reached: reached}}, from) do
    forked == [] and :lists.member(from, missing) and
      not :lists.any(fn number -> number >= from end, reached)
  end

  defp refuse(reason),
    do: {:finish, {:local, :log_disputed}, :winner, :log_disputed, {:disputed, reason}}

  # The lane's own reply: its accepted answer, or the error its walk chose.
  defp own(%{lane: {:answer, id, _, _, _}, ending: ending}, cancel, verdict),
    do: {:finish, {:attempt, id}, cancel, ending, verdict}

  defp own(%{lane: {:failed, %{reply: reply, ending: ending}}}, cancel, verdict),
    do: {:finish, reply, cancel, ending, verdict}
end
