defmodule Lasso.RPC.SideRequest do
  @moduledoc """
  Sends one copy of a replay-safe client read to the next upstream when its first attempt is
  slow to answer, and lets the first success answer the client.

  The runner offers the read's first send; a read at a numbered block is left to missing-block
  recovery. `LassoCore.Request.side_after_ms/4` times the side request from the first route's
  mean latency over successful reads in the read's family, so the reads it cuts never lengthen
  its own wait. It runs in its own process as a read pinned to the next distinct upstream in
  the cursor's order, through that route's own gates: its circuit, rate limit, capacity lease
  and head policy, so a gate that refuses sends nothing. A success is handed to the request's
  owner, which cancels the attempt it is waiting on as superseded, a timeout over its whole
  window, stops the walk and answers with the side request's result.
  A side request that fails answers nothing, and the walk goes on as if it had not been sent.
  When the walk answers first the side request is stopped: before its send nothing goes out,
  and after it the attempt is cancelled and its lease returned.
  """

  alias Lasso.Core.Request.{ExecutionScope, RequestOwner}
  alias Lasso.RPC.{AttemptProjection, MissingBlock, RequestContext, RequestPipeline}
  alias Lasso.RPC.Response.{Capacity, Success}
  alias Lasso.RPC.RoutingEvidence.Workload
  alias Lasso.RPC.Selection.CandidateCursor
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
      Process.put(@key, start(ctx, {rest, channel.instance_id}, after_ms))
    end

    :ok
  end

  def maybe_start(_walk), do: :ok

  @doc """
  Answers with the side request's result when it superseded the walk, and otherwise stops the
  side request and returns the walk's result.
  """
  @spec settle(term()) :: term()
  def settle(result) do
    case Process.delete(@key) do
      nil ->
        result

      {pid, ref} ->
        case RequestOwner.take_superseding() do
          {^ref, answer} ->
            release(result)
            answer

          _none ->
            Process.exit(pid, :shutdown)

            receive do
              {:request_owner_superseded, ^ref, answer} -> release(answer)
            after
              0 -> :ok
            end

            result
        end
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

  defp next_upstream(cursor, instance_id) do
    case CandidateCursor.next(cursor) do
      {:ok, %{instance_id: ^instance_id}, rest} -> next_upstream(rest, instance_id)
      {:ok, target, _rest} -> {:ok, target}
      _done -> :none
    end
  end

  defp start(ctx, {rest, instance_id}, after_ms) do
    owner = self()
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
            with {:ok, target} <- next_upstream(rest, instance_id) do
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

    {pid, ref}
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
