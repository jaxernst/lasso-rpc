defmodule Lasso.RPC.ProviderKnowledge.Constraint do
  @moduledoc "Conservative typed constraints derived from an application's transient error."

  alias Lasso.BlockSync.Observation
  alias Lasso.BlockSync.Registry, as: BlockSyncRegistry
  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.Observations.HeadSnapshot
  alias Lasso.Providers.Catalog
  alias Lasso.RPC.AttemptTerminal
  alias Lasso.RPC.ProviderKnowledge.Revalidation
  alias Lasso.RPC.Response.Success
  alias LassoCore.Analysis

  @doc "Returns only bounded metadata needed by outcome learners."
  @spec evidence_options(map(), map(), map()) :: keyword()
  def evidence_options(channel, ctx, outcome) do
    constraint = kind(outcome)

    revalidating? =
      match?(%{request_origin: :system, observation_activity: :revalidation}, Map.get(ctx, :opts))

    verification =
      cond do
        verified_local_head?(ctx, outcome) ->
          :known_answer

        revalidating? ->
          Revalidation.verification(outcome.result, ctx.method)

        verified_nonempty?(outcome, ctx.method) ->
          :non_empty

        missing_block?(outcome, ctx.method) ->
          :missing

        true ->
          nil
      end

    historical? =
      (constraint == :archival or not is_nil(verification)) and
        is_integer(Analysis.historical_height(ctx.method, ctx.params))

    cond do
      constraint == :archival and historical? ->
        [
          constraint_kind: :archival,
          head_height: head_height(channel),
          provider_head_height: provider_head_height(channel)
        ]

      not is_nil(verification) and historical? ->
        [
          constraint_kind: constraint,
          head_height: head_height(channel),
          result_verification: verification
        ]

      true ->
        [constraint_kind: constraint, result_verification: verification]
    end
  end

  # HeadPolicy already validated the dispatched header before rewriting it to
  # the client's scalar block number. Reuse that accepted evidence, not its body.
  defp verified_local_head?(
         %{
           method: "eth_blockNumber",
           head_policy: %{
             mode: "local",
             last_error: nil,
             evidence: %{upstream_method: "eth_getBlockByNumber", block_number: number}
           }
         },
         %{
           fact: %AttemptTerminal.Response{kind: :success},
           result: {:ok, %Success{}, _elapsed}
         }
       )
       when is_binary(number) and byte_size(number) <= 66,
       do: true

  defp verified_local_head?(_ctx, _outcome), do: false

  @spec kind(map()) :: :block_range | :archival | :quota_exhaustion | :result_volume | nil
  def kind(%{
        fact: %AttemptTerminal.Response{kind: :application_error},
        result: {:error, %JError{} = error, _elapsed}
      }),
      do: LassoCore.Classify.constraint_kind(error)

  def kind(%{fact: fact, result: {:error, error}}),
    do: kind(%{fact: fact, result: {:error, error, 0}})

  def kind(_), do: nil

  defp verified_nonempty?(%{result: {:ok, %Success{} = response, _elapsed}}, method),
    do: Success.verifiable_nonempty?(response, method)

  defp verified_nonempty?(%{result: {:ok, %Success{} = response}}, method),
    do: Success.verifiable_nonempty?(response, method)

  defp verified_nonempty?(_, _method), do: false

  # A null block is a scoped miss for one upstream at one time. Historical-depth
  # learning counts only verified non-empty answers, so it never becomes depth
  # evidence.
  defp missing_block?(%{result: {:ok, %Success{} = response, _elapsed}}, "eth_getBlockByNumber"),
    do: Success.null_result?(response)

  defp missing_block?(%{result: {:ok, %Success{} = response}}, "eth_getBlockByNumber"),
    do: Success.null_result?(response)

  defp missing_block?(_outcome, _method), do: false

  defp head_height(channel) do
    with %{table: _table} = snapshot <- Catalog.snapshot(),
         {:ok, plan} <- Catalog.get_routing_plan(snapshot, channel.profile, channel.chain_id),
         {:ok, head_snapshot} <- BlockSyncRegistry.get_cached_head_snapshot(plan.head_scope) do
      HeadSnapshot.archive_reference_height(head_snapshot)
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp provider_head_height(channel) do
    with %{table: _} = snapshot <- Catalog.snapshot(),
         {:ok, plan} <- Catalog.get_routing_plan(snapshot, channel.profile, channel.chain_id),
         provider when not is_nil(provider) <-
           Enum.find(plan.providers, &(&1.instance_id == channel.instance_id)),
         {:ok, %{height: height}} <-
           Observation.read_transport(
             channel.chain_id,
             channel.instance_id,
             channel.transport,
             System.system_time(:millisecond),
             Map.fetch!(provider.head_freshness_ms, channel.transport)
           ) do
      height
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
