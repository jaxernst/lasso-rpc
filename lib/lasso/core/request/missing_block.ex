defmodule Lasso.RPC.MissingBlock do
  @moduledoc "Logical-request census of numeric-block answers and recovery."

  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.JSONRPC.Error
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.Response.Success
  alias Lasso.RPC.{RoutingPlan, Selection.CandidateCursor}
  alias Lasso.RPC.Selection.HeadSuitability
  alias LassoCore.Recovery

  require LassoCore.Recovery

  @doc "Whether a validated numeric answer needs head evidence for its missing-block decision."
  @spec candidate?(term(), term()) :: boolean()
  def candidate?(%{method: method} = ctx, outcome) do
    answer = answer(outcome)
    not is_nil(height(ctx)) and (missing?(method, answer) or empty_logs?(method, answer))
  end

  def candidate?(_ctx, _outcome), do: false

  @doc "Records the first ordinary answer and first missing answer independently of retries."
  @spec observe(map(), map(), map(), HeadSuitability.t() | nil) :: map()
  def observe(ctx, channel, outcome, head) do
    case height(ctx) do
      nil -> ctx
      height -> observe_answer(ctx, channel, outcome, head, height)
    end
  end

  defp observe_answer(ctx, channel, outcome, head, height) do
    answer = answer(outcome)
    missing? = missing?(ctx, answer, head, channel)
    metadata = metadata(ctx, channel)

    census =
      if match?({:ok, _}, answer) and not ctx.missing_block.original? do
        emit(:original, Map.put(metadata, :result, if(missing?, do: :missing, else: :present)))
        %{ctx.missing_block | original?: true}
      else
        ctx.missing_block
      end

    census =
      if missing? and is_nil(census.missing) do
        metadata = Map.put(metadata, :position, position(head, channel, height))
        emit(:missing, metadata)
        %{census | missing: metadata}
      else
        census
      end

    %{ctx | missing_block: census}
  end

  @doc "The numeric selector already validated and bounded by request analysis."
  @spec height(term()) :: non_neg_integer() | nil
  def height(%{block_facts: %{block: {:number, height}}})
      when is_integer(height) and height >= 0,
      do: height

  def height(%{block_facts: %{range: {{:number, from}, {:number, to}}}})
      when is_integer(from) and is_integer(to) and from >= 0 and to >= from,
      do: to

  def height(_ctx), do: nil

  @doc "Reads fresh evidence in the current phase's scope, including pinned-provider requests."
  @spec capture(map(), map(), term()) :: HeadSuitability.t() | nil
  def capture(ctx, _channel, %CandidateCursor{plan: plan}), do: capture_plan(plan, ctx)

  def capture(ctx, channel, _source) do
    with %{} = snapshot <- Catalog.snapshot(),
         {:ok, plan} <- Catalog.get_routing_plan(snapshot, channel.profile, ctx.chain_id) do
      capture_plan(plan, ctx)
    else
      _unavailable -> nil
    end
  end

  defp capture_plan(%RoutingPlan{} = plan, ctx) do
    snapshot =
      case BlockSyncRegistry.get_head_snapshot(
             plan.head_scope,
             plan.generation,
             System.system_time(:millisecond)
           ) do
        {:ok, %HeadSnapshot{} = snapshot} -> snapshot
        _unavailable -> :unavailable
      end

    HeadSuitability.capture(plan, ctx.method, ctx.block_facts, height(ctx), snapshot)
  end

  defp answer(%{result: {:ok, result, _latency}}), do: {:ok, result}
  defp answer(%{result: {:error, error, _latency}}), do: {:error, error}
  defp answer(%{result: result}), do: result
  defp answer(_outcome), do: :none

  @doc "Whether a numeric-block answer reports a missing block."
  @spec missing?(String.t(), term()) :: boolean()
  def missing?(method, answer),
    do: recovery(&Recovery.missing/1, %{method: method, head?: false}, nil, answer, nil, nil)

  @doc "Whether an answer reports a missing block, with the phase's head evidence."
  @spec missing?(map(), term(), HeadSuitability.t() | nil, map()) :: boolean()
  def missing?(ctx, answer, head, channel),
    do: recovery(&Recovery.missing/1, %{method: ctx.method}, ctx, answer, head, channel)

  @doc """
  The peer routes whose evidence shows an empty log answer's propagation gap,
  and so the only routes its recovery may use.
  """
  @spec gap_routes(HeadSuitability.t(), map(), non_neg_integer()) :: [tuple()]
  def gap_routes(%HeadSuitability{} = head, channel, height),
    do: Recovery.gap_routes(core_head(head), {channel.instance_id, channel.transport}, height)

  @doc false
  # Answers a recovery rule's questions from the request, its answer, the head evidence and
  # the answering channel, reading each fact only when the rule asks for it.
  @spec recovery((map() -> term()), map(), map() | nil, term(), term(), map() | nil) :: term()
  def recovery(rule, facts, ctx, answer, head, channel) do
    case rule.(facts) do
      {:read, key} ->
        value = recovery_fact(key, facts, ctx, answer, head, channel)
        recovery(rule, Map.put(facts, key, value), ctx, answer, head, channel)

      verdict ->
        verdict
    end
  end

  defp recovery_fact(:origin, _facts, ctx, _answer, _head, _channel),
    do: ctx.opts.request_origin

  defp recovery_fact(:head_policy?, _facts, ctx, _answer, _head, _channel),
    do: not is_nil(ctx.head_policy)

  defp recovery_fact(:recovering?, _facts, ctx, _answer, _head, _channel),
    do: not is_nil(ctx.null_recovery)

  defp recovery_fact(:method, _facts, ctx, _answer, _head, _channel), do: ctx.method
  defp recovery_fact(:kind, _facts, _ctx, {:ok, %Success{}}, _head, _channel), do: :success

  defp recovery_fact(:kind, _facts, _ctx, {:error, %Error{category: :block_not_available}}, _, _),
    do: :block_not_available

  defp recovery_fact(:kind, _facts, _ctx, _answer, _head, _channel), do: :other

  defp recovery_fact(:head?, _facts, _ctx, _answer, head, _channel),
    do: match?(%HeadSuitability{}, head)

  defp recovery_fact(:height, _facts, ctx, _answer, _head, _channel) do
    case height(ctx) do
      nil -> :none
      height -> {:some, height}
    end
  end

  defp recovery_fact(:checked?, %{method: method}, _ctx, {:ok, result}, _head, _channel) do
    case Recovery.answer_check(method) do
      :null_result -> Success.null_result?(result)
      :empty_array -> Success.empty_array_result?(result)
      :none -> false
    end
  end

  defp recovery_fact(:head, _facts, _ctx, _answer, head, _channel), do: core_head(head)

  defp recovery_fact(:route, _facts, _ctx, _answer, _head, channel),
    do: {channel.instance_id, channel.transport}

  defp core_head(%HeadSuitability{evidence: evidence, band: band}) do
    observations = for {route, observed} <- evidence, do: observation(route, observed)
    Recovery.head(observations: observations, band: band)
  end

  defp observation(route, %{} = observed) do
    height = Map.get(observed, :height)

    Recovery.observation(
      route: route,
      fresh?: Map.get(observed, :fresh?) == true,
      height: if(is_integer(height), do: {:some, height}, else: :none)
    )
  end

  defp observation(route, _unavailable),
    do: Recovery.observation(route: route, fresh?: false, height: :none)

  defp empty_logs?("eth_getLogs", {:ok, %Success{} = result}),
    do: Success.empty_array_result?(result)

  defp empty_logs?(_method, _answer), do: false

  defp position(%HeadSuitability{evidence: evidence}, channel, height) do
    route = {channel.instance_id, channel.transport}

    cond do
      reached?(Map.get(evidence, route), height) ->
        :at_or_below_answering

      Enum.any?(evidence, fn {other, head} -> other != route and reached?(head, height) end) ->
        :reached_by_other

      Enum.any?(evidence, fn {_route, head} -> match?(%{fresh?: true}, head) end) ->
        :above_all_fresh

      true ->
        :unknown
    end
  end

  defp position(_head, _channel, _height), do: :unknown

  defp reached?(%{fresh?: true, height: observed}, height) when is_integer(observed),
    do: observed >= height

  defp reached?(_head, _height), do: false

  @doc "Records one final outcome, attributed to its final answering route."
  @spec finish(:ok | :error, term(), map()) :: :ok
  def finish(status, value, ctx) do
    if height(ctx) do
      result =
        cond do
          final_missing?(ctx, {status, value}) -> :missing
          status == :ok -> :present
          true -> :error
        end

      metadata =
        ctx
        |> metadata(ctx.executed_channel)
        |> Map.merge(%{result: result, account_id: ctx.account_id})

      envelope = ctx.execution_envelope

      :telemetry.execute(
        [:lasso, :rpc, :missing_block, :final],
        %{
          count: 1,
          dispatch_count: envelope.dispatch_count,
          elapsed_us: max(System.monotonic_time(:microsecond) - envelope.started_at_us, 0)
        },
        metadata
      )
    end

    :ok
  end

  defp final_missing?(%{missing_block: %{missing: %{provider_id: original}}} = ctx, answer) do
    missing?(ctx.method, answer) or
      (empty_logs?(ctx.method, answer) and provider(ctx.executed_channel) == original)
  end

  defp final_missing?(ctx, answer), do: missing?(ctx.method, answer)

  @doc "Folds recovery decisions into the census of original missing answers."
  @spec decision(map(), atom()) :: :ok
  def decision(%{missing_block: %{missing: metadata}}, reason) when is_map(metadata) do
    :telemetry.execute(
      [:lasso, :rpc, :null_recovery, :decision],
      %{count: 1},
      Map.merge(metadata, %{result: reason, reason: reason})
    )
  end

  def decision(_ctx, _reason), do: :ok

  defp metadata(ctx, channel) do
    %{
      profile: ctx.routing_profile || ctx.opts.profile,
      chain_id: ctx.chain_id,
      method: ctx.method,
      transport: ctx.opts.ingress_transport,
      request_origin: ctx.opts.request_origin,
      provider_id: provider(channel)
    }
  end

  defp provider(%{provider_id: provider}), do: provider
  defp provider(_channel), do: :none

  defp emit(:original, metadata),
    do: :telemetry.execute([:lasso, :rpc, :missing_block, :original], %{count: 1}, metadata)

  defp emit(:missing, metadata),
    do: :telemetry.execute([:lasso, :rpc, :missing_block, :missing], %{count: 1}, metadata)
end
