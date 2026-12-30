defmodule Lasso.BlockPublication.Admission do
  @moduledoc "Request-local admission. Open grants use ETS; handoffs may wait for local notification."
  alias Lasso.BlockPublication.{Gate, Handoff}
  alias Lasso.Core.Request.ExecutionScope
  alias Lasso.JSONRPC.{Error, Quantity}
  alias Lasso.RPC.{PreparedRequest, RequestContext}
  alias Lasso.RPC.Response.Success
  alias LassoCore.Head

  @spec choose(RequestContext.t(), ExecutionScope.CallerGuard.t() | nil) ::
          {:continue, RequestContext.t()}
          | {:ok, Success.t(), RequestContext.t()}
          | {:error, Error.t() | :caller_abandoned | :deadline_exhausted, RequestContext.t()}
  def choose(ctx, caller_guard \\ nil) do
    case protected(ctx) do
      {:some, acquisition} ->
        admit(acquisition, {ctx.opts.profile, ctx.chain_id}, ctx, caller_guard)

      :none ->
        {:continue, ctx}
    end
  end

  defp admit(acquisition, key, ctx, caller_guard) do
    grant =
      case read_grant(key, ctx, caller_guard) do
        {:ok, grant} -> {:granted, grant}
        {:error, reason} -> {:refused, reason}
        :unmanaged -> :unmanaged
      end

    admitted(Head.admit(acquisition, grant, policy_mode(ctx)), grant, key, ctx)
  end

  defp policy_mode(%{head_policy: %{mode: "global"}}), do: :global
  defp policy_mode(_ctx), do: :other

  defp admitted(:continue, _grant, _key, ctx), do: {:continue, ctx}
  defp admitted({:close, reason}, _grant, _key, ctx), do: {:error, reason, ctx}

  defp admitted({:refuse, reason}, _grant, _key, ctx) do
    error = error(reason)
    :ok = record_refusal(ctx, error)
    {:error, error, ctx}
  end

  defp admitted(:fetch_published, {:granted, grant}, key, ctx),
    do: {:continue, granted(ctx, key, grant)}

  defp admitted({:serve_published, shape}, {:granted, grant}, key, ctx) do
    ctx = granted(ctx, key, grant)
    id = ctx.rpc_request["id"]

    response = %Success{
      id: id,
      jsonrpc: "2.0",
      raw_bytes:
        IO.iodata_to_binary([
          ~s({"jsonrpc":"2.0","id":),
          Jason.encode!(id),
          ",\"result\":",
          published_json(shape, grant),
          "}"
        ])
    }

    {:ok, response, ctx}
  end

  defp published_json(:number, grant), do: grant.number_json
  defp published_json(:header, grant), do: grant.header_json

  defp read_grant(key, ctx, caller_guard) do
    case Gate.read(key) do
      {:error, :publication_changing} ->
        Handoff.await(
          key,
          RequestContext.deadline_us(ctx),
          ExecutionScope.caller_monitor(caller_guard)
        )

      result ->
        result
    end
  end

  defp granted(ctx, key, grant) do
    evidence = %{
      policy: "global",
      scope: "profile_chain_fleet",
      source: "published_block",
      instance: Lasso.Cluster.Topology.self_node_id(),
      generation: Gate.boot(),
      publication_epoch: grant.epoch,
      block_number: grant.block["number"],
      block_hash: grant.block["hash"],
      max_head_age_ms: grant.max_age_ms,
      block_age_ms: max(0, System.system_time(:millisecond) - grant.block["timestamp_ms"]),
      regional_evidence: grant.evidence,
      chain_change: grant.chain_change,
      canonicality: "provider_observed"
    }

    %{
      ctx
      | head_policy: %{
          key: key,
          mode: "global",
          grant: grant,
          evidence: evidence,
          last_error: nil
        }
    }
  end

  @doc "Counts one refused head read by its bounded reason."
  @spec record_refusal(RequestContext.t(), Error.t()) :: :ok
  def record_refusal(ctx, %Error{data: %{reason: reason}}) do
    :telemetry.execute([:lasso, :rpc, :head_policy, :refused], %{count: 1}, %{
      reason: reason,
      mode: refusal_mode(ctx),
      profile: ctx.opts.profile,
      chain_id: ctx.chain_id
    })
  end

  defp refusal_mode(%{head_policy: %{mode: mode}}), do: mode
  defp refusal_mode(_ctx), do: "off"

  @spec selection_request(RequestContext.t()) :: {String.t(), list()}
  def selection_request(ctx),
    do: {"eth_getBlockByHash", [ctx.head_policy.grant.block["hash"], true]}

  @spec prepare_attempt(RequestContext.t()) :: RequestContext.t()
  def prepare_attempt(ctx) do
    {method, params} = selection_request(ctx)
    request = %{ctx.rpc_request | "method" => method, "params" => params}
    {:ok, prepared} = PreparedRequest.new(request, ctx.prepared_request.transport_id)
    %{ctx | prepared_request: prepared}
  end

  @spec accept(Success.t(), RequestContext.t()) ::
          {:ok, Success.t(), RequestContext.t()} | {:retry, Error.t(), RequestContext.t()}
  def accept(response, ctx) do
    block = ctx.head_policy.grant.block

    with {:ok, %{"number" => number, "hash" => hash, "transactions" => txs}} <-
           Success.decode_result(response),
         {:ok, height} <- Quantity.decode(number),
         true <- Head.published?(height, lowered(hash), txs, block["height"], block["hash"]) do
      {:ok, response, ctx}
    else
      _ ->
        error = error(:published_block_unavailable)
        {:retry, error, %{ctx | head_policy: %{ctx.head_policy | last_error: error}}}
    end
  end

  @doc "Whether publication can guard the request, including after activation during a send."
  @spec protectable?(RequestContext.t()) :: boolean()
  def protectable?(ctx), do: protected(ctx) != :none

  @spec guarded?(RequestContext.t()) :: boolean()
  def guarded?(ctx) do
    protectable?(ctx) and Gate.read({ctx.opts.profile, ctx.chain_id}) != :unmanaged
  end

  defp protected(ctx), do: Head.protected(ctx.opts.request_origin, ctx.method, ctx.params)

  defp lowered(hash) when is_binary(hash), do: {:some, String.downcase(hash)}
  defp lowered(_hash), do: :none

  @spec error(atom()) :: Error.t()
  def error(reason) do
    Error.new(-32_001, "Published block is unavailable",
      category: :block_not_available,
      retriable?: true,
      breaker_penalty?: false,
      data: %{policy: "global", scope: "profile_chain_fleet", reason: Atom.to_string(reason)}
    )
  end
end
