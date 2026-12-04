Code.require_file("tools/core_purity.ex", __DIR__)

defmodule Lasso.MixProject do
  use Mix.Project

  def project do
    [
      app: :lasso,
      version: "0.13.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      listeners: [Phoenix.CodeReloader],
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [tracers: [LassoCore.Purity]],
      compilers: Mix.compilers() ++ [:core_purity],
      test_paths:
        if(System.get_env("LASSO_TEST_HARNESS") == "1", do: ["harness/test"], else: ["test"]),
      releases: releases(),
      aliases: aliases(),
      deps: deps(),
      dialyzer: dialyzer(),
      hex: [
        # Cowlib has no patched release for these encoder-only advisories. Lasso and its
        # Cowboy/Plug stack do not call cow_cookie:cookie/1 or Cowlib's structured-header
        # encoders.
        #
        # No Hex release fixes these two memory-exhaustion advisories. Keep a reverse proxy
        # that speaks HTTP/1.1 upstream in front of any public node, and remove both ignores
        # at the first Hex release with the fixes.
        ignore_advisories: [
          "CVE-2026-43966",
          "CVE-2026-43969",
          "CVE-2026-113431",
          "CVE-2026-115701"
        ]
      ]
    ]
  end

  defp releases do
    [
      lasso: [
        include_executables_for: [:unix],
        applications: [runtime_tools: :permanent],
        steps: [:assemble, &install_operator_commands/1, &install_profiles/1]
      ]
    ]
  end

  defp install_operator_commands(release) do
    generated = Path.join([release.path, "bin", "lasso"])
    runtime = Path.join([release.path, "bin", "lasso-runtime"])
    File.rename!(generated, runtime)
    File.cp!(Path.expand("rel/operator-lasso", __DIR__), generated)
    File.chmod!(generated, 0o755)
    release
  end

  defp install_profiles(release) do
    target = Path.join(release.path, "config/profiles")
    File.mkdir_p!(target)
    File.cp_r!(Path.expand("config/profiles", __DIR__), target)
    release
  end

  defp aliases do
    [
      "assets.setup": ["tailwind.install", "esbuild.install"],
      "assets.build": ["tailwind lasso", "esbuild lasso"],
      "assets.deploy": ["tailwind lasso --minify", "esbuild lasso --minify", "phx.digest"]
    ]
  end

  # Compile paths based on environment
  # Test support modules are only compiled in test environment
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    extra_apps =
      case Mix.env() do
        :dev -> [:logger, :runtime_tools, :wx, :observer, :tools]
        _ -> [:logger, :runtime_tools]
      end

    [
      extra_applications: extra_apps,
      mod: {Lasso.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_keccak, "~> 0.7"},
      {:rustler, "~> 0.36.2", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:dotenvy, "~> 0.8.0"},
      {:jason, "~> 1.4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.21"},
      {:mint_web_socket, "~> 1.0"},
      {:phoenix, "~> 1.8"},
      {:phoenix_pubsub, "~> 2.1"},
      {:phoenix_live_view, "~> 1.1.34"},
      {:phoenix_html, "~> 4.0"},
      {:gettext, "~> 0.20"},
      {:plug_cowboy, "~> 2.8"},
      {:decimal, "~> 3.0"},
      {:yaml_elixir, "~> 2.9"},
      {:finch, "~> 0.23.0"},
      {:phoenix_live_dashboard, "~> 0.8", only: :dev},
      {:esbuild, "~> 0.8", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.2.0", runtime: Mix.env() == :dev},
      {:tailwind_formatter, "~> 0.4.2", only: :dev},
      {:telemetry_metrics, "~> 0.6"},
      {:telemetry_poller, "~> 1.0"},
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_exporter, "~> 1.11"},
      {:mox, "~> 1.0", only: :test},
      {:meck, "~> 0.9", only: [:dev, :test]},
      {:lazy_html, "~> 0.1", only: :test},
      {:cors_plug, "~> 3.0"},
      {:libcluster, "~> 3.3"},
      {:local_cluster, "~> 2.0", only: [:test]},
      {:recon, "~> 2.5"},
      {:observer_cli, "~> 1.7"},
      {:eflambe, "~> 0.3", only: :dev}
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "priv/plts/core.plt",
      plt_local_path: "priv/plts/local.plt",
      ignore_warnings: ".dialyzer_ignore.exs",
      list_unused_filters: true
    ]
  end
end
