defmodule LassoWeb.RPC.BatchResult do
  @moduledoc false

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{RequestOutcome, Response}

  def finish(item, result, fallback) do
    {response, context} = normalize(result, item.request_id)

    %{
      index: item.index,
      request_id: item.request_id,
      respond?: item.respond?,
      meta: item[:meta],
      response: response,
      context: context,
      outcome: outcome(context, response, item, fallback)
    }
  end

  defp normalize({:ok, response, context}, _id), do: {response, context}

  defp normalize({:ok, value}, id) do
    bytes = Jason.encode!(%{jsonrpc: "2.0", result: value, id: id})
    {%Response.Success{id: id, jsonrpc: "2.0", raw_bytes: bytes}, nil}
  end

  defp normalize({:error, error, context}, id), do: {error_response(error, id), context}
  defp normalize({:error, %JError{} = error}, id), do: {error_response(error, id), nil}
  defp normalize({:error, reason}, id), do: {error_response(owner_error(reason), id), nil}

  defp error_response(error, id),
    do: %Response.Error{id: id, jsonrpc: "2.0", error: JError.from(error)}

  # Completion carries its own billing decision, including when the transport suppresses a reply.
  defp outcome(%{outcome: %{} = outcome}, _response, _item, _fallback), do: outcome

  defp outcome(_context, response, item, {transport, op_id, chain_id, actor_scope}) do
    {ending, attempts, error} =
      case response do
        %Response.Error{error: error} ->
          {ending, attempts} = local_terminal(error)
          {ending, attempts, error}

        _ ->
          {:local_success, 0, nil}
      end

    %{
      op_id: item[:op_id] || op_id,
      method: item.method,
      chain_id: item[:chain_id] || chain_id,
      batch_position: item.index,
      attempts: attempts,
      actor_scope: Map.get(item, :actor_scope, actor_scope),
      ingress_transport: transport
    }
    |> RequestOutcome.put_admitted_profile(item[:admitted_profile])
    |> then(&RequestOutcome.local(ending, error, &1))
  end

  defp owner_error(:response_handoff_failed),
    do: owner_error({:owner_down, :response_handoff_failed})

  defp owner_error(reason) do
    {code, message, category, retriable?} = batch_owner_error_fields(reason)

    JError.new(code, message,
      category: category,
      retriable?: retriable?,
      breaker_penalty?: false,
      data: %{reason: bounded_batch_reason(reason)}
    )
  end

  defp batch_owner_error_fields({:owner_down, _reason}) do
    {-32_000, "Request outcome unavailable after owner exit", :server_error, false}
  end

  defp batch_owner_error_fields(_reason) do
    {-32_005, "Local request capacity unavailable", :local_capacity_rejection, true}
  end

  defp bounded_batch_reason(:owner_spawn_failed), do: :owner_spawn_failed
  defp bounded_batch_reason(:deadline_expired), do: :deadline_expired
  defp bounded_batch_reason({:owner_down, _reason}), do: :owner_down
  defp bounded_batch_reason(_reason), do: :owner_failed

  def local_terminal(%{data: %{reason: :deadline_expired}}), do: {:deadline_expired, 0}

  def local_terminal(%{data: %{reason: reason}}) when reason in [:owner_down, :owner_failed],
    do: {:local_error, nil}

  def local_terminal(_error), do: {:local_error, 0}
end
