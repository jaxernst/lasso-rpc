defmodule Lasso.RPC.SideRequest do
  @moduledoc """
  Sends one copy of a replay-safe client read to the next upstream when its first attempt is
  slow to answer, and lets the first success answer the client.

  The runner offers the read's first send; a read at a numbered block is left to missing-block
  recovery. `LassoCore.Request.side_after_ms/4` times the side request from the first route's
  mean latency over successful reads in the read's family, so the reads it cuts never lengthen
  its own wait. It runs in its own process as a read pinned to the next distinct upstream in
  the cursor's order, through that route's own gates: its circuit, rate limit, capacity lease
  and head policy, so a gate that refuses sends nothing. A read at the moving head skips an
  upstream whose head may be behind the first route's, as `LassoCore.Request` decides. A
  success is handed to the request's owner, which cancels the attempt it is waiting on as
  superseded, a timeout over its whole window, stops the walk and answers with the side
  request's result.
  A side request that fails answers nothing. The walk never sends to the upstream the side
  request went to, and a walk that sends again before the side request has stops it. When the
  walk ends in a retryable failure after the side request was sent, the owner waits for it
  within the deadline; otherwise the walk's result answers at once and the side request is
  stopped: before its send nothing goes out, and after it the attempt is cancelled and its
  lease returned.
  """

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{AttemptProjection, MissingBlock, RequestContext, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.{CandidateCursor, HeadSuitability}
  alias LassoCore.Request

  @key {__MODULE__, :side}

  @doc "Starts the side request for a walk's first send when the read and its routes allow one."
  @spec maybe_start(map()) :: :ok
  def maybe_start(%{ctx: ctx, channel: channel, rest: %CandidateCursor{} = rest}) do
    with 1 <- RequestContext.dispatch_count(ctx),
         %{provider_override: nil, captured_channel: nil} <- ctx.opts,
         nil <- MissingBlock.height(ctx),
         nil <- Process.get(@key),
         {:some, after_ms} <- timing(ctx, channel) do
      Process.put(@key, start(ctx, {rest, {channel.instance_id, channel.transport}}, after_ms))
    end

    :ok
  end

  def maybe_start(_walk), do: :ok

  @doc """
  Refuses a walk's send to the upstream its side request went to, and stops a side request
  not yet sent once the walk sends again, so a read never reaches one upstream twice.
  """
  @spec admit(String.t(), atom()) :: :ok | {:error, :duplicate_dispatch}
  def admit(instance_id, transport) do
    case Process.get(@key) do
      nil ->
        :ok

      side ->
        side = sent(side)
        Process.put(@key, side)
        if is_nil(side.sent), do: Process.exit(side.pid, :shutdown)
        if side.sent == {instance_id, transport}, do: {:error, :duplicate_dispatch}, else: :ok
    end
  end

  @doc """
  Answers with the side request's result when it superseded the walk or answers while the
  owner waits on it, and otherwise stops the side request and returns the walk's result.
  """
  @spec settle(term()) :: term()
  def settle(result) do
    case Process.delete(@key) do
      nil ->
        result

      side ->
        side = sent(side)

        case RequestOwner.take_superseding() do
          {ref, answer} when ref == side.ref ->
            release(result)
            answer

          _none ->
            finish(result, side, wait(result, side))
        end
    end
  end

  defp sent(%{ref: ref, sent: nil} = side) do
    receive do
      {:side_request_sent, ^ref, channel} -> %{side | sent: channel}
    after
      0 -> side
    end
  end

  defp sent(side), do: side

  defp wait(_result, %{sent: nil}), do: :none
  defp wait({:error, %JError{retriable?: false}, _ctx}, _side), do: :none

  defp wait({:error, _error, _ctx}, %{deadline_us: deadline_us}) do
    remaining_ms = div(deadline_us - System.monotonic_time(:microsecond), 1_000)
    if remaining_ms > 0, do: {:wait, remaining_ms}, else: :none
  end

  defp wait(_result, _side), do: :none

  defp finish(result, %{pid: pid, ref: ref} = side, {:wait, wait_ms}) do
    monitor = Process.monitor(pid)

    receive do
      {:request_owner_superseded, ^ref, answer} ->
        Process.demonitor(monitor, [:flush])
        release(result)
        answer

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        flush(ref)
        result
    after
      wait_ms ->
        Process.demonitor(monitor, [:flush])
        finish(result, side, :none)
    end
  end

  defp finish(result, %{pid: pid, ref: ref}, :none) do
    Process.exit(pid, :shutdown)
    flush(ref)
    result
  end

  defp flush(ref) do
    receive do
      {:request_owner_superseded, ^ref, answer} ->
        release(answer)
        flush(ref)

      {:side_request_sent, ^ref, _channel} ->
        flush(ref)
    after
      0 -> :ok
    end
  end

  defp timing(ctx, channel) do
    workload = Workload.for_request(ctx.opts.request_origin, ctx.method)
    scope = AttemptProjection.scope_state(ctx.opts.profile, ctx.chain_id)
    now_us = System.monotonic_time(:microsecond)
    %{instance_id: instance_id, transport: transport} = channel
    mean = AttemptProjection.success_latency_ms(scope, instance_id, transport, workload, now_us)
    mean_ms = if is_number(mean), do: ceil(mean)

    Request.side_after_ms(
      ctx.opts.request_origin,
      RequestContext.execution_safety(ctx),
      Workload.family(ctx.method),
      mean_ms
    )
  end

  defp next_upstream(cursor, {instance_id, _transport} = first, head) do
    with {:ok, target, rest} <- CandidateCursor.next(cursor) do
      route = {target.instance_id, target.transport}

      if target.instance_id != instance_id and reaches?(head, first, route),
        do: {:ok, target},
        else: next_upstream(rest, first, head)
    end
  end

  # A read at the moving head goes only to an upstream whose head is not behind the first route's.
  defp reaches?(%HeadSuitability{requirement: :at_head, evidence: evidence}, first, route),
    do: Request.side_head_reaches?(evidence[first], evidence[route])

  defp reaches?(_head, _first, _route), do: true

  defp start(ctx, {rest, first}, after_ms) do
    owner = self()
    head = CandidateCursor.head_suitability(rest)
    ref = make_ref()
    deadline_us = RequestContext.deadline_us(ctx)
    {chain_id, method, params, opts} = {ctx.chain_id, ctx.method, ctx.params, ctx.opts}

    {:ok, pid} =
      Task.start(fn ->
        owner_ref = Process.monitor(owner)

        receive do
          {:DOWN, ^owner_ref, :process, _pid, _reason} -> :ok
        after
          after_ms ->
            # Opening the next route's channel can wait on a connect, so it happens here.
            with {:ok, target} <- next_upstream(rest, first, head) do
              send(owner, {:side_request_sent, ref, {target.instance_id, target.transport}})

              opts = %{
                opts
                | provider_override: target.provider_id,
                  failover_on_override: false,
                  transport: target.transport
              }

              scope = ExecutionScope.local(self(), deadline_us)
              result = RequestPipeline.execute_owned(scope, chain_id, method, params, opts)
              hand_over(result, owner, owner_ref, ref)
            end
        end
      end)

    %{pid: pid, ref: ref, deadline_us: deadline_us, sent: nil}
  end

  defp hand_over({:ok, _response, _ctx} = answer, owner, owner_ref, ref) do
    send(owner, {:request_owner_superseded, ref, answer})

    # This process owns the answer's response bytes until the owner is done.
    receive do
      {:DOWN, ^owner_ref, :process, _pid, _reason} -> :ok
    after
      60_000 -> :ok
    end
  end

  defp hand_over(other, _owner, _owner_ref, _ref), do: release(other)

  defp release({:ok, %Success{} = response, _ctx}),
    do: Success.release_capacity(response, :side_request)

  defp release({:error, error, _ctx}), do: Capacity.release(error, :side_request)
  defp release(_result), do: :ok
end
