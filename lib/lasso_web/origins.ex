defmodule LassoWeb.Origins do
  @moduledoc """
  The browser sites allowed to read HTTP answers, from `LASSO_CORS_ORIGINS`.

  Each entry is `{scheme, host, port}`. A host starting with `*.` matches any subdomain of
  the rest. Unset, any site is allowed.
  """

  @doc "The `access-control-allow-origin` value for a request, or nil to send none."
  @spec cors(Plug.Conn.t()) :: String.t() | nil
  def cors(conn) do
    case Application.get_env(:lasso, :cors_origins) do
      nil ->
        "*"

      origins ->
        with [origin | _] <- Plug.Conn.get_req_header(conn, "origin"),
             {:ok, %URI{host: host} = uri} when is_binary(host) <- URI.new(origin),
             true <- Enum.any?(origins, &matches?(&1, uri)) do
          origin
        else
          _ -> nil
        end
    end
  end

  defp matches?({scheme, "*." <> domain, port}, %URI{scheme: scheme, port: port, host: host}),
    do: String.ends_with?(host, "." <> domain)

  defp matches?({scheme, host, port}, uri),
    do: {scheme, host, port} == {uri.scheme, uri.host, uri.port}
end
