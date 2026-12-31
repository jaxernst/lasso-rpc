defmodule LassoWeb.RPC.BatchResult do
  @moduledoc false

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.{ReplyProjection, RequestOutcome, Response}
  alias Lasso.RPC.Response.Capacity
  alias LassoWeb.RPC.Helpers

  def finish(item, result, settlement, requested_profile) do
    {response, context} = normalize(result, item.request_id)
    outcome = outcome(context, response, item, settlement)

    {response, meta_outcome, context} =
      if item.respond?,
        do: project(response, outcome, context, item.request_id, requested_profile),
        else: {response, outcome, context}

    %{
      index: item.index,
      request_id: item.request_id,
      respond?: item.respond?,
      meta: item[:meta],
      response: response,
      context: context,
      outcome: outcome,
      meta_outcome: if(meta_outcome == outcome, do: nil, else: meta_outcome)
    }
  end

  # Client metadata describes the delivered reply; the published Outcome keeps the served one.
  defp project(response, outcome, context, id, requested_profile) do
    reply = reply(response)

    case ReplyProjection.project(reply, outcome, id, requested_profile) do
      ^reply ->
        {response, outcome, context}

      projected ->
        {replace(response, projected, id), RequestOutcome.projected(outcome, reply, projected),
         RequestOutcome.projected_context(context, reply, projected)}
    end
  end

  defp reply(%Response.Error{error: error}), do: error
  defp reply(response), do: response

  # The projected reply carries the original's lease, so its bytes stay charged until handoff.
  defp replace(response, projected, id) do
    lease = Capacity.lease(response)

    case projected do
      %JError{} = error -> error_response(%{error | capacity_lease: lease}, id)
      value -> %{success(value, id) | capacity_lease: lease}
    end
  end

  defp normalize({:ok, response, context}, _id), do: {response, context}
  defp normalize({:ok, value}, id), do: {success(value, id), nil}

  defp normalize({:error, :response_handoff_failed, _context}, id),
    do: normalize({:error, :response_handoff_failed}, id)

  defp normalize({:error, error, context}, id), do: {error_response(error, id), context}
  defp normalize({:error, %JError{} = error}, id), do: {error_response(error, id), nil}
  defp normalize({:error, reason}, id), do: {error_response(owner_error(reason), id), nil}

  defp success(value, id) do
    bytes = Jason.encode!(%{jsonrpc: "2.0", result: value, id: id})
    %Response.Success{id: id, jsonrpc: "2.0", raw_bytes: bytes}
  end

  defp error_response(error, id),
    do: %Response.Error{id: id, jsonrpc: "2.0", error: JError.from(error)}

  # Completion carries its own billing decision, including when the transport suppresses a reply.
  defp outcome(%{outcome: %{} = outcome}, _response, _item, settlement),
    do: RequestOutcome.put_admitted_profile(outcome, settlement[:service_profile])

  defp outcome(_context, response, item, settlement) do
    {ending, attempts, error} =
      case response do
        %Response.Error{error: error} ->
          {ending, attempts} = local_terminal(error)
          {ending, attempts, error}

        _ ->
          {:local_success, 0, nil}
      end

    facts =
      Map.merge(settlement, %{
        op_id: item[:op_id] || settlement[:op_id],
        method: item.method,
        batch_position: item.index,
        attempts: attempts
      })

    RequestOutcome.local(ending, error, facts)
  end

  defp owner_error(:response_handoff_failed),
    do: owner_error({:owner_down, :response_handoff_failed})

  defp owner_error(:client_deadline_expired), do: Helpers.client_timeout_error()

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

  defp batch_owner_error_fields(:deadline_expired) do
    {-32_005, "This call waited too long behind the others in its batch. Send smaller batches.",
     :local_capacity_rejection, true}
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
