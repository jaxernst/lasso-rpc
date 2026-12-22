# core-failover-12

- `core-failover-12` A non-routing child (cluster, telemetry, metrics export, error-classification store, credential health, benchmark persistence, process registry) that crashes repeatedly or cannot start again never restarts the routing engine or the HTTP endpoint; it backs off on its own and RPC keeps serving throughout. A routing child that crashes still restarts under the engine supervisor.

[Area and shared preconditions](README.md).

Guard: `harness/test/non_routing_restart_test.exs` uses real HTTP RPC and an owned fixture upstream while killing supervised processes.

## Driving it through surfaces

Configure an owned file profile with one fixture upstream and keep a client reading `eth_gasPrice` over HTTP.

- Kill the Prometheus exporter four times within 5 s. Every read is served, `Lasso.Supervisor` and `LassoWeb.Endpoint` keep their pids, other observers keep theirs, and an `[:lasso, :observability, :observer_unavailable]` event reports the backoff. The exporter is running again afterwards.
- Make an observer's restart fail, then let it succeed. It backs off alone, other observers keep their pids, and it recovers without a fleet configuration event.
- Kill the fleet table serializer. It restarts under the engine supervisor and reads keep being served.

The oracle is the served responses, the supervisor and endpoint pids, and the observer-unavailable telemetry.
