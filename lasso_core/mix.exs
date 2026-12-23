Code.require_file("tools/core_purity.ex", __DIR__)

defmodule LassoCore.MixProject do
  use Mix.Project

  def project do
    [
      app: :lasso_core,
      version: "0.15.0",
      elixir: "~> 1.17",
      elixirc_options: [tracers: [LassoCore.Purity]],
      compilers: Mix.compilers() ++ [:core_purity]
    ]
  end
end
