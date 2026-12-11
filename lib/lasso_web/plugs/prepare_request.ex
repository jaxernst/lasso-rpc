defmodule LassoWeb.Plugs.PrepareRequest do
  @moduledoc """
  Records request timing and parses HTTP requests within Lasso's byte budget.

  Pass parser options such as `:parsers` and `:pass`. JSON uses Lasso's decoder.
  """

  @behaviour Plug

  alias LassoWeb.Plugs.{RequestByteBudget, RequestTimingPlug}
  alias LassoWeb.RPC.Helpers
  alias Plug.Parsers.{BadEncodingError, ParseError, RequestTooLargeError}

  @impl Plug
  def init(opts), do: RequestByteBudget.init(Keyword.put(opts, :json_decoder, Lasso.JSON.Decoder))

  @impl Plug
  def call(conn, opts) do
    conn
    |> RequestTimingPlug.call([])
    |> RequestByteBudget.call(opts)
  rescue
    error in RequestTooLargeError ->
      Helpers.reject_http_envelope(conn, 413, -32_600, :invalid_request)
      reraise error, __STACKTRACE__

    error in RequestByteBudget.CapacityError ->
      Helpers.reject_http_envelope(conn, 503, -32_008, :local_capacity_rejection)
      reraise error, __STACKTRACE__

    error in [
      BadEncodingError,
      ParseError,
      Plug.Conn.InvalidQueryError,
      RequestByteBudget.HeaderError
    ] ->
      Helpers.reject_http_envelope(conn, 400, -32_700, :parse_error)
      reraise error, __STACKTRACE__
  end
end
