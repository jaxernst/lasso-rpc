defmodule LassoCore.Engine.Split do
  @moduledoc """
  The root of a split numeric `eth_getLogs` read: one lifecycle and one finish for all its
  pieces.

  The root owns every piece's state, one allowance of sends, the caller's deadline and the
  read's only answer. Each child is one send: an ordinary request for one piece's range, which
  runs the request pipeline unchanged and reports one result. A failover is the root starting
  that piece again without the provider that failed it, so no send leaves without the root
  reserving it first, and only the root allows another send, a reread of the tail or the answer.

  `new/1` takes the plan: `pieces` in block order, `sends` (the allowance, `pieces + 4` from
  `LassoCore.LogSplit`), optional `spent` (sends already made for this read, such as a failed
  whole send), `providers` (the candidate ids), `parallel` (children at once), `deadline_us`,
  `floor_us` (the least time an attempt gets), `max_pieces` and `tail` (the newest piece reaches
  the unsettled depth, so it is never halved).

  Events:
    * `:start`;
    * `{:header, ref, {:ok, hash} | {:failed, provider} | :failed, sends}`: the hash of the
      range's last block, or no hash and the provider that gave none, if known;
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
    * `{:piece, ref, index, {from, to}, excluded, until_us}` starts a child;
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

  The header pair runs on every split read: one read by ordinary routing before the newest
  piece, sent once more to another provider if it finds no block, and one after every piece is
  held, sent to the provider that served the newest piece.
  When that provider names another hash, has no header for the block or fails the read, or when
  a row at the range's last block carries another hash than the first read, the newest piece is
  read once more from another provider, against the hash the second read named, if any. A second
  mismatch ends the read. A failure the root cannot answer with another send ends the read: never
  a shorter list.

  A piece every provider refused for its size is halved, again if need be, while both halves,
  the queued pieces and the closing header read fit the allowance, the piece cap and the
  deadline. A provider that refused a width gets only narrower pieces for the rest of the read.
  Once every provider refused a piece no wider than the narrowest the piece cap allows, the read
  ends with the size refusal at once. That refusal names a width only when a piece of that width
  was served in this read.
  """

  @strength [:none, :not_compared, :compared, :other_disproven, :settled, :proven]

  @spec new(map()) :: map()
  def new(%{pieces: [_ | _] = pieces, sends: sends} = plan) when is_integer(sends) do
    count = length(pieces)

    %{
      phase: :new,
      plan: plan,
      count: count,
      pieces: number(pieces, 1, %{}),
      queue: :lists.reverse(seq(1, count), []),
      running: %{},
      next_ref: 1,
      sends: sends,
      spent: Map.get(plan, :spent, 0),
      in_flight: 0,
      most_in_flight: 0,
      anchor: :none,
      reread: false,
      anchor_retried: false,
      rate: :none,
      too_large: %{}
    }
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
      {:ok, state} -> header(state, now_us, nil)
      :none -> finish(state, {:error, :no_sends})
    end
  end

  def step(%{running: running} = state, {:header, ref, result, sends}, now_us) do
    case Map.get(running, ref) do
      :header -> header_result(settle_sends(drop(state, ref), sends), result, now_us)
      _unknown -> {state, [{:release, ref}]}
    end
  end

  def step(%{running: running} = state, {:piece, ref, result}, now_us) do
    case Map.get(running, ref) do
      {:piece, index} -> piece_result(drop(state, ref), index, ref, result, now_us)
      _unknown -> {state, [{:release, ref}]}
    end
  end

  def step(%{phase: :join} = state, {:join, :ok}, _now_us), do: finish(state, served(state))

  def step(%{phase: :join} = state, {:join, {:error, :off_anchor}}, now_us),
    do: off_anchor(state, :off_anchor, now_us)

  def step(%{phase: :join} = state, {:join, {:error, reason}}, _now_us),
    do: finish(state, {:error, {:join, reason}})

  def step(state, :timeout, _now_us), do: stop(state, [], {:error, :deadline})
  def step(state, :too_large, _now_us), do: stop(state, [], {:error, :too_large})
  def step(state, :caller_gone, _now_us), do: stop(state, [], {:error, :caller_gone})

  defp header_result(%{phase: :anchor} = state, {:ok, hash}, now_us),
    do: launch(%{state | phase: :pieces, anchor: hash}, now_us, [])

  defp header_result(%{phase: :settle, anchor: hash, count: count} = state, {:ok, hash}, _now_us),
    do: {%{state | phase: :join}, [{:join, held_refs(state, count), {last_block(state), hash}}]}

  defp header_result(%{phase: :settle} = state, result, now_us),
    do: off_anchor(state, result, now_us)

  # A first header read that found no block or failed is sent once more, to another provider,
  # when the allowance holds a send for it.
  defp header_result(%{phase: :anchor, anchor_retried: false} = state, failed, now_us) do
    with id when id != nil <- other_provider(state, failed_provider(failed)),
         {:ok, state} <- reserve(state) do
      header(%{state | anchor_retried: true}, now_us, id)
    else
      _none -> stop(state, [], {:error, :header})
    end
  end

  defp header_result(state, _failed, _now_us), do: stop(state, [], {:error, :header})

  defp failed_provider({:failed, id}), do: id
  defp failed_provider(_failed), do: nil

  defp other_provider(%{plan: plan}, failed),
    do: first_other(Map.fetch!(plan, :providers), failed)

  defp first_other([failed | rest], failed), do: first_other(rest, failed)
  defp first_other([id | _rest], _failed), do: id
  defp first_other([], _failed), do: nil

  # The newest piece does not match the first header read: it is read once more, from a provider
  # other than the one that served it, against the hash the closing read named, if any. With no
  # such provider, or on a second mismatch, the read ends.
  defp off_anchor(%{reread: true} = state, _result, _now_us),
    do: finish(state, {:error, :tail_moving})

  defp off_anchor(%{count: newest, pieces: pieces, anchor: anchor} = state, result, now_us) do
    %{status: {:held, ref, facts}} = held = Map.get(pieces, newest)
    piece = %{held | status: :queued, excluded: exclude([], Map.get(facts, :provider))}
    anchor = if match?({:ok, _hash}, result), do: elem(result, 1), else: anchor

    state = %{
      state
      | phase: :pieces,
        anchor: anchor,
        reread: true,
        pieces: Map.put(pieces, newest, piece),
        queue: [newest]
    }

    if left?(state, piece),
      do: launch(state, now_us, [{:discard, ref}]),
      else: finish(state, {:error, :tail_moving})
  end

  defp piece_result(state, index, ref, {:ok, facts}, now_us) do
    %{pieces: pieces} = state = settle_sends(state, Map.get(facts, :sends, 1))
    held = %{Map.get(pieces, index) | status: {:held, ref, facts}}
    state = %{state | pieces: Map.put(pieces, index, held)}

    launch(state, now_us, [])
  end

  defp piece_result(state, index, _ref, {:failed, failure}, now_us) do
    %{pieces: pieces} = state = settle_sends(state, Map.get(failure, :sends, 1))
    %{excluded: excluded} = piece = Map.get(pieces, index)
    piece = %{piece | status: :queued, excluded: exclude(excluded, Map.get(failure, :provider))}
    state = refused_size(%{state | pieces: Map.put(pieces, index, piece)}, piece, failure)

    case Map.get(failure, :class) do
      :final ->
        stop(state, [], {:error, {:piece, Map.get(piece, :range)}})

      :rate ->
        retry(note_rate(state, Map.get(failure, :retry_at_us)), index, piece, now_us)

      :size ->
        cond do
          nobody?(state) -> stop(state, [], {:error, {:size, served_width(state)}})
          left?(state, piece) -> retry(state, index, piece, now_us)
          true -> halve(state, index, piece, now_us, [])
        end

      _retry ->
        retry(state, index, piece, now_us)
    end
  end

  defp retry(%{queue: queue} = state, index, piece, now_us) do
    if left?(state, piece),
      do: launch(%{state | queue: [index | queue]}, now_us, []),
      else: stop(state, [], exhausted(state, piece))
  end

  defp exhausted(%{rate: :none}, %{range: range}), do: {:error, {:piece, range}}
  defp exhausted(%{rate: retry_at}, _piece), do: {:busy, retry_at}

  # Every provider left refused the piece's size, so it is halved, again if need be. A halving
  # needs room for both halves, the pieces still queued and the closing header read: in the
  # allowance, within the piece cap and before the deadline at the floor. Otherwise the read ends
  # with the size refusal. The newest piece is never halved while it reaches the unsettled depth.
  defp halve(state, index, %{range: {from, to}}, now_us, commands) do
    %{plan: plan, count: count, sends: sends, spent: spent, queue: queue} = state

    refused =
      to == from or
        (index == count and Map.get(plan, :tail, false)) or
        count + 1 > Map.get(plan, :max_pieces, count + 1) or
        sends - spent - length(queue) - 1 < 2

    halved = if refused, do: state, else: split_piece(state, index, from, to)

    if refused or not admitted?(halved, now_us),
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

  defp split_piece(state, index, from, to) do
    %{pieces: pieces, count: count, queue: queue, running: running} = state
    middle = from + div(to - from, 2)
    lower = %{range: {from, middle}, status: :queued, excluded: []}
    upper = %{range: {middle + 1, to}, status: :queued, excluded: []}

    moved =
      :lists.foldl(
        fn
          i, acc when i < index -> Map.put(acc, i, Map.get(pieces, i))
          i, acc when i == index -> acc |> Map.put(i, lower) |> Map.put(i + 1, upper)
          i, acc -> Map.put(acc, i + 1, Map.get(pieces, i))
        end,
        %{},
        seq(1, count)
      )

    shifted = :lists.map(fn i -> if(i > index, do: i + 1, else: i) end, queue)

    renumbered =
      :lists.foldl(
        fn ref, acc ->
          case Map.get(running, ref) do
            {:piece, i} when i > index -> Map.put(acc, ref, {:piece, i + 1})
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
        count: count + 1,
        queue: [index, index + 1 | shifted]
    }
  end

  # Starts queued pieces up to the window while the allowance and the deadline admit them, and
  # moves on to the closing header read once every piece is held.
  defp launch(%{queue: [], in_flight: 0} = state, now_us, commands) do
    if all_held?(state) do
      case reserve(%{state | phase: :settle}) do
        {:ok, state} ->
          {state, header_commands} = header(state, now_us, newest_provider(state))
          {state, commands ++ header_commands}

        :none ->
          stop(state, commands, {:error, :no_sends})
      end
    else
      {state, commands}
    end
  end

  defp launch(%{queue: []} = state, _now_us, commands), do: {state, commands}

  defp launch(
         %{queue: [index | rest], in_flight: in_flight, plan: plan, pieces: pieces} = state,
         now_us,
         commands
       ) do
    piece = Map.get(pieces, index)

    cond do
      in_flight >= Map.get(plan, :parallel, 1) ->
        {state, commands}

      not left?(state, piece) ->
        halve(%{state | queue: rest}, index, piece, now_us, commands)

      not admitted?(state, now_us) ->
        stop(state, commands, {:error, :deadline})

      true ->
        case reserve(state) do
          {:ok, state} -> start_piece(state, index, rest, now_us, commands)
          :none -> stop(state, commands, exhausted(state, piece))
        end
    end
  end

  defp start_piece(state, index, rest, now_us, commands) do
    {ref, state} = new_ref(state)
    %{pieces: pieces, running: running, in_flight: in_flight, most_in_flight: most} = state
    %{range: range} = piece = Map.get(pieces, index)
    excluded = barred(state, piece)

    state = %{
      state
      | queue: rest,
        running: Map.put(running, ref, {:piece, index}),
        pieces: Map.put(pieces, index, %{piece | status: :running}),
        in_flight: in_flight + 1,
        most_in_flight: max(most, in_flight + 1)
    }

    command = {:piece, ref, index, range, excluded, until(state, now_us, 0)}
    launch(state, now_us, commands ++ [command])
  end

  defp header(state, now_us, pin) do
    {ref, %{running: running} = state} = new_ref(state)
    state = %{state | running: Map.put(running, ref, :header)}
    {state, [{:header, ref, until(state, now_us, 1), pin}]}
  end

  defp newest_provider(%{pieces: pieces, count: count}) do
    %{status: {:held, _ref, facts}} = Map.get(pieces, count)
    Map.get(facts, :provider)
  end

  defp last_block(%{pieces: pieces, count: count}) do
    %{range: {_from, to}} = Map.get(pieces, count)
    to
  end

  # The time an attempt gets: what is left, shared by the rounds still to run, never under the
  # floor.
  defp until(%{plan: plan} = state, now_us, extra_rounds) do
    rounds = max(rounds_left(state) + extra_rounds, 1)
    left = Map.fetch!(plan, :deadline_us) - now_us
    now_us + max(div(left, rounds), Map.get(plan, :floor_us, 0))
  end

  defp admitted?(%{plan: plan} = state, now_us) do
    left = Map.fetch!(plan, :deadline_us) - now_us
    (rounds_left(state) + 1) * Map.get(plan, :floor_us, 0) <= left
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
