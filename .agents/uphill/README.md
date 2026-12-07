# Uphill metrics

Proxy efficiency records reductions and allocated heap words across HTTP reads, a single
failover, batches of ten, and WebSocket reads. The count gate uses the median of fifteen
windows per request shape and measures owned request work, including spawned request
owners, transport tasks and caller watchers. Shared pools and upstream fixtures stay
outside the per-request counts. Run `scripts/request-cost --check` to see baseline deltas
and the tolerance for each request shape.
Counts depend on the runtime, so the baseline records the OS, OTP and Elixir versions
that CI pins. On any other runtime the check prints its deltas as advisory and passes. A
change to the CI runtime re-records the baseline in the same change.

Simplicity scores source lines, locked dependencies and xref cycles. The script
also prints request shell recompile time in its log. Routing quality arrives in W1-B and portability arrives in Wave 3B.

Run `npx --yes uphill@0.0.13` for the current metrics. Comparisons need tooling in
both revisions. Uphill creates a separate checkout with its own dependencies and build
artifacts. Use the manual **CI** workflow for CPU certification against a baseline commit
that uses the same test configuration and dependencies.
