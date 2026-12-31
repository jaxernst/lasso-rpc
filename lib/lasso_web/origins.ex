defmodule LassoWeb.Origins do
  @moduledoc """
  Answers CORS for the browser sites `LASSO_CORS_ORIGINS` names. Takes `CORSPlug` options.

  Each entry is `{scheme, host, port}`. A host starting with `*.` matches any subdomain of
  the rest. Unset, any site is allowed. With a list, answers to unlisted sites vary by origin
  too, so a cache can't serve them to a listed one.
  """

  @behaviour Plug

  import Plug.Conn

  @impl Plug
  defdelegate init(opts), to: CORSPlug

  @impl Plug
  def call(conn, opts) do
    case Application.get_env(:lasso, :cors_origins) do
      nil ->
        CORSPlug.call(conn, opts)

      origins ->
        if origin = listed_origin(conn, origins),
          do: CORSPlug.call(conn, Keyword.put(opts, :origin, origin)),
          else: conn |> merge_resp_headers([{"vary", "Origin"}]) |> refuse_preflight()
    end
  end

  # CORSPlug would still send a refused preflight the allowed methods and headers.
  defp refuse_preflight(%{method: "OPTIONS"} = conn) do
    case get_req_header(conn, "access-control-request-method") do
      [] -> conn
      _ -> conn |> send_resp(204, "") |> halt()
    end
  end

  defp refuse_preflight(conn), do: conn

  defp listed_origin(conn, origins) do
    with [origin | _] <- get_req_header(conn, "origin"),
         {:ok, %URI{host: host} = uri} when is_binary(host) <- URI.new(origin),
         true <- Enum.any?(origins, &matches?(&1, uri)) do
      origin
    else
      _ -> nil
    end
  end

  defp matches?({scheme, "*." <> domain, port}, %URI{scheme: scheme, port: port, host: host}),
    do: String.ends_with?(host, "." <> domain)

  defp matches?({scheme, host, port}, uri),
    do: {scheme, host, port} == {uri.scheme, uri.host, uri.port}
end
