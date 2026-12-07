# Uphill metrics

Simplicity scores source lines, locked dependencies and xref cycles. The script
also prints request shell recompile time in its log. It fetches dependencies itself, so
it runs on a fresh clone.

Run `npx --yes uphill@0.0.13` for the current metrics. Comparisons need tooling in
both revisions. Uphill creates a separate checkout with its own dependencies and build
artifacts.

Request cost is not an Uphill metric. `scripts/request-cost --check` gates reductions
and allocated heap words per request shape with a tolerance for each, and is part of
`scripts/check`. Counts depend on the runtime, so the baseline records the OS, OTP and
Elixir versions that CI pins. On any other runtime the check prints its deltas as
advisory and passes. A change to the CI runtime re-records the baseline in the same
change. Use the manual **CI** workflow for CPU certification against a baseline commit
that uses the same test configuration and dependencies.
