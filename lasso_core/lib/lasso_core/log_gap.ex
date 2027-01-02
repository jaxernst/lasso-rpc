defmodule LassoCore.LogGap do
  @moduledoc """
  Whether an `eth_getLogs` answer looks short beside the block headers Lasso already holds, and
  whether a second provider's answer may be served in its place.

  A header's bloom has a bit set for every log in its block. Where the answer has no row and the
  bloom rules the filter out, the two agree. Where the bloom leaves room for a match, either the
  provider left the logs out or the bloom matched by chance, and one provider of another operator
  is asked for the same logs. `first/3` makes that choice, `may_answer?/4` says who may be asked,
  and `second/5` picks the answer to serve.

  The shell looks up the headers, hashes, decodes both answers and sends the request. It looks the
  headers up again for `second/5`, since the block may have been replaced while the second provider
  answered.

  A height is judged by the one block held there. When the held headers name two, or the one isn't
  on the newest chain Lasso has heard of, the height is contested and the first answer stands: an
  empty answer from the chain must not be replaced by the logs of a block that has left it, and one
  provider's longer chain doesn't settle which block that is. Being on the newest chain heard of
  doesn't prove that a block wasn't replaced.

  The second answer is served only when it holds the whole first answer, each row the same in every
  field, and a held header supports each row it adds. No finding verifies an answer: a bloom shows
  neither that a log exists nor how many there are. A second provider that copies the held block's
  hash and invents a log the bloom leaves room for has its answer served.
  """

  alias LassoCore.LogProof

  @typedoc """
  A header held from a provider's `newHeads`, bound to its hash, with what its bloom says of the
  filter and whether its block is on the newest chain Lasso has heard of. Several providers may have
  sent one block's. `from` names the provider, or is nil when the request may not learn its name,
  and `operator` is nil when it isn't known who runs it.
  """
  @type header :: %{
          number: non_neg_integer(),
          hash: <<_::256>>,
          on_chain: boolean(),
          bloom: :maybe | :no | :unknown,
          fill: 0..2048 | :unknown,
          from: String.t() | nil,
          operator: term() | nil
        }
  @typedoc """
  The filter with the blocks it selects, the number of values in its shortest group (nil when it
  names none), and who runs the provider of the first answer.
  """
  @type request :: %{
          criteria: map(),
          span: {:hash, <<_::256>>} | {:range, non_neg_integer(), non_neg_integer()},
          values: pos_integer() | nil,
          operator: term() | nil
        }
  @typedoc """
  A row with its decoded JSON object, since the proof's reading of a row leaves out fields such as
  `blockTimestamp`.
  """
  @type row :: LogProof.row(map())
  @typedoc """
  The second answer. `carried` has the key of each row it adds whose own address and topics are in
  the bloom held for the row's block.
  """
  @type answer :: %{
          operator: term() | nil,
          rows: [row()] | :unreadable,
          carried: %{optional(LogProof.row_key()) => true}
        }
  @typedoc """
  Why a height went unchecked, or why the second answer was refused. `:no_answer` stands until a
  second answer is judged. The shell sets the last three: no provider `may_answer?/4` allows can
  be asked now, missing-block recovery asks about the gap instead, or the check itself failed. A
  filter the proof can't read has that reason.
  """
  @type reason ::
          :no_header
          | :contested
          | :no_bloom
          | :bloom_full
          | :bloom_disagrees
          | :no_answer
          | :no_other_operator
          | :unreadable_answer
          | :disordered
          | :rows_missing
          | :rows_differ
          | :same_answer
          | :filter
          | :partial_block
          | :different_block
          | :not_at_gap
          | :no_candidate
          | :recovery
          | :check_failed
          | LogProof.filter_reason()
  @typedoc """
  `:agreed` lists the blocks whose bloom rules the filter out, one for every height looked at that
  has no row. It says the answer agrees with those headers, not that they are the chain's.
  `:unchecked` carries the reason of the newest height that went unchecked, and lists any blocks
  that agreed beside it. `:gap` lists the suspect blocks and why the first answer stands.
  `:replaced` lists the blocks the second answer adds. `from` is whose header it was.
  """
  @type finding :: %{
          result: :not_needed | :agreed | :unchecked | :gap | :replaced,
          reason: reason() | nil,
          blocks: [%{number: non_neg_integer(), hash: <<_::256>>, from: String.t() | nil}]
        }

  @doc """
  What to do with the first answer, given which of the heights `looked/2` names have a row in it.
  """
  @spec first(request(), [header()], %{optional(non_neg_integer()) => true}) ::
          {:serve | :ask, finding()}
  def first(%{span: span, values: values}, held, present) do
    heights =
      :lists.map(
        fn number -> height(at(held, number), values, Map.has_key?(present, number)) end,
        looked(span, held)
      )

    agreed = pick(heights, :agreed)
    suspects = pick(heights, :suspect)
    unchecked = pick(heights, :unchecked)

    cond do
      suspects != [] -> {:ask, finding(:gap, :no_answer, suspects)}
      unchecked != [] -> {:serve, finding(:unchecked, newest(unchecked), agreed)}
      agreed != [] -> {:serve, finding(:agreed, nil, agreed)}
      heights == [] and Map.keys(present) == [] -> {:serve, finding(:unchecked, :no_header, [])}
      true -> {:serve, finding(:not_needed, nil, [])}
    end
  end

  @doc """
  Whether a provider of this operator may be asked about a finding's gap: it isn't the first
  provider's operator, and a header from a third party or the first provider shows the gap.
  """
  @spec may_answer?(request(), finding(), [header()], term() | nil) :: boolean()
  def may_answer?(%{operator: first}, %{blocks: blocks}, held, operator) do
    suspects = hashes(blocks)

    other?(first, operator) and
      :lists.any(
        fn %{hash: hash, operator: from} ->
          other?(from, operator) and :lists.member(hash, suspects)
        end,
        held
      )
  end

  @doc """
  Which answer to serve, given the finding `first/3` asked about, the headers held now, the first
  answer's rows and the second answer.
  """
  @spec second(request(), finding(), [header()], [row()] | :unreadable, answer()) ::
          {:first | :second, finding()}
  def second(
        %{criteria: criteria, span: span, operator: operator},
        %{blocks: gaps} = gap,
        held,
        first,
        %{operator: other, rows: rows} = answer
      ) do
    with :ok <- known(operator, other),
         :ok <- readable(first, rows),
         :ok <- ordered(rows),
         {:ok, added} <- added(first, rows),
         {:ok, blocks} <- supported(added, span, held, numbers(first), answer),
         :ok <- fills(blocks, gaps),
         :ok <- selected(added, criteria) do
      {:second, finding(:replaced, nil, blocks)}
    else
      reason -> {:first, %{gap | reason: reason}}
    end
  end

  # The headers of the one block held at a height, if it is on the newest chain heard of.
  defp at(held, number) do
    at_height = :lists.filter(fn %{number: height} -> height == number end, held)

    case {:lists.uniq(hashes(at_height)), at_height} do
      {[], []} -> :no_header
      {[_hash], [%{on_chain: true} | _]} -> {:ok, at_height}
      _two_or_replaced -> :contested
    end
  end

  @doc """
  The heights of a request that are looked at, newest first: the last two of a range, or that of
  the held block a hash names. A provider that is behind leaves out the end of a search.
  """
  @spec looked({:hash, <<_::256>>} | {:range, non_neg_integer(), non_neg_integer()}, [header()]) ::
          [non_neg_integer()]
  def looked({:range, to, to}, _held), do: [to]
  def looked({:range, _from, to}, _held), do: [to, to - 1]

  def looked({:hash, hash}, held) do
    named = :lists.filter(fn %{hash: held_hash} -> held_hash == hash end, held)
    :lists.uniq(:lists.map(fn %{number: number} -> number end, named))
  end

  defp covers?({:hash, wanted}, _number, hash), do: hash == wanted
  defp covers?({:range, from, to}, number, _hash), do: number >= from and number <= to

  defp height(_at, _values, true), do: :present
  defp height({:ok, [%{bloom: :no} = header | _]}, _values, false), do: {:agreed, block(header)}

  defp height({:ok, [%{bloom: :maybe, fill: fill} = header | _]}, values, false) do
    if telling?(fill, values),
      do: {:suspect, block(header)},
      else: {:unchecked, :bloom_full}
  end

  defp height({:ok, _headers}, _values, false), do: {:unchecked, :no_bloom}
  defp height(reason, _values, false), do: {:unchecked, reason}

  # A value sets three bits, so a bloom with `fill` of its 2,048 bits set holds a value by chance
  # with odds of (fill / 2048)^3. The question is worth a call while the odds for all the values
  # together are at most 1 in 40.
  defp telling?(:unknown, _values), do: false
  defp telling?(_fill, nil), do: true
  defp telling?(fill, values), do: values * fill * fill * fill * 40 <= 2048 * 2048 * 2048

  defp known(first, second),
    do: if(other?(first, second), do: :ok, else: :no_other_operator)

  defp other?(a, b), do: a != nil and b != nil and a != b

  defp readable(first, second) when is_list(first) and is_list(second), do: :ok
  defp readable(_first, _second), do: :unreadable_answer

  defp ordered([{{_, index}, number, _, _} | [{{_, next_index}, next, _, _} | _] = rest]) do
    if next > number or (next == number and next_index > index),
      do: ordered(rest),
      else: :disordered
  end

  defp ordered(_one_or_none), do: :ok

  # The rows only the second answer has, once it has every row of the first. Those are compared as
  # whole objects, so a field or spelling only one provider uses makes them differ, and `match?/2`
  # tells 1 from 1.0, as `==` doesn't. A key it repeats at two heights could stand for a row of the
  # first and hide an added one, so it adds none.
  defp added(first, second) do
    first_rows = by_key(first)
    second_rows = by_key(second)

    cond do
      length(Map.keys(second_rows)) != length(second) ->
        :disordered

      not :lists.all(fn {key, _, _, _} -> Map.has_key?(second_rows, key) end, first) ->
        :rows_missing

      not :lists.all(
        fn {key, _, _, _} = row -> match?(^row, Map.fetch!(second_rows, key)) end,
        first
      ) ->
        :rows_differ

      true ->
        case :lists.filter(fn {key, _, _, _} -> not Map.has_key?(first_rows, key) end, second) do
          [] -> :same_answer
          added -> {:ok, added}
        end
    end
  end

  defp by_key(rows),
    do: :lists.foldl(fn {key, _, _, _} = row, acc -> Map.put(acc, key, row) end, %{}, rows)

  defp numbers(rows),
    do: :lists.foldl(fn {_, number, _, _}, acc -> Map.put(acc, number, true) end, %{}, rows)

  # The block of each height the rows fill, or why the first unsupported row isn't supported.
  defp supported(rows, span, held, present, answer) do
    :lists.foldl(
      fn
        {_, number, _, _} = row, {:ok, blocks} ->
          with {:ok, header} <- support(row, span, held, present, answer) do
            if :lists.any(fn %{number: height} -> height == number end, blocks),
              do: {:ok, blocks},
              else: {:ok, [block(header) | blocks]}
          end

        _row, reason ->
          reason
      end,
      {:ok, []},
      rows
    )
  end

  defp support({{hash, _} = key, number, _, _}, span, held, present, answer) do
    %{operator: operator, carried: carried} = answer

    cond do
      not covers?(span, number, hash) ->
        :filter

      Map.has_key?(present, number) ->
        :partial_block

      true ->
        with {:ok, [%{hash: only} | _] = headers} <- at(held, number) do
          cond do
            only != hash -> :different_block
            not Map.has_key?(carried, key) -> :bloom_disagrees
            true -> independent(headers, operator)
          end
        end
    end
  end

  defp independent(headers, operator) do
    case :lists.search(fn %{operator: from} -> other?(from, operator) end, headers) do
      {:value, header} -> {:ok, header}
      false -> :no_other_operator
    end
  end

  defp fills(blocks, gaps) do
    suspects = hashes(gaps)

    if :lists.any(fn hash -> :lists.member(hash, suspects) end, hashes(blocks)),
      do: :ok,
      else: :not_at_gap
  end

  defp hashes(blocks), do: :lists.map(fn %{hash: hash} -> hash end, blocks)

  defp selected(rows, criteria),
    do: if(LogProof.selects_rows?(rows, criteria), do: :ok, else: :filter)

  defp pick(heights, kind) do
    :lists.flatmap(
      fn
        {^kind, value} -> [value]
        _other -> []
      end,
      heights
    )
  end

  defp newest([reason | _]), do: reason

  defp block(%{number: number, hash: hash, from: from}),
    do: %{number: number, hash: hash, from: from}

  defp finding(result, reason, blocks), do: %{result: result, reason: reason, blocks: blocks}
end
