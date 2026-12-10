defmodule DownstreamHost.Application do
  use Application

  @impl true
  def start(_type, _args) do
    {:ok, _} = Application.ensure_all_started(Application.spec(:lasso, :applications))

    port = String.to_integer(System.get_env("PORT_BASE", "38200"))
    System.put_env("DOWNSTREAM_UPSTREAM_URL", "http://127.0.0.1:#{port}")

    children = [
      {Plug.Cowboy, scheme: :http, plug: DownstreamHost.Upstream, ip: {127, 0, 0, 1}, port: port},
      Lasso.Supervisor,
      DownstreamHost.Endpoint
    ]

    Supervisor.start_link(children, strategy: :rest_for_one)
  end
end
