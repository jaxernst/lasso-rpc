defmodule DownstreamHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :downstream_host,
      version: "0.1.0",
      build_path: "../../_build/downstream_host",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      deps: [{:lasso, path: "../.."}]
    ]
  end

  def application do
    [
      mod: {DownstreamHost.Application, []},
      included_applications: [:lasso]
    ]
  end
end
