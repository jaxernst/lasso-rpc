defmodule LassoWeb.Router do
  use LassoWeb, :router
  require Logger

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {LassoWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", LassoWeb do
    pipe_through(:browser)

    get("/", PageController, :redirect_to_dashboard)
    live("/dashboard", Dashboard, :index)
    live("/dashboard/:profile", Dashboard, :show)
  end

  scope "/", LassoWeb do
    get("/metrics", PrometheusController, :index)
  end

  scope "/api", LassoWeb do
    pipe_through(:api)

    # Health and status endpoints
    get("/health", HealthController, :health)
    get("/ready", ReadyController, :ready)
    get("/metrics/:chain", MetricsController, :metrics)

    # Chain endpoints
    get("/chains", ChainController, :index)
  end

  require LassoWeb.RPCIngress
  LassoWeb.RPCIngress.http_routes()
end
