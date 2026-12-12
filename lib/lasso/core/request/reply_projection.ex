defmodule Lasso.RPC.ReplyProjection do
  @moduledoc """
  Hands each client reply to the configured `:lasso, :reply_callback` before it is serialized.

  The callback takes `(reply, context)` and returns the reply to serialize. A reply is
  `{:ok, result}` or `{:error, %Lasso.JSONRPC.Error{}}`. An upstream result arrives as an
  undecoded `Lasso.RPC.Response.Success`; return it unchanged or return `{:ok, value}` with
  any JSON-encodable value to replace it. The context is body-free: the JSON-RPC request
  id, method, chain, origin, ingress transport, batch position and the requested, service
  and effective profiles.

  Projection runs after the terminal answer and its Outcome are fixed, so it never changes
  routing, attempts or billing facts. When the callback raises or returns anything else,
  an error reply becomes a generic `Internal error` that keeps its code, a result is
  delivered unchanged, and `[:lasso, :rpc, :reply, :hook, :failure]` is emitted.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.HostHook
  alias Lasso.RPC.Response

  @type reply :: Response.Success.t() | JError.t() | term()

  @spec configured?() :: boolean()
  def configured?, do: is_function(callback(), 2)

  @doc """
  Returns the reply to serialize. A `JError` is an error reply; any other value is a result.
  """
  @spec project(reply(), map() | nil, term()) :: reply()
  def project(reply, outcome, request_id) do
    case callback() do
      callback when is_function(callback, 2) -> run(callback, reply, outcome, request_id)
      _unset -> reply
    end
  end

  defp callback, do: Application.get_env(:lasso, :reply_callback)

  defp run(callback, reply, outcome, request_id) do
    tagged = tag(reply)
    context = context(outcome, request_id)

    HostHook.run(
      fn -> untag(callback.(tagged, context), tagged, reply) end,
      [:lasso, :rpc, :reply, :hook],
      %{ingress_transport: context.ingress_transport},
      "RPC reply hook failed",
      :failed
    )
    |> case do
      :failed -> fail_closed(reply)
      projected -> projected
    end
  end

  defp tag(%JError{} = error), do: {:error, error}
  defp tag(result), do: {:ok, result}

  defp untag(tagged, tagged, reply), do: reply
  defp untag({:error, %JError{} = error}, _tagged, _reply), do: %{error | capacity_lease: nil}
  defp untag({:ok, %Response.Success{} = s}, _tagged, _reply), do: %{s | capacity_lease: nil}

  defp untag({:ok, result}, _tagged, _reply) do
    _ = Jason.encode_to_iodata!(result)
    result
  end

  defp fail_closed(%JError{code: code}),
    do: %JError{code: if(is_integer(code), do: code, else: -32_603), message: "Internal error"}

  defp fail_closed(result), do: result

  defp context(outcome, request_id) do
    %{
      request_id: request_id,
      method: outcome[:method],
      chain_id: outcome[:chain_id],
      origin: outcome[:origin],
      ingress_transport: outcome[:ingress_transport],
      batch_position: outcome[:batch_position],
      requested_profile: outcome[:requested_profile] || outcome[:service_profile],
      service_profile: outcome[:service_profile],
      effective_profile: outcome[:effective_profile]
    }
  end
end
