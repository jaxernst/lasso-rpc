# Used by "mix format"
[
  # TailwindFormatter temporarily disabled due to parsing bugs with comparison operators in HEEx
  # Re-enable periodically to sort Tailwind classes:
  plugins: [Phoenix.LiveView.HTMLFormatter],
  # plugins: [Phoenix.LiveView.HTMLFormatter, TailwindFormatter],
  inputs: [
    "*.{heex,ex,exs}",
    "priv/*/seeds.exs",
    "{config,lib,test,harness,fixtures}/**/*.{heex,ex,exs}",
    "lasso_core/mix.exs",
    "lasso_core/{lib,tools}/**/*.ex",
    "lasso_shared/mix.exs",
    "lasso_shared/lib/**/*.ex",
    "scripts/request_cost/*.exs"
  ]
]
