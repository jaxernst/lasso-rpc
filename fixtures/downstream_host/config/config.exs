import Config

config :logger, level: :warning

config :lasso,
  standalone_web: false,
  node_id: "downstream-host",
  http_pool: [size: 256, count: 1],
  backend_config: [
    backend: Lasso.Config.Backend.File,
    config: [profiles_dir: Path.expand("profiles", __DIR__)]
  ]

config :downstream_host, DownstreamHost.Endpoint,
  adapter: Phoenix.Endpoint.Cowboy2Adapter,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT", "0"))],
  render_errors: [formats: [json: LassoWeb.ErrorJSON], layout: false],
  server: true
