defmodule Lasso.RPC.StaleHedge do
  @moduledoc """
  Measures a route that has no current latency evidence by sending a copy of a client read to
  it, without touching the client's answer.

  A replay-safe client read that goes to a measured route may carry a hedge: the same read,
  pinned to a reliable route of the same profile that the ranking left without current evidence,
  sent as a `request_origin: :system` request from its own task. The hedge's answer is released
  and dropped. Its outcome lands in the route's system evidence for the read's family, which
  ranks client reads that lack current client evidence, so the route can earn traffic again.
  System evidence is keyed by upstream instance, so every profile on this node that includes
  the route ranks on it, as with head polls.

  A route takes at most one hedge per family per evidence lifetime on this node. The window is a
  claim row in `:lasso_stale_hedges` that expires with the evidence and is never released early,
  so a hedge whose outcome records nothing still waits out the window. A route that cannot take
  the read at all (an unsupported method, an unknown logs span, a declared request budget)
  claims the window without a send, so later reads skip it cheaply. The row also counts sends
  since the node started.

  Trace and debug reads are never hedged, and logs reads only within the route's learned or
  declared span. A missing table refuses every hedge.
  """

  require Logger

  alias Lasso.RPC.{
    AttemptProjection,
    Channel,
    ExecutionEnvelope,
    RequestOptions,
    RequestPipeline
  }

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.RPC.Providers.AdapterFilter
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.CandidateCursor

  @table :lasso_stale_hedges
  @hedged_families [:basic, :state, :logs, :transaction]

  @spec create_table!() :: atom()
  def create_table!, do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

  @doc """
  Starts a hedge for the cursor's stale route when the client read and the route admit one.
  Never blocks on the hedge and never changes `ctx`.
  """
  @spec maybe_start(Channel.t(), CandidateCursor.t() | term(), map()) :: :ok
  def maybe_start(
        %Channel{} = selected,
        %CandidateCursor{hedge: {:ranked, candidate, transport}} = cursor,
        ctx
      ) do
    family = Workload.family(ctx.method)
    key = {ctx.chain_id, candidate.instance_id, transport, family}
    now_ms = System.monotonic_time(:millisecond)

    with true <- ctx.opts.request_origin == :client,
         true <- ctx.execution_envelope.execution_safety == :replay_safe,
         true <- family in @hedged_families,
         true <- candidate.instance_id != selected.instance_id,
         true <- window_open?(key, now_ms),
         {:ok, target} <- CandidateCursor.hedge_channel(cursor) do
      case admit(target, candidate.config, ctx) do
        :ok -> if claim(key, now_ms, 1), do: send_hedge(target, ctx)
        :route_refuses -> claim(key, now_ms, 0)
        :read_refuses -> :skip
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("Stale hedge skipped: #{Exception.message(error)}")
      :ok
  end

  def maybe_start(_selected, _cursor, _ctx), do: :ok

  @doc """
  Hedges sent per route on this node for `chain_id`: `window` counts the families whose claim
  is still held, `total` every send since the node started.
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

  defp admit(target, config, ctx) do
    cond do
      small_budget?(config) ->
        :route_refuses

      not AdapterFilter.method_supported?(target, ctx.method) ->
        :route_refuses

      ctx.method == "eth_getLogs" and AdapterFilter.logs_span_limit(target) == nil ->
        :route_refuses

      AdapterFilter.validate_params(target, ctx.method, ctx.params) != :ok ->
        :read_refuses

      true ->
        :ok
    end
  end

  # A declared request budget marks a provider whose sends are scarce, so it takes no hedges.
  # This is the one place that decides which budgets are small enough to skip.
  defp small_budget?(config), do: Map.get(config, :request_budget) != nil

  defp window_open?(key, now_ms) do
    case :ets.lookup(@table, key) do
      [{^key, expires_ms, _sends, _sent?}] -> expires_ms <= now_ms
      [] -> true
    end
  rescue
    ArgumentError -> false
  end

  # Claims the window once: a concurrent read that loses the insert or the replacement sends
  # nothing.
  defp claim(key, now_ms, sends) do
    expires_ms = now_ms + AttemptProjection.evidence_lifetime_ms()
    sent? = sends > 0

    :ets.insert_new(@table, {key, expires_ms, sends, sent?}) or
      :ets.select_replace(@table, [
        {{key, :"$1", :"$2", :_}, [{:<, :"$1", now_ms}],
         [{{{:const, key}, expires_ms, {:+, :"$2", sends}, sent?}}]}
      ]) == 1
  rescue
    ArgumentError -> false
  end

  defp send_hedge(target, ctx) do
    remaining_ms = max(ExecutionEnvelope.remaining_ms(ctx.execution_envelope), 1)

    opts = %RequestOptions{
      ctx.opts
      | profile: target.profile,
        captured_channel: target,
        provider_override: nil,
        transport: target.transport,
        request_origin: :system,
        timeout_ms: remaining_ms,
        request_id: nil,
        jsonrpc_id: nil,
        jsonrpc_id_present?: false,
        observation_activity: nil,
        request_context: nil,
        plug_start_time: nil
    }

    deadline_us = System.monotonic_time(:microsecond) + remaining_ms * 1_000
    {chain_id, method, params} = {ctx.chain_id, ctx.method, ctx.params}

    Task.Supervisor.start_child(Lasso.TaskSupervisor, fn ->
      scope = ExecutionScope.local(self(), deadline_us)

      case RequestPipeline.execute_owned(scope, chain_id, method, params, opts) do
        {:ok, %Success{} = response, _ctx} -> Success.release_capacity(response, :stale_hedge)
        {:error, error, _ctx} -> Capacity.release(error, :stale_hedge)
        _other -> :ok
      end
    end)
  end
end
