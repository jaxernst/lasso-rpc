defmodule Lasso.RPC.LogSplitRead do
  @moduledoc """
  A numeric `eth_getLogs` read on a `split_logs: on` chain, sent whole or as consecutive pieces
  as `LassoCore.LogSplit` decides.

  The plan's input is read once: each provider of the route capture with its operator key, its
  declared `max_block_range`, the widest span it has served (the span learner's largest success,
  never a refused width) and its rest (`Lasso.Providers.InstanceState.read_rate_limit/3`, the one
  place rests are tracked). A read sent whole that fails with a range refusal, a rate limit or a
  timeout is planned again without its provider, so a read that works today costs what it costs
  today.

  Each piece is an ordinary request through the pipeline with the piece's range, so it passes
  the filter check a whole reply passes and keeps its own failover. The pieces then pass
  `LassoCore.LogSplit.joined/1`. A read reaching into the chain's unsettled depth reads the hash
  of its last block before the newest piece and again before serving; a changed hash reads the
  newest piece once more, and a second change fails the read. Any piece that cannot be served,
  or a join that fails, ends the read with that error: never a shorter list.

  The read's own sends stay within the plan's `sends`: each piece keeps one, and the spare ones
  pay for failover, the header reads and a newest piece read again. A comparison peer's sends
  belong to `verify_logs` and are not counted here.
  """

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.Core.Support.LogRangeLimit
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.JSONRPC.Quantity
  alias Lasso.Providers.InstanceState
  alias Lasso.RPC.{ChainState, ProviderKnowledge, RequestContext, Response, TransportRegistry}
  alias Lasso.RPC.Selection.SiblingLast
  alias LassoCore.{Budget, LogSplit}

  @max_pieces 8
  @floor_ms 250
  @split_failures [:log_range_limit, :rate_limit, :timeout]

  @type requester :: (String.t(), list(), Lasso.RPC.RequestOptions.t() -> term())

  @doc """
  The read to plan, or `nil` when splitting does not apply: another method, a range not given
  by two block numbers, a pinned request, a piece of a split read, or a chain without
  `split_logs: on`.
  """
  @spec engaged(RequestContext.t(), term()) :: map() | nil
  def engaged(%RequestContext{method: "eth_getLogs", opts: opts} = ctx, capture) do
    with nil <- opts.split_sends,
         nil <- opts.provider_override,
         {:ok, _snapshot, %{split_logs: "on"} = plan} <- capture,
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
  Runs the read: `whole` runs today's request, and `requester` one more request of the same
  caller, a piece or a header read. A result the read makes itself carries `ctx` as given, for
  the caller to finish; a piece's or the whole request's result carries that request's own.
  """
  @spec run(map(), RequestContext.t(), (-> term()), requester()) :: term()
  def run(read, ctx, whole, requester) do
    case LogSplit.plan(plan_read(read, ctx, [], :none), providers(read), settings()) do
      {:pieces, plan} -> pieces(read, ctx, plan, requester)
      {:range, size} when is_integer(size) -> {:error, LogRangeLimit.declared_refusal(size), ctx}
      {:busy, retry_at} -> {:error, busy(retry_at), ctx}
      _whole -> after_whole(read, ctx, whole.(), requester)
    end
  end

  @doc "The requester that sends a request of this caller within the same deadline."
  @spec requester(RequestContext.t(), (term(), pos_integer(), String.t(), list(), term() ->
                                         term())) :: requester()
  def requester(ctx, execute) do
    deadline_us = RequestContext.deadline_us(ctx)
    scope = ExecutionScope.local(self(), deadline_us)
    fn method, params, opts -> execute.(scope, ctx.chain_id, method, params, opts) end
  end

  defp after_whole(
         read,
         ctx,
         {:error, %JError{category: category} = error, _ctx} = result,
         requester
       )
       when category in @split_failures do
    whole = if category == :timeout, do: :timeout, else: :failed
    failed = if is_binary(error.provider_id), do: [error.provider_id], else: []

    case LogSplit.plan(plan_read(read, ctx, failed, whole), providers(read), settings()) do
      {:pieces, plan} -> pieces(read, ctx, plan, requester, failed)
      {:busy, retry_at} -> {:error, busy(retry_at), ctx}
      _today -> result
    end
  end

  defp after_whole(_read, _ctx, result, _requester), do: result

  # Every provider holding the range rests, so a smaller range cannot help: the answer is the
  # rate error with the time the first of them is back.
  defp busy(retry_at) do
    JError.new(-32_005, "Rate limited: the providers holding this range are resting, retry",
      data: %{retry_after_ms: max(retry_at - now_ms(), 1)},
      category: :rate_limit,
      retriable?: true,
      breaker_penalty?: false,
      source: :lasso
    )
  end

  defp pieces(read, ctx, plan, requester, failed \\ []) do
    tail? = read.to >= read.head - LogSplit.depth(read.block_time_ms) + 1
    spare = :counters.new(1, [])
    :counters.put(spare, 1, plan.sends - length(plan.pieces))
    read = Map.put(read, :spare, spare)

    read = Map.put(read, :tail?, tail?)

    with {:ok, anchor} <- anchor(read, ctx, tail?, requester),
         {:ok, held, plan} <-
           read_pieces(read, ctx, Map.put(plan, :halved, []), requester, failed),
         {:ok, held} <- settle_tail(read, ctx, plan, anchor, held, requester, failed) do
      serve(ctx, held)
    end
  end

  defp anchor(_read, _ctx, false, _requester), do: {:ok, :none}
  defp anchor(read, ctx, true, requester), do: header_hash(read, ctx, requester)

  defp read_pieces(read, ctx, plan, requester, failed, index \\ 1, held \\ []) do
    case Enum.at(plan.pieces, index - 1) do
      nil ->
        {:ok, held, plan}

      piece ->
        case read_piece(read, ctx, plan, index, piece, requester, failed) do
          {:ok, answer} ->
            read_pieces(read, ctx, plan, requester, failed, index + 1, held ++ [answer])

          {:error, %JError{category: :log_range_limit}, _ctx} = error ->
            case halve(read, plan, index, piece) do
              {:ok, plan} ->
                read_pieces(read, ctx, plan, requester, failed, index, held)

              :fail ->
                release(held)
                error
            end

          {:error, _error, _ctx} = error ->
            release(held)
            error
        end
    end
  end

  # Every provider refused a piece no wider than the spans they serve, so its answer is too
  # large: the piece is halved once, its halves paid from the spare sends. The newest piece is
  # never halved while it reaches the unsettled depth, which would put a seam there.
  defp halve(read, plan, index, piece) do
    left = :counters.get(read.spare, 1)
    spent = plan.sends - left - (length(plan.pieces) - index)
    newest? = index == length(plan.pieces)

    with false <- piece in plan.halved,
         false <- read.tail? and newest?,
         true <- left >= 2,
         {:ok, halved} <- LogSplit.halve(plan, index, spent, settings()) do
      :counters.sub(read.spare, 1, 2)
      halves = Enum.slice(halved.pieces, index - 1, 2)
      {:ok, %{halved | halved: halves ++ plan.halved}}
    else
      _no -> :fail
    end
  end

  defp read_piece(read, ctx, plan, index, {from, to} = piece, requester, failed, own \\ 1) do
    now_ms = now_ms()
    timeout = LogSplit.attempt_ms(plan, index, now_ms, deadline_ms(ctx), settings())

    filter =
      Map.merge(read.filter, %{
        "fromBlock" => Quantity.encode(from),
        "toBlock" => Quantity.encode(to)
      })

    opts = piece_opts(ctx, timeout, failed)

    case send_counted(read, ctx, requester, "eth_getLogs", [filter], opts, own) do
      {:ok, %Response.Success{} = response, piece_ctx} ->
        case Response.Success.decode_result(response) do
          {:ok, rows} when is_list(rows) ->
            {:ok, %{piece: piece, rows: rows, response: response, ctx: piece_ctx}}

          _unreadable ->
            Response.Success.release_capacity(response, :split_discarded)
            {:error, JError.new(-32_603, "Upstream logs answer was unreadable"), piece_ctx}
        end

      {:error, %JError{}, _ctx} = error ->
        error

      {:error, reason, piece_ctx} ->
        {:error, JError.from(reason), piece_ctx}
    end
  end

  # The hash of the range's last block read again before serving: unchanged, the pieces stand;
  # changed, the newest piece is read once more against the new hash.
  defp settle_tail(_read, _ctx, _plan, :none, held, _requester, _failed), do: {:ok, held}

  defp settle_tail(read, ctx, plan, anchor, held, requester, failed) do
    case header_hash(read, ctx, requester) do
      {:ok, ^anchor} ->
        {:ok, held}

      {:ok, moved} ->
        {kept, [tail]} = Enum.split(held, -1)
        release([tail])
        index = length(plan.pieces)

        case read_piece(read, ctx, plan, index, tail.piece, requester, failed, 0) do
          {:ok, answer} ->
            case header_hash(read, ctx, requester) do
              {:ok, ^moved} ->
                {:ok, kept ++ [answer]}

              {:ok, _again} ->
                release(kept ++ [answer])

                {:error,
                 JError.new(
                   -32_000,
                   "The range's newest blocks changed while it was read, retry"
                 ), ctx}

              {:error, _error, _ctx} = error ->
                release(kept ++ [answer])
                error
            end

          {:error, _error, _ctx} = error ->
            release(kept)
            error
        end

      {:error, _error, _ctx} = error ->
        release(held)
        error
    end
  end

  defp header_hash(read, ctx, requester) do
    timeout = max(@floor_ms, div(deadline_ms(ctx) - now_ms(), 4))

    case send_counted(
           read,
           ctx,
           requester,
           "eth_getBlockByNumber",
           [Quantity.encode(read.to), false],
           piece_opts(ctx, timeout, []),
           0
         ) do
      {:ok, %Response.Success{} = response, header_ctx} ->
        decoded = Response.Success.decode_result(response)
        Response.Success.release_capacity(response, :split_consumed)

        case decoded do
          {:ok, %{"hash" => hash}} when is_binary(hash) ->
            {:ok, hash}

          _other ->
            {:error, JError.new(-32_603, "The range's last block was not found"), header_ctx}
        end

      {:error, %JError{}, _ctx} = error ->
        error

      {:error, reason, header_ctx} ->
        {:error, JError.from(reason), header_ctx}
    end
  end

  defp serve(ctx, held) do
    result =
      case LogSplit.joined(Enum.map(held, &{&1.piece, &1.rows})) do
        :ok ->
          body =
            held
            |> Enum.map(&elements(&1.response))
            |> Enum.reject(&(&1 == ""))
            |> Enum.intersperse(",")

          id = Jason.encode!(ctx.rpc_request["id"])

          bytes =
            IO.iodata_to_binary([~s({"jsonrpc":"2.0","id":), id, ~s(,"result":[), body, "]}"])

          {:ok, response} = Response.from_bytes(bytes)
          {:ok, response, List.last(held).ctx}

        {:error, reason} ->
          {:error, JError.new(-32_000, "Upstream logs pieces did not join (#{reason}), retry"),
           ctx}
      end

    release(held)
    result
  end

  # The elements of a piece's result array, as its upstream encoded them.
  defp elements(response) do
    {:ok, array} = Response.Success.result_bytes(response)
    array |> String.trim() |> String.slice(1..-2//1) |> String.trim()
  end

  defp release(held),
    do: Enum.each(held, &Response.Success.release_capacity(&1.response, :split_discarded))

  # One request of the read: `own` is 1 for a planned piece's first send, which the plan holds
  # for it, and 0 for a send paid from the spare ones.
  defp send_counted(read, ctx, requester, method, params, opts, own) do
    case own + :counters.get(read.spare, 1) do
      0 ->
        {:error, JError.new(-32_000, "Upstream logs read ran out of sends, retry"), ctx}

      limit ->
        result = requester.(method, params, %{opts | split_sends: limit})
        :counters.sub(read.spare, 1, lane_sends(result) - own)
        result
    end
  end

  defp lane_sends({_status, _value, %RequestContext{request: %{budget: budget}}}),
    do: budget.dispatch_count - Map.get(budget, :peer_dispatches, 0)

  defp lane_sends(_result), do: 0

  defp piece_opts(ctx, timeout_ms, failed) do
    %{
      ctx.opts
      | timeout_ms: timeout_ms,
        exclude_providers: Enum.uniq(ctx.opts.exclude_providers ++ failed),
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

  defp settings,
    do: %{
      split?: true,
      max_pieces: @max_pieces,
      floor_ms: @floor_ms,
      first_try_percent: Budget.first_try_percent()
    }

  defp providers(%{plan: plan}) do
    now_ms = now_ms()

    for provider <- plan.providers do
      %{
        id: provider.id,
        operator: SiblingLast.operator(%{template_provider_config: provider.config}),
        declared: declared(provider),
        served: served(provider, plan),
        oldest: nil,
        rest_until: rest_until(provider, now_ms),
        budget: nil
      }
    end
  end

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

  defp block_time(plan) do
    case Lasso.Config.ConfigStore.get_chain(plan.profile, plan.chain_id) do
      {:ok, %{block_time_ms: ms}} when is_integer(ms) and ms > 0 -> ms
      _unknown -> 12_000
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp deadline_ms(ctx), do: div(RequestContext.deadline_us(ctx), 1_000)
end
