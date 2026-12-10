defmodule LassoWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias Lasso.RPC.RequestOutcome
  alias LassoCore.Outcome
  alias LassoWeb.RPC.Helpers

  # Handle parse errors with JSON-RPC format
  @spec render(String.t(), map()) :: map()
  def render(
        template,
        %{
          conn: %Plug.Conn{method: "POST", request_path: "/rpc/" <> _} = conn,
          reason: reason,
          status: status
        } = assigns
      ) do
    publish_rejection(conn, reason, status)
    response(template, assigns)
  end

  def render(template, assigns), do: response(template, assigns)

  defp response("400.json", _assigns) do
    JError.to_response(parse_error(), nil)
  end

  defp response("413.json", %{
         conn: %Plug.Conn{method: "POST", request_path: "/rpc/" <> _rest}
       }) do
    JError.to_response(size_error(), nil)
  end

  defp response("503.json", %{reason: %LassoWeb.Plugs.RequestByteBudget.CapacityError{}}) do
    JError.to_response(capacity_error(), nil)
  end

  # By default, Phoenix returns the status message from
  # the template name. For example, "404.json" becomes
  # "Not Found".
  defp response(template, _assigns) do
    %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
  end

  defp publish_rejection(conn, reason, status) do
    if RequestOutcome.configured?() do
      case rejection_error(reason) do
        nil ->
          :ok

        {code, category} ->
          id = Helpers.http_op_id(conn)
          RequestOutcome.publish(Outcome.envelope(id, status, code, category))
      end
    end
  end

  defp rejection_error(%Plug.Parsers.RequestTooLargeError{}), do: {-32_600, :invalid_request}
  defp rejection_error(%Plug.Parsers.ParseError{}), do: {-32_700, :parse_error}
  defp rejection_error(%Plug.Conn.InvalidQueryError{}), do: {-32_700, :parse_error}

  defp rejection_error(%LassoWeb.Plugs.RequestByteBudget.HeaderError{}),
    do: {-32_700, :parse_error}

  defp rejection_error(%LassoWeb.Plugs.RequestByteBudget.CapacityError{}),
    do: {-32_008, :local_capacity_rejection}

  defp rejection_error(%Plug.Parsers.BadEncodingError{}), do: {-32_700, :parse_error}
  defp rejection_error(%Phoenix.NotAcceptableError{}), do: {nil, :not_acceptable}
  defp rejection_error(_), do: nil

  defp parse_error, do: JError.new(-32_700, "Parse error: Invalid JSON")
  defp size_error, do: JError.new(-32_600, "Invalid Request: request body too large")

  defp capacity_error do
    JError.new(-32_008, "Local request byte capacity unavailable",
      category: :local_capacity_rejection,
      retriable?: true,
      breaker_penalty?: false
    )
  end
end
