defmodule DownstreamHost.Endpoint do
  use Phoenix.Endpoint, otp_app: :downstream_host

  require LassoWeb.RPCIngress
  LassoWeb.RPCIngress.websocket_routes()

  plug(Plug.RequestId)
  plug(LassoWeb.Plugs.PrepareRequest, parsers: [:json], pass: ["*/*"])

  plug(DownstreamHost.Router)
end
