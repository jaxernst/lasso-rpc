defmodule LassoWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.
  """

  alias Lasso.JSONRPC.Error, as: JError
  alias LassoWeb.RPC.Helpers

  # Handle parse errors with JSON-RPC format
  @spec render(String.t(), map()) :: map()
  def render("400.json", _assigns) do
    error_response = JError.new(-32_700, "Parse error: Invalid JSON")
    JError.to_response(error_response, nil)
  end

  def render("413.json", %{
        conn: %Plug.Conn{method: "POST", request_path: "/rpc/" <> _rest}
      }) do
    error_response = JError.new(-32_600, "Invalid Request: request body too large")
    JError.to_response(error_response, nil)
  end

  def render("503.json", %{reason: %LassoWeb.Plugs.RequestByteBudget.CapacityError{}}) do
    error_response =
      JError.new(-32_008, "Local request byte capacity unavailable",
        category: :local_capacity_rejection,
        retriable?: true,
        breaker_penalty?: false
      )

    JError.to_response(error_response, nil)
  end

  def render("406.json", %{conn: conn, reason: %Phoenix.NotAcceptableError{}}) do
    Helpers.reject_http_envelope(conn, 406, nil, :not_acceptable)
    render("406.json", %{})
  end

  # By default, Phoenix returns the status message from
  # the template name. For example, "404.json" becomes
  # "Not Found".
  def render(template, _assigns) do
    %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
  end
end
