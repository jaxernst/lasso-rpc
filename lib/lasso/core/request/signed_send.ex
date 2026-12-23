defmodule Lasso.RPC.SignedSend do
  @moduledoc """
  What a signed send's attempt tells the request runner beyond what a read's does: how
  exhaustion answers its last dispatched error, whether the attempt ends the send
  indeterminate, whether it may have broadcast the transaction, and whether its refusal leaves
  the send to the next route.
  """
  require LassoCore.Ending

  alias Lasso.RPC.RequestContext
  alias LassoCore.Classify.Transaction
  alias LassoCore.Ending

  @doc "A broadcast whose route was captured keeps its last dispatched error once routing runs out."
  def dispatched_error(ctx) do
    case {RequestContext.execution_safety(ctx), ctx.routing_capture} do
      {:raw_transaction_broadcast, {:ok, _, %{route: %{}}}} -> :captured_broadcast
      {:raw_transaction_broadcast, _} -> :broadcast
      _ -> :replay_safe
    end
  end

  @doc """
  A send that may not run again ends indeterminate once its attempt may have reached the
  upstream: a sync send that timed out, or an ambiguous failure of a send known only by its
  signed bytes, including a gateway status whose control no provider rule decided and a
  gateway status over a capacity refusal.
  """
  def indeterminate?(ctx, %{ending: ending, timed_out: timed_out}, details) do
    sync? = ctx.method == "eth_sendRawTransactionSync"
    bytes? = RequestContext.classified_by(ctx) == :signed_bytes

    case ending do
      Ending.deadline(dispatch_certainty: certainty) ->
        (sync? or bytes?) and certainty != :not_dispatched

      Ending.transport_failure(dispatch_certainty: certainty) ->
        (bytes? or (sync? and timed_out)) and certainty != :not_dispatched

      Ending.invalid_response() ->
        bytes?

      Ending.response(kind: :application_error, error_category: {:some, :ambiguous}) ->
        bytes?

      Ending.response(kind: :application_error, error_category: {:some, :provider_failure}) ->
        bytes? and gateway_status_control?(details)

      Ending.response(kind: :application_error, error_category: {:some, :quota}) ->
        bytes? and gateway_status?(details)

      _ending ->
        false
    end
  end

  @doc "A raw send with no recognized answer may have broadcast it; its rejection decides."
  def possible_broadcast?(%{method: "eth_sendRawTransaction"}, %{ending: ending}, details) do
    rejection = if details == :none, do: :none, else: {:some, Transaction.reason(details)}
    Ending.rejection_decides?(ending) and Ending.unrecognized_rejection?(rejection)
  end

  def possible_broadcast?(_ctx, _observed, _details), do: false

  @doc """
  A raw send refused as an unknown method, or a registry broadcast refused for quota,
  executed nothing and leaves its send to the next route.
  """
  def refused?(
        %{method: "eth_sendRawTransaction"},
        Ending.response(kind: :application_error, error_code: {:some, -32_601})
      ),
      do: true

  def refused?(ctx, Ending.response(kind: :application_error, error_category: {:some, :quota})),
    do:
      RequestContext.execution_safety(ctx) == :raw_transaction_broadcast and
        RequestContext.classified_by(ctx) == :registry

  def refused?(_ctx, _ending), do: false

  defp gateway_status_control?(%{resolution: %{baseline_path: :gateway_status} = resolution}),
    do: resolution.classification_path == :gateway_status or resolution.shared_control?

  defp gateway_status_control?(_details), do: false

  defp gateway_status?(%{http_status: status}), do: status in [502, 503, 504]
  defp gateway_status?(_details), do: false
end
