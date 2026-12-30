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
  straddle a reorg. A proof checks the differing blocks it names against their headers and
  receipts and settles only those blocks. The lane is side `:a` and the peer side `:b` in the
  `{:log_proof, [{number, kind}]}` wire spec.

  An unavailable comparison is told apart from a confirmed disagreement. The peer may be late,
  refused before sending, failed or without an answer; either answer may be unreadable; or an
  operator may be unknown or the one that answered the lane. Then the lane's answer is served.
  An operator of `nil` or `:unknown` is unknown: such a lane gets no peer, and its accepted
  answer is served at once as `{:unavailable, :operator_unknown}` without waiting for one. A
  lane answer too large to read (`:too_large` in place of its digests) is likewise served at
  once as `{:unavailable, :too_large}`, and an accepted lane answer beside a peer answer too
  large to read is served as `{:unavailable, :too_large}`.
  An `:unread` block is no disagreement, since the digest cannot tell whether its rows differ:
  when the proof is late or inconclusive and every difference is `:unread`, the answer is
  served with the comparison unavailable. Any other difference is a known conflict, and only a
  finished proof can clear it: one that is late, cut at its deadline or failed ends in the dispute
  error whatever `on_dispute` says and whatever it had already disproven.
  An answer proven wrong is never served, so two contradicted answers end in an error. Whether an
  unresolved disagreement about the rows of blocks both answers have rows in returns an error or
  serves the lane's answer marked is `on_dispute`: `:error` or `:serve_marked`.
  Waits and proofs end 50 ms before the request deadline. A lane error the lane alone would
  return at once ends the request at once with that error and cancels the peer; after any other
  lane failure the peer's answer is awaited until its deadline and served.

  Verdicts: `:agreed`; `:settled` when every difference is `:unread` and the proof matched both
  sides on all of them; `:other_disproven` when the proof contradicted the other side at every
  difference;
  `{:disputed, :both_disproven | :unsettled | :proof_late | :third_named_other | :header_gap}`;
  `{:unavailable, reason}`; and `:none` when there is no answer to settle.

  All the differing blocks are decided together, before either answer can win: an answer wrong in
  one block says nothing about which branch owns another. One answer beats the other only when
  receipts disprove the other at every difference, which the shell's proof reports as a
  contradiction. An `:unread` block is no difference the lane has to win, but the peer replaces
  the lane only where receipts matched the peer there or disproved the lane.

  A block where only one answer has rows, `{:only, side}` or `{:order, side}`, names no block for
  the empty side: that side may have left the logs out, or stand on another branch of a reorg,
  and no header read beside it tells the two apart, since the provider's header, the peer and a
  third instance can all still name the abandoned block. Such a height is decided only when the
  rows are disproven and the receipts of the block they name hold no matching log, the empty
  side's `:matched`. Otherwise the request ends in the dispute error, serving marked or not.
  `:omitted` says the empty side's own header named the block whose receipts hold logs: evidence
  of a dispute, not a contradiction. One exception keeps the lane's rows: a peer that is behind,
  below.

  A third instance naming the peer's block is no proof against the lane, since in a reorg every
  lagging provider holds the same abandoned block. The lane is served as
  `{:unavailable, :unsettled}` when another operator backs it: one instance of a third operator,
  by its header by number, named the lane's block, and not the peer's, at every differing
  height, the lane's rows matching evidence of that block at each, or a header of another
  operator, the peer's own included, named the block the lane's rows name at every difference
  (`backed`). That is agreement, not proof. Nothing backs the peer.

  The side left is served over a contradicted one only when no instance of a third operator, by
  its header by number, named a block at a differing height that the side's rows are not of: rows
  bound to or naming another hash, or rows its evidence contradicts. With evidence against both
  sides the verdict is `{:disputed, :third_named_other}`. A third header that is absent is
  evidence against no one.

  A lane that is not contradicted is never replaced. Where both answers have rows in every
  differing block, it is served as `{:unavailable, :unsettled}` when the proof covered every
  observed difference, matched the lane on each differing block with evidence the proof
  attributes to an instance that answered neither side, and matched the peer nowhere, unless the
  peer's rows or own header named another block. Matching receipts show rows belong to a real
  block, not that the block is canonical. Two answers the proof both matched stay disputed. A
  block where either side has rows its receipts cannot judge, past its last receipt or in a
  block its bloom rules out, settles for neither side: when every observed difference is such a
  block, and both answers have rows in each, the lane's answer is served as `{:unavailable,
  :beyond_receipts}`, and otherwise the dispute stays.

  A peer whose only difference is a missing tail, from block `from` on, is behind rather than in
  dispute when its tracked head, fresh when its attempt was sent, is below `from`, its own
  provider answered a finished proof that it has no block `from`, and nothing the proof read
  says otherwise: no header its provider returned at or above `from`, and none that names
  another block than the lane's rows do. The lane's answer is then served as `{:unavailable,
  {:behind, from}}`: the tail was never compared, and a peer that has not reached it cannot show
  that the lane's blocks are canonical. Either sign alone, a null header or a lower head, shows
  no lag, since a block can also be missing from a branch. A dispute over a missing tail whose
  short side's own header at `from` was null is reported as `{:disputed, :header_gap}`.
  """

  alias LassoCore.LogCompare

  @margin_us 50_000

  @type settings :: %{
          wait_us: pos_integer(),
          proof_us: pos_integer(),
          prove_max: pos_integer(),
          on_dispute: :error | :serve_marked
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
  def new(%{wait_us: wait, proof_us: proof, prove_max: most, on_dispute: dispute} = settings)
      when is_integer(wait) and wait > 0 and is_integer(proof) and proof > 0 and
             is_integer(most) and most > 0 and dispute in [:error, :serve_marked] do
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
  Per proven block and side, `:matched`, `:contradicted`, `:omitted` or `:unproven`, and per
  side the blocks whose own header read found no block (`facts.missing`) or a header
  (`facts.reached`); a failed read proves neither. A proof is unfinished when `facts.cut` says it
  ran to its deadline with a read not back in time, or when `facts.failed` says it broke, as any
  other result does.
  """
  @spec proven(map(), term()) :: map()
  def proven(
        %{proof: {:pending, blocks, _}} = quorum,
        {:log_proof, %{lane: lane, peer: peer} = proof}
      )
      when length(lane) == length(blocks) and length(peer) == length(blocks) do
    facts =
      case proof do
        %{facts: facts} when is_map(facts) -> facts
        _none -> %{}
      end

    sides = %{
      a: side_facts(facts, :lane),
      b: side_facts(facts, :peer),
      third: third(facts),
      unfinished: unfinished(facts)
    }

    %{quorum | proof: {:done, blocks, lane, peer, sides}}
  end

  def proven(%{proof: {:pending, blocks, _}} = quorum, _result) do
    unproven = :lists.map(fn _block -> :unproven end, blocks)
    sides = %{a: no_facts(), b: no_facts(), third: [], unfinished: :failed}
    %{quorum | proof: {:done, blocks, unproven, unproven, sides}}
  end

  defp unfinished(%{failed: true}), do: :failed
  defp unfinished(%{cut: true}), do: :cut
  defp unfinished(_facts), do: :no

  # Per side, the blocks its own provider answered with no header (`missing`), with a header
  # (`reached`) or with a header naming another block (`forked`), those whose rows matched
  # evidence of the block they name (`bound`), those where the header by number of the one third
  # instance that returned them all named that same block (`corroborated`), those where any third
  # instance's named a block the side's rows are not of (`refuted`), those where a header of
  # another operator than the side's, a third instance's or the other side's own, named the block
  # its rows name (`backed`), and those where it has rows the block's receipts cannot judge
  # (`beyond`).
  defp side_facts(facts, side),
    do: %{
      missing: numbers(facts, :missing, side),
      reached: numbers(facts, :reached, side),
      forked: numbers(facts, :forked, side),
      bound: numbers(facts, :bound, side),
      corroborated: numbers(facts, :corroborated, side),
      backed: numbers(facts, :backed, side),
      refuted: numbers(facts, :refuted, side),
      beyond: numbers(facts, :beyond, side)
    }

  # The blocks whose evidence an instance that answered neither side supplied.
  defp third(%{third_source: numbers}) when is_list(numbers), do: numbers
  defp third(_facts), do: []

  defp no_facts,
    do: %{
      missing: [],
      reached: [],
      forked: [],
      bound: [],
      corroborated: [],
      backed: [],
      refuted: [],
      beyond: []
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

  defp by_block({:done, chosen, lane, peer, _missing}, acc), do: by_block(chosen, lane, peer, acc)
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

  def decide(%{compared: {:unreadable, _}} = quorum, _now_us, _deadline_us),
    do: {quorum, own(quorum, :winner, {:unavailable, :unreadable})}

  def decide(%{compared: {:differ, blocks, cut}, proof: :none} = quorum, now_us, deadline_us) do
    %{settings: %{proof_us: proof, prove_max: most}} = quorum
    until = min(now_us + proof, deadline_us - @margin_us)

    if until <= now_us do
      {quorum, late(quorum, blocks)}
    else
      chosen = choose(blocks, cut, most)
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

  # A check that never came back clears no known conflict. Unread blocks are none.
  defp late(quorum, blocks) do
    if unread?(blocks),
      do: own(quorum, :winner, {:unavailable, :unread}),
      else: refuse(:proof_late)
  end

  # The one decision over every differing block. An answer proven wrong anywhere is never served,
  # and the side left is served only when it wins every difference and no third instance's header
  # named, at one, a block its rows are not of: with evidence against both sides, the dispute stays.
  defp settle(%{peer: {:answer, peer_id, _, _, _}, proof: proof} = quorum, blocks) do
    {:done, _chosen, lane, peer, %{unfinished: unfinished}} = proof
    lane_wrong? = :lists.member(:contradicted, lane)
    peer_wrong? = :lists.member(:contradicted, peer)
    reason = if unfinished == :cut, do: :proof_late, else: :unsettled

    cond do
      lane_wrong? and peer_wrong? ->
        refuse(:both_disproven)

      unread?(blocks) and not lane_wrong? and not peer_wrong? ->
        undecided(quorum, blocks)

      unfinished != :no and (lane_wrong? or peer_wrong?) ->
        refuse(reason)

      unfinished != :no ->
        refuse(gap(quorum, reason))

      peer_wrong? and wins?(quorum, blocks, :a) ->
        if refuted?(quorum, :a),
          do: unsettled(quorum, :third_named_other),
          else: own(quorum, :winner, :other_disproven)

      lane_wrong? and wins?(quorum, blocks, :b) ->
        if refuted?(quorum, :b),
          do: refuse(:third_named_other),
          else: {:finish, {:attempt, peer_id}, :winner, :winner, :other_disproven}

      lane_wrong? or (one_sided?(blocks) and peer_wrong?) ->
        refuse(:unsettled)

      one_sided?(blocks) ->
        case behind(quorum) do
          :none -> refuse(gap(quorum, :unsettled))
          from -> own(quorum, :winner, {:unavailable, {:behind, from}})
        end

      true ->
        undecided(quorum, blocks)
    end
  end

  # Whether receipts disprove the other side at every difference and, where only the other side
  # has rows, hold no matching log. An unread block is no difference for the lane, but the peer
  # replaces the lane only where receipts matched the peer or disproved the lane.
  defp wins?(%{proof: proof}, blocks, side) do
    proven = by_block(proof, %{})

    :lists.all(
      fn {number, kind} ->
        {lane, peer} = Map.get(proven, number, {:unasked, :unasked})
        {winner, loser} = if side == :a, do: {lane, peer}, else: {peer, lane}

        case kind do
          :unread -> loser == :contradicted or side == :a or winner == :matched
          {_one_sided, _side} -> loser == :contradicted and winner == :matched
          _rows_on_both -> loser == :contradicted
        end
      end,
      blocks
    )
  end

  defp one_sided?(blocks),
    do:
      :lists.any(
        fn {_number, kind} -> kind not in [:content, :fork, :unread, :order] end,
        blocks
      )

  defp refuted?(%{proof: {:done, _, _, _, sides}}, side) do
    %{refuted: refuted} = Map.fetch!(sides, side)
    refuted != []
  end

  # The lane is not disproven, no answer won, and either both have rows in every differing block or
  # all of them are unread. Only the lane is served: settled when the proof matched both sides on
  # every unread difference, and otherwise marked unsettled where a third instance's evidence or
  # another operator's header backs it. A block where either side has rows its receipts cannot judge
  # settles for neither side: when every difference is one, the lane is served uncompared, and
  # otherwise nothing backs it.
  defp undecided(%{proof: proof} = quorum, blocks) do
    {:done, chosen, lane, peer, %{a: %{beyond: beyond_a}, b: %{beyond: beyond_b}}} = proof
    whole = length(chosen) == length(blocks)

    beyond =
      :lists.filter(fn {number, _kind} -> :lists.member(number, beyond_a ++ beyond_b) end, chosen)

    backed? = third?(quorum, blocks) or corroborated?(quorum, :a) or backed?(quorum)

    cond do
      whole and beyond != [] and length(beyond) == length(chosen) ->
        own(quorum, :winner, {:unavailable, :beyond_receipts})

      whole and beyond == [] and matched?(lane) and matched?(peer) and unread?(blocks) ->
        own(quorum, :winner, :settled)

      whole and beyond == [] and backed? ->
        own(quorum, :winner, {:unavailable, :unsettled})

      unread?(blocks) ->
        own(quorum, :winner, {:unavailable, :unread})

      true ->
        unsettled(quorum, :unsettled)
    end
  end

  # The lane, matched on every differing block by evidence a third instance supplied, where the
  # peer was matched on none and neither its rows nor its own header named another block. That
  # evidence shows the lane's rows belong to a real block, not that the block is canonical.
  defp third?(%{proof: {:done, chosen, lane, peer, sides}}, blocks) do
    %{third: third, b: %{forked: forked}} = sides

    matched?(lane) and not :lists.member(:matched, peer) and
      :lists.all(
        fn {number, kind} ->
          kind != :fork and kind != :unread and :lists.member(number, third) and
            not :lists.member(number, forked)
        end,
        chosen
      ) and length(chosen) == length(blocks)
  end

  # The lane is backed where another operator's header named the block its rows name at every
  # difference. Nothing backs the peer.
  defp backed?(%{proof: {:done, chosen, _lane, _peer, %{a: %{backed: backed}}}}) do
    :lists.all(fn {number, _kind} -> :lists.member(number, backed) end, chosen)
  end

  # Sides that name different blocks are told apart by one third instance: a side whose rows
  # matched evidence of the block they name at every differing height, where that instance's
  # header by number named the same block at each, when the rows name different blocks or
  # either side's own header named a block other than the evidence's. Each height is resolved on
  # its own: where that instance named the other side's block too, the sides differ in what the
  # proof does not authenticate, and the dispute stays.
  defp corroborated?(%{proof: {:done, chosen, _lane, _peer, sides}}, side) do
    %{bound: bound, corroborated: third} = Map.fetch!(sides, side)
    %{corroborated: also} = Map.fetch!(sides, other(side))
    %{forked: forked_a} = Map.fetch!(sides, :a)
    %{forked: forked_b} = Map.fetch!(sides, :b)

    fork? =
      forked_a != [] or forked_b != [] or
        :lists.any(fn {_number, kind} -> kind == :fork end, chosen)

    fork? and
      :lists.all(
        fn {number, _kind} ->
          :lists.member(number, bound) and :lists.member(number, third) and
            not :lists.member(number, also)
        end,
        chosen
      )
  end

  # The first block of the lane's tail when a finished proof shows the peer has not reached it:
  # every difference is a block after the peer's last where only the lane has rows, the peer's head,
  # fresh when its attempt was sent, is below the first, its own provider returned no header there,
  # and no header the proof read says otherwise.
  defp behind(%{compared: {:differ, [{from, _} | _] = blocks, :b}, peer: peer} = quorum) do
    {:answer, _, _, _, head} = peer

    %{a: %{forked: forked, refuted: refuted}, b: %{missing: missing, reached: reached}} =
      read(quorum)

    if tail?(blocks, :a) and is_integer(head) and head < from and forked == [] and
         refuted == [] and :lists.member(from, missing) and
         not :lists.any(fn number -> number >= from end, reached),
       do: from,
       else: :none
  end

  defp behind(_quorum), do: :none

  defp read(%{proof: {:done, _, _, _, sides}}), do: sides

  defp other(:a), do: :b
  defp other(:b), do: :a

  defp matched?(values), do: :lists.all(fn value -> value == :matched end, values)

  # The first block of a cut-short side's missing tail goes first: the short side's own header
  # there can show it isn't behind. Observed differences go before unread blocks.
  defp choose(blocks, cut, most) do
    first = tail_start(blocks, cut)
    rest = :lists.filter(fn block -> not :lists.member(block, first) end, blocks)
    observed = :lists.filter(fn {_number, kind} -> kind != :unread end, rest)
    unread = :lists.filter(fn {_number, kind} -> kind == :unread end, rest)
    :lists.sublist(first ++ observed ++ unread, most)
  end

  defp tail_start(_blocks, :none), do: []

  defp tail_start(blocks, short) do
    long = if short == :a, do: :b, else: :a

    case :lists.search(fn {_number, kind} -> kind == {:only, long} end, blocks) do
      {:value, block} -> [block]
      false -> []
    end
  end

  defp unread?(blocks), do: :lists.all(fn {_number, kind} -> kind == :unread end, blocks)

  # A dispute over a missing tail whose short side's own provider returned no header where the
  # tail starts is reported as `:header_gap`.
  defp gap(%{compared: {:differ, [{from, _} | _] = blocks, short}} = quorum, reason)
       when short in [:a, :b] do
    %{missing: missing} = Map.fetch!(read(quorum), short)

    if tail?(blocks, other(short)) and :lists.member(from, missing),
      do: :header_gap,
      else: reason
  end

  defp gap(_quorum, reason), do: reason

  defp tail?(blocks, side),
    do: :lists.all(fn {_number, kind} -> kind == {:only, side} end, blocks)

  defp unsettled(%{settings: %{on_dispute: :error}}, reason), do: refuse(reason)
  defp unsettled(quorum, reason), do: own(quorum, :winner, {:disputed, reason})

  defp refuse(reason),
    do: {:finish, {:local, :log_disputed}, :winner, :log_disputed, {:disputed, reason}}

  # The lane's own reply: its accepted answer, or the error its walk chose.
  defp own(%{lane: {:answer, id, _, _, _}, ending: ending}, cancel, verdict),
    do: {:finish, {:attempt, id}, cancel, ending, verdict}

  defp own(%{lane: {:failed, %{reply: reply, ending: ending}}}, cancel, verdict),
    do: {:finish, reply, cancel, ending, verdict}
end
