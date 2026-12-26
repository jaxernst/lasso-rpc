defmodule Lasso.RPC.ReplyProjection do
  @moduledoc """
  Hands each client reply to the configured `:lasso, :reply_callback` before it is serialized.

  The callback takes `(reply, context)` and returns the reply to serialize. A reply is
  `{:ok, result}` or `{:error, %Lasso.JSONRPC.Error{}}`. An upstream result arrives as an
  undecoded `Lasso.RPC.Response.Success`. The callback returns one of:

    * the reply it received, unchanged;
    * `{:ok, value}` with a JSON value that is not a struct, delivered under the request's id;
    * `{:error, error}` with an integer code, a binary message and JSON data that is not a
      struct.

  A returned value or error data is encoded once, inside the protected call, and those
  bytes are delivered. Values must be plain JSON terms: a nested `Jason.Fragment` or custom
  encoder is emitted as it encodes, without validation.

  The context is body-free: the JSON-RPC request id, method, chain, origin, ingress
  transport, batch position, the profile the request path named (nil when it named none),
  the service and effective profiles, the provider that produced the reply, and `relayed?`,
  which is true when the reply is an upstream's own answer and false when Lasso built or
  normalized it.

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
  @spec project(reply(), map() | nil, term(), String.t() | nil) :: reply()
  def project(reply, outcome, request_id, requested_profile) do
    case callback() do
      callback when is_function(callback, 2) ->
        run(callback, reply, context(reply, outcome, request_id, requested_profile))

      _unset ->
        reply
    end
  end

  defp callback, do: Application.get_env(:lasso, :reply_callback)

  defp run(callback, reply, context) do
    tagged = tag(reply)

    HostHook.run(
      fn -> {:projected, accept(callback.(tagged, context), tagged, reply)} end,
      [:lasso, :rpc, :reply, :hook],
      %{ingress_transport: context.ingress_transport},
      "RPC reply hook failed",
      :failed
    )
    |> case do
      {:projected, projected} -> projected
      :failed -> fail_closed(reply)
    end
  end

  defp tag(%JError{} = error), do: {:error, error}
  defp tag(result), do: {:ok, result}

  defp accept(tagged, tagged, reply), do: reply

  defp accept({:ok, value}, _tagged, _reply) when not is_struct(value), do: encoded(value)

  defp accept({:error, %JError{code: code, message: message, data: data} = error}, _, _)
       when is_integer(code) and is_binary(message) and not is_struct(data) do
    _ = Jason.encode_to_iodata!(message)
    %{error | data: encoded(data), capacity_lease: nil}
  end

  defp encoded(nil), do: nil
  defp encoded(value), do: value |> Jason.encode_to_iodata!() |> Jason.Fragment.new()

  defp fail_closed(%JError{code: code}),
    do: %JError{code: if(is_integer(code), do: code, else: -32_603), message: "Internal error"}

  defp fail_closed(result), do: result

  defp context(reply, outcome, request_id, requested_profile) do
    %{
      request_id: request_id,
      method: outcome[:method],
      chain_id: outcome[:chain_id],
      origin: outcome[:origin],
      ingress_transport: outcome[:ingress_transport],
      batch_position: outcome[:batch_position],
      requested_profile: requested_profile,
      service_profile: outcome[:service_profile],
      effective_profile: outcome[:effective_profile],
      provider_id: provider(reply, outcome),
      relayed?: relayed?(reply, outcome)
    }
  end

  defp provider(%JError{provider_id: provider}, outcome),
    do: outcome[:served_provider] || provider

  defp provider(_result, outcome), do: outcome[:served_provider]

  defp relayed?(%JError{source: source}, _outcome), do: source == :jsonrpc

  defp relayed?(_result, outcome),
    do: outcome[:upstream_kind] == :success and outcome[:log_split] == nil
end
