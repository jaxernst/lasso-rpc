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
  starts. It expires with the evidence, so a hedge whose outcome records nothing still waits out
  the window. A route that cannot take the read at all (an unsupported method, an unknown logs
  span, a declared request budget) keeps the claim without a send, so later reads skip it after
  one lookup. A read the route would reject, or a route whose gates refuse it right now, hands
  the window back. The row counts the hedges dispatched upstream since the node started.

  Trace and debug reads are never hedged, and logs reads only within the route's learned or
  declared span. A missing table refuses every hedge.
  """

  require Logger

  alias Lasso.RPC.{
    AttemptProjection,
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

  @table :lasso_stale_hedges
  @hedged_families [:basic, :state, :logs, :transaction]

  @spec create_table!() :: atom()
  def create_table!, do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

  @doc """
  Claims the hedge window for the cursor's stale route once the client read has its answer, and
  starts the hedge in its own task. The caller pays only the claim; the task materializes the
  route, applies its gates and sends.
  """
  @spec maybe_start(CandidateCursor.t() | term(), RequestPipeline.result()) :: :ok
  def maybe_start(
        %CandidateCursor{hedge: {:ranked, candidate, transport}} = cursor,
        {_status, _response, %RequestContext{} = ctx}
      ) do
    key = {ctx.chain_id, candidate.instance_id, transport, Workload.family(ctx.method)}

    with true <- ctx.opts.request_origin == :client,
         true <- ctx.execution_envelope.execution_safety == :replay_safe,
         true <- elem(key, 3) in @hedged_families,
         false <- RequestContext.attempted_instance?(ctx, candidate.instance_id, transport),
         true <- claim(key) do
      start(cursor, candidate.config, key, ctx)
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

  defp start(cursor, config, key, ctx) do
    timeout_ms = MethodPolicy.timeout_for(ctx.method)
    {opts, chain_id, method, params} = {ctx.opts, ctx.chain_id, ctx.method, ctx.params}

    Task.Supervisor.start_child(Lasso.TaskSupervisor, fn ->
      deadline_us = System.monotonic_time(:microsecond) + timeout_ms * 1_000

      with {:ok, target} <- CandidateCursor.hedge_channel(%{cursor | deadline_us: deadline_us}),
           :ok <- admit(target, config, method, params) do
        send_hedge(target, {chain_id, method, params}, opts, timeout_ms, deadline_us, key)
      else
        :route_refuses -> :ok
        _read_or_route_unavailable -> reopen(key)
      end
    end)
  end

  defp admit(target, config, method, params) do
    cond do
      small_budget?(config) or not AdapterFilter.method_supported?(target, method) ->
        :route_refuses

      method == "eth_getLogs" and AdapterFilter.logs_span_limit(target) == nil ->
        :route_refuses

      method == "eth_getLogs" and not logs_span_within_limit?(target, params) ->
        :read_refuses

      AdapterFilter.validate_params(target, method, params) != :ok ->
        :read_refuses

      true ->
        :ok
    end
  end

  # A declared request budget marks a provider whose sends are scarce, so it takes no hedges.
  # This is the one place that decides which budgets are small enough to skip.
  defp small_budget?(config), do: Map.get(config, :request_budget) != nil

  # A logs hedge needs both ends of the range as block numbers, so its cost is bounded by the
  # route's span limit. `latest` counts only against a qualified head; other tags never do.
  defp logs_span_within_limit?(target, params) do
    head = %{profile: target.profile, chain_id: target.chain_id}

    with [%{} = filter] <- List.wrap(params),
         {:ok, from} <- logs_bound(Map.get(filter, "fromBlock", "latest"), head),
         {:ok, to} <- logs_bound(Map.get(filter, "toBlock", "latest"), head) do
      to >= from and to - from <= AdapterFilter.logs_span_limit(target)
    else
      _unbounded -> false
    end
  end

  defp logs_bound("latest", head), do: AdapterHelpers.parse_block_number("latest", head)
  defp logs_bound("0x" <> _ = bound, head), do: AdapterHelpers.parse_block_number(bound, head)
  defp logs_bound(_bound, _head), do: :error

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

  # A read the route would reject, or a route its gates refuse right now, leaves the window to
  # the next read.
  defp reopen(key),
    do: :ets.update_element(@table, key, {2, System.monotonic_time(:millisecond) - 1})

  defp send_hedge(target, {chain_id, method, params}, client_opts, timeout_ms, deadline_us, key) do
    opts = %RequestOptions{
      client_opts
      | profile: target.profile,
        captured_channel: target,
        provider_override: nil,
        transport: target.transport,
        request_origin: :system,
        timeout_ms: timeout_ms,
        request_id: nil,
        jsonrpc_id: nil,
        jsonrpc_id_present?: false,
        observation_activity: nil,
        request_context: nil,
        plug_start_time: nil
    }

    scope = ExecutionScope.local(self(), deadline_us)
    result = RequestPipeline.execute_owned(scope, chain_id, method, params, opts)

    case result do
      {:ok, %Success{} = response, _ctx} -> Success.release_capacity(response, :stale_hedge)
      {:error, error, _ctx} -> Capacity.release(error, :stale_hedge)
      _other -> :ok
    end

    with {_status, _response, %RequestContext{execution_envelope: %{dispatch_count: sent}}}
         when sent > 0 <- result do
      :ets.update_counter(@table, key, {3, 1})
      :ets.update_element(@table, key, {4, true})
    end
  end
end
