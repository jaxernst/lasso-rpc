defmodule LassoCore.Engine.Split do
  @moduledoc """
  The root of a split numeric `eth_getLogs` read: one lifecycle and one finish for all its
  pieces.

  The root owns every piece's state, one allowance of sends, the caller's deadline and the
  read's only answer. Each child is one send: an ordinary request for one piece's range, which
  runs the request pipeline unchanged and reports one result. A failover is the root starting
  that piece again without the provider that failed it, so no send leaves without the root
  reserving it first, and only the root allows another send, a move of the tail or the answer.

  `new/1` takes the plan: `pieces` in block order, `sends` (the allowance, `pieces + 9` from
  `LassoCore.LogSplit`), optional `spent` (sends already made for this read, such as a failed
  whole send), `providers` (the candidate ids), `parallel` (children at once), `deadline_us`,
  `floor_us` (the least time an attempt gets), `max_pieces`, optional `unsettled` (the first block
  inside the chain's unsettled depth: no cut of the newest piece leaves a seam at or above it),
  `compared` (every piece is compared with another
  operator, so the newest piece is not pinned) and optional `declared` (each provider's stated
  span, wider pieces it refuses).

  Events:
    * `:start`;
    * `{:header, ref, {:ok, hash} | :no_block | {:failed, provider} | :failed, sends}`: the
      hash of the range's last block, no block at that height, or a failed read and its
      provider, if known;
    * `{:piece, ref, {:ok, facts}}`, where `facts` holds `provider`, `comparison` and `sends`;
    * `{:piece, ref, {:failed, failure}}`, where `failure` holds `provider`, `class`, `sends` and,
      for a rest, `retry_at_us`;
    * `{:join, :ok | {:error, reason}}`: whether the held pieces join;
    * `:too_large`: the held pieces' bytes passed the limit of one answer;
    * `:caller_gone`: no one waits for the answer any more;
    * `:timeout`, delivered at the deadline.

  A child's `sends` is 0 or 1. A failure's `class` is `:retry` (another provider may serve the
  piece), `:size` (the provider refused the piece's size or range), `:rate` (the provider rests
  until `retry_at_us`) or `:final` (the error is the answer whoever is asked).

  Commands, in execution order:
    * `{:header, ref, until_us, pin}` reads the last block's hash, from the provider `pin`
      names, or by ordinary routing when `pin` is `nil`;
    * `{:piece, ref, index, {from, to}, excluded, until_us, pin}` starts a child, sent to the
      provider `pin` names, or by ordinary routing without the `excluded` providers when `pin`
      is `nil`;
    * `{:discard, ref}` drops the bytes of the piece held from child `ref` before it is read
      again;
    * `{:cancel, refs}` stops running children; their late results are answered with
      `{:release, ref}`, never with a send or a second answer;
    * `{:join, refs, anchor}` joins the pieces held from these children, in block order, where
      `anchor` is `{to, hash}`: every row at the range's last block must carry that hash;
    * `{:finish, {kind, value, totals}}`, once, where `kind` is `:served` (with each piece's
      provider in block order and the weakest comparison), `:busy` (the earliest retry time) or
      `:error`, and `totals` counts pieces, the sends reserved and the most children in flight.
      An error that a piece's reads end, by a final failure or with no send left to retry it, is
      `{:piece, {from, to}}`, the piece's range.
      The reservation only admits sends; what was really sent is counted where it is sent.

  The newest piece is read between two headers from one provider: the opening header, read as
  the first older pieces start, from the plan's first provider whose stated width (`declared`)
  takes the newest piece, and the closing header, read from the provider that read the newest piece the moment it
  is held, while the other pieces go on. A provider that names the same hash for the range's last
  block before and after its newest piece had that block during the read, so a provider that was
  behind or on another branch then is caught. An opening header with no block or a failed read
  goes to the next such provider, which then reads the newest piece. The newest piece starts the
  moment its opening header is in, before any other waiting piece, and the older pieces go on
  while it moves. When the newest piece fails,
  the closing header names another hash, has no block or fails, or a row at the range's last block
  carries another hash, that provider is out for the newest piece, and the opening header, the
  newest piece and the closing header move together to the next provider that has failed none of
  them, again for each provider left, while the allowance and the deadline hold all three. Until
  the first move, other failovers leave three sends of the allowance for it; later moves take
  what is left.
  Otherwise the read ends: with `:tail_moving` only when two providers named different hashes for
  the range's last block, with the newest piece's error or `:header` when its last read or header
  read failed, and otherwise with `:newest_unread`. A compared read does not pin the newest
  piece, since a pinned piece is not compared: the other operator's answer checks its rows
  instead. A newest piece no other operator checked is read once more, pinned, when the
  allowance holds that send, and the answer keeps the weaker comparison. A node whose log index
  lags its own headers is not caught; a whole read has that exposure too.

  A piece every provider refused for its size is halved, again if need be, while both halves,
  the queued pieces and the closing header read fit the allowance, the piece cap and the
  deadline. A provider that refused a width gets only narrower pieces for the rest of the read.
  Once every provider refused a piece no wider than the narrowest the piece cap allows, the read
  ends with the size refusal at once. That refusal names a width only when a piece of that width
  was served in this read.

  A piece that failed otherwise, a rest included, goes to a provider left at its width. With
  none left, it is cut in equal parts to the widest width a provider that has not failed it
  takes, while the parts fit as a halving's halves must; the newest piece's last part then moves
  with both headers. A piece no provider is left for at any width is read once more from the
  provider that failed it, when that failure named no size or rest and the allowance holds the
  send. Otherwise the read ends with the piece's error.
  """

  alias LassoCore.LogSplit

  @strength [:none, :not_compared, :compared, :other_disproven, :settled, :proven]

  @spec new(map()) :: map()
  def new(%{pieces: [_ | _] = pieces, sends: sends} = plan) when is_integer(sends) do
    count = length(pieces)

    %{
      phase: :new,
      plan: plan,
      count: count,
      pieces: number(pieces, 1, %{}),
      queue: :lists.reverse(seq(1, count - 1), []),
      running: %{},
      next_ref: 1,
      sends: sends,
      spent: Map.get(plan, :spent, 0),
      in_flight: 0,
      most_in_flight: 0,
      anchor: :none,
      anchor_by: nil,
      tail: :opening,
      moves: 0,
      tail_pinned: false,
      shunned: [],
      seen: %{},
      tail_failure: :none,
      rate: :none,
      too_large: declared(plan)
    }
  end

  # A provider that declares a span refuses any wider piece, as one that refused it would.
  defp declared(plan) do
    spans = Map.get(plan, :declared, %{})
    :lists.foldl(fn id, acc -> Map.put(acc, id, Map.get(spans, id) + 1) end, %{}, Map.keys(spans))
  end

  @doc "Processes one event at `now_us` and returns the commands in execution order."
  @spec step(map(), term(), integer()) :: {map(), list()}
  def step(%{phase: :done} = state, {:header, ref, _result, _sends}, _now_us),
    do: {state, [{:release, ref}]}

  def step(%{phase: :done} = state, {:piece, ref, _result}, _now_us),
    do: {state, [{:release, ref}]}

  def step(%{phase: :done} = state, _event, _now_us), do: {state, []}

  def step(%{phase: :new} = state, :start, now_us) do
    case reserve(%{state | phase: :anchor}) do
      {:ok, state} ->
        {state, commands} = header(state, now_us, :open, other_provider(state))
        launch(state, now_us, commands)

      :none ->
        finish(state, {:error, :no_sends})
    end
  end

  def step(%{running: running} = state, {:header, ref, result, sends}, now_us) do
    case Map.get(running, ref) do
      {:header, role, pin} ->
        header_result(settle_sends(drop(state, ref), sends), role, pin, result, now_us)

      _unknown ->
        {state, [{:release, ref}]}
    end
  end

  def step(%{running: running} = state, {:piece, ref, result}, now_us) do
    case Map.get(running, ref) do
      {:piece, index} -> piece_result(drop(state, ref), index, ref, result, now_us)
      _unknown -> {state, [{:release, ref}]}
    end
  end

  def step(%{phase: :join} = state, {:join, :ok}, _now_us), do: finish(state, served(state))

  def step(%{phase: :join, anchor_by: id} = state, {:join, {:error, :off_anchor}}, now_us),
    do: move(%{state | phase: :pieces, tail_failure: :unsettled} |> shun(id), now_us)

  def step(%{phase: :join} = state, {:join, {:error, reason}}, _now_us),
    do: finish(state, {:error, {:join, reason}})

  def step(state, :timeout, _now_us), do: stop(state, [], {:error, :deadline})
  def step(state, :too_large, _now_us), do: stop(state, [], {:error, :too_large})
  def step(state, :caller_gone, _now_us), do: stop(state, [], {:error, :caller_gone})

  # The opening header names the hash the newest piece is read against, and its provider reads
  # the newest piece, which starts before any other waiting piece.
  defp header_result(%{queue: queue, count: count} = state, :open, pin, {:ok, hash}, now_us) do
    state = see(state, pin, hash)

    state = %{
      state
      | phase: :pieces,
        anchor: hash,
        anchor_by: pin,
        tail: :open,
        queue: [count | queue]
    }

    launch(state, now_us, [])
  end

  # A first opening header that found no block or failed goes to the next provider that has
  # not failed the newest piece, while the allowance holds a send for it beside the move it keeps.
  defp header_result(%{phase: :anchor} = state, :open, pin, failed, now_us) do
    state = shun(%{state | tail_failure: header_failure(failed)}, pin)

    with id when id != nil <- other_provider(state),
         true <- spare?(state, 1),
         {:ok, state} <- reserve(state) do
      header(state, now_us, :open, id)
    else
      _none -> stop(state, [], ending(state))
    end
  end

  defp header_result(state, :open, pin, failed, now_us),
    do: move(shun(%{state | tail_failure: header_failure(failed)}, pin), now_us)

  defp header_result(%{anchor: hash} = state, :close, pin, {:ok, hash}, now_us),
    do: launch(%{see(state, pin, hash) | tail: :settled}, now_us, [])

  defp header_result(state, :close, pin, {:ok, hash}, now_us),
    do: move(shun(%{see(state, pin, hash) | tail_failure: :unsettled}, pin), now_us)

  defp header_result(state, :close, pin, failed, now_us),
    do: move(shun(%{state | tail_failure: header_failure(failed)}, pin), now_us)

  # A header with no block says nothing changed for certain; a failed one names its read.
  defp header_failure(:no_block), do: :unsettled
  defp header_failure(_failed), do: :header

  # The hash each provider last named for the range's last block.
  defp see(%{seen: seen} = state, nil, _hash), do: %{state | seen: seen}
  defp see(%{seen: seen} = state, id, hash), do: %{state | seen: Map.put(seen, id, hash)}

  # The newest piece and both its headers are read again, from the next provider that has failed
  # none of them, while the allowance holds those three sends beside the queued pieces and the
  # deadline holds three more rounds. Otherwise the read ends as `ending/1` says.
  defp move(%{count: count} = state, now_us) do
    with id when id != nil <- other_provider(state),
         true <- room?(state, 3) and admitted?(state, now_us, 3),
         {:ok, %{pieces: pieces, shunned: shunned, moves: moves} = state} <- reserve(state) do
      tail = Map.get(pieces, count)

      state = %{
        state
        | pieces: Map.put(pieces, count, %{tail | status: :queued, excluded: shunned}),
          moves: moves + 1,
          tail: :opening,
          anchor: :none,
          anchor_by: nil
      }

      {state, commands} = header(state, now_us, :open, id)
      launch(state, now_us, discard(tail) ++ commands)
    else
      _no_move -> cut_newest(state, now_us)
    end
  end

  # With no provider left for the newest piece at its width, it is cut as `retry/5` cuts a piece:
  # the older parts are queued, and the last part moves with both headers.
  defp cut_newest(%{pieces: pieces, count: count, shunned: shunned} = state, now_us) do
    %{excluded: excluded} = tail = Map.get(pieces, count)
    failed = %{tail | excluded: shunned ++ excluded}

    with true <- other_provider(state) == nil,
         %{count: newest, queue: queue} = cut <- narrowed(state, count, failed, now_us) do
      queue = :lists.filter(fn index -> index != newest end, queue)
      {state, commands} = move(%{cut | queue: queue}, now_us)
      {state, discard(tail) ++ commands}
    else
      _none -> stop(state, [], ending(state))
    end
  end

  # The newest blocks changed only when two providers named different hashes for the range's
  # last block. Otherwise the read ends with the newest piece's own error, the failed header's,
  # or, when only one provider disagreed with itself or had no block, a plain failure.
  defp ending(%{seen: seen, tail_failure: failure, pieces: pieces, count: count} = state) do
    cond do
      disagree?(Map.values(seen)) -> {:error, :tail_moving}
      failure == :piece -> exhausted(state, Map.get(pieces, count))
      failure == :header -> {:error, :header}
      true -> {:error, :newest_unread}
    end
  end

  defp disagree?([first | rest]), do: :lists.any(fn hash -> hash != first end, rest)
  defp disagree?([]), do: false

  defp discard(%{status: {:held, ref, _facts}}), do: [{:discard, ref}]
  defp discard(_piece), do: []

  # The first provider of the plan that has failed none of this read's headers or newest pieces
  # and is not barred from the newest piece.
  defp other_provider(%{plan: plan, shunned: shunned, pieces: pieces, count: count} = state) do
    barred = barred(state, Map.get(pieces, count))

    first_free(Map.fetch!(plan, :providers), shunned ++ barred)
  end

  defp first_free([], _taken), do: nil

  defp first_free([id | rest], taken),
    do: if(:lists.member(id, taken), do: first_free(rest, taken), else: id)

  defp shun(state, nil), do: state
  defp shun(%{shunned: shunned} = state, id), do: %{state | shunned: exclude(shunned, id)}

  defp piece_result(%{count: index} = state, index, ref, {:ok, facts}, now_us) do
    %{pieces: pieces, anchor_by: anchor_by, queue: queue} =
      state = settle_sends(state, Map.get(facts, :sends, 1))

    held = %{Map.get(pieces, index) | status: {:held, ref, facts}}

    if unchecked?(state, facts) do
      queued = %{held | status: :queued, excluded: []}
      state = %{state | tail_pinned: true, pieces: Map.put(pieces, index, queued)}
      launch(%{state | queue: [index | queue]}, now_us, [{:discard, ref}])
    else
      state = %{state | pieces: Map.put(pieces, index, held)}

      case reserve(state) do
        {:ok, state} ->
          {state, commands} =
            header(state, now_us, :close, Map.get(facts, :provider) || anchor_by)

          launch(state, now_us, commands)

        :none ->
          stop(state, [], {:error, :no_sends})
      end
    end
  end

  defp piece_result(state, index, ref, {:ok, facts}, now_us) do
    %{pieces: pieces} = state = settle_sends(state, Map.get(facts, :sends, 1))
    held = %{Map.get(pieces, index) | status: {:held, ref, facts}}
    state = %{state | pieces: Map.put(pieces, index, held)}

    launch(state, now_us, [])
  end

  defp piece_result(state, index, _ref, {:failed, failure}, now_us) do
    %{pieces: pieces, count: count} = state = settle_sends(state, Map.get(failure, :sends, 1))
    %{excluded: excluded} = piece = Map.get(pieces, index)
    provider = Map.get(failure, :provider)
    piece = %{piece | status: :queued, excluded: exclude(excluded, provider)}
    state = refused_size(%{state | pieces: Map.put(pieces, index, piece)}, piece, failure)

    case Map.get(failure, :class) do
      :final ->
        stop(state, [], {:error, {:piece, Map.get(piece, :range)}})

      :size ->
        cond do
          nobody?(state) -> stop(state, [], {:error, {:size, served_width(state)}})
          not left?(state, piece) -> halve(state, index, piece, now_us, [])
          index == count -> move(failed_tail(state, provider), now_us)
          true -> retry(state, index, piece, failure, now_us)
        end

      class ->
        state =
          if class == :rate, do: note_rate(state, Map.get(failure, :retry_at_us)), else: state

        if index == count,
          do: move(again_tail(failed_tail(state, provider), failure, now_us), now_us),
          else: retry(state, index, piece, failure, now_us)
    end
  end

  # A newest piece that failed with no other provider left for it at any width is read once
  # more, with its headers, from the provider that failed it, when that failure named no size or
  # rest.
  defp again_tail(%{pieces: pieces, count: count, shunned: shunned} = state, failure, now_us) do
    %{excluded: excluded} = tail = Map.get(pieces, count)
    provider = Map.get(failure, :provider)

    if other_provider(state) == nil and again?(tail, failure) and
         narrowed(state, count, %{tail | excluded: shunned ++ excluded}, now_us) == :none do
      tail = %{tail | excluded: without(excluded, provider)} |> Map.put(:again, true)
      %{state | shunned: without(shunned, provider), pieces: Map.put(pieces, count, tail)}
    else
      state
    end
  end

  defp again?(piece, failure),
    do:
      Map.get(failure, :class) == :retry and Map.get(failure, :provider) != nil and
        not Map.get(piece, :again, false)

  # The provider that failed the newest piece is out for it; a pinned piece's failure names its
  # pin even when the failure names no provider.
  defp failed_tail(%{anchor_by: anchor_by, pieces: pieces, count: count} = state, provider) do
    %{excluded: excluded} = tail = Map.get(pieces, count)
    id = provider || if(pinned?(state), do: anchor_by)

    state = %{
      state
      | tail_failure: :piece,
        pieces: Map.put(pieces, count, %{tail | excluded: exclude(excluded, id)})
    }

    shun(state, id)
  end

  defp pinned?(%{plan: plan, tail_pinned: again}),
    do: again or not Map.get(plan, :compared, false)

  # An unpinned newest piece of a compared read that no other operator checked is read once
  # more from the provider of its opening header, when the allowance holds that send beside the
  # move it keeps.
  defp unchecked?(%{plan: plan, tail_pinned: false, anchor_by: id} = state, facts)
       when id != nil do
    Map.get(plan, :compared, false) and
      :lists.member(Map.get(facts, :comparison, :none), [:none, :not_compared]) and
      spare?(state, 1)
  end

  defp unchecked?(_state, _facts), do: false

  # A failed piece goes to a provider left at its width. With none left, it is cut to the widest
  # width a provider that has not failed it takes; with no such provider, it is read once more
  # from the provider that failed it, when that failure named no size or rest. Otherwise the read
  # ends with the piece's error.
  defp retry(%{queue: queue, pieces: pieces} = state, index, piece, failure, now_us) do
    cond do
      left?(state, piece) ->
        if spare?(state, 1),
          do: launch(%{state | queue: [index | queue]}, now_us, []),
          else: stop(state, [], exhausted(state, piece))

      (cut = narrowed(state, index, piece, now_us)) != :none ->
        launch(cut, now_us, [])

      again?(piece, failure) and spare?(state, 1) ->
        %{excluded: excluded} = piece
        excluded = without(excluded, Map.get(failure, :provider))
        again = Map.put(%{piece | excluded: excluded}, :again, true)

        launch(
          %{state | queue: [index | queue], pieces: Map.put(pieces, index, again)},
          now_us,
          []
        )

      true ->
        stop(state, [], exhausted(state, piece))
    end
  end

  # The piece in equal parts no wider than the widest width a provider that has not failed it
  # takes, when the parts, the queued pieces and the closing header fit the allowance, the piece
  # cap and the deadline.
  defp narrowed(%{plan: plan, count: count, too_large: too_large} = state, index, piece, now_us) do
    %{range: {from, to}, excluded: excluded} = piece

    widest =
      :lists.foldl(
        fn id, widest ->
          if :lists.member(id, excluded) or not Map.has_key?(too_large, id),
            do: widest,
            else: max(widest, Map.get(too_large, id) - 1)
        end,
        0,
        Map.fetch!(plan, :providers)
      )

    case widest do
      0 ->
        :none

      width ->
        parts = div(to - from + width, width)

        fits =
          parts >= 2 and settled_seams?(plan, index == count, from, to, parts) and
            count + parts - 1 <= Map.get(plan, :max_pieces, count + parts - 1) and
            spare?(state, parts)

        cut = if fits, do: split_piece(state, index, even(from, to, parts)), else: state
        if fits and admitted?(cut, now_us, 1), do: cut, else: :none
    end
  end

  # A cut of the newest piece leaves no seam inside the unsettled depth: its last part starts at
  # or below the first unsettled block.
  defp settled_seams?(plan, newest?, from, to, parts) do
    case Map.get(plan, :unsettled) do
      first when newest? and is_integer(first) -> to - div(to - from + 1, parts) + 1 <= first
      _other -> true
    end
  end

  # `parts` consecutive ranges covering `from` to `to`, the wider ones first.
  defp even(from, to, 1), do: [{from, to}]

  defp even(from, to, parts) do
    width = div(to - from + parts, parts)
    [{from, from + width - 1} | even(from + width, to, parts - 1)]
  end

  defp exhausted(%{rate: :none}, %{range: range}), do: {:error, {:piece, range}}
  defp exhausted(%{rate: retry_at}, _piece), do: {:busy, retry_at}

  # Every provider left refused the piece's size, so it is halved, again if need be. A halving
  # needs room for both halves, the pieces still queued and the closing header read: in the
  # allowance, within the piece cap and before the deadline at the floor. Otherwise the read ends
  # with the size refusal. The newest piece is never halved while it reaches the unsettled depth.
  defp halve(state, index, %{range: {from, to}}, now_us, commands) do
    %{plan: plan, count: count} = state

    refused =
      to == from or
        not settled_seams?(plan, index == count, from, to, 2) or
        count + 1 > Map.get(plan, :max_pieces, count + 1) or
        not spare?(state, 2)

    halved = if refused, do: state, else: split_piece(state, index, even(from, to, 2))

    if refused or not admitted?(halved, now_us, 1),
      do: stop(state, commands, {:error, {:size, served_width(state)}}),
      else: launch(halved, now_us, commands)
  end

  # Every provider refused a piece no wider than the narrowest width `max_pieces` pieces allow,
  # so no plan within the piece cap is served.
  defp nobody?(%{plan: plan, pieces: pieces, count: count, too_large: too_large}) do
    %{range: {from, _}} = Map.get(pieces, 1)
    %{range: {_, to}} = Map.get(pieces, count)
    max_pieces = Map.get(plan, :max_pieces, count)
    narrowest = div(to - from + max_pieces, max_pieces)

    :lists.all(
      fn id -> Map.get(too_large, id, narrowest + 1) <= narrowest end,
      Map.fetch!(plan, :providers)
    )
  end

  # A provider that refused a piece for its size gets only strictly narrower pieces for the rest
  # of this read.
  defp refused_size(state, %{range: {from, to}}, %{class: :size, provider: provider})
       when provider != nil do
    %{too_large: too_large} = state
    width = to - from + 1

    %{
      state
      | too_large: Map.put(too_large, provider, min(width, Map.get(too_large, provider, width)))
    }
  end

  defp refused_size(state, _piece, _failure), do: state

  # The providers a piece may not go to: those that failed it, and those that refused a piece at
  # least as wide for its size.
  defp barred(%{too_large: too_large}, %{range: {from, to}, excluded: excluded}) do
    width = to - from + 1

    :lists.foldl(
      fn provider, acc ->
        if Map.get(too_large, provider) <= width, do: exclude(acc, provider), else: acc
      end,
      excluded,
      Map.keys(too_large)
    )
  end

  # The widest piece served in this read, the only width a size refusal may name.
  defp served_width(%{pieces: pieces, count: count}) do
    :lists.foldl(
      fn i, widest ->
        case Map.get(pieces, i) do
          %{status: {:held, _ref, _facts}, range: {from, to}} -> max(widest || 0, to - from + 1)
          _other -> widest
        end
      end,
      nil,
      seq(1, count)
    )
  end

  # The piece at `index` replaced by pieces over `ranges`, in block order.
  defp split_piece(state, index, ranges) do
    %{pieces: pieces, count: count, queue: queue, running: running} = state
    added = length(ranges) - 1

    moved =
      :lists.foldl(
        fn
          i, acc when i < index -> Map.put(acc, i, Map.get(pieces, i))
          i, acc when i == index -> number(ranges, index, acc)
          i, acc -> Map.put(acc, i + added, Map.get(pieces, i))
        end,
        %{},
        seq(1, count)
      )

    shifted = :lists.map(fn i -> if(i > index, do: i + added, else: i) end, queue)

    renumbered =
      :lists.foldl(
        fn ref, acc ->
          case Map.get(running, ref) do
            {:piece, i} when i > index -> Map.put(acc, ref, {:piece, i + added})
            other -> Map.put(acc, ref, other)
          end
        end,
        %{},
        Map.keys(running)
      )

    %{
      state
      | pieces: moved,
        running: renumbered,
        count: count + added,
        queue: seq(index, index + added) ++ shifted
    }
  end

  # Starts queued pieces up to the window while the allowance and the deadline admit them, and
  # moves on to the closing header read once every piece is held.
  defp launch(%{queue: [], in_flight: 0, tail: :settled} = state, _now_us, commands) do
    %{count: count, anchor: anchor} = state

    if all_held?(state),
      do:
        {%{state | phase: :join},
         commands ++ [{:join, held_refs(state, count), {last_block(state), anchor}}]},
      else: {state, commands}
  end

  defp launch(%{queue: []} = state, _now_us, commands), do: {state, commands}

  defp launch(
         %{queue: queue, in_flight: in_flight, plan: plan, pieces: pieces} = state,
         now_us,
         commands
       ) do
    [index | rest] = newest_first(state, queue)
    state = %{state | queue: [index | rest]}
    piece = Map.get(pieces, index)

    cond do
      in_flight >= Map.get(plan, :parallel, 1) ->
        {state, commands}

      not left?(state, piece) ->
        halve(%{state | queue: rest}, index, piece, now_us, commands)

      not admitted?(state, now_us, 1) ->
        stop(state, commands, {:error, :deadline})

      true ->
        case reserve(state) do
          {:ok, state} -> start_piece(state, index, rest, now_us, commands)
          :none -> stop(state, commands, exhausted(state, piece))
        end
    end
  end

  # The newest piece, once its opening header is in, starts before any other waiting piece.
  defp newest_first(%{count: count}, queue) do
    if :lists.member(count, queue),
      do: [count | :lists.filter(fn index -> index != count end, queue)],
      else: queue
  end

  defp start_piece(state, index, rest, now_us, commands) do
    {ref, state} = new_ref(state)
    %{pieces: pieces, running: running, in_flight: in_flight, most_in_flight: most} = state
    %{range: range} = piece = Map.get(pieces, index)
    {excluded, pin} = pinned(state, index, barred(state, piece))

    state = %{
      state
      | queue: rest,
        running: Map.put(running, ref, {:piece, index}),
        pieces: Map.put(pieces, index, %{piece | status: :running}),
        in_flight: in_flight + 1,
        most_in_flight: max(most, in_flight + 1)
    }

    command = {:piece, ref, index, range, excluded, until(state, now_us, 0), pin}
    launch(state, now_us, commands ++ [command])
  end

  # The newest piece goes to the provider of its opening header, unless that provider refused a
  # piece as wide for its size, or the piece is compared with another operator and has not
  # come back unchecked.
  defp pinned(
         %{count: index, anchor_by: id, plan: plan, tail_pinned: pinned_again},
         index,
         barred
       )
       when id != nil do
    if :lists.member(id, barred) or (Map.get(plan, :compared, false) and not pinned_again),
      do: {barred, nil},
      else: {barred, id}
  end

  defp pinned(_state, _index, barred), do: {barred, nil}

  defp header(state, now_us, role, pin) do
    {ref, %{running: running} = state} = new_ref(state)
    state = %{state | running: Map.put(running, ref, {:header, role, pin})}
    state = if role == :close, do: %{state | tail: :closing}, else: state
    {state, [{:header, ref, until(state, now_us, 1), pin}]}
  end

  defp last_block(%{pieces: pieces, count: count}) do
    %{range: {_from, to}} = Map.get(pieces, count)
    to
  end

  # The time rule is `LassoCore.LogSplit`'s, the same the read was planned with.
  defp until(%{plan: plan} = state, now_us, extra_rounds) do
    rounds = max(rounds_left(state) + extra_rounds, 1)
    left = Map.fetch!(plan, :deadline_us) - now_us
    now_us + LogSplit.share(left, rounds, Map.get(plan, :floor_us, 1))
  end

  defp admitted?(%{plan: plan} = state, now_us, rounds) do
    left = Map.fetch!(plan, :deadline_us) - now_us
    LogSplit.fits?(left, rounds_left(state) + rounds - 1, Map.get(plan, :floor_us, 1))
  end

  defp room?(%{sends: sends, spent: spent, queue: queue}, needed),
    do: sends - spent - length(queue) >= needed

  # Whether a failover of another kind than a move fits: beside the queued pieces, the newest
  # piece's header sends still owed, and the three sends kept for the newest piece's first move.
  defp spare?(%{tail: tail, moves: moves} = state, needed) do
    owed =
      case tail do
        :open -> 1
        :opening -> 2
        _closing_or_settled -> 0
      end

    kept = if moves == 0, do: 3, else: 0
    room?(state, needed + owed + kept)
  end

  defp rounds_left(%{plan: plan, queue: queue, in_flight: in_flight}) do
    parallel = Map.get(plan, :parallel, 1)
    div(length(queue) + in_flight + parallel - 1, parallel)
  end

  defp reserve(%{sends: sends, spent: spent} = state) when spent < sends,
    do: {:ok, %{state | spent: spent + 1}}

  defp reserve(_state), do: :none

  # A child refused before sending returns its reservation.
  defp settle_sends(%{spent: spent} = state, 0), do: %{state | spent: spent - 1}
  defp settle_sends(state, _sent), do: state

  defp drop(%{running: running, in_flight: in_flight} = state, ref) do
    in_flight =
      case Map.get(running, ref) do
        {:piece, _index} -> in_flight - 1
        _header -> in_flight
      end

    %{state | running: Map.put(running, ref, :ended), in_flight: in_flight}
  end

  defp left?(%{plan: plan} = state, piece) do
    barred = barred(state, piece)
    :lists.any(fn id -> not :lists.member(id, barred) end, Map.fetch!(plan, :providers))
  end

  defp without(excluded, provider), do: :lists.filter(fn id -> id != provider end, excluded)

  defp exclude(excluded, nil), do: excluded

  defp exclude(excluded, provider),
    do: if(:lists.member(provider, excluded), do: excluded, else: [provider | excluded])

  defp note_rate(%{rate: :none} = state, at) when is_integer(at), do: %{state | rate: at}

  defp note_rate(%{rate: earlier} = state, at) when is_integer(at),
    do: %{state | rate: min(earlier, at)}

  defp note_rate(state, _at), do: state

  defp all_held?(%{pieces: pieces, count: count}),
    do:
      :lists.all(fn i -> match?(%{status: {:held, _, _}}, Map.get(pieces, i)) end, seq(1, count))

  defp new_ref(%{next_ref: ref} = state), do: {ref, %{state | next_ref: ref + 1}}

  defp served(%{pieces: pieces, count: count}) do
    facts = :lists.map(fn i -> held_facts(Map.get(pieces, i)) end, seq(1, count))
    sources = :lists.map(fn f -> Map.get(f, :provider) end, facts)
    {:served, %{sources: sources, comparison: weakest(facts)}}
  end

  defp held_facts(%{status: {:held, _ref, facts}}), do: facts

  defp held_ref(%{status: {:held, ref, _facts}}), do: ref

  defp held_refs(%{pieces: pieces}, count),
    do: :lists.map(fn i -> held_ref(Map.get(pieces, i)) end, seq(1, count))

  defp weakest(facts) do
    ranks = :lists.map(fn f -> strength(Map.get(f, :comparison, :none), @strength, 0) end, facts)
    :lists.nth(:lists.min(ranks) + 1, @strength)
  end

  defp strength(_comparison, [], _rank), do: 0
  defp strength(comparison, [comparison | _rest], rank), do: rank
  defp strength(comparison, [_other | rest], rank), do: strength(comparison, rest, rank + 1)

  defp running_refs(%{running: running}) do
    refs = :lists.filter(fn ref -> Map.get(running, ref) != :ended end, Map.keys(running))
    :lists.sort(fn a, b -> a <= b end, refs)
  end

  # Ends the read and cancels the children still running.
  defp stop(state, commands, outcome) do
    {state, finish_commands} = finish(state, outcome)

    case running_refs(state) do
      [] -> {state, commands ++ finish_commands}
      refs -> {state, commands ++ [{:cancel, refs} | finish_commands]}
    end
  end

  defp finish(state, {kind, value}) do
    %{count: count, spent: spent, most_in_flight: most} = state
    totals = %{pieces: count, reserved: spent, most_in_flight: most}
    {%{state | phase: :done}, [{:finish, {kind, value, totals}}]}
  end

  defp number([], _index, acc), do: acc

  defp number([range | rest], index, acc),
    do:
      number(rest, index + 1, Map.put(acc, index, %{range: range, status: :queued, excluded: []}))

  defp seq(from, to) when from > to, do: []
  defp seq(from, to), do: [from | seq(from + 1, to)]
end
