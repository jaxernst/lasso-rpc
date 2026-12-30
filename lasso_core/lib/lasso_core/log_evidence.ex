defmodule LassoCore.LogEvidence do
  @moduledoc """
  Which `eth_getLogs` answers are checked against block evidence, and the verdict on one.

  A request is covered when its filter names one block by hash, or a numeric range of at most
  two blocks, and `LassoCore.LogProof` can read its criteria. Every other request is
  served as before with an unverified reason.

  Evidence for a requested block is a block `LassoCore.LogProof` verified, a verified header
  whose bloom rules the filter out, or the reason there is none. A verified header only proves
  the block with its own hash, so evidence counts only when its hash or number is the one the
  request names. The answer is then compared with every requested block at once. A bloom only
  confirms an empty answer: rows in a block whose only evidence is its header leave the answer
  unverified, as do rows past the block's last receipt, which its receipts root does not
  commit. Rows naming another hash at a requested height are a possible honest fork, judged by
  the receipts of the block they name, which `named_blocks/3` lists. Logs missing from a
  numbered block the answer returned no rows for may come from another block at that height, so
  they refuse the answer only once its own upstream's header names the evidence's block:
  `to_confirm/5` names those blocks and `confirmed/2` gives the verdict. No header proves logs
  wrong; only receipts do. Only a contradiction rejects the answer.
  """

  alias LassoCore.{LogCompare, LogFilter, LogProof}

  @max_span 2
  @failed_ttl_us 10_000_000

  # The route's own doing: an error answer, an unreadable one, a header for another block,
  # evidence that does not hash to what it claims, or reads that outlast the route's time. A
  # format Lasso cannot read fails on every source and is not one source's fault.
  @route_faults [
    :evidence_late,
    :evidence_error,
    :unreadable_evidence,
    :evidence_mismatch,
    :malformed_header,
    :header_hash_missing,
    :header_hash_mismatch,
    :malformed_receipts,
    :receipts_root_mismatch
  ]

  @type selector :: {:hash, <<_::256>>} | {:number, non_neg_integer()}
  @type evidence ::
          {:verified, LogProof.block()}
          | {:ruled_out, LogProof.header()}
          | {:unverified, atom()}
  @type verdict :: :matched | {:contradicted, atom()} | {:unverified, atom()}
  @type basis :: :independent | :same_source | :none
  @type finding :: %{verdict: verdict(), basis: basis(), blocks: [<<_::256>>]}
  @type facts :: %{
          completeness: :verified | :unverified,
          log_contents: :verified | :unverified,
          basis: basis(),
          blocks: [<<_::256>>]
        }

  @doc """
  The blocks a logs request's params name, or why it is not checked. `LogProof.span/1` reads
  the criteria through `LassoCore.LogFilter`, as strictly as a proof needs.
  """
  @spec coverage(term()) :: {:covered, [selector()], map()} | {:uncovered, atom()}
  def coverage([criteria]) when is_map(criteria) do
    case LogProof.span(criteria) do
      {:ok, {:hash, hash}} ->
        {:covered, [{:hash, hash}], criteria}

      {:ok, {:range, from, to}} when to - from < @max_span ->
        {:covered, numbers(from, to, []), criteria}

      {:ok, {:range, _from, _to}} ->
        {:uncovered, :span_too_wide}

      {:unverified, reason} ->
        {:uncovered, reason}
    end
  end

  def coverage(_params), do: {:uncovered, :unsupported_filter}

  defp numbers(from, to, acc) when to < from, do: acc
  defp numbers(from, to, acc), do: numbers(from, to - 1, [{:number, to} | acc])

  @doc "Whether a verified header or block is the one a selector names."
  @spec names?(selector(), term()) :: boolean()
  def names?({:hash, hash}, %{hash: hash}), do: true
  def names?({:number, number}, %{number: number}), do: true
  def names?(_selector, _header), do: false

  @doc """
  The order a fetch reads evidence routes in, each route given as its instance with when its last
  read failed, or `nil`: the routes other than the answering one in the given order, then the
  answering one, then every route that failed within ten seconds, in the given order. Some
  upstreams fail every evidence read, so without this they would take a fetch's two routes again
  and again.
  """
  @spec source_order([{term(), integer() | nil}], term(), integer()) :: [term()]
  def source_order(routes, answering, now_us) do
    :lists.flatmap(
      fn place -> placed(place, routes, answering, now_us) end,
      [:other, :answering, :failed]
    )
  end

  @doc "Whether a route whose last read failed at `at_us`, or `nil`, still counts as failed."
  @spec failed_since?(integer() | nil, integer()) :: boolean()
  def failed_since?(at_us, now_us), do: is_integer(at_us) and now_us - at_us <= @failed_ttl_us

  defp placed(place, routes, answering, now_us) do
    :lists.flatmap(
      fn {id, at_us} ->
        if place(id == answering, failed_since?(at_us, now_us)) == place, do: [id], else: []
      end,
      routes
    )
  end

  defp place(_answering?, true), do: :failed
  defp place(true, false), do: :answering
  defp place(false, false), do: :other

  @doc """
  Whether a route's evidence reads count as failed for `source_order/3`, given how they ended and
  whether they ended within the request's wait: `true` when the upstream answered with an error,
  something unreadable or evidence that does not verify, when the reads outlasted the route's
  time, or when evidence came after the wait; `false` for evidence within the wait; `nil` when
  Lasso itself refused or lost the read, or the block has no evidence there yet, which says
  nothing about the route.
  """
  @spec failed?(evidence() | {:header, term()}, boolean()) :: boolean() | nil
  def failed?({:unverified, reason}, _in_time) when reason in @route_faults, do: true
  def failed?({:unverified, _reason}, _in_time), do: nil
  def failed?(_evidence, in_time), do: not in_time

  @doc "Whether every requested block has evidence or a reason it has none."
  @spec settled?([selector()], %{optional(selector()) => evidence()}) :: boolean()
  def settled?(selectors, evidence),
    do: :lists.all(fn selector -> Map.has_key?(evidence, selector) end, selectors)

  @doc """
  The verdict on decoded `rows` for the covered `selectors`, given the evidence for each. A row
  marked `:repeated` held a key twice and is judged on each key's last value: a contradiction
  stands, and a match is `malformed_answer`, since clients that keep the first value read
  another row.
  """
  @spec judge(
          [selector()],
          %{optional(selector()) => evidence()},
          map(),
          term(),
          :request | :proven
        ) :: verdict()
  def judge(selectors, evidence, filter, rows, scope \\ :request) do
    {missing?, whole} =
      case blocks(selectors, evidence, []) do
        {:ok, blocks} -> {false, compared(blocks, evidence, filter, rows, scope)}
        {:unverified, _reason} = unverified -> {true, unverified}
      end

    case selectors do
      [_, _ | _] when is_list(rows) ->
        heights = heights(selectors, evidence, filter, rows)
        malformed = ranked({:unverified, :malformed_answer}, [])

        # Missing evidence says nothing about the answer, so a row that does not read comes first.
        if missing? and :lists.member(malformed, heights),
          do: first_ranked([malformed | heights]),
          else: first_ranked([ranked(whole, []) | heights])

      _one ->
        whole
    end
  end

  defp compared(blocks, evidence, filter, rows, scope) do
    {committed, reason} = committed(rows, evidence)
    reason = reason || if(repeated?(rows), do: :malformed_answer)

    case verdict(LogProof.compare(blocks, filter, committed, scope)) do
      :matched when reason != nil -> {:unverified, reason}
      verdict -> verdict
    end
  end

  # Each requested block is judged on its own evidence and its own rows, whatever the other
  # block's evidence, and the range takes the first verdict in this order: a contradiction, a row
  # naming another block, a log missing where the answer has no row (which its own upstream's
  # header must confirm), a row that does not read, missing evidence, a match. The whole answer is
  # judged too when every block's evidence is in hand, for rows outside the blocks and their order
  # across them.
  defp heights(selectors, evidence, filter, rows) do
    :lists.map(
      fn selector ->
        case Map.get(evidence, selector) do
          {kind, %{number: number}} = found when kind in [:verified, :ruled_out] ->
            hash = evidence_hash(found)
            in_block = in_block(rows, number, others(Map.values(evidence), hash))
            verdict = at_height(selector, found, filter, in_block)

            if verdict == {:contradicted, :missing} and
                 unplaced?(rows, number, hash, evidence) and
                 only_missing?(found, filter, in_block),
               do: ranked({:unverified, :malformed_answer}, in_block),
               else: ranked(verdict, in_block)

          found ->
            ranked(judge([selector], %{selector => found}, filter, [], :proven), [])
        end
      end,
      selectors
    )
  end

  # The rows at the number, without any that names no single block and has the other's hash: that
  # hash is no fork here.
  defp in_block(rows, number, others) do
    :lists.filter(
      fn row ->
        row_number(row) == {:ok, number} and
          not (:lists.member(row_hash(row), others) and ambiguous?(row))
      end,
      rows
    )
  end

  # A log is not shown to be missing while an unreadable row may be it, unless the rows that do
  # read, and that the receipts judge, are wrong by themselves.
  defp only_missing?({:verified, block} = found, filter, in_block) do
    {committed, _reason} = committed(in_block, %{found: found})

    case LogProof.compare([block], filter, committed, :proven) do
      {:contradicted, :missing, %{altered: 0, extra: 0}} -> true
      _wrong -> false
    end
  end

  defp only_missing?(_found, _filter, _in_block), do: false

  # A row at the block names another one there only by a hash that reads; one that does not is
  # judged as a malformed row.
  defp at_height(selector, found, filter, in_block) do
    hash = evidence_hash(found)

    if :lists.any(fn row -> row_hash(row) not in [{:ok, hash}, :error] end, in_block),
      do: {:unverified, :different_block},
      else: judge([selector], %{selector => found}, filter, in_block, :proven)
  end

  defp ranked({:contradicted, :missing} = verdict, []), do: {2, verdict}
  defp ranked({:contradicted, _reason} = verdict, _rows), do: {0, verdict}
  defp ranked({:unverified, :different_block} = verdict, _rows), do: {1, verdict}
  defp ranked({:unverified, _reason} = verdict, _rows), do: {3, verdict}
  defp ranked(:matched, _rows), do: {4, :matched}

  defp first_ranked([first | rest]) do
    {_rank, verdict} =
      :lists.foldl(
        fn {rank, _} = next, {best, _} = kept -> if rank < best, do: next, else: kept end,
        first,
        rest
      )

    verdict
  end

  defp refused_height?([_, _ | _] = selectors, evidence, filter, rows),
    do:
      :lists.any(fn {rank, _verdict} -> rank == 0 end, heights(selectors, evidence, filter, rows))

  defp refused_height?(_selectors, _evidence, _filter, _rows), do: false

  @doc """
  One side's verdict on one block named inside a wide answer, given the block's evidence under
  `selector` and the side's rows in that block, or `:unreadable`. The answer's block bounds
  count as met. Rows naming two blocks at one height are contradicted without any evidence: no
  chain holds both. Otherwise a contradiction stands on the receipts alone only when the side's
  rows name the evidence's hash. Then a row's `blockTimestamp` contradicts too unless
  `LassoCore.LogCompare.seconds/1` reads it as the header's timestamp, and one that cannot be
  read leaves the block `:unproven` when nothing else is wrong; a row that spells the key in
  another case too is held to every value it gives. Where no row
  names another hash, a row with a field the proof cannot read contradicts verified receipts,
  unless its hash and transaction index read and put it past them: no log there has such a
  field, and a row passed over could hide one altered or missing. A side with
  no rows there, or rows naming another hash, is `:confirm`: contradicted only once its own
  upstream's header read now by number names that hash. Late, missing or unreadable evidence,
  rows past the receipts or proven only by a bloom, and transaction hashes the receipts disagree
  with are `:unproven`.
  """
  @spec proven(selector(), evidence() | nil, map(), [map()] | :unreadable) ::
          :matched | :contradicted | :confirm | :unproven
  def proven(_selector, _evidence, _filter, :unreadable), do: :unproven

  def proven(selector, evidence, filter, rows) do
    case block_hashes(rows) do
      [_, _ | _] -> :contradicted
      _one_or_none -> proven_block(selector, evidence, filter, rows)
    end
  end

  @doc "The different blocks these rows of one height name; an unreadable hash names none."
  @spec block_hashes([map()]) :: [<<_::256>>]
  def block_hashes(rows), do: :lists.uniq(:lists.flatmap(&readable_hash/1, rows))

  defp readable_hash(row) do
    case row_hash(row) do
      {:ok, hash} -> [hash]
      :error -> []
    end
  end

  @doc "Whether a row naming the block under `hash` gives a time other than its header's."
  @spec misdated?([map()], <<_::256>>, non_neg_integer()) :: boolean()
  def misdated?(rows, hash, timestamp) do
    timestamps(naming(rows, hash), timestamp) == :other
  end

  defp naming(rows, hash), do: :lists.filter(fn row -> row_hash(row) == {:ok, hash} end, rows)

  defp proven_block(selector, evidence, filter, rows) do
    named = naming(rows, evidence_hash(evidence))
    named? = rows != [] and length(named) == length(rows)
    dated = timestamps(named, evidence_timestamp(evidence))

    case dated != :other and proven_receipts(selector, evidence, filter, rows, named?) do
      false -> :contradicted
      :matched when dated == :unreadable -> :unproven
      verdict -> verdict
    end
  end

  @doc """
  Whether a side's rows in one block include one the block's receipts in `evidence` cannot
  judge: at or past the count of its receipts, or in a block its bloom rules out, as a log some
  chains add outside the receipts is.
  """
  @spec outside_receipts?(evidence() | nil, [map()] | :unreadable) :: boolean()
  def outside_receipts?(evidence, rows) when is_list(rows),
    do: elem(committed(rows, %{block: evidence}), 1) != nil

  def outside_receipts?(_evidence, _rows), do: false

  defp proven_receipts(selector, evidence, filter, rows, named?) do
    case judge([selector], %{selector => evidence}, filter, rows, :proven) do
      :matched ->
        :matched

      {:contradicted, _reason} ->
        if named?, do: :contradicted, else: :confirm

      {:unverified, :different_block} ->
        :confirm

      {:unverified, :malformed_answer} ->
        if held_to?(evidence, rows), do: :contradicted, else: :unproven

      _unproven ->
        :unproven
    end
  end

  # Whether a row that does not read is judged by these receipts, as it is when none names a block
  # other than theirs.
  defp held_to?({:verified, %{hash: hash}}, rows),
    do: :lists.all(fn row -> row_hash(row) in [{:ok, hash}, :error] end, rows)

  defp held_to?(_evidence, _rows), do: false

  # Rows naming the evidence's block are held to its header's timestamp; a row without one says
  # nothing about it, and one that can't be read hides no false one beside it.
  defp timestamps(rows, timestamp) when is_integer(timestamp),
    do: :lists.foldl(&row_timestamp(&1, &2, timestamp), :same, rows)

  defp timestamps(_rows, _timestamp), do: :same

  defp row_timestamp(_row, :other, _timestamp), do: :other

  defp row_timestamp(row, acc, timestamp) do
    case Map.get(row, "blockTimestamp") do
      {:spelled, values} -> :lists.foldl(&held_time(&1, &2, timestamp), acc, values)
      value -> held_time(value, acc, timestamp)
    end
  end

  defp held_time(_value, :other, _timestamp), do: :other
  defp held_time(nil, acc, _timestamp), do: acc

  defp held_time(value, acc, timestamp) do
    case quantity(value) do
      {:ok, value} -> if same_time?(value, timestamp), do: acc, else: :other
      :error -> :unreadable
    end
  end

  # Both are read alike, so a chain whose own headers count milliseconds convicts no honest row.
  defp same_time?(value, timestamp),
    do: LogCompare.seconds(value) == LogCompare.seconds(timestamp)

  defp evidence_timestamp({kind, %{timestamp: timestamp}}) when kind in [:verified, :ruled_out],
    do: timestamp

  defp evidence_timestamp(_evidence), do: nil

  @doc "The block hash every one of these rows names, or `nil`."
  @spec named_hash([map()]) :: <<_::256>> | nil
  def named_hash([row | rest]) do
    with {:ok, hash} <- row_hash(row),
         true <- :lists.all(fn other -> row_hash(other) == {:ok, hash} end, rest) do
      hash
    else
      _other -> nil
    end
  end

  def named_hash(_rows), do: nil

  @doc """
  The numbered blocks, with their evidence's hash, whose hash the answering upstream's own
  header must report before missing logs refuse the answer: the blocks the answer has no row in,
  nor an unreadable row that may be in them, while their evidence holds a log the filter
  selects, since such an answer names no block there. Any other verdict needs none, nor does one
  where any block's rows contradict its evidence.
  """
  @spec to_confirm(
          verdict(),
          [selector()],
          %{optional(selector()) => evidence()},
          map(),
          term()
        ) :: [{selector(), <<_::256>>}]
  def to_confirm(verdict, selectors, evidence, filter, rows) when is_list(rows) do
    if refused_height?(selectors, evidence, filter, rows),
      do: [],
      else: omitted(verdict, selectors, evidence, filter, rows)
  end

  def to_confirm(_verdict, _selectors, _evidence, _filter, _rows), do: []

  defp omitted(verdict, selectors, evidence, filter, rows) do
    :lists.flatmap(
      fn
        {:number, number} = selector ->
          case dispute(verdict, Map.get(evidence, selector), number, {filter, rows, evidence}) do
            nil -> []
            hash -> [{selector, hash}]
          end

        {:hash, _hash} ->
          []
      end,
      selectors
    )
  end

  defp dispute({:contradicted, :missing}, {:verified, %{hash: hash} = block}, number, answer) do
    {filter, rows, evidence} = answer

    if LogProof.selects?(block, filter) and not row_at?(rows, number) and
         not unplaced?(rows, number, hash, evidence),
       do: hash
  end

  defp dispute(_verdict, _evidence, _number, _answer), do: nil

  @doc """
  The numbered blocks where a row names another hash than the evidence's, each with the first
  such hash: the block whose receipts judge the answer there. A row that names no single block
  and has the hash of another selected block's evidence is left out, as `judge/5` leaves it out.
  """
  @spec named_blocks([selector()], %{optional(selector()) => evidence()}, [map()]) ::
          [{selector(), <<_::256>>}]
  def named_blocks(selectors, evidence, rows) do
    selected = :lists.map(fn selector -> Map.get(evidence, selector) end, selectors)

    :lists.flatmap(
      fn
        {:number, number} = selector ->
          case evidence_hash(Map.get(evidence, selector)) do
            nil -> []
            hash -> other_named(selector, hash, in_block(rows, number, others(selected, hash)))
          end

        {:hash, _hash} ->
          []
      end,
      selectors
    )
  end

  defp other_named(_selector, _hash, []), do: []

  defp other_named(selector, hash, [row | rest]) do
    case row_hash(row) do
      {:ok, named} when named != hash -> [{selector, named}]
      _same -> other_named(selector, hash, rest)
    end
  end

  @doc """
  The `{number, hash}` blocks the rows have no row in, or `:other` when a row at one of them
  names another hash. The rows name each block they have a row in.
  """
  @spec unbacked([{non_neg_integer(), <<_::256>>}], [map()]) ::
          [{non_neg_integer(), <<_::256>>}] | :other
  def unbacked(blocks, rows) do
    at =
      :lists.map(
        fn {number, hash} ->
          {number, hash, :lists.filter(fn row -> row_number(row) == {:ok, number} end, rows)}
        end,
        blocks
      )

    other? =
      :lists.any(
        fn {_number, hash, at} ->
          not :lists.all(fn row -> row_hash(row) == {:ok, hash} end, at)
        end,
        at
      )

    if other?,
      do: :other,
      else: :lists.flatmap(fn {n, hash, at} -> if(at == [], do: [{n, hash}], else: []) end, at)
  end

  @doc "The numbered blocks the answer has no row in, each with its evidence's hash or `nil`."
  @spec unnamed([selector()], %{optional(selector()) => evidence()}, [map()]) ::
          [{selector(), <<_::256>> | nil}]
  def unnamed(selectors, evidence, rows) do
    :lists.flatmap(
      fn
        {:number, number} = selector ->
          hash = evidence_hash(Map.get(evidence, selector))
          if row_at?(rows, number), do: [], else: [{selector, hash}]

        {:hash, _hash} ->
          []
      end,
      selectors
    )
  end

  @doc """
  The verdict once the answering upstream's own header was read for each block `to_confirm/5`
  named: `:same` when the header names the evidence's hash, the hash it names when that is
  another, `:absent` when the upstream has no such block, and `:none` without a header in time.
  Another hash comes only beside a `:same`, since alone it is a dispute. Any block agreeing
  refuses the answer, since that block's receipts hold the log it left out; otherwise it is
  unverified and held while other upstreams are tried, as `:unconfirmed` when a header did not
  come, and as `:unreached` when the upstream has not reached the blocks.
  """
  @spec confirmed(verdict(), [:same | :absent | :none | <<_::256>>]) :: verdict()
  def confirmed(verdict, outcomes) do
    cond do
      :lists.member(:same, outcomes) -> verdict
      :lists.member(:none, outcomes) -> {:unverified, :unconfirmed}
      true -> {:unverified, :unreached}
    end
  end

  @doc """
  What a request gets when the answer it held is all that is left: `:error`, a retryable error,
  when upstreams disagree about a block and none of the others settled it, otherwise
  `:serve_marked`, the held answer marked unverified. A check that could not finish is always
  served, and `on_dispute` names what a dispute gets.
  """
  @spec held(finding(), :error | :serve_marked) :: :error | :serve_marked
  def held(%{verdict: {:unverified, :sources_disagree}}, :error), do: :error
  def held(_finding, _on_dispute), do: :serve_marked

  @doc "What a request whose upstreams disagree about a block gets, as `held/2` reads it."
  @spec on_dispute() :: :error | :serve_marked
  def on_dispute, do: :error

  defp repeated?(rows) when is_list(rows),
    do: :lists.any(fn row -> match?(%{repeated: true}, row) end, rows)

  defp repeated?(_rows), do: false

  # The rows the evidence commits, and why any other row leaves the answer unverified: a block
  # proven only by its header's bloom commits no row, and verified receipts commit none past
  # their count.
  defp committed(rows, evidence) when is_list(rows) do
    index = :lists.foldl(&index/2, %{}, Map.values(evidence))

    {kept, reason} =
      :lists.foldl(
        fn row, {kept, reason} ->
          case uncommitted(row, index) do
            nil -> {[row | kept], reason}
            found -> {kept, reason || found}
          end
        end,
        {[], nil},
        rows
      )

    {:lists.reverse(kept, []), reason}
  end

  defp committed(rows, _evidence), do: {rows, nil}

  defp index({:verified, %{hash: hash, receipts: count}}, acc), do: Map.put(acc, hash, count)
  defp index({:ruled_out, %{hash: hash}}, acc), do: Map.put(acc, hash, :bloom)
  defp index(_evidence, acc), do: acc

  defp uncommitted(row, index) do
    case row_hash(row) do
      {:ok, hash} -> beyond(Map.get(index, hash), row)
      :error -> nil
    end
  end

  defp beyond(:bloom, _row), do: :bloom_only

  defp beyond(count, %{"transactionIndex" => position}) when is_integer(count) do
    case quantity(position) do
      {:ok, position} when position >= count -> :beyond_receipts
      _within -> nil
    end
  end

  defp beyond(_count, _row), do: nil

  @doc """
  The finding on a verdict: whose evidence it rests on, given who is credited with each block's
  evidence and who answered, as the shell keys them, and the hashes of the blocks it was judged
  against. The basis is `:same_source` when the answering key supplied any block's evidence,
  `:independent` when others supplied all of it, and `:none` without evidence.
  """
  @spec finding(verdict(), [selector()], %{optional(selector()) => evidence()}, map(), term()) ::
          finding()
  def finding(verdict, selectors, evidence, sources, answering) do
    %{
      verdict: verdict,
      basis: basis(Map.values(sources), answering),
      blocks: :lists.flatmap(&checked(Map.get(evidence, &1)), selectors)
    }
  end

  defp basis([], _answering), do: :none

  defp basis(sources, answering),
    do: if(:lists.member(answering, sources), do: :same_source, else: :independent)

  defp checked(evidence) do
    case evidence_hash(evidence) do
      nil -> []
      hash -> [hash]
    end
  end

  @doc """
  A match's verdict once the answering upstream's own header was read for each numbered block its
  rows leave out: it stands only when every one named the evidence's hash.
  """
  @spec answer_named(verdict(), [:same | :other | :absent | :none]) :: verdict()
  def answer_named(verdict, outcomes) do
    if :lists.all(fn outcome -> outcome == :same end, outcomes),
      do: verdict,
      else: {:unverified, :unnamed}
  end

  @doc """
  What a served answer's finding establishes, in the terms of client log metadata, with whose
  headers it rests on: `:same_source` when any block's evidence came from the answering side,
  `:independent` when it all came from others. A match stays `:matched` on the answering side's
  evidence only for a block the caller named by hash.
  """
  @spec facts(finding()) :: facts()
  def facts(%{verdict: :matched, basis: basis, blocks: blocks}) when basis != :none,
    do: %{completeness: :verified, log_contents: :verified, basis: basis, blocks: blocks}

  def facts(%{basis: basis, blocks: blocks}),
    do: %{completeness: :unverified, log_contents: :unverified, basis: basis, blocks: blocks}

  defp evidence_hash({:verified, %{hash: hash}}), do: hash
  defp evidence_hash({:ruled_out, %{hash: hash}}), do: hash
  defp evidence_hash(_evidence), do: nil

  defp blocks([], _evidence, acc), do: {:ok, :lists.reverse(acc, [])}

  defp blocks([selector | rest], evidence, acc) do
    case Map.get(evidence, selector) do
      {:verified, block} ->
        if names?(selector, block),
          do: blocks(rest, evidence, [block | acc]),
          else: {:unverified, :evidence_mismatch}

      # The bloom proves no log in the block matches the filter, which is all `compare` reads.
      {:ruled_out, %{hash: hash, number: number} = header} ->
        if names?(selector, header),
          do: blocks(rest, evidence, [%{hash: hash, number: number, logs: []} | acc]),
          else: {:unverified, :evidence_mismatch}

      {:unverified, reason} ->
        {:unverified, reason}

      _late ->
        {:unverified, :evidence_late}
    end
  end

  # The receipts root does not commit to transaction hashes, so rows that name another one than
  # the receipts are neither proven nor convicted.
  defp verdict({:matched, %{label_mismatches: 0}}), do: :matched
  defp verdict({:matched, _info}), do: {:unverified, :transaction_hash_mismatch}
  defp verdict({:different_block, _info}), do: {:unverified, :different_block}
  defp verdict({:unverified, reason}), do: {:unverified, reason}
  defp verdict({:contradicted, reason, _counts}), do: {:contradicted, reason}

  defp row_at?(rows, number), do: :lists.any(fn row -> row_number(row) == {:ok, number} end, rows)

  # A row that names no single block, since its number does not read or a miscased key gives a
  # second number or hash, may be in the block at `number` with this hash unless its numbers, or
  # its hashes, all name the other block and nothing in it names this one.
  defp unplaced?(rows, number, hash, evidence) do
    others = others(Map.values(evidence), hash)

    :lists.any(
      fn row ->
        ambiguous?(row) and
          not elsewhere?(numbers(row), hashes(row), {:ok, number}, {:ok, hash}, others)
      end,
      rows
    )
  end

  defp elsewhere?(numbers, hashes, number, hash, others) do
    (:lists.all(fn read -> read not in [number, :error] end, numbers) and
       not :lists.member(hash, hashes)) or
      (:lists.all(fn read -> :lists.member(read, others) end, hashes) and
         not :lists.member(number, numbers))
  end

  # The hashes of the other blocks whose evidence is in hand, as `row_hash/1` reads them.
  defp others(evidence, hash) do
    known = :lists.map(fn found -> {:ok, evidence_hash(found)} end, evidence)
    :lists.filter(fn other -> other not in [{:ok, hash}, {:ok, nil}] end, known)
  end

  defp ambiguous?(row) do
    row_number(row) == :error or
      :lists.any(
        fn key -> LogFilter.alias_of(key) in ["blockNumber", "blockHash"] end,
        Map.keys(row)
      )
  end

  defp numbers(row),
    do:
      :lists.map(
        fn value -> row_number(%{"blockNumber" => value}) end,
        spelled(row, "blockNumber")
      )

  defp hashes(row),
    do: :lists.map(fn value -> row_hash(%{"blockHash" => value}) end, spelled(row, "blockHash"))

  # The field's value under its own key, nil without one, and under each miscased key.
  defp spelled(row, _field) when not is_map(row), do: [nil]

  defp spelled(row, field) do
    keys = :lists.filter(fn key -> LogFilter.alias_of(key) == field end, Map.keys(row))
    :lists.map(fn key -> Map.get(row, key) end, [field | keys])
  end

  # Read as the proof reads it, so a row never names a block to one and not to the other.
  defp row_number(row), do: LogProof.row_number(row)

  # Every reader of a row takes either case of the `0x` prefix, so no spelling hides its hash.
  defp row_hash(%{"blockHash" => <<?0, x, hex::binary-size(64)>>}) when x in [?x, ?X] do
    case Base.decode16(hex, case: :mixed) do
      {:ok, hash} -> {:ok, hash}
      :error -> :error
    end
  end

  defp row_hash(_row), do: :error

  defp quantity(<<?0, x, hex::binary>>)
       when x in [?x, ?X] and byte_size(hex) >= 1 and byte_size(hex) <= 64 do
    padded = if odd?(byte_size(hex)), do: "0" <> hex, else: hex

    case Base.decode16(padded, case: :mixed) do
      {:ok, bytes} -> {:ok, :binary.decode_unsigned(bytes)}
      :error -> :error
    end
  end

  defp quantity(_value), do: :error

  defp odd?(size), do: size - div(size, 2) * 2 == 1
end
