defmodule LassoWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.
  """

  alias Lasso.JSONRPC.Error, as: JError

  # Handle parse errors with JSON-RPC format
  @spec render(String.t(), map()) :: map()
  def render("400.json", _assigns) do
    JError.to_response(parse_error(), nil)
  end

  def render("413.json", %{
        conn: %Plug.Conn{method: "POST", request_path: "/rpc/" <> _rest}
      }) do
    JError.to_response(size_error(), nil)
  end

  def render("503.json", %{reason: %LassoWeb.Plugs.RequestByteBudget.CapacityError{}}) do
    JError.to_response(capacity_error(), nil)
  end

  # By default, Phoenix returns the status message from
  # the template name. For example, "404.json" becomes
  # "Not Found".
  def render(template, _assigns) do
    %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
  end

  @doc false
  @spec attach_outcomes() :: :ok | {:error, :already_exists}
  def attach_outcomes do
    :telemetry.attach(
      __MODULE__,
      [:phoenix, :error_rendered],
      &__MODULE__.publish_rejection/4,
      nil
    )
  end

  @doc false
  @spec publish_rejection(term(), map(), map(), term()) :: :ok
  def publish_rejection(
        _event,
        _measurements,
        %{
          conn: %Plug.Conn{method: "POST", request_path: "/rpc/" <> _} = conn,
          reason: reason,
          status: status
        },
        _config
      ) do
    case rejection_error(reason) do
      nil ->
        :ok

      error ->
        id =
          List.first(Plug.Conn.get_resp_header(conn, "x-request-id")) ||
            Logger.metadata()[:request_id]

        Lasso.RPC.RequestOutcome.publish(Lasso.RPC.RequestOutcome.rejection(id, status, error))
    end
  end

  def publish_rejection(_event, _measurements, _metadata, _config), do: :ok

  defp rejection_error(%Plug.Parsers.RequestTooLargeError{}), do: size_error()
  defp rejection_error(%Plug.Parsers.ParseError{}), do: parse_error()
  defp rejection_error(%LassoWeb.Plugs.RequestByteBudget.HeaderError{}), do: parse_error()
  defp rejection_error(%LassoWeb.Plugs.RequestByteBudget.CapacityError{}), do: capacity_error()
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
