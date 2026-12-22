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
  that height: both leave the answer unverified until the block sits `settle_depth/0` blocks
  below the known head. Below it, `to_confirm/6` names the blocks whose hash a header read now
  must report before the answer is refused, and `confirmed/2` gives the verdict once it has.
  Only a contradiction rejects the answer.
  """

  alias LassoCore.LogProof

  @max_span 2
  @settle_depth 64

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

  @doc "The most blocks a numeric range may span and still be checked."
  @spec max_span() :: pos_integer()
  def max_span, do: @max_span

  @doc "How far below the head a numbered block must be before its missing logs convict."
  @spec settle_depth() :: pos_integer()
  def settle_depth, do: @settle_depth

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

  @doc "Whether every requested block has evidence or a reason it has none."
  @spec settled?([selector()], %{optional(selector()) => evidence()}) :: boolean()
  def settled?(selectors, evidence),
    do: :lists.all(fn selector -> Map.has_key?(evidence, selector) end, selectors)

  @doc """
  The verdict on decoded `rows` for the covered `selectors`, given the evidence that arrived for
  each and the known head height, `{:some, height}` or `:none`.
  """
  @spec judge([selector()], %{optional(selector()) => evidence()}, map(), term(), term()) ::
          verdict()
  def judge(selectors, evidence, filter, rows, head) do
    case blocks(selectors, evidence, []) do
      {:ok, blocks} ->
        {committed, reason} = committed(rows, evidence)

        case verdict(LogProof.compare(blocks, filter, committed), selectors, rows, head) do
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
  block there. For rows naming another block they are the settled blocks where rows do. Any
  other verdict, and a block the answer's own rows tie to the evidence's hash, needs none.
  """
  @spec to_confirm(
          verdict(),
          [selector()],
          %{optional(selector()) => evidence()},
          map(),
          term(),
          term()
        ) :: [{selector(), <<_::256>>}]
  def to_confirm(verdict, selectors, evidence, filter, rows, head) when is_list(rows) do
    :lists.flatmap(
      fn
        {:number, number} = selector ->
          case dispute(verdict, Map.get(evidence, selector), number, {filter, rows, head}) do
            nil -> []
            hash -> [{selector, hash}]
          end

        {:hash, _hash} ->
          []
      end,
      selectors
    )
  end

  def to_confirm(_verdict, _selectors, _evidence, _filter, _rows, _head), do: []

  defp dispute({:contradicted, :missing}, {:verified, %{hash: hash} = block}, number, answer) do
    {filter, rows, _head} = answer
    if LogProof.selects?(block, filter) and not row_at?(rows, number), do: hash
  end

  defp dispute({:unverified, :different_block}, evidence, number, {_filter, rows, head}) do
    hash = evidence_hash(evidence)

    if hash != nil and settled_height?(number, head) and names_other?(rows, number, hash),
      do: hash
  end

  defp dispute(_verdict, _evidence, _number, _answer), do: nil

  defp names_other?(rows, number, hash) do
    :lists.any(
      fn row -> row_number(row) == {:ok, number} and other_hash?(row_hash(row), hash) end,
      rows
    )
  end

  @doc """
  The verdict once each block `to_confirm/6` named was read again: `:same` when the header names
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

  defp verdict({:matched, _info}, _selectors, _rows, _head), do: :matched

  defp verdict({:different_block, _info}, _selectors, _rows, _head),
    do: {:unverified, :different_block}

  defp verdict({:unverified, reason}, _selectors, _rows, _head), do: {:unverified, reason}

  defp verdict({:contradicted, :missing, _counts}, selectors, rows, head) do
    if :lists.any(&unsettled_empty?(&1, rows, head), selectors),
      do: {:unverified, :unsettled_block},
      else: {:contradicted, :missing}
  end

  defp verdict({:contradicted, reason, _counts}, _selectors, _rows, _head),
    do: {:contradicted, reason}

  defp unsettled_empty?({:number, number}, rows, head),
    do: not settled_height?(number, head) and not row_at?(rows, number)

  defp unsettled_empty?({:hash, _hash}, _rows, _head), do: false

  defp settled_height?(number, {:some, height}), do: number + @settle_depth <= height
  defp settled_height?(_number, _head), do: false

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
