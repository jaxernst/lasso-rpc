defmodule DownstreamHost.Endpoint do
  use Phoenix.Endpoint, otp_app: :downstream_host

  require LassoWeb.RPCIngress
  LassoWeb.RPCIngress.websocket_routes()

  plug(Plug.RequestId)
  plug(LassoWeb.Plugs.RequestTimingPlug)

  plug(LassoWeb.Plugs.RequestByteBudget,
    parsers: [:json],
    pass: ["*/*"],
    json_decoder: Lasso.JSON.Decoder
  )

  plug(DownstreamHost.Router)
end
