defmodule LassoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :lasso

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  @session_options [
    store: :cookie,
    key: "_lasso_key",
    signing_salt: "QxjVyFyh",
    same_site: "Lax"
  ]

  # LiveView socket for real-time updates
  socket("/live", Phoenix.LiveView.Socket,
    websocket: [compress: true, connect_info: [session: @session_options]],
    longpoll: [connect_info: [session: @session_options]]
  )

  require LassoWeb.RPCIngress
  LassoWeb.RPCIngress.websocket_routes()

  # Serve at "/" the static files from "priv/static" directory.
  plug(Plug.Static,
    at: "/",
    from: :lasso,
    gzip: false,
    only: LassoWeb.static_paths()
  )

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    plug(Phoenix.CodeReloader)
  end

  if Mix.env() == :dev do
    plug(Phoenix.LiveDashboard.RequestLogger,
      param_key: "request_logger",
      cookie_key: "request_logger"
    )
  end

  plug(Plug.RequestId)

  # Capture request start time for accurate E2E latency measurement
  plug(LassoWeb.Plugs.RequestTimingPlug)

  # plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])

  plug(LassoWeb.Plugs.RequestByteBudget,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Lasso.JSON.Decoder
  )

  # JSON parse error handling is now handled by LassoWeb.ErrorJSON
  # which returns proper JSON-RPC error responses instead of HTML error pages.

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)

  plug(CORSPlug,
    origin: "*",
    max_age: 86_400,
    expose: ["x-lasso-meta", "x-lasso-profile", "x-lasso-request-id", "x-request-id"],
    methods: ["GET", "POST", "OPTIONS"],
    headers: [
      "Content-Type",
      "Authorization",
      "X-Requested-With",
      "X-Lasso-Provider",
      "X-Lasso-Transport",
      "X-Lasso-Include-Meta"
    ]
  )

  plug(LassoWeb.Plugs.TracedRouter)
end
