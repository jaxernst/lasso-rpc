defmodule Lasso.RPC.StaleHedge do
  @moduledoc """
  Measures a route that has no current latency evidence by sending a copy of a client read to
  it, without touching the client's answer.

  A replay-safe client read that went to a measured route may carry a hedge: the same read,
  pinned to a reliable route of the same profile that the ranking left without current evidence
  and that the read did not try, sent as a `request_origin: :system` request from its own task
  once the client read has its answer. It never competes with that read for capacity. The hedge
  gets the timeout an ordinary read of the method gets, from the moment it is sent. Its answer is
  released and dropped. Its outcome lands in the route's system evidence for the read's family,
  which ranks client reads that lack current client evidence, so the route can earn traffic
  again. System evidence is keyed by upstream instance, so every profile on this node that
  includes the route ranks on it, as with head polls.

  A route takes at most one hedge per family and transport per evidence lifetime on this node.
  The window is a claim row in `:lasso_stale_hedges`, taken on the client path before the task
  starts. A read its own params rule out leaves it untouched: a route with a declared request
  budget, or a logs read with an end that is neither a block number nor `latest`, or a reversed
  range. A hedge that is sent keeps the window until it expires with the evidence, so one whose
  outcome records nothing still waits out the window. A hedge the route refuses before sending
  (an unsupported method, a read outside its limits, `latest` without a qualified head, closed
  gates), or one that admission refuses before it reaches the upstream, hands the window back.
  The row counts the hedges dispatched upstream since the node started.

  Trace and debug reads are never hedged, and logs reads only within the route's learned or
  declared span. A missing table refuses every hedge.

  A hedge takes a node upstream admission slot as head polls and probes do, with no priority
  below client reads. At saturation, a hedge held by a hung route can refuse a later client read
  that would otherwise have fit. That is an accepted limit of this design, bounded by the
  window above and stated in ROUTING.md; ranking system work below client reads at admission
  is separate work.
  """

  require Logger

  alias Lasso.RPC.{
    AttemptProjection,
    Facts,
    RequestContext,
    RequestOptions,
    RequestPipeline
  }

  alias Lasso.Config.MethodPolicy
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.RPC.Providers.{AdapterFilter, AdapterHelpers}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.CandidateCursor
  alias LassoCore.Hedge

  @table :lasso_stale_hedges

  @spec create_table!() :: atom()
  def create_table!, do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

  @doc """
  Claims the hedge window for the cursor's stale route once the client read has its answer, and
  starts the hedge in its own task. The caller pays the claim and a look at the read's own params
  and the route's config; the task materializes the route, applies its gates and sends.
  """
  @spec maybe_start(CandidateCursor.t() | term(), RequestPipeline.result()) :: :ok
  def maybe_start(
        %CandidateCursor{hedge: {:ranked, candidate, transport}} = cursor,
        {_status, _response, %RequestContext{} = ctx}
      ) do
    key = {ctx.chain_id, candidate.instance_id, transport, Workload.family(ctx.method)}

    rule =
      &Hedge.claim(
        ctx.opts.request_origin,
        ctx.request.budget.execution_safety,
        elem(key, 3),
        logs(ctx.method),
        &1
      )

    case Facts.ask(rule, &claim_fact(&1, &2, ctx, candidate, transport, key)) do
      :start -> start(cursor, key, ctx)
      :skip -> :ok
    end

    :ok
  rescue
    error ->
      Logger.warning("Stale hedge skipped: #{Exception.message(error)}")
      :ok
  end

  def maybe_start(_cursor, _result), do: :ok

  @doc """
  Hedges dispatched per route on this node for `chain_id`: `window` counts the families whose
  claim is held after a dispatch, `total` every dispatch since the node started.
  """
  @spec counts(pos_integer()) :: %{
          {binary(), :http | :ws} => %{window: non_neg_integer(), total: non_neg_integer()}
        }
  def counts(chain_id) do
    now_ms = System.monotonic_time(:millisecond)

    @table
    |> :ets.match_object({{chain_id, :_, :_, :_}, :_, :_, :_})
    |> Enum.reduce(%{}, fn {{_, instance_id, transport, _family}, expires_ms, sends, sent?},
                           acc ->
      window = if sent? and expires_ms > now_ms, do: 1, else: 0

      Map.update(
        acc,
        {instance_id, transport},
        %{window: window, total: sends},
        &%{window: &1.window + window, total: &1.total + sends}
      )
    end)
  rescue
    ArgumentError -> %{}
  end

  defp claim_fact(:attempted, _facts, ctx, candidate, transport, _key),
    do: RequestContext.attempted_instance?(ctx, candidate.instance_id, transport)

  defp claim_fact(:small_budget, _facts, _ctx, candidate, _transport, _key),
    do: small_budget?(candidate.config)

  defp claim_fact(:range_ends, _facts, ctx, _candidate, _transport, _key),
    do: range_ends(ctx.params)

  defp claim_fact(:claim, _facts, _ctx, _candidate, _transport, key), do: claim(key)

  defp start(cursor, key, ctx) do
    timeout_ms = MethodPolicy.timeout_for(ctx.method)
    {chain_id, method, params} = {ctx.chain_id, ctx.method, ctx.params}

    # A plain spawn: starting the hedge never waits on or exits through another process, so it
    # cannot delay or lose the client's answer. Its own deadline bounds its lifetime.
    Task.start(fn ->
      # Preparation gets its own cap. A lookup that runs out sends nothing, so it records no
      # evidence; one that finishes leaves the send its full timeout.
      prepare_by_us = System.monotonic_time(:microsecond) + timeout_ms * 1_000
      hedge = %{cursor: %{cursor | deadline_us: prepare_by_us}}
      request = {chain_id, method, params}

      case Facts.ask(
             &Hedge.run(logs(method), &1),
             &hedge_fact(&1, &2, hedge, request, timeout_ms)
           ) do
        :record ->
          :ets.update_counter(@table, key, {3, 1})
          :ets.update_element(@table, key, {4, true})

        :reopen ->
          reopen(key)
      end
    end)
  end

  defp logs("eth_getLogs"), do: :logs
  defp logs(_method), do: :other

  defp hedge_fact(:target, _facts, %{cursor: cursor}, _request, _timeout_ms) do
    case CandidateCursor.hedge_channel(cursor) do
      {:ok, target} ->
        {:found, target}

      _refused ->
        :none
    end
  end

  defp hedge_fact(:supported, facts, _hedge, {_chain_id, method, _params}, _timeout_ms),
    do: AdapterFilter.method_supported?(target(facts), method)

  defp hedge_fact(:logs_limit, facts, _hedge, _request, _timeout_ms) do
    case AdapterFilter.logs_span_limit(target(facts)) do
      limit when is_integer(limit) -> {:some, limit}
      _unbounded -> :none
    end
  end

  defp hedge_fact(:logs_from, facts, _hedge, {_chain_id, _method, params}, _timeout_ms),
    do: logs_bound(target(facts), params, "fromBlock")

  defp hedge_fact(:logs_to, facts, _hedge, {_chain_id, _method, params}, _timeout_ms),
    do: logs_bound(target(facts), params, "toBlock")

  defp hedge_fact(:params_valid, facts, _hedge, {_chain_id, method, params}, _timeout_ms),
    do: AdapterFilter.validate_params(target(facts), method, params) == :ok

  defp hedge_fact(:dispatched, facts, _hedge, request, timeout_ms),
    do: dispatched?(send_hedge(target(facts), request, timeout_ms))

  defp target(%{target: {:found, target}}), do: target

  # A declared request budget marks a provider whose sends are scarce, so it takes no hedges.
  # This is the one place that decides which budgets are small enough to skip.
  defp small_budget?(config), do: Map.get(config, :request_budget) != nil

  # The ends of a logs read's range from its params alone, so the reply never waits on a head
  # lookup; the task resolves `latest` against the head.
  defp range_ends([%{} = filter]),
    do:
      {range_end(Map.get(filter, "fromBlock", "latest")),
       range_end(Map.get(filter, "toBlock", "latest"))}

  defp range_ends(%{} = filter), do: range_ends([filter])
  defp range_ends(_params), do: {:unbounded, :unbounded}

  defp range_end("latest"), do: :latest

  defp range_end("0x" <> _ = bound) do
    case AdapterHelpers.parse_block_number(bound, %{}) do
      {:ok, number} -> number
      _invalid -> :unbounded
    end
  end

  defp range_end(_bound), do: :unbounded

  # A logs hedge needs a known span and both ends of the range as block numbers within it, so
  # its cost is bounded. `latest` counts only against a qualified head; other tags never do.
  defp logs_bound(target, params, field) do
    head = %{profile: target.profile, chain_id: target.chain_id}

    case List.wrap(params) do
      [%{} = filter] -> block_bound(Map.get(filter, field, "latest"), head)
      _unbounded -> :error
    end
  end

  defp block_bound("latest", head), do: bound(AdapterHelpers.parse_block_number("latest", head))

  defp block_bound("0x" <> _ = bound, head),
    do: bound(AdapterHelpers.parse_block_number(bound, head))

  defp block_bound(_bound, _head), do: :error

  defp bound({:ok, height}), do: {:ok, height}
  defp bound(_unknown), do: :error

  defp window_open?(key, now_ms) do
    case :ets.lookup(@table, key) do
      [{^key, expires_ms, _sends, _sent?}] -> expires_ms <= now_ms
      [] -> true
    end
  rescue
    ArgumentError -> false
  end

  # Claims the window once: a concurrent read that loses the insert or the replacement starts
  # nothing.
  defp claim(key) do
    now_ms = System.monotonic_time(:millisecond)
    expires_ms = now_ms + AttemptProjection.evidence_lifetime_ms()

    window_open?(key, now_ms) and
      (:ets.insert_new(@table, {key, expires_ms, 0, false}) or
         :ets.select_replace(@table, [
           {{key, :"$1", :"$2", :_}, [{:<, :"$1", now_ms}],
            [{{{:const, key}, expires_ms, :"$2", false}}]}
         ]) == 1)
  rescue
    ArgumentError -> false
  end

  # A hedge that refuses or is refused before reaching the upstream leaves the window to the
  # next read.
  defp reopen(key),
    do: :ets.update_element(@table, key, {2, System.monotonic_time(:millisecond) - 1})

  defp send_hedge(target, {chain_id, method, params}, timeout_ms) do
    opts = %RequestOptions{
      profile: target.profile,
      captured_channel: target,
      transport: target.transport,
      request_origin: :system,
      timeout_ms: timeout_ms,
      request_id: "stale-hedge:#{System.unique_integer([:positive, :monotonic])}"
    }

    scope = ExecutionScope.local(self(), System.monotonic_time(:microsecond) + timeout_ms * 1_000)
    result = RequestPipeline.execute_owned(scope, chain_id, method, params, opts)

    case result do
      {:ok, %Success{} = response, _ctx} -> Success.release_capacity(response, :stale_hedge)
      {:error, error, _ctx} -> Capacity.release(error, :stale_hedge)
      _other -> :ok
    end

    result
  end

  defp dispatched?({_status, _response, %RequestContext{request: %{budget: budget}}}),
    do: budget.dispatch_count > 0

  defp dispatched?(_result), do: false
end
