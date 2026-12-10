defmodule DownstreamHost.Router do
  use Phoenix.Router

  import Phoenix.Controller, only: [accepts: 2]
  require LassoWeb.RPCIngress

  LassoWeb.RPCIngress.http_routes()
end
