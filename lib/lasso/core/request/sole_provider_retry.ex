defmodule Lasso.RPC.SoleProviderRetry do
  @moduledoc """
  Whether a client read that failed on the chain's only provider asks it once more.

  A chain sets `retry_sole_provider` for this. Failover covers a dropped connection or a gateway
  error wherever another provider can answer; with one provider the client gets the error.
  """

  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Providers.InstanceState
  alias Lasso.RPC.{RequestContext, RoutingPlan}
  alias LassoCore.Budget

  @wait_ms 100

  @doc """
  Waits, then says whether to send again. Only a read whose first send failed in transit or with
  a gateway status waits, and only with time left for another attempt. After the wait, which
  ends early if the caller leaves, the provider's circuit must be closed and it must not rest.
  """
  @spec decide(RequestContext.t(), map(), ExecutionScope.CallerGuard.t() | nil) ::
          :retry | :refuse | :caller_abandoned
  def decide(ctx, %{channel: channel, error: error}, guard) do
    cond do
      not (applies?(ctx) and transient?(error)) ->
        :refuse

      remaining_ms(ctx) < @wait_ms + Budget.minimum_attempt_ms() ->
        :refuse

      wait(guard) == :caller_abandoned ->
        :caller_abandoned

      InstanceState.read_candidate_gate(channel.instance_id, channel.transport) ==
          {:closed, false} ->
        :retry

      true ->
        :refuse
    end
  end

  defp applies?(%{
         routing_capture:
           {:ok, _snapshot, %RoutingPlan{retry_sole_provider: true, providers: [_]}},
         opts: %{request_origin: :client},
         request: %{budget: %{execution_safety: :replay_safe, dispatch_count: 1}}
       }),
       do: true

  defp applies?(_ctx), do: false

  defp transient?(%JError{category: :network_error}), do: true

  defp transient?(%JError{category: :server_error, http_status: status}),
    do: status in [502, 503, 504]

  defp transient?(_error), do: false

  defp remaining_ms(ctx),
    do: Budget.remaining_ms(ctx.request.budget, RequestContext.since_start_us(ctx))

  defp wait(guard) do
    monitor = ExecutionScope.caller_monitor(guard)

    receive do
      {:DOWN, ^monitor, :process, _caller, _reason} -> :caller_abandoned
    after
      @wait_ms -> :ok
    end
  end
end
