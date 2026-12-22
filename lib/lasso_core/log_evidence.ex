defmodule LassoCore.LogEvidence do
  @moduledoc """
  Which `eth_getLogs` answers are checked against block evidence, and the verdict on one.

  A request is covered when its filter names one block by hash, or a numeric range of at most
  `max_span/0` blocks, and `LassoCore.LogProof` can read its criteria. Every other request is
  served as before with an unverified reason.

  Evidence for a requested block is a block `LassoCore.LogProof` verified, a verified header
  whose bloom rules the filter out, or the reason there is none. A verified header only proves
  the block with its own hash, so evidence counts only when its hash or number is the one the
  request names. The answer is then compared with every requested block at once. Rows naming
  another hash at a requested height are a possible honest fork and leave the answer
  unverified. Logs missing from a numbered block the answer returned no rows for convict it only
  once that block sits `settle_depth/0` blocks below the known head, since nearer the head the
  answering upstream may hold another block at that height. Only a contradiction rejects the
  answer.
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

  @doc "The blocks a logs request's params name, or why it is not checked."
  @spec coverage(term()) :: {:covered, [selector()], map()} | {:uncovered, atom()}
  def coverage([filter]) when is_map(filter) do
    case LogProof.bloom_values(filter) do
      {:ok, _groups} -> covered(filter)
      {:unverified, reason} -> {:uncovered, reason}
    end
  end

  def coverage(_params), do: {:uncovered, :unsupported_filter}

  defp covered(%{"blockHash" => hash} = filter) when hash != nil do
    with false <- Map.get(filter, "fromBlock") != nil or Map.get(filter, "toBlock") != nil,
         <<"0x", hex::binary-size(64)>> <- hash,
         {:ok, bytes} <- Base.decode16(hex, case: :mixed) do
      {:covered, [{:hash, bytes}], filter}
    else
      true -> {:uncovered, :ambiguous_filter}
      _malformed -> {:uncovered, :malformed_filter}
    end
  end

  defp covered(filter) do
    case {bound(Map.get(filter, "fromBlock")), bound(Map.get(filter, "toBlock"))} do
      {{:ok, from}, {:ok, to}} when to >= from and to - from < @max_span ->
        {:covered, numbers(from, to, []), filter}

      {{:ok, from}, {:ok, to}} when to >= from ->
        {:uncovered, :span_too_wide}

      {{:ok, _from}, {:ok, _to}} ->
        {:uncovered, :invalid_range}

      {{:ok, _from}, {:uncovered, reason}} ->
        {:uncovered, reason}

      {{:uncovered, reason}, _to} ->
        {:uncovered, reason}
    end
  end

  # Geth reads a bound as a tag or a hex quantity without leading zeros.
  defp bound(<<"0x0">>), do: {:ok, 0}
  defp bound(<<"0x0", _rest::binary>>), do: {:uncovered, :malformed_filter}

  defp bound(<<"0x", _digits::binary>> = value) do
    case quantity(value) do
      {:ok, number} -> {:ok, number}
      :error -> {:uncovered, :malformed_filter}
    end
  end

  defp bound(tag) when tag in [nil, "latest", "pending", "safe", "finalized", "earliest"],
    do: {:uncovered, :moving_bound}

  defp bound(_value), do: {:uncovered, :malformed_filter}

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
      {:ok, blocks} -> verdict(LogProof.compare(blocks, filter, rows), selectors, rows, head)
      {:unverified, _reason} = unverified -> unverified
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

  defp unsettled_empty?({:number, number}, rows, head) do
    not settled_height?(number, head) and
      not :lists.any(fn row -> row_number(row) == {:ok, number} end, rows)
  end

  defp unsettled_empty?({:hash, _hash}, _rows, _head), do: false

  defp settled_height?(number, {:some, height}), do: number + @settle_depth <= height
  defp settled_height?(_number, _head), do: false

  defp row_number(%{"blockNumber" => number}), do: quantity(number)
  defp row_number(_row), do: :error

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
