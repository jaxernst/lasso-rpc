# Uphill metrics

Proxy efficiency records reductions and allocated heap words across HTTP reads, a single
failover, batches of ten, and WebSocket reads. The count gate uses the median of seven
windows per request shape and measures owned request work, including spawned request
owners, transport tasks and caller watchers. Shared pools and upstream fixtures stay
outside the per-request counts. The baseline records exploratory measurements.
The gate requires calibration within the one-percent tolerance cap. Run `scripts/request-cost --check` to see baseline deltas.

Simplicity records source lines, locked dependencies, xref cycles and request shell
recompile time. Routing quality arrives in W1-B and portability arrives in Wave 3B.

Run `npx --yes uphill@0.0.13` for the current metrics. Comparisons need tooling in
both revisions. Uphill creates a separate checkout with its own dependencies and build
artifacts. Use the manual **CI** workflow for CPU certification against a baseline commit
that uses the same test configuration and dependencies.
