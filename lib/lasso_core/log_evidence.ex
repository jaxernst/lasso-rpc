defmodule LassoCore.LogEvidence do
  @moduledoc """
  Which `eth_getLogs` answers are checked against block evidence, and the verdict on one.

  A request is covered when its filter names one block by hash, or a numeric range of at most
  `max_span/0` blocks, and `LassoCore.LogProof` can read its criteria. Every other request is
  served as before with an unverified reason.

  Evidence for a requested block is a block `LassoCore.LogProof` verified, a verified header
  whose bloom rules the filter out, or the reason there is none. A verified header only proves
  the block with its own hash, so evidence counts only when its hash or number is the one the
  request names. The answer is then compared with every requested block at once. A bloom only
  confirms an empty answer: rows in a block whose only evidence is its header leave the answer
  unverified, as do rows past the block's last receipt, which its receipts root does not
  commit. Rows naming another hash at a requested height are a possible honest fork, and logs
  missing from a numbered block the answer returned no rows for may come from another block at
  that height, so neither refuses the answer on the evidence alone: `to_confirm/5` names the
  blocks whose hash a header read now must report first, and `confirmed/2` gives the verdict
  once it has. Only a contradiction rejects the answer.
  """

  alias LassoCore.LogProof

  @max_span 2
  @quick_ms 200
  @alike_ms 50
  @quick_ttl_us 3_600_000_000
  @retry_ttl_us 300_000_000
  @lapse_ttl_us 30_000_000
  # What another route's header said of a block stands this long, so a block costs about one
  # header per interval and a reorg leaves a match on the replaced block standing no longer.
  @vouch_ttl_us 5_000_000

  # The upstream's own doing: an error answer, an unreadable one, a header for another block,
  # or evidence that does not hash to what it claims. A format Lasso cannot read fails on every
  # source and is not one source's fault.
  @source_faults [
    :evidence_error,
    :unreadable_evidence,
    :evidence_mismatch,
    :malformed_header,
    :header_hash_missing,
    :header_hash_mismatch,
    :malformed_receipts,
    :receipts_root_mismatch
  ]
  # Lasso's own refusal of the read, or a crash of the process reading it.
  @local [:evidence_busy, :evidence_failed]

  @type selector :: {:hash, <<_::256>>} | {:number, non_neg_integer()}
  @type evidence ::
          {:verified, LogProof.block()}
          | {:ruled_out, LogProof.header()}
          | {:unverified, atom()}
  @type verdict :: :matched | {:contradicted, atom()} | {:unverified, atom()}
  @type basis :: :independent | :same_source | :none
  @type vouched :: {binary(), :same | :other | :none, integer()}
  @type finding :: %{verdict: verdict(), basis: basis(), blocks: [<<_::256>>]}
  @type facts :: %{
          completeness: :verified | :unverified,
          log_contents: :verified | :unverified,
          basis: basis(),
          blocks: [<<_::256>>]
        }

  @doc "The most blocks a numeric range may span and still be checked."
  @spec max_span() :: pos_integer()
  def max_span, do: @max_span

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
  The order a fetch reads evidence routes in. Each route comes as its instance with its kept time
  from `kept_time/3`, `:failed` or `:lapsed`, and when it was taken, `{ms, at_us}`, or `nil`. A
  time of at most 200 ms counts for an hour; a slower one or a failure counts for five minutes,
  since a cold connection or a rate limit passes, and a lapse, a timed route's first failure, for
  30 s, since a good source's rate limit is brief; older entries count as unknown. Quick routes
  other than the answering one come first: those within twice the quickest one's time, or 50 ms,
  in the given order, so routes about as quick share the reads, then the others, fastest first.
  Unknown routes follow in the given order, so one is tried only while no quick one is known; then
  the rest, fastest first, an unknown answering route before any known slow one, and failed routes
  last.
  """
  @spec source_order(
          [{term(), {non_neg_integer() | :failed | :lapsed, integer()} | nil}],
          term(),
          integer()
        ) :: [term()]
  def source_order(routes, answering, now_us) do
    timed = :lists.map(fn {id, last} -> {id, recent(last, now_us)} end, routes)
    quick = in_tier(timed, answering, :quick)
    quickest = :lists.foldl(fn {_id, ms}, least -> min(ms, least) end, @quick_ms, quick)
    alike_ms = max(2 * quickest, @alike_ms)
    alike = :lists.filter(fn {_id, ms} -> ms <= alike_ms end, quick)
    slower = :lists.filter(fn {_id, ms} -> ms > alike_ms end, quick)
    unknown = in_tier(timed, answering, :unknown)
    rest = :lists.sort(&faster?/2, in_tier(timed, answering, :rest))
    order = alike ++ :lists.sort(&faster?/2, slower) ++ unknown ++ rest
    :lists.map(fn {id, _ms} -> id end, order)
  end

  @doc """
  Whether a fetch over these routes, timed as for `source_order/3`, may read a second one: not
  when every route's last read failed recently, as on a chain whose evidence no
  source can prove, where a second route would cost two more reads for the same failure.
  """
  @spec spare?([{term(), {non_neg_integer() | :failed | :lapsed, integer()} | nil}], integer()) ::
          boolean()
  def spare?(routes, now_us),
    do: :lists.any(fn {_id, last} -> recent(last, now_us) != :failed end, routes)

  defp in_tier(routes, answering, tier),
    do: :lists.filter(fn route -> tier(route, answering) == tier end, routes)

  defp recent({:lapsed, at_us}, now_us) when now_us - at_us <= @lapse_ttl_us, do: :failed
  defp recent({:lapsed, _at_us}, _now_us), do: nil

  defp recent({ms, at_us}, now_us)
       when is_integer(ms) and ms <= @quick_ms and now_us - at_us <= @quick_ttl_us,
       do: ms

  defp recent({ms, at_us}, now_us) when now_us - at_us <= @retry_ttl_us, do: ms
  defp recent(_last, _now_us), do: nil

  defp tier({answering, _ms}, answering), do: :rest
  defp tier({_id, nil}, _answering), do: :unknown
  defp tier({_id, ms}, _answering) when is_integer(ms) and ms <= @quick_ms, do: :quick
  defp tier(_route, _answering), do: :rest

  defp faster?({_id, ms}, {_other, other_ms}), do: rank(ms) <= rank(other_ms)

  defp rank(:failed), do: {1, 0}
  defp rank(ms), do: {0, ms || 0}

  @doc """
  What a route's evidence read leaves on record, given how it ended, whether the route read
  receipts, and the time it took: a whole block's time; `:failed` when the upstream answered
  with an error, something unreadable, or evidence that does not verify; nothing when Lasso
  itself refused or lost the read; otherwise, for a header alone or a route out of time, only a
  time that already shows the route slow, since receipts are the slow part.
  """
  @spec speed(evidence() | {:header, term()}, boolean(), non_neg_integer()) ::
          non_neg_integer() | :failed | nil
  def speed({:verified, _block}, true, ms), do: ms
  def speed({:unverified, reason}, _receipts, _ms) when reason in @source_faults, do: :failed
  def speed({:unverified, reason}, _receipts, _ms) when reason in @local, do: nil
  def speed(_partial, _receipts, ms) when ms > @quick_ms, do: ms
  def speed(_partial, _receipts, _ms), do: nil

  @doc """
  The time a route keeps after a read `speed/3` timed, given its entry as `source_order/3` takes
  it, so that no single read decides its place: a slower read at most doubles the kept time, or
  raises it to 50 ms, and a quicker one moves it halfway. A first read, or one after a failure or
  once the kept time has expired, is kept as read. A failure is kept as `:lapsed` when the route
  had a time or a lapse that still counts, as when one rate limit fails several reads at once, and
  as `:failed` otherwise, so a timed route is put last for five minutes only when it fails again
  after its 30 s.
  """
  @spec kept_time(
          {non_neg_integer() | :failed | :lapsed, integer()} | nil,
          non_neg_integer() | :failed,
          integer()
        ) :: non_neg_integer() | :failed | :lapsed
  def kept_time(last, ms, now_us) when is_integer(ms) do
    case recent(last, now_us) do
      kept when is_integer(kept) and ms > kept -> min(ms, max(2 * kept, @alike_ms))
      kept when is_integer(kept) -> div(kept + ms, 2)
      _first -> ms
    end
  end

  def kept_time({:lapsed, at_us}, :failed, now_us) when now_us - at_us <= @lapse_ttl_us,
    do: :lapsed

  def kept_time(last, :failed, now_us),
    do: if(is_integer(recent(last, now_us)), do: :lapsed, else: :failed)

  @doc """
  What another route's header said of the block with this hash, `:same`, `:other` or `:none`, as
  recorded with when, for five seconds; `nil` once the record is older or names another hash.
  """
  @spec vouched(vouched() | nil, binary(), integer()) :: :same | :other | :none | nil
  def vouched({hash, outcome, at_us}, hash, now_us) when now_us - at_us <= @vouch_ttl_us,
    do: outcome

  def vouched(_vouched, _hash, _now_us), do: nil

  @doc "Whether every requested block has evidence or a reason it has none."
  @spec settled?([selector()], %{optional(selector()) => evidence()}) :: boolean()
  def settled?(selectors, evidence),
    do: :lists.all(fn selector -> Map.has_key?(evidence, selector) end, selectors)

  @doc "The verdict on decoded `rows` for the covered `selectors`, given the evidence for each."
  @spec judge([selector()], %{optional(selector()) => evidence()}, map(), term()) :: verdict()
  def judge(selectors, evidence, filter, rows) do
    case blocks(selectors, evidence, []) do
      {:ok, blocks} ->
        {committed, reason} = committed(rows, evidence)

        case verdict(LogProof.compare(blocks, filter, committed)) do
          :matched when reason != nil -> {:unverified, reason}
          verdict -> verdict
        end

      {:unverified, _reason} = unverified ->
        unverified
    end
  end

  @doc """
  The numbered blocks, with their evidence's hash, whose hash a header read now must report
  before the verdict refuses the answer. For missing logs they are the blocks the answer has no
  row in while their evidence holds a log the filter selects, since such an answer names no
  block there. For rows naming another block they are the blocks where rows do. Any other
  verdict, and a block the answer's own rows tie to the evidence's hash, needs none.
  """
  @spec to_confirm(
          verdict(),
          [selector()],
          %{optional(selector()) => evidence()},
          map(),
          term()
        ) :: [{selector(), <<_::256>>}]
  def to_confirm(verdict, selectors, evidence, filter, rows) when is_list(rows) do
    :lists.flatmap(
      fn
        {:number, number} = selector ->
          case dispute(verdict, Map.get(evidence, selector), number, {filter, rows}) do
            nil -> []
            hash -> [{selector, hash}]
          end

        {:hash, _hash} ->
          []
      end,
      selectors
    )
  end

  def to_confirm(_verdict, _selectors, _evidence, _filter, _rows), do: []

  defp dispute({:contradicted, :missing}, {:verified, %{hash: hash} = block}, number, answer) do
    {filter, rows} = answer
    if LogProof.selects?(block, filter) and not row_at?(rows, number), do: hash
  end

  defp dispute({:unverified, :different_block}, evidence, number, {_filter, rows}) do
    hash = evidence_hash(evidence)
    if hash != nil and names_other?(rows, number, hash), do: hash
  end

  defp dispute(_verdict, _evidence, _number, _answer), do: nil

  defp names_other?(rows, number, hash) do
    :lists.any(
      fn row -> row_number(row) == {:ok, number} and other_hash?(row_hash(row), hash) end,
      rows
    )
  end

  @doc """
  The verdict once each block `to_confirm/5` named was read again: `:same` when the header names
  the evidence's hash, `:other` when it names another and `:none` without a header in time. Only
  every block agreeing refuses the answer; otherwise it is unverified and held while other
  upstreams are tried.
  """
  @spec confirmed(verdict(), [:same | :other | :none]) :: verdict()
  def confirmed(verdict, outcomes) do
    cond do
      :lists.member(:other, outcomes) -> {:unverified, :sources_disagree}
      :lists.all(fn outcome -> outcome == :same end, outcomes) -> convicted(verdict)
      true -> {:unverified, :unconfirmed}
    end
  end

  defp convicted({:unverified, :different_block}), do: {:contradicted, :different_block}
  defp convicted(verdict), do: verdict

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
  The finding on a verdict: whose evidence it rests on, given the instance credited with each
  block's evidence and the answering instance, and the hashes of the blocks it was judged
  against. The basis is `:same_source` when the answering instance supplied any block's
  evidence, `:independent` when other upstream instances, which may share an operator, supplied
  all of it, and `:none` without evidence.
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
  What a served answer's finding establishes, in the terms of client log metadata, with whose
  headers it rests on: `:same_source` when any block's evidence came from the answering
  upstream itself, `:independent` when it all came from others.
  """
  @spec facts(finding()) :: facts()
  def facts(%{verdict: :matched, basis: basis, blocks: blocks}) when basis != :none,
    do: %{completeness: :verified, log_contents: :verified, basis: basis, blocks: blocks}

  def facts(%{basis: basis, blocks: blocks}),
    do: %{completeness: :unverified, log_contents: :unverified, basis: basis, blocks: blocks}

  defp other_hash?({:ok, named}, hash), do: named != hash
  defp other_hash?(:error, _hash), do: false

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

  defp row_number(%{"blockNumber" => number}), do: quantity(number)
  defp row_number(_row), do: :error

  defp row_hash(%{"blockHash" => <<"0x", hex::binary-size(64)>>}) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, hash} -> {:ok, hash}
      :error -> :error
    end
  end

  defp row_hash(_row), do: :error

  defp quantity(<<"0x", hex::binary>>) when byte_size(hex) >= 1 and byte_size(hex) <= 64 do
    padded = if odd?(byte_size(hex)), do: "0" <> hex, else: hex

    case Base.decode16(padded, case: :mixed) do
      {:ok, bytes} -> {:ok, :binary.decode_unsigned(bytes)}
      :error -> :error
    end
  end

  defp quantity(_value), do: :error

  defp odd?(size), do: size - div(size, 2) * 2 == 1
end
