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
  served with the comparison unavailable. When the proof is late or inconclusive and every
  difference is a block only the lane holds rows in, the lane's answer holds everything the
  peer's does and is served as `{:unavailable, :proof_late}` or `{:unavailable, :unsettled}`.
  An answer proven wrong is never served outside
  observation, so two contradicted answers end in an error. Whether an unresolved disagreement
  returns an error or serves the lane's answer marked is `on_dispute`: `:error` or
  `:serve_marked`. With `observe: true` the lane's own reply is always served and the verdict
  is still computed; the reply and its time differ from the lane alone only by the wait after
  an accepted answer, so a lane error ends the request at once with `{:unavailable, :lane_failed}`.
  Waits and proofs end 50 ms before the request deadline. A lane error the lane alone would
  return at once ends the request at once with that error and cancels the peer; after any other
  lane failure the peer's answer is awaited until its deadline and served.

  Verdicts: `:agreed`; `:settled` when every difference is `:unread` and the proof matched both
  sides on all of them; `:other_disproven`, or `{:other_disproven, from}` when the shorter
  side's tail from `from` went uncompared, when the proof contradicted only the other side, and
  `{:other_disproven, from | nil, :proof_late}` when that proof was cut at its deadline;
  `{:disputed, :both_disproven | :unsettled | :proof_late | :third_named_other | :header_gap}`;
  `{:unavailable, reason}`; and `:none` when there is no answer to settle.

  The lane's answer is given up only when receipts disprove it, which the shell's proof reports
  as a contradiction, or when its own provider shows it lacks the block (behind).
  A third instance naming the peer's block is no proof against the lane, since in a reorg every
  lagging provider holds the same abandoned block. The lane is served as
  `{:unavailable, :unsettled}` when another operator backs it: one instance of a third operator,
  by its header by number, named the lane's block, and not the peer's, at every differing
  height, the lane's rows matching evidence of that block at each, or a header of another
  operator, the peer's own included, named the block the lane's rows name at every difference
  but those where only the lane has rows (`backed`). That is agreement, not proof. Nothing backs
  the peer.

  A contradicted answer is ruled out before lag is considered: two contradicted answers end in an
  error, and one is never served outside observation, whichever side is short. The side left is
  served over a contradicted one only when no instance of a third operator, by its header by
  number, named a block at a differing height that the side's rows are not of: rows bound to or
  naming another hash, or rows its evidence contradicts. With evidence against both sides the
  verdict is `{:disputed, :third_named_other}`. A third header that is late or absent is evidence
  against no one.

  When neither side is contradicted and neither is behind, the peer is never served. The lane is
  served as `{:unavailable, :unsettled}` when the proof covered every observed difference,
  matched the lane on each differing block with evidence the proof attributes to an instance
  that answered neither side, and matched the peer nowhere, unless the peer's rows or own header
  named another block. Matching receipts show rows belong to a real block, not that the block is
  canonical. Two answers the proof both matched stay disputed. A block where either side has
  rows its receipts cannot judge, past its last receipt or in a block its bloom rules out,
  settles for neither side: when every observed difference is such a
  block, the lane's answer is served as `{:unavailable, :beyond_receipts}`, and otherwise the
  dispute stays.

  A side whose only difference is a missing tail, from block `from` on, is behind rather than in
  dispute when its own provider lacks `from`: its own header read in the proof found no such
  block, or its tracked head, fresh when its attempt was sent, is below it. Two calls to one
  provider can land on machines a block apart, so a null header shows lag only when nothing
  known contradicts it: a fresh head at or above `from`, or a header that provider returned at
  or above `from`, rules lag out, and a dispute that lag would otherwise have settled is
  reported as `{:disputed, :header_gap}`. The tail from `from` on
  was never compared, so between two answers the proof contradicted nowhere the verdict is
  `{:unavailable, {:behind, from}}`: the longer is served when the proof matched it on `from`
  and no third instance's header named another block at `from`, and the lane's answer
  otherwise. That match chooses the answer; it does not extend the comparison. When the shorter answer is contradicted, the longer is served as
  `{:other_disproven, from}`. When the longer answer is contradicted and the lane is short, the
  lane's answer is served as `{:unavailable, {:behind, from}}`; when the lane is the longer,
  contradicted side, the peer's short answer is known incomplete and the request ends in the
  dispute error.
  """

  alias LassoCore.LogCompare

  @margin_us 50_000

  @type settings :: %{
          required(:wait_us) => pos_integer(),
          required(:proof_us) => pos_integer(),
          required(:prove_max) => pos_integer(),
          required(:on_dispute) => :error | :serve_marked,
          required(:observe) => boolean(),
          optional(:extend_us) => pos_integer()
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
  def new(
        %{wait_us: wait, proof_us: proof, prove_max: most, on_dispute: dispute, observe: observe} =
          settings
      )
      when is_integer(wait) and wait > 0 and is_integer(proof) and proof > 0 and
             is_integer(most) and most > 0 and dispute in [:error, :serve_marked] and
             observe in [true, false] do
    true = extension?(settings, proof)

    %{
      settings: settings,
      range: :none,
      lane: :open,
      peer: {:unavailable, :not_sent},
      wait_until_us: :none,
      compared: :none,
      proof: :none,
      proof_from_us: :none,
      extended: false,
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
  whose own header read found no block (`facts.missing`) or a header (`facts.reached`); a
  failed read proves neither. `facts.cut` is true when the proof ran to its deadline with a read
  not back in time; a disagreement it leaves unsettled is then `:proof_late`, and an answer served
  over a disproven one says so.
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
      cut: Map.get(facts, :cut) == true,
      changed: false
    }

    done(quorum, blocks, lane, peer, sides)
  end

  def proven(%{proof: {:pending, blocks, _}} = quorum, _result) do
    unproven = :lists.map(fn _block -> :unproven end, blocks)
    sides = %{a: no_facts(), b: no_facts(), third: [], cut: false, changed: false}
    done(quorum, blocks, unproven, unproven, sides)
  end

  # A second reading adds to the first: what either found stays a fact. A block proven matched in
  # one and contradicted in the other, or a third instance's header by number that named a side's
  # block in one and another block in the other, marks the proof `changed`.
  defp done(%{extended: {lane0, peer0, sides0}} = quorum, blocks, lane, peer, sides) do
    %{a: a0, b: b0, third: third0} = sides0
    %{a: a, b: b, third: third} = sides
    a = merge_facts(a0, a)
    b = merge_facts(b0, b)

    changed =
      conflict?(lane0, lane) or conflict?(peer0, peer) or both?(a) or both?(b)

    sides = %{sides | a: a, b: b, third: union(third0, third), changed: changed}
    lane = merge_verdicts(lane0, lane)
    peer = merge_verdicts(peer0, peer)
    %{quorum | proof: {:done, blocks, lane, peer, sides}}
  end

  defp done(quorum, blocks, lane, peer, sides),
    do: %{quorum | proof: {:done, blocks, lane, peer, sides}}

  defp merge_facts(first, second),
    do:
      :lists.foldl(
        fn key, acc ->
          Map.put(acc, key, union(Map.fetch!(first, key), Map.fetch!(second, key)))
        end,
        second,
        Map.keys(second)
      )

  defp union(first, second),
    do: first ++ :lists.filter(fn number -> not :lists.member(number, first) end, second)

  defp merge_verdicts([first | firsts], [second | seconds]),
    do: [merge_verdict(first, second) | merge_verdicts(firsts, seconds)]

  defp merge_verdicts([], []), do: []

  defp merge_verdict(:unproven, second), do: second
  defp merge_verdict(first, :unproven), do: first
  defp merge_verdict(_first, :contradicted), do: :contradicted
  defp merge_verdict(first, _second), do: first

  defp conflict?([first | firsts], [second | seconds]),
    do:
      {first, second} in [{:matched, :contradicted}, {:contradicted, :matched}] or
        conflict?(firsts, seconds)

  defp conflict?([], []), do: false

  defp both?(%{corroborated: corroborated, refuted: refuted}),
    do: :lists.any(fn number -> :lists.member(number, refuted) end, corroborated)

  # Per side, the blocks its own provider answered with no header (`missing`), with a header
  # (`reached`) or with a header naming another block (`forked`), those where a third instance's
  # header named a block other than the evidence's (`contested`), those whose rows matched
  # evidence of the block they name (`bound`), those where one third instance's header by number
  # named that same block (`corroborated`) or a block the side's rows are not of (`refuted`),
  # those where a header of another operator than the side's, a third instance's or the other
  # side's own, named the block its rows name (`backed`), and those where it has rows the block's
  # receipts cannot judge (`beyond`).
  defp side_facts(facts, side),
    do: %{
      missing: numbers(facts, :missing, side),
      reached: numbers(facts, :reached, side),
      forked: numbers(facts, :forked, side),
      contested: numbers(facts, :contested, side),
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
      contested: [],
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

  def decide(%{lane: {:failed, %{cancel: cancel}}, settings: %{observe: true}} = quorum, _, _),
    do: {quorum, own(quorum, cancel, {:unavailable, :lane_failed})}

  def decide(%{lane: {:failed, %{terminal: true, cancel: cancel}}} = quorum, _now_us, _dl),
    do: {quorum, own(quorum, cancel, {:unavailable, :lane_failed})}

  def decide(%{lane: {:failed, lane}, peer: peer} = quorum, now_us, deadline_us) do
    %{cancel: cancel, ending: ending, sent: sent} = lane

    case peer do
      {:answer, id, _, _, _} when ending == :deadline ->
        {quorum, reply(quorum, {:attempt, id}, cancel, :deadline, {:unavailable, :deadline})}

      {:answer, id, _, _, _} ->
        {quorum, reply(quorum, {:attempt, id}, cancel, :winner, {:unavailable, :lane_failed})}

      :pending when ending != :deadline and now_us < deadline_us ->
        {quorum, :hold}

      :pending ->
        {quorum, own(quorum, :deadline, :none)}

      {:failed, id} when not sent ->
        {quorum, reply(quorum, {:held, id, :as_is}, cancel, :winner, :none)}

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
      quorum = %{quorum | proof: {:pending, chosen, until}, proof_from_us: now_us}
      {quorum, {:prove, chosen, until}}
    end
  end

  def decide(%{compared: {:differ, blocks, _}, proof: {:pending, _, until}} = quorum, now, _) do
    if now >= until,
      do: {quorum, late(quorum, blocks)},
      else: {quorum, {:hold, until}}
  end

  def decide(%{proof: {:done, _, _, _, %{changed: true}}} = quorum, _now_us, _deadline_us),
    do: {quorum, refuse(quorum, :unsettled)}

  def decide(
        %{compared: {:differ, blocks, _}, proof: {:done, chosen, lane, peer, _}} = quorum,
        now_us,
        deadline_us
      ) do
    action = settle(quorum, blocks, chosen, lane, peer)

    case extension(quorum, action, now_us, deadline_us) do
      {:extend, until} ->
        %{proof: {:done, _, _, _, sides}} = quorum
        quorum = %{quorum | proof: {:pending, chosen, until}, extended: {lane, peer, sides}}
        {quorum, {:prove, chosen, until}}

      :none ->
        {quorum, action}
    end
  end

  defp extension?(%{extend_us: extend_us}, proof_us) when is_integer(extend_us),
    do: extend_us > proof_us

  defp extension?(%{extend_us: _invalid}, _proof_us), do: false
  defp extension?(_settings, _proof_us), do: true

  # With `extend_us` set, a proof that ended at its deadline with reads still out, whose answers
  # would end in the dispute error, is read once more, until `extend_us` after the first proof
  # began and never within the margin of the request's deadline. Anything the proof's facts let
  # be served is served on the first proof's schedule.
  defp extension(
         %{settings: %{extend_us: extend}, extended: false, proof_from_us: from, proof: proof},
         {:finish, {:local, :log_disputed}, _cancel, _ending, _verdict},
         now_us,
         deadline_us
       )
       when is_integer(extend) and is_integer(from) do
    until = min(from + extend, deadline_us - @margin_us)

    case proof do
      {:done, _, _, _, %{cut: true}} when until > now_us -> {:extend, until}
      _settled -> :none
    end
  end

  defp extension(_quorum, _action, _now_us, _deadline_us), do: :none

  defp late(quorum, blocks) do
    case behind(quorum) do
      {_short, from} -> own(quorum, :winner, {:unavailable, {:behind, from}})
      :none -> dispute(quorum, blocks, :proof_late)
    end
  end

  # One contradicted block disproves its side, and an answer proven wrong is served only under
  # observation. Disproven answers are ruled out first, whichever side lags; lag only chooses
  # between the answers left. The side left is served over a disproven one only when no third
  # instance's header named, at a differing height, a block its rows are not of: with evidence
  # against both sides, the dispute stays.
  defp settle(%{peer: {:answer, peer_id, _, _, _}} = quorum, blocks, chosen, lane, peer) do
    case {:lists.member(:contradicted, lane), :lists.member(:contradicted, peer), behind(quorum)} do
      {true, true, _} ->
        refuse(quorum, :both_disproven)

      {false, true, {:a, from}} ->
        own(quorum, :winner, {:unavailable, {:behind, from}})

      {false, true, lag} ->
        if refuted?(quorum, :a),
          do: unsettled(quorum, :third_named_other),
          else: own(quorum, :winner, disproven(quorum, lag))

      {true, false, {:b, _from}} ->
        refuse(quorum, undecided_reason(quorum))

      {true, false, lag} ->
        if refuted?(quorum, :b),
          do: refuse(quorum, :third_named_other),
          else: reply(quorum, {:attempt, peer_id}, :winner, :winner, disproven(quorum, lag))

      {false, false, {short, from}} ->
        lag(quorum, short, from, if(short == :a, do: peer, else: lane), chosen)

      {false, false, :none} ->
        undecided(quorum, blocks, length(chosen) == length(blocks), lane, peer)
    end
  end

  # A proof cut at its deadline may have left out the third header that refutes the side left,
  # so the answer says the proof was late.
  defp disproven(%{proof: {:done, _, _, _, %{cut: true}}}, lag),
    do: {:other_disproven, from(lag), :proof_late}

  defp disproven(_quorum, {_short, from}), do: {:other_disproven, from}
  defp disproven(_quorum, :none), do: :other_disproven

  defp from({_short, from}), do: from
  defp from(:none), do: nil

  defp refuted?(%{proof: {:done, _, _, _, sides}}, side) do
    %{refuted: refuted} = Map.fetch!(sides, side)
    refuted != []
  end

  # Neither answer is disproven nor behind: only the lane is served, settled when the proof
  # matched both sides on every unread difference, and otherwise marked unsettled where a third
  # instance's evidence or another operator's header backs it. A block where either side has rows
  # its receipts cannot judge settles for neither side: when every difference is one, the lane is
  # served uncompared, and otherwise the dispute stays.
  defp undecided(%{proof: proof} = quorum, blocks, whole, lane, peer) do
    {:done, chosen, _lane, _peer, %{a: %{beyond: beyond_a}, b: %{beyond: beyond_b}}} = proof

    beyond =
      :lists.filter(fn {number, _kind} -> :lists.member(number, beyond_a ++ beyond_b) end, chosen)

    cond do
      whole and beyond != [] and length(beyond) == length(chosen) ->
        own(quorum, :winner, {:unavailable, :beyond_receipts})

      beyond != [] ->
        dispute(quorum, blocks, undecided_reason(quorum))

      whole and matched?(lane) and matched?(peer) and unread?(blocks) ->
        own(quorum, :winner, :settled)

      whole and (third?(quorum, blocks) or corroborated?(quorum, :a) or backed?(quorum)) ->
        own(quorum, :winner, {:unavailable, :unsettled})

      true ->
        dispute(quorum, blocks, undecided_reason(quorum))
    end
  end

  # A proof that ended at its deadline with reads still out reports the disagreement it could
  # not settle as late, not as unsettled.
  defp undecided_reason(%{proof: {:done, _, _, _, %{cut: true}}}), do: :proof_late
  defp undecided_reason(_quorum), do: :unsettled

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
  # difference but those where only the lane has rows. Nothing backs the peer.
  defp backed?(%{proof: {:done, chosen, _lane, _peer, %{a: %{backed: backed}}}}) do
    backed != [] and
      :lists.all(
        fn {number, kind} -> kind == {:only, :a} or :lists.member(number, backed) end,
        chosen
      )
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

  # Neither answer is disproven: the longer is served when the proof matched it where the short
  # side stops and no third instance's header named another block there, and the lane's
  # otherwise. Either way the tail from `from` on went uncompared.
  defp lag(
         %{proof: {:done, _, _, _, %{a: %{contested: contested}}}} = quorum,
         short,
         from,
         long,
         chosen
       ) do
    verdict = {:unavailable, {:behind, from}}

    if short == :a and :lists.nth(index(chosen, from), long) == :matched and
         not :lists.member(from, contested),
       do: served_peer(quorum, verdict),
       else: own(quorum, :winner, verdict)
  end

  # The side cut short and the first block it lacks, when every difference is a block only the
  # other side holds and the short side's own provider is known not to have the first of them.
  defp behind(quorum) do
    case lag_of(quorum) do
      {:behind, short, from} -> {short, from}
      _other -> :none
    end
  end

  # The short side of a missing tail, as `{:behind, side, from}` when its own provider lacks
  # `from`, or `{:gap, side, from}` when its own header read found no block at `from` but its
  # fresh head or a header it returned at or above `from` shows the provider has it there.
  defp lag_of(%{compared: {:differ, [{from, _} | _] = blocks, short}} = quorum)
       when short in [:a, :b] do
    long = other(short)

    if :lists.all(fn {_number, kind} -> kind == {:only, long} end, blocks),
      do: {lacks(quorum, short, from), short, from},
      else: :none
  end

  defp lag_of(_quorum), do: :none

  # A null own header at `from` shows lag unless something already known says the provider has
  # the block: a tracked head at or above it, fresh when the attempt was sent, or a header its
  # provider returned at or above it. Without a null header, only a fresh head below `from` does.
  defp lacks(%{proof: proof} = quorum, side, from) do
    head =
      case Map.fetch!(quorum, if(side == :a, do: :lane, else: :peer)) do
        {:answer, _, _, _, head} -> head
        _none -> :unknown
      end

    %{missing: absent, reached: reached} =
      case proof do
        {:done, _, _, _, sides} -> Map.fetch!(sides, side)
        _not_done -> no_facts()
      end

    has? =
      (is_integer(head) and head >= from) or :lists.any(fn number -> number >= from end, reached)

    cond do
      has? and :lists.member(from, absent) -> :gap
      has? -> :reached
      :lists.member(from, absent) or is_integer(head) -> :behind
      true -> :unknown
    end
  end

  defp served_peer(%{peer: {:answer, id, _, _, _}} = quorum, verdict),
    do: reply(quorum, {:attempt, id}, :winner, :winner, verdict)

  defp index(chosen, number), do: index(chosen, number, 1)
  defp index([{number, _} | _], number, at), do: at
  defp index([_ | rest], number, at), do: index(rest, number, at + 1)

  defp other(:a), do: :b
  defp other(:b), do: :a

  defp matched?(values), do: :lists.all(fn value -> value == :matched end, values)

  # The first block of a cut-short side's missing tail goes first: one proven block there
  # disproves the short side. Observed differences go before unread blocks.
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

  # Unread blocks are no disagreement: the digest could not tell whether their rows differ. A
  # check that did not finish takes no answer away: when every difference is a block only the
  # lane holds rows in, the lane's answer holds everything the peer's does and is served with the
  # comparison unavailable.
  defp dispute(quorum, blocks, reason) do
    cond do
      unread?(blocks) -> own(quorum, :winner, {:unavailable, :unread})
      lane_holds_all?(blocks) -> own(quorum, :winner, {:unavailable, reason})
      true -> unsettled(quorum, gap(quorum, reason))
    end
  end

  # A dispute that a null own header would have made lag, had nothing shown its provider has the
  # block, is reported as `:header_gap`.
  defp gap(quorum, reason) do
    case lag_of(quorum) do
      {:gap, _side, _from} -> :header_gap
      _other -> reason
    end
  end

  defp lane_holds_all?(blocks),
    do: :lists.all(fn {_number, kind} -> kind == {:only, :a} end, blocks)

  defp unsettled(%{settings: %{on_dispute: :error}} = quorum, reason), do: refuse(quorum, reason)
  defp unsettled(quorum, reason), do: own(quorum, :winner, {:disputed, reason})

  defp refuse(%{settings: %{observe: false}}, reason),
    do: {:finish, {:local, :log_disputed}, :winner, :log_disputed, {:disputed, reason}}

  defp refuse(quorum, reason), do: own(quorum, :winner, {:disputed, reason})

  defp reply(%{settings: %{observe: true}} = quorum, _reply, cancel, _ending, verdict),
    do: own(quorum, cancel, verdict)

  defp reply(_quorum, reply, cancel, ending, verdict),
    do: {:finish, reply, cancel, ending, verdict}

  # The lane's own reply: its accepted answer, or the error its walk chose.
  defp own(%{lane: {:answer, id, _, _, _}, ending: ending}, cancel, verdict),
    do: {:finish, {:attempt, id}, cancel, ending, verdict}

  defp own(%{lane: {:failed, %{reply: reply, ending: ending}}}, cancel, verdict),
    do: {:finish, reply, cancel, ending, verdict}
end
