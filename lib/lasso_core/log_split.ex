defmodule LassoCore.LogSplit do
  @moduledoc """
  Whether a numeric `eth_getLogs` range is read whole, as today, or as consecutive pieces, and
  which pieces.

  Each provider is given in route order as a map: `id`, `operator` (its inferred operator key, or
  `nil` when unknown), `declared` (its configured `max_block_range`, or `nil`), `served` (the
  widest span it has served, or `nil`), `oldest` (the oldest block it serves logs for, or `nil`
  for all), `rest_until` (the millisecond until which it rests, or `nil`) and `budget` (the sends
  its typed-in request budget still admits before the deadline, or `nil` for no budget). A
  declared span wins over a served one. Before the whole send only a declared span limits a
  provider, so a width served by an earlier read narrows no later one. Once the whole send has
  failed, a provider takes its declared span, else the widest it served, else, for this read
  only, half the read's width.

  A read is the inclusive range `from` to `to`, the `head`, the chain's `block_time_ms`, `now_ms`
  and `deadline_ms`, `compare?` (whether `verify_logs: full` compares it), `failed` (the providers
  whose whole send for this read failed) and `whole`: `:none` before the whole send, `:timeout`
  when it ran out of time, `:failed` when it failed otherwise. The chain's unsettled depth is
  `depth/1` blocks below the head.

  Settings are `split?`, `max_pieces`, `window`, how many pieces are read at once, `floor_ms`,
  the least time an attempt gets, and
  `first_try_percent`, the share of the time left the whole send gets, as
  `LassoCore.Budget.first_try_percent/0` sets it for a first try.

  `plan/3` answers:

    * `:whole`: read as today. Splitting is off, two ready providers take the range whole, or
      one does and the read is not compared, or no provider is ready and none rests.
    * `{:pieces, plan}`: read `plan.pieces` in order, each at most `plan.span` blocks. A piece
      covers no seam inside the unsettled depth, so the unsettled tail is one piece. `plan.paired?`
      says whether two operators take each piece, so a piece has a second try elsewhere and,
      when compared, a peer. `plan.sends` caps the read's sends, retries, halvings and the header
      reads included: the pieces and nine more when a ready provider declares its span, and
      otherwise `max_pieces` and nine more (two header reads, three kept for the newest piece's
      first move and four for other failovers), since pieces laid at a served or trial width may be
      refused and halved. When one provider alone takes the span, the pieces count at the
      next-narrower span a provider takes, at most `max_pieces`, so pieces it refuses can be cut
      for the others. `plan.providers` names the ready providers the pieces may go to, in
      route order: a resting provider gets none. `plan.declared` maps each of them that
      declares a span to that span.
    * `{:range, size}`: no plan fits; `size` is the widest range that would be read now, or
      `nil` when none would.
    * `{:busy, retry_at_ms}`: every provider that holds the range's blocks rests, so a smaller
      read would not help and the same read works once the first rest ends.
    * `:today`: the whole send ran out of time and what is left cannot cover the pieces, so the
      read ends with the error it already has.

  A resting provider and one whose whole send failed are left out of the plan from the start.
  Pieces use the widest span two distinct known operators take, when the read then fits in
  `max_pieces`, and otherwise the widest span one ready provider takes. A plan is admitted only
  when every round of `window` pieces and the header read get the floor before the deadline and the budgets of the
  providers that take the span cover every piece.
  """

  alias LassoCore.Budget

  @type provider :: %{
          id: term(),
          operator: term() | nil,
          declared: pos_integer() | nil,
          served: pos_integer() | nil,
          oldest: non_neg_integer() | nil,
          rest_until: integer() | nil,
          budget: non_neg_integer() | nil
        }
  @type read :: %{
          from: non_neg_integer(),
          to: non_neg_integer(),
          head: non_neg_integer(),
          block_time_ms: pos_integer(),
          now_ms: integer(),
          deadline_ms: integer(),
          compare?: boolean(),
          failed: [term()],
          whole: :none | :timeout | :failed
        }
  @type settings :: %{
          split?: boolean(),
          max_pieces: pos_integer(),
          window: pos_integer(),
          floor_ms: pos_integer(),
          first_try_percent: pos_integer()
        }
  @type piece :: {non_neg_integer(), non_neg_integer()}
  @type plan :: %{
          span: pos_integer(),
          pieces: [piece()],
          paired?: boolean(),
          sends: pos_integer(),
          providers: [term()],
          declared: %{optional(term()) => pos_integer()}
        }
  @type decision ::
          :whole
          | :today
          | {:pieces, plan()}
          | {:range, pos_integer() | nil}
          | {:busy, integer()}

  @spare_sends 9
  @unsettled_ms 60_000
  # The deepest reorg recorded on Ethereum, seven blocks on its beacon chain, so a slow chain's
  # depth is never shallower.
  @min_depth 7

  @doc "How the read is sent, as the module doc describes."
  @spec plan(read(), [provider()], settings()) :: decision()
  def plan(_read, _providers, %{split?: false}), do: :whole

  def plan(
        %{from: from, to: to, now_ms: now_ms, compare?: compare?, whole: whole} = read,
        providers,
        settings
      ) do
    holders = holders(read, providers)

    ready =
      :lists.map(
        fn provider -> trial(provider, read) end,
        :lists.filter(fn provider -> not resting?(provider, now_ms) end, holders)
      )

    takers = :lists.filter(fn provider -> takes?(provider, to - from + 1, whole) end, ready)

    cond do
      ready == [] -> rested(holders, now_ms)
      length(takers) >= 2 -> :whole
      length(takers) == 1 and not compare? -> :whole
      length(takers) == 1 -> paired(read, ready, settings)
      true -> pieces(read, ready, settings)
    end
  end

  @doc """
  The widest range a refusal names: with splitting off, the widest span a ready provider
  takes; with it on, the most pieces `plan/3` would admit times that span.
  """
  @spec size(read(), [provider()], settings()) :: pos_integer() | nil
  def size(%{now_ms: now_ms} = read, providers, settings) do
    ready =
      :lists.filter(fn provider -> not resting?(provider, now_ms) end, holders(read, providers))

    widest(read, ready, settings)
  end

  @doc """
  Whether a piece's new failure replaces the one it holds as the error its read would end
  with: a final error over a size refusal, over a rest, over any other, and among equals the
  newer.
  """
  @spec stronger?(atom(), atom() | nil) :: boolean()
  def stronger?(_new, nil), do: true
  def stronger?(new, held), do: strength(new) >= strength(held)

  defp strength(:final), do: 3
  defp strength(:size), do: 2
  defp strength(:rate), do: 1
  defp strength(_retry), do: 0

  @doc """
  How many blocks below the head a chain can still change: about a minute of blocks, at least
  the deepest reorg recorded on a slow chain. A seam is a risk only there.
  """
  @spec depth(pos_integer()) :: pos_integer()
  def depth(block_time_ms), do: max(@min_depth, div(@unsettled_ms, block_time_ms))

  @doc """
  Whether a split read with `rounds` rounds of pieces still to run fits in the time `left`: each
  round, and the closing header read after them, gets the floor.
  """
  @spec fits?(integer(), non_neg_integer(), pos_integer()) :: boolean()
  def fits?(left, rounds, floor), do: (rounds + 1) * floor <= left

  @doc """
  The time an attempt of a split read gets, with `rounds` rounds still to run counting its own:
  the first try's share of the time `left`, but no more than leaves each later round the floor,
  and never under the floor. A hanging provider so costs one attempt, not the read.
  """
  @spec share(integer(), pos_integer(), pos_integer()) :: integer()
  def share(left, rounds, floor) do
    first_try = div(left * Budget.first_try_percent(), 100)
    max(min(first_try, left - (rounds - 1) * floor), floor)
  end

  @doc """
  Whether the whole send is cut to its share (`whole_ms/2`): only when a timeout on it, from any
  one provider or none, would still leave a plan of pieces. Otherwise the cut would only turn a
  slow whole answer into the client's timeout, so the whole send keeps the full deadline.
  """
  @spec cut?(read(), [provider()], settings()) :: boolean()
  def cut?(%{now_ms: now_ms, failed: failed} = read, providers, settings) do
    later = %{read | now_ms: now_ms + whole_ms(read, settings), whole: :timeout}

    :lists.any(
      fn timed_out ->
        pieces?(plan(%{later | failed: timed_out ++ failed}, providers, settings))
      end,
      [[] | :lists.map(fn %{id: id} -> [id] end, providers)]
    )
  end

  defp pieces?({:pieces, _plan}), do: true
  defp pieces?(_decision), do: false

  @doc "The time the whole send gets: its share of the time left, at least the floor."
  @spec whole_ms(read(), settings()) :: non_neg_integer()
  def whole_ms(%{now_ms: now_ms, deadline_ms: deadline_ms}, %{
        floor_ms: floor_ms,
        first_try_percent: percent
      }) do
    left = deadline_ms - now_ms
    min(left, max(floor_ms, div(left * percent, 100)))
  end

  defp holders(%{failed: failed} = read, providers) do
    :lists.filter(
      fn %{id: id} = provider -> not :lists.member(id, failed) and holds?(provider, read) end,
      providers
    )
  end

  defp rested(holders, now_ms) do
    case :lists.filter(fn provider -> resting?(provider, now_ms) end, holders) do
      [] -> :whole
      resting -> {:busy, :lists.min(:lists.map(fn %{rest_until: until} -> until end, resting))}
    end
  end

  # One provider takes the range whole, but a compared read has no peer for it: it is split up
  # front when two operators take each piece, and otherwise sent whole.
  defp paired(read, ready, settings) do
    case spans(read, ready, settings) do
      [{span, true} | _] -> admit(read, ready, settings, span, true, :whole)
      _unpaired -> :whole
    end
  end

  defp pieces(read, ready, settings) do
    case spans(read, ready, settings) do
      [] -> {:range, widest(read, ready, settings)}
      [{span, paired?} | _] -> admit(read, ready, settings, span, paired?, :refuse)
    end
  end

  defp admit(
         %{from: from, to: to, whole: whole} = read,
         ready,
         settings,
         span,
         paired?,
         otherwise
       ) do
    count = count(to - from + 1, span)

    cond do
      admitted?(read, ready, settings, span, count) ->
        pieces = lay(from, to, span, [])
        ids = :lists.map(fn %{id: id} -> id end, ready)
        sends = sends(ready, to - from + 1, span, count, settings)

        {:pieces,
         %{
           span: span,
           pieces: pieces,
           paired?: paired?,
           sends: sends,
           providers: ids,
           declared: declared_spans(ready)
         }}

      otherwise == :whole ->
        :whole

      whole == :timeout and not timely?(read, settings, count) ->
        :today

      true ->
        {:range, widest(read, ready, settings)}
    end
  end

  # The spans a plan may use, most preferred first: the widest two operators take, then the
  # widest one provider takes, each only when the read fits in `max_pieces` and the unsettled
  # tail fits in one piece.
  defp spans(%{from: from, to: to} = read, ready, %{max_pieces: max_pieces}) do
    tail = tail(read)
    single = single(ready)
    pair = pair(ready)

    :lists.filter(
      fn {span, _paired?} ->
        is_integer(span) and span >= tail and count(to - from + 1, span) <= max_pieces
      end,
      [{pair, true}, {single, pair != nil and single == pair}]
    )
  end

  defp widest(_read, ready, %{split?: false}), do: single(ready)

  defp widest(read, ready, %{max_pieces: max_pieces} = settings) do
    case single(ready) do
      nil ->
        nil

      span ->
        if span < tail(read) do
          span
        else
          most =
            :lists.foldl(
              fn count, best ->
                if admitted?(read, ready, settings, span, count), do: count, else: best
              end,
              0,
              counts(max_pieces, [])
            )

          if most == 0, do: nil, else: most * span
        end
    end
  end

  defp declared_spans(ready) do
    :lists.foldl(
      fn
        %{id: id, declared: span}, acc when is_integer(span) -> Map.put(acc, id, span)
        _provider, acc -> acc
      end,
      %{},
      ready
    )
  end

  defp sends(ready, blocks, span, count, %{max_pieces: max_pieces}) do
    if :lists.any(fn %{declared: declared} -> declared != nil end, ready),
      do: min(max(count, narrower(ready, blocks, span)), max_pieces) + @spare_sends,
      else: max_pieces + @spare_sends
  end

  # When one provider alone takes the span, its pieces count at the next-narrower span a
  # provider takes, so pieces it refuses can still be cut for the others.
  defp narrower(ready, blocks, span) do
    case :lists.filter(fn provider -> wider?(span(provider), span) end, ready) do
      [_alone] ->
        case :lists.foldl(
               fn provider, widest -> narrower_span(span(provider), span, widest) end,
               0,
               ready
             ) do
          0 -> 0
          next -> count(blocks, next)
        end

      _shared ->
        0
    end
  end

  defp wider?(nil, _span), do: false
  defp wider?(known, span), do: known >= span

  defp narrower_span(known, span, widest) when is_integer(known) and known < span,
    do: max(known, widest)

  defp narrower_span(_known, _span, widest), do: widest

  defp admitted?(read, ready, settings, span, count),
    do: timely?(read, settings, count) and covered?(ready, span, count)

  # Every round of `window` pieces and the header read before serving get the floor before the
  # deadline.
  defp timely?(%{now_ms: now_ms, deadline_ms: deadline_ms}, settings, count) do
    %{floor_ms: floor_ms, window: window} = settings
    fits?(deadline_ms - now_ms, div(count + window - 1, window), floor_ms)
  end

  defp covered?(ready, span, count) do
    budgets =
      :lists.flatmap(
        fn %{budget: budget} = provider ->
          if takes?(provider, span, :pieces), do: [budget], else: []
        end,
        ready
      )

    cond do
      budgets == [] -> false
      :lists.member(nil, budgets) -> true
      true -> :lists.sum(budgets) >= count
    end
  end

  defp single(ready) do
    case known(ready) do
      [] -> nil
      spans -> :lists.foldl(fn span, widest -> max(span, widest) end, 0, spans)
    end
  end

  # The second widest of the operators' widest known spans, counting each known operator once.
  defp pair(ready) do
    widest =
      :lists.foldl(
        fn %{operator: operator} = provider, acc ->
          case {operator, span(provider)} do
            {nil, _span} -> acc
            {_operator, nil} -> acc
            {operator, span} -> Map.put(acc, operator, max(span, Map.get(acc, operator, 0)))
          end
        end,
        %{},
        ready
      )

    case :lists.sort(fn a, b -> a >= b end, Map.values(widest)) do
      [_first, second | _rest] -> second
      _fewer -> nil
    end
  end

  defp known(ready), do: :lists.filter(fn span -> span != nil end, :lists.map(&span/1, ready))

  defp span(%{declared: declared}) when is_integer(declared), do: declared
  defp span(%{served: nil} = provider), do: Map.get(provider, :trial)
  defp span(%{served: served}), do: served

  # Once the whole send has failed, a provider with no known span is tried at half the read's
  # width, for this read only.
  defp trial(provider, %{whole: :none}), do: provider

  defp trial(provider, %{from: from, to: to}) do
    if span(provider) == nil,
      do: Map.put(provider, :trial, div(to - from + 2, 2)),
      else: provider
  end

  # Before the whole send, only a declared span keeps a provider from the whole range: a span
  # it served earlier is no limit, so no read is narrowed by what an earlier one learned.
  defp takes?(%{declared: nil}, _blocks, :none), do: true

  defp takes?(provider, blocks, _whole) do
    case span(provider) do
      nil -> true
      span -> span >= blocks
    end
  end

  defp holds?(%{oldest: nil}, _read), do: true
  defp holds?(%{oldest: oldest}, %{from: from}), do: oldest <= from

  defp resting?(%{rest_until: until}, now_ms), do: is_integer(until) and until > now_ms

  defp tail(%{from: from, to: to, head: head, block_time_ms: block_time_ms}) do
    unsettled = head - depth(block_time_ms) + 1

    if to < unsettled, do: 0, else: to - max(from, unsettled) + 1
  end

  defp count(blocks, span), do: div(blocks + span - 1, span)

  defp counts(0, acc), do: acc
  defp counts(n, acc), do: counts(n - 1, [n | acc])

  # Pieces from the top down, so the newest piece is whole and the oldest may be short.
  defp lay(from, to, span, acc) when to - from + 1 <= span, do: [{from, to} | acc]
  defp lay(from, to, span, acc), do: lay(from, to - span, span, [{to - span + 1, to} | acc])

  @doc """
  Whether the pieces' decoded rows, given in piece order as `{{from, to}, rows}`, join into one
  answer: every row inside its piece's blocks, rows in strictly rising block and log index
  order across the whole read, each block hash at one height, and every row at block `to`
  carrying the `anchor`'s hash, where `anchor` is `{to, hash}`. Strict order rules out a log
  twice, and disjoint pieces a hash in two pieces. Each piece already passed the filter check a
  whole reply passes.
  """
  @spec joined([{piece(), [map()]}], {non_neg_integer(), binary()}) ::
          :ok
          | {:error,
             :unreadable | :outside_piece | :unordered | :hash_at_two_heights | :off_anchor}
  def joined(pieces, anchor) do
    result =
      :lists.foldl(
        fn
          {piece, rows}, {:ok, last, hashes} when is_list(rows) ->
            rows_in(piece, rows, last, hashes, anchor)

          _piece, {:ok, _last, _hashes} ->
            {:error, :unreadable}

          _piece, error ->
            error
        end,
        {:ok, nil, %{}},
        pieces
      )

    case result do
      {:ok, _last, _hashes} -> :ok
      error -> error
    end
  end

  defp rows_in(_piece, [], last, hashes, _anchor), do: {:ok, last, hashes}

  defp rows_in({from, to} = piece, [row | rest], last, hashes, anchor) do
    with {:ok, number, index, hash} <- row_key(row),
         :ok <- inside(number, from, to),
         :ok <- after_last(last, {number, index}),
         :ok <- one_height(hashes, hash, number),
         :ok <- on_anchor(anchor, number, hash) do
      rows_in(piece, rest, {number, index}, Map.put(hashes, hash, number), anchor)
    end
  end

  defp on_anchor({number, anchor}, number, hash) do
    if :string.casefold(hash) == :string.casefold(anchor),
      do: :ok,
      else: {:error, :off_anchor}
  end

  defp on_anchor(_anchor, _number, _hash), do: :ok

  defp row_key(%{"blockNumber" => number, "logIndex" => index, "blockHash" => hash})
       when is_binary(hash) do
    case {hex_quantity(number), hex_quantity(index)} do
      {{:ok, number}, {:ok, index}} -> {:ok, number, index, hash}
      _unreadable -> {:error, :unreadable}
    end
  end

  defp row_key(_row), do: {:error, :unreadable}

  defp inside(number, from, to) when number >= from and number <= to, do: :ok
  defp inside(_number, _from, _to), do: {:error, :outside_piece}

  defp after_last(nil, _key), do: :ok
  defp after_last(last, key) when key > last, do: :ok
  defp after_last(_last, _key), do: {:error, :unordered}

  defp one_height(hashes, hash, number) do
    case Map.get(hashes, hash, number) do
      ^number -> :ok
      _other -> {:error, :hash_at_two_heights}
    end
  end

  defp hex_quantity(<<?0, x, hex::binary>>)
       when x in [?x, ?X] and byte_size(hex) >= 1 and byte_size(hex) <= 64 do
    padded = if div(byte_size(hex), 2) * 2 == byte_size(hex), do: hex, else: "0" <> hex

    case Base.decode16(padded, case: :mixed) do
      {:ok, bytes} -> {:ok, :binary.decode_unsigned(bytes)}
      :error -> :error
    end
  end

  defp hex_quantity(_value), do: :error
end
