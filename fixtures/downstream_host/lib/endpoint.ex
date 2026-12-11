defmodule DownstreamHost.Endpoint do
  use Phoenix.Endpoint, otp_app: :downstream_host

  require LassoWeb.RPCIngress
  LassoWeb.RPCIngress.websocket_routes()

  plug(Plug.RequestId)
  plug(LassoWeb.Plugs.PrepareRequest, parsers: [:json], pass: ["*/*"])

  plug(:host_admission)
  plug(DownstreamHost.Router)

  defp host_admission(conn, _) do
    case Application.get_env(:downstream_host, :admit_http) do
      admit when is_function(admit, 1) -> admit.(conn)
      _ -> conn
    end
  end
end
