defmodule LassoShared.MixProject do
  use Mix.Project

  def project do
    [
      app: :lasso_shared,
      version: "0.16.2",
      elixir: "~> 1.17",
      # Read only when this project compiles on its own; a dependency uses its parent's.
      build_path: "../_build/lasso_shared",
      deps_path: "../deps",
      lockfile: "../mix.lock",
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  # No path dependency: a sparse Git checkout of this folder holds nothing beside it.
  defp deps do
    [
      {:jason, "~> 1.4.5"},
      {:libcluster, "~> 3.3"},
      {:phoenix_pubsub, "~> 2.1"},
      {:telemetry, "~> 1.0"}
    ]
  end
end
