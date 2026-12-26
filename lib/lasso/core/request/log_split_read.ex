defmodule Lasso.RPC.LogSplitRead do
  @moduledoc """
  A numeric `eth_getLogs` read on a `log_ranges: split` chain, sent whole or as pieces as
  `LassoCore.LogSplit` plans it, with the pieces run by `LassoCore.Engine.Split`.

  The plan's input is read once: each provider of the route capture with its operator key, its
  declared `max_block_range`, the widest span it has served (the span learner's largest success,
  never a refused width) and its rest (`Lasso.Providers.InstanceState.read_rate_limit/3`, the one
  place rests are tracked). A read sent whole that fails with a rate limit or a timeout is
  planned again without its provider; one that fails with a range refusal keeps it, at its
  declared span or a trial width. Either way that send counts in the pieces' allowance.
  A read whose providers all rest gets the rate error with its retry time, and no send. A
  declared request budget counts at half of what it has left, and a read takes its pieces from
  the budgets when it plans; when the halves cannot cover them, the read gets the rate error
  timed to their refill, and no send.

  This module carries out the root's commands: each child is an ordinary request for one
  piece's range with one send, run in its own process, so it passes the filter check and, under `verify_logs: full`,
  the comparison a whole read passes. It holds the pieces' bytes, reads the header pair, joins
  the pieces with `LassoCore.LogSplit.joined/1` and builds the one answer. The client's request
  is finished once, with each piece's provider and the weakest comparison.
  """

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.{ErrorNormalizer, LogRangeLimit}
  alias Lasso.Core.Transport.UpstreamAdmission
  alias Lasso.Discovery.ChainRegistry
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.{HeadEvidence, InstanceState}

  alias Lasso.RPC.{
    ChainState,
    ProviderKnowledge,
    RequestContext,
    Response,
    SplitWindow,
    TransportRegistry
  }

  alias Lasso.RPC.Response.Capacity
  alias Lasso.RPC.Selection.SiblingLast
  alias LassoCore.{Budget, LogSplit}
  alias LassoCore.Engine.Split

  @floor_ms 250
  @window 4
  @split_failures [:log_range_limit, :rate_limit, :timeout]

  @type requester :: (String.t(), list(), Lasso.RPC.RequestOptions.t() -> term())
  @doc """
  The read to plan, or `nil` when splitting does not apply: another method, a range not given
  by two block numbers, a pinned request, a piece of a split read, or a chain without
  `log_ranges: split`.
  """
  @spec engaged(RequestContext.t(), term()) :: map() | nil
  def engaged(%RequestContext{method: "eth_getLogs", opts: opts} = ctx, capture) do
    with nil <- opts.split_sends,
         nil <- opts.provider_override,
         {:ok, _snapshot, %{log_ranges: "split"} = plan} <- capture,
         [%{"fromBlock" => from, "toBlock" => to} = filter] <- ctx.rpc_request["params"],
         false <- Map.has_key?(filter, "blockHash"),
         {:ok, from} <- Quantity.decode(from),
         {:ok, to} <- Quantity.decode(to),
         true <- to >= from,
         {:ok, head} <- ChainState.consensus_height(ctx.chain_id) do
      %{
        from: from,
        to: to,
        filter: filter,
        head: head,
        plan: plan,
        block_time_ms: block_time(plan)
      }
    else
      _other -> nil
    end
  end

  def engaged(_ctx, _capture), do: nil

  @doc """
  Runs the read: `whole` runs today's request, ending by the monotonic microsecond it is given,
  and `requester` one more request of the same caller, a piece or a header read. A whole send
  that could be followed by pieces ends, with its failover, within its share of the time
  (`LassoCore.LogSplit.whole_ms/2`), so the pieces keep the rest. `caller` is the monitor of
  the caller, if it has one: when it goes, the read stops. A result the read makes itself carries `ctx` as given, for
  the caller to finish; a piece's or the whole request's result carries that request's own.
  The whole send is cut to its share only when `LassoCore.LogSplit.cut?/3` says pieces could
  still follow its timeout; otherwise it has the full deadline, as an unsplit read does.
  """
  @spec run(map(), RequestContext.t(), reference() | nil, (integer() -> term()), requester()) ::
          term()
  def run(read, ctx, caller, whole, requester) do
    read = Map.put(read, :caller, caller)
    providers = providers(read)
    planned = plan_read(read, ctx, [], :none)

    case LogSplit.plan(planned, providers, settings(read)) do
      {:pieces, plan} ->
        charged(read, ctx, plan, providers, requester, {0, 0})

      {:range, size} when is_integer(size) ->
        narrowed(read, ctx, providers, size)

      {:busy, retry_at} ->
        {:error, busy(retry_at), ctx}

      _whole ->
        after_whole(read, ctx, whole.(whole_until(read, planned, providers, ctx)), requester)
    end
  end

  # The whole send keeps all the time unless its timeout could still be saved by pieces.
  defp whole_until(read, planned, providers, ctx) do
    if LogSplit.cut?(planned, providers, settings(read)),
      do: (planned.now_ms + LogSplit.whole_ms(planned, settings(read))) * 1_000,
      else: RequestContext.deadline_us(ctx)
  end

  @doc """
  The requester that sends a request of this caller within the same deadline. It is called from
  a child process, which owns that request while the caller watches it.
  """
  @spec requester(RequestContext.t(), (term(), pos_integer(), String.t(), list(), term() ->
                                         term())) :: requester()
  def requester(ctx, execute) do
    root = self()
    chain_id = ctx.chain_id
    deadline_us = RequestContext.deadline_us(ctx)

    fn method, params, opts ->
      execute.(
        ExecutionScope.monitored(self(), root, deadline_us),
        chain_id,
        method,
        params,
        opts
      )
    end
  end

  defp after_whole(read, ctx, {:error, %JError{} = error, whole_ctx} = result, requester) do
    case whole_failure(error, whole_ctx) do
      nil -> result
      {whole, failed} -> after_failure(read, ctx, result, requester, whole, failed)
    end
  end

  defp after_whole(_read, _ctx, result, _requester), do: result

  # A whole send refused for its range or rate, or out of time, may still be read as pieces. A
  # walk whose every attempt ran into its deadline ran out of time, whatever error closed it.
  defp whole_failure(%JError{category: :log_range_limit}, _whole_ctx), do: {:failed, []}

  defp whole_failure(%JError{category: category, provider_id: id}, _whole_ctx)
       when category in @split_failures do
    whole = if category == :timeout, do: :timeout, else: :failed
    {whole, if(is_binary(id), do: [id], else: [])}
  end

  defp whole_failure(_error, whole_ctx) do
    attempts = RequestContext.attempted_channels(whole_ctx)

    if attempts != [] and Enum.all?(attempts, &(&1.category == :deadline_expired)),
      do: {:timeout, attempts |> Enum.map(& &1.channel.provider_id) |> Enum.uniq()}
  end

  defp after_failure(read, ctx, result, requester, whole, failed) do
    whole_ctx = elem(result, 2)

    providers = providers(read)

    case LogSplit.plan(plan_read(read, ctx, failed, whole), providers, settings(read)) do
      {:pieces, plan} ->
        sent = {lane_sends(whole_ctx), peer_sends(whole_ctx)}
        charged(read, ctx, plan, providers, requester, sent)

      {:busy, retry_at} ->
        {:error, busy(retry_at),
         %{ctx | read_sends: lane_sends(whole_ctx) + peer_sends(whole_ctx)}}

      _today ->
        result
    end
  end

  # A read plans on at most half of what each declared request budget holds now and takes its
  # pieces from those budgets before its first piece, so two reads planning at once cannot both
  # have the same half and ordinary sends keep the other. The pieces are spread in route order
  # over the providers that take the plan's span, at most half of each; when one of them has no
  # budget, nothing is taken. When the halves do not cover the pieces, nothing is taken, and the
  # answer is as `spent/4` says. A piece spends its read's sends for its provider before that
  # provider's budget, and the sends never spent go back when the read ends.
  defp charged(read, ctx, plan, providers, requester, sent) do
    takers = takers(providers, plan)

    if Enum.any?(takers, &(&1.budget == nil)) do
      root(read, ctx, plan, requester, sent, [])
    else
      buckets = buckets(read, takers)

      {taken, short} =
        Enum.reduce(buckets, {[], length(plan.pieces)}, fn bucket, {taken, left} ->
          sends = min(left, div(UpstreamAdmission.budget_sends(bucket), 2))

          if sends > 0 and UpstreamAdmission.take_budget(bucket, sends) == :ok,
            do: {[{bucket, sends} | taken], left - sends},
            else: {taken, left}
        end)

      if short == 0 do
        root(read, ctx, plan, requester, sent, taken)
      else
        give_back(taken)
        {:error, spent(buckets, length(plan.pieces), plan.span, short), ctx}
      end
    end
  end

  # The plan's answer when no plan fits: when only the budgets' halves keep the pieces out, the
  # answer is as `spent/4` says, else the range error.
  defp narrowed(read, ctx, providers, size) do
    unbudgeted = Enum.map(providers, &%{&1 | budget: nil})

    with {:pieces, plan} <-
           LogSplit.plan(plan_read(read, ctx, [], :none), unbudgeted, settings(read)),
         takers = takers(providers, plan),
         false <- Enum.any?(takers, &(&1.budget == nil)),
         short when short > 0 <- length(plan.pieces) - Enum.sum(Enum.map(takers, & &1.budget)) do
      {:error, spent(buckets(read, takers), length(plan.pieces), plan.span, short), ctx}
    else
      _no -> {:error, LogRangeLimit.declared_refusal(size), ctx}
    end
  end

  # A read the halves of full budgets would cover gets the rate error, timed to when the budgets
  # refill enough. A read they never cover gets the range error naming the widest range they
  # would: retrying the same read later would not help.
  defp spent(buckets, pieces, span, short) do
    case Enum.sum(Enum.map(buckets, &div(&1.config.burst, 2))) do
      full when pieces <= full -> busy(now_ms() + refill_ms(buckets, short), :budget)
      0 -> LogRangeLimit.size_refusal()
      full -> LogRangeLimit.declared_refusal(full * span)
    end
  end

  defp takers(providers, %{providers: ids, span: span}) do
    Enum.filter(providers, fn provider ->
      provider.id in ids and (provider.declared || provider.served || span) >= span
    end)
  end

  # Each distinct budget of these providers, once.
  defp buckets(%{plan: plan}, takers) do
    ids = MapSet.new(takers, & &1.id)

    plan.providers
    |> Enum.filter(&(&1.id in ids))
    |> Enum.map(& &1.config.request_budget_handle)
    |> Enum.uniq_by(& &1.identity)
  end

  # The time until the halves gain `short` sends: the half of each budget still refilling grows
  # by one every two of its intervals, and a full budget's half grows no more.
  defp refill_ms(buckets, short) do
    refilling =
      Enum.filter(buckets, &(UpstreamAdmission.budget_sends(&1) < &1.config.burst))

    per_second =
      Enum.sum(
        Enum.map(
          if(refilling == [], do: buckets, else: refilling),
          & &1.config.requests_per_second
        )
      )

    ceil(short * 2_000 / per_second)
  end

  defp give_back(taken),
    do: Enum.each(taken, fn {bucket, sends} -> UpstreamAdmission.return_budget(bucket, sends) end)

  defp credit([]), do: nil

  defp credit(taken) do
    Map.new(taken, fn {bucket, sends} ->
      counter = :atomics.new(1, signed: true)
      :atomics.put(counter, 1, sends)
      {bucket.identity, counter}
    end)
  end

  # Every provider holding the range rests, or their budgets' halves cannot cover it, so a
  # smaller range cannot help: the answer is the rate error with the time the read could go.
  defp busy(retry_at_ms, reason \\ :resting) do
    JError.new(-32_005, busy_message(reason),
      data: %{retry_after_ms: max(retry_at_ms - now_ms(), 1)},
      category: :rate_limit,
      retriable?: true,
      breaker_penalty?: false,
      source: :lasso
    )
  end

  defp busy_message(:resting),
    do: "Rate limited: the providers holding this range are resting, retry"

  defp busy_message(:budget),
    do: "Rate limited: the request budgets of the providers holding this range are spent, retry"

  # Carries out the root's commands, feeding each result back as an event until the root
  # finishes. Each header read and piece runs in its own child process, so up to the root's
  # window of children send at once. `children` maps a child's tag to its piece ID and process,
  # `held` keeps each held piece's answer by its ID, and `order` the IDs the join named, in
  # block order.
  # `sent` holds the sends and comparison sends the whole request made before the pieces. Each
  # child counts its sends on its own counter as each goes out, and `count` takes them when the
  # child is done with, so a piece that failed or was cancelled still counts the sends it
  # started, and a child that ended before sending counts none and gives its reservation back.
  defp root(read, ctx, plan, requester, {spent, _peer} = sent, taken) do
    state =
      Split.new(%{
        pieces: plan.pieces,
        sends: plan.sends,
        spent: spent,
        providers: plan.providers,
        declared: plan.declared,
        parallel: @window,
        deadline_us: RequestContext.deadline_us(ctx),
        floor_us: @floor_ms * 1_000,
        max_pieces: read.plan.log_range_pieces,
        unsettled: read.head - LogSplit.depth(read.block_time_ms) + 1,
        compared: read.plan.verify_logs == "full"
      })

    {state, commands} = Split.step(state, :start, now_us())

    run = %{
      read: read,
      ctx: ctx,
      requester: requester,
      children: %{},
      monitors: %{},
      held: %{},
      bytes: 0,
      errors: %{},
      header_error: nil,
      order: [],
      sent: sent,
      count: :counters.new(3, [:atomics]),
      credit: credit(taken)
    }

    charge = SplitWindow.charge(taken, run.credit)

    try do
      carry_out(commands, state, run)
    after
      SplitWindow.settle(charge, taken, run.credit)
    end
  end

  defp carry_out([], state, run) do
    {event, run} = await(run)
    {state, more} = Split.step(state, event, now_us())
    carry_out(more, state, run)
  end

  defp carry_out([{:finish, {kind, value, totals}} | _rest], _state, run) do
    %{sent: {sends, peer_sends}, count: count} = run

    totals = %{
      pieces: totals.pieces,
      sends: sends + :counters.get(count, 1),
      peer_sends: peer_sends + :counters.get(count, 2),
      moved: :counters.get(count, 3),
      most_in_flight: totals.most_in_flight
    }

    {status, value, ctx} = finish({kind, value, totals}, run)
    {status, value, %{ctx | read_sends: totals.sends + totals.peer_sends}}
  end

  defp carry_out([command | rest], state, run) do
    {events, run} = carry(command, run)

    {state, more} =
      Enum.reduce(events, {state, []}, fn event, {state, acc} ->
        {state, commands} = Split.step(state, event, now_us())
        {state, acc ++ commands}
      end)

    carry_out(rest ++ more, state, run)
  end

  # The next child's result, a child that ended without one, the caller going, or the deadline.
  defp await(%{children: children, monitors: monitors, read: %{caller: caller}} = run) do
    wait_ms = max(div(RequestContext.deadline_us(run.ctx) - now_us() + 999, 1_000), 0)

    receive do
      {:DOWN, ^caller, :process, _pid, _reason} ->
        {:caller_gone, run}

      {:split_child, tag, event, result} when is_map_key(children, tag) ->
        adopt(tag, event, result, run)

      {:DOWN, monitor, :process, _pid, _reason} when is_map_key(monitors, monitor) ->
        lost(Map.fetch!(monitors, monitor), run)
    after
      wait_ms -> {:timeout, run}
    end
  end

  # Takes a child's held bytes from it; bytes that cannot be taken fail the piece. The pieces
  # held together may hold no more bytes than one answer may, so a piece past that ends the read.
  defp adopt(tag, event, result, run) do
    %{ref: ref, pid: pid, monitor: monitor} = Map.fetch!(run.children, tag)
    Process.demonitor(monitor, [:flush])
    {event, run} = forget(run, tag) |> keep_error(event)

    case Capacity.accept(result, pid, tag) do
      {:ok, response, %{range: range, rows: rows, elements: elements}} ->
        bytes = run.bytes + byte_size(response.raw_bytes)

        if bytes > UpstreamAdmission.response_limit() do
          Response.Success.release_capacity(response, :split_discarded)
          {:too_large, run}
        else
          held = %{range: range, rows: rows, elements: elements, response: response}
          {event, %{run | held: Map.put(run.held, ref, held), bytes: bytes}}
        end

      {:error, :response_handoff_failed, %{failure: failure}} ->
        {{:piece, ref, {:failed, failure}}, run}

      nil ->
        {event, run}
    end
  end

  defp lost(tag, run) do
    %{ref: ref, kind: kind, count: count} = Map.fetch!(run.children, tag)
    sends = :counters.get(count, 1)

    event =
      case kind do
        :header -> {:header, ref, :failed, sends}
        :piece -> {:piece, ref, {:failed, %{provider: nil, class: :retry, sends: sends}}}
      end

    {event, forget(run, tag)}
  end

  # The error each piece's range would end the read with, kept as `LogSplit.stronger?/2` says.
  defp keep_error(run, {:piece, ref, {:failed, %{error: error, range: range} = failure}}) do
    failure = Map.drop(failure, [:error, :range])
    held = Map.get(run.errors, range)

    run =
      if LogSplit.stronger?(failure.class, held && elem(held, 0)),
        do: %{run | errors: Map.put(run.errors, range, {failure.class, error})},
        else: run

    {{:piece, ref, {:failed, failure}}, run}
  end

  defp keep_error(run, {:header, ref, {:failed, provider, error}, sends}),
    do: {{:header, ref, {:failed, provider}, sends}, %{run | header_error: error}}

  defp keep_error(run, event), do: {event, run}

  defp forget(run, tag) do
    {%{monitor: monitor, count: count}, children} = Map.pop!(run.children, tag)
    :counters.add(run.count, 1, :counters.get(count, 1))
    :counters.add(run.count, 2, :counters.get(count, 2))
    :counters.add(run.count, 3, :counters.get(count, 3))
    %{run | children: children, monitors: Map.delete(run.monitors, monitor)}
  end

  defp carry({:header, ref, until_us, pin}, %{read: read, requester: requester} = run) do
    params = [Quantity.encode(read.to), false]
    count = :counters.new(3, [:atomics])
    opts = %{child_opts(run.ctx, until_us, [], count) | provider_override: pin}
    work = fn -> header(ref, read.to, requester.("eth_getBlockByNumber", params, opts)) end
    {[], start(run, ref, :header, count, work)}
  end

  defp carry({:piece, ref, _index, {from, to}, excluded, until_us, pin}, run) do
    %{read: read, requester: requester} = run

    filter =
      Map.merge(read.filter, %{
        "fromBlock" => Quantity.encode(from),
        "toBlock" => Quantity.encode(to)
      })

    count = :counters.new(3, [:atomics])

    opts = %{
      child_opts(run.ctx, until_us, excluded, count)
      | provider_override: pin,
        split_credit: run.credit
    }

    work = fn -> piece(ref, {from, to}, requester.("eth_getLogs", [filter], opts)) end
    {[], start(run, ref, :piece, count, work)}
  end

  defp carry({:join, refs, anchor}, run) do
    pieces = for ref <- refs, held = Map.fetch!(run.held, ref), do: {held.range, held.rows}
    {[{:join, LogSplit.joined(pieces, anchor)}], %{run | order: refs}}
  end

  defp carry({:cancel, refs}, run), do: Enum.flat_map_reduce(refs, run, &stop/2)

  defp carry({kind, ref}, run) when kind in [:discard, :release] do
    {held, rest} = Map.split(run.held, [ref])
    release(held)

    bytes =
      Enum.reduce(held, 0, fn {_ref, %{response: r}}, acc -> acc + byte_size(r.raw_bytes) end)

    {[], %{run | held: rest, bytes: run.bytes - bytes}}
  end

  defp start(run, ref, kind, count, work) do
    root = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        {event, result} = work.()
        Capacity.deliver(result, root, tag, {:split_child, tag, event, result})
      end)

    child = %{ref: ref, kind: kind, pid: pid, monitor: monitor, count: count}

    %{
      run
      | children: Map.put(run.children, tag, child),
        monitors: Map.put(run.monitors, monitor, tag)
    }
  end

  # Ends a running child. An answer it delivered first is a late result: its bytes went with the
  # child, and the root hears it so that it answers with a release, never a send.
  defp stop(ref, run) do
    case Enum.find(run.children, fn {_tag, child} -> child.ref == ref end) do
      nil ->
        {[], run}

      {tag, %{pid: pid, monitor: monitor}} ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
        end

        run = forget(run, tag)

        receive do
          {:split_child, ^tag, event, result} ->
            Capacity.release(result, :split_cancelled)
            {[event], run}
        after
          0 -> {[], run}
        end
    end
  end

  # A child's work: the event for the root and the bytes it hands over, if any.
  # A header for another height than the one asked counts as no block.
  defp header(ref, height, {:ok, %Response.Success{} = response, header_ctx}) do
    decoded = Response.Success.decode_result(response)
    Response.Success.release_capacity(response, :split_consumed)

    result =
      with {:ok, %{"hash" => hash, "number" => number}} when is_binary(hash) <- decoded,
           {:ok, ^height} <- Quantity.decode(number) do
        {:ok, hash}
      else
        _no_block -> :no_block
      end

    {{:header, ref, result, lane_sends(header_ctx)}, nil}
  end

  defp header(ref, _height, {:error, error, header_ctx}) do
    error = JError.from(error)
    Capacity.release(error, :split_discarded)
    provider = error.provider_id || provider_id(header_ctx)
    {{:header, ref, {:failed, provider, error}, lane_sends(header_ctx)}, nil}
  end

  defp piece(ref, range, {:ok, %Response.Success{} = response, piece_ctx}) do
    facts = facts(piece_ctx)
    failure = %{provider: facts.provider, class: :retry, sends: facts.sends}

    case Response.Success.decode_result(response) do
      {:ok, rows} when is_list(rows) ->
        held = %{
          range: range,
          rows: Enum.map(rows, &join_keys/1),
          elements: elements(response),
          failure: failure
        }

        {{:piece, ref, {:ok, facts}}, {:ok, response, held}}

      _unreadable ->
        Response.Success.release_capacity(response, :split_discarded)
        {{:piece, ref, {:failed, failure}}, nil}
    end
  end

  defp piece(ref, range, {:error, error, piece_ctx}) do
    error = JError.from(error)
    failure = Map.merge(failure(error, piece_ctx), %{error: error, range: range})
    Capacity.release(error, :split_discarded)
    {{:piece, ref, {:failed, failure}}, nil}
  end

  # The join reads only these fields, so only they cross to the root.
  defp join_keys(row) when is_map(row), do: Map.take(row, ~w(blockNumber logIndex blockHash))
  defp join_keys(row), do: row

  defp finish({:served, %{sources: sources, comparison: comparison}, totals}, run) do
    %{ctx: ctx, held: held, order: order} = run
    report(ctx, :served, totals)

    body =
      order
      |> Enum.map(&Map.fetch!(held, &1).elements)
      |> Enum.reject(&(&1 == ""))
      |> Enum.intersperse(",")

    id = Jason.encode!(ctx.rpc_request["id"])
    bytes = IO.iodata_to_binary([~s({"jsonrpc":"2.0","id":), id, ~s(,"result":[), body, "]}"])
    {:ok, response} = Response.from_bytes(bytes)

    case charge(response, held, order) do
      {:ok, response} ->
        split = %{sources: sources, comparison: comparison, totals: totals}
        {:ok, response, %{ctx | log_split: split}}

      {:refused, :response_too_large} ->
        {:error, too_large(), ctx}

      {:refused, rejection} ->
        error =
          ErrorNormalizer.normalize({:local_capacity_rejection, rejection},
            context: :transport,
            transport: :http
          )

        {:error, error, ctx}
    end
  end

  defp finish({:error, :caller_gone, totals}, run) do
    report(run.ctx, :error, totals)
    release(run.held)

    error =
      JError.new(-32_000, "Request caller abandoned execution",
        category: :cancelled,
        retriable?: false,
        breaker_penalty?: false
      )

    {:error, error, RequestContext.put_terminal_reason(run.ctx, :caller_abandoned)}
  end

  defp finish({:error, :too_large, totals}, run) do
    report(run.ctx, :error, totals)
    release(run.held)
    {:error, too_large(), run.ctx}
  end

  defp finish({:busy, retry_at_us, totals}, run) do
    report(run.ctx, :busy, totals)
    release(run.held)
    {:error, busy(div(retry_at_us, 1_000)), run.ctx}
  end

  defp finish({:error, {:size, width}, totals}, run) do
    report(run.ctx, :error, totals)
    release(run.held)

    error =
      if is_integer(width),
        do: LogRangeLimit.declared_refusal(width),
        else: LogRangeLimit.size_refusal()

    {:error, error, run.ctx}
  end

  defp finish({:error, {:piece, range}, totals}, run) when is_map_key(run.errors, range) do
    report(run.ctx, :error, totals)
    release(run.held)
    {_class, error} = Map.fetch!(run.errors, range)
    {:error, error, run.ctx}
  end

  defp finish({:error, :header, totals}, %{header_error: %JError{} = error} = run) do
    report(run.ctx, :error, totals)
    release(run.held)
    {:error, error, run.ctx}
  end

  defp finish({:error, reason, totals}, run) do
    report(run.ctx, :error, totals)
    release(run.held)
    {:error, JError.new(-32_000, error_message(reason)), run.ctx}
  end

  # The answer keeps the oldest piece's lease, charged for the answer's bytes too, until it is
  # written; the other pieces' bytes are freed.
  defp charge(response, held, [oldest | _rest]) do
    {%{^oldest => %{response: kept}}, others} = Map.split(held, [oldest])
    release(others)
    lease = Capacity.lease(kept)

    case lease && UpstreamAdmission.reserve_retention(lease, byte_size(response.raw_bytes)) do
      :ok ->
        {:ok, %{response | capacity_lease: lease}}

      nil ->
        {:ok, response}

      {:error, rejection} ->
        Response.Success.release_capacity(kept, :split_discarded)
        {:refused, rejection}
    end
  end

  # The error one `eth_getLogs` answer over the response limit gets.
  defp too_large do
    {:ok, :local, error} =
      LogRangeLimit.translate(
        "eth_getLogs",
        ErrorNormalizer.normalize({:response_limit, :response_too_large},
          context: :transport,
          transport: :http
        )
      )

    error
  end

  defp error_message(:tail_moving),
    do: "The range's newest blocks changed while it was read, retry"

  defp error_message(:newest_unread),
    do: "No provider read the range's newest blocks consistently, retry"

  defp error_message({:join, reason}), do: "Upstream logs pieces did not join (#{reason}), retry"

  defp error_message(_reason), do: "Upstream logs read could not be completed, retry"

  defp report(ctx, kind, totals) do
    :telemetry.execute([:lasso, :rpc, :log_split], totals, %{
      chain_id: ctx.chain_id,
      outcome: kind
    })
  end

  defp facts(piece_ctx) do
    comparison =
      case piece_ctx do
        %RequestContext{outcome: %{log_quorum: %{status: status}}} -> status
        _other -> :none
      end

    %{
      provider: provider_id(piece_ctx),
      comparison: comparison,
      sends: lane_sends(piece_ctx)
    }
  end

  defp failure(%JError{} = error, piece_ctx) do
    class =
      cond do
        error.category == :rate_limit -> :rate
        error.category == :log_range_limit -> :size
        error.retriable? == false and error.category in [:invalid_params, :client_error] -> :final
        true -> :retry
      end

    %{
      provider: error.provider_id || provider_id(piece_ctx),
      class: class,
      sends: lane_sends(piece_ctx),
      retry_at_us: retry_at_us(error)
    }
  end

  defp retry_at_us(%JError{category: :rate_limit, data: %{retry_after_ms: ms}})
       when is_integer(ms),
       do: now_us() + ms * 1_000

  defp retry_at_us(%JError{category: :rate_limit}), do: now_us() + 1_000_000
  defp retry_at_us(_error), do: nil

  defp provider_id(%RequestContext{selected_provider: %{id: id}}), do: id
  defp provider_id(_ctx), do: nil

  defp lane_sends(%RequestContext{request: %{budget: budget}}),
    do: budget.dispatch_count - Map.get(budget, :peer_dispatches, 0)

  defp lane_sends(_ctx), do: 0

  defp peer_sends(%RequestContext{request: %{budget: budget}}),
    do: Map.get(budget, :peer_dispatches, 0)

  defp peer_sends(_ctx), do: 0

  # The elements of a piece's result array, as its upstream encoded them, cut out in the piece's
  # own process so the root only joins them. JSON whitespace is four ASCII bytes, so the trim
  # works on bytes and never walks the rows as text.
  defp elements(response) do
    {:ok, array} = Response.Success.result_bytes(response)
    "[" <> inner = array |> trimmed_start() |> trimmed_end()
    inner |> binary_part(0, byte_size(inner) - 1) |> trimmed_start() |> trimmed_end()
  end

  defp trimmed_start(<<byte, rest::binary>>) when byte in ~c" \t\r\n", do: trimmed_start(rest)
  defp trimmed_start(bytes), do: bytes

  defp trimmed_end(bytes) do
    last = byte_size(bytes) - 1

    if last >= 0 and :binary.at(bytes, last) in ~c" \t\r\n",
      do: trimmed_end(binary_part(bytes, 0, last)),
      else: bytes
  end

  defp release(held),
    do:
      Enum.each(held, fn {_index, piece} ->
        Response.Success.release_capacity(piece.response, :split_discarded)
      end)

  # A child is one send: the root reserved it, and a failover is the root starting the piece
  # again without the provider that failed it. Its clock starts when it does, so its time runs
  # to `until_us` and not from the caller's start.
  defp child_opts(ctx, until_us, excluded, count) do
    %{
      ctx.opts
      | split_sends: 1,
        plug_start_time: nil,
        split_count: count,
        timeout_ms: max(div(until_us - now_us(), 1_000), 1),
        exclude_providers: Enum.uniq(ctx.opts.exclude_providers ++ excluded),
        request_context: nil
    }
  end

  defp plan_read(read, ctx, failed, whole) do
    %{
      from: read.from,
      to: read.to,
      head: read.head,
      block_time_ms: read.block_time_ms,
      now_ms: now_ms(),
      deadline_ms: deadline_ms(ctx),
      compare?: read.plan.verify_logs == "full",
      failed: failed,
      whole: whole
    }
  end

  defp settings(%{plan: plan}),
    do: %{
      split?: true,
      max_pieces: plan.log_range_pieces,
      window: @window,
      floor_ms: @floor_ms,
      first_try_percent: Budget.first_try_percent()
    }

  defp providers(%{plan: plan, head: head}) do
    now_ms = now_ms()

    for provider <- plan.providers do
      %{
        id: provider.id,
        operator: SiblingLast.operator(%{template_provider_config: provider.config}),
        declared: declared(provider),
        served: served(provider, plan),
        oldest: oldest(provider.history_from, head),
        rest_until: rest_until(provider, now_ms),
        budget: budget(provider.config)
      }
    end
  end

  defp oldest(%{logs: {:block, first}}, _head), do: first
  defp oldest(%{logs: {:age, age}}, head), do: max(head - age, 0)
  defp oldest(_history_from, _head), do: nil

  defp budget(%{request_budget_handle: bucket}) when is_map(bucket),
    do: div(UpstreamAdmission.budget_sends(bucket), 2)

  defp budget(_config), do: nil

  defp declared(%{capabilities: %{limits: %{max_block_range: cap}}}) when is_integer(cap), do: cap
  defp declared(_provider), do: nil

  defp served(provider, plan) do
    with %{id: _} = subject <-
           TransportRegistry.learning_subject_for(
             plan.profile,
             plan.chain_id,
             :http,
             provider.config
           ),
         scope =
           ProviderKnowledge.capability_scope(
             %{
               learning_subject: subject,
               profile: plan.profile,
               chain_id: plan.chain_id,
               history_from: provider.history_from
             },
             provider.capabilities,
             "eth_getLogs"
           )
           |> Map.merge(%{method: "eth_getLogs", partition: :client, allow_learned?: true}),
         {:ok, %{support: %{largest_success: served}}} when is_integer(served) and served > 0 <-
           ProviderKnowledge.span_limit(scope, :logs) do
      served
    else
      _unknown -> nil
    end
  end

  defp rest_until(provider, now_ms) do
    case InstanceState.read_rate_limit(provider.instance_id, :http, include_learned: false) do
      %{rate_limited: true, remaining_ms: remaining} when is_integer(remaining) ->
        now_ms + remaining

      _ready ->
        nil
    end
  end

  # The block time head comparison uses, which sets the unsettled depth. A chain with none known
  # takes the shortest Lasso ships, so its depth errs deep.
  defp block_time(plan) do
    configured =
      case Lasso.Config.ConfigStore.get_chain(plan.profile, plan.chain_id) do
        {:ok, %{block_time_ms: ms}} -> ms
        _unknown -> nil
      end

    case HeadEvidence.block_time_ms(plan.chain_id, configured) do
      {:default, _ms} -> ChainRegistry.fastest_block_time_ms()
      {_source, ms} -> ms
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp now_us, do: System.monotonic_time(:microsecond)
  defp deadline_ms(ctx), do: div(RequestContext.deadline_us(ctx), 1_000)
end
