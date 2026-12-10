defmodule DownstreamHost.Upstream do
  use Plug.Builder

  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason)
  plug(:respond)

  defp respond(%{body_params: %{"id" => id, "method" => method}} = conn, _opts) do
    result =
      case method do
        "eth_blockNumber" ->
          "0x2a"

        "eth_chainId" ->
          "0x3039"

        "eth_getBlockByNumber" ->
          %{"number" => "0x2a", "hash" => "0x" <> String.duplicate("a", 64)}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{jsonrpc: "2.0", id: id, result: result}))
  end
end
