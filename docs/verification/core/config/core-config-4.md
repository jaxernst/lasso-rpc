# core-config-4

- `core-config-4` A host fleet source can preflight documents and attach a projection to each prepared generation. Preflight returns per-document results keyed by profile ID while whole-fleet checks still reject duplicate IDs and slug collisions. Each provider capacity call carries the projection of the caller's generation, and a failed or rejected build leaves no projection behind.

[Area and shared preconditions](README.md).

Guard: `harness/test/fleet_projection_test.exs` uses fleet pushes, real HTTP RPC, upstream WebSocket connections and owned fixture upstreams.

## Driving it through surfaces

Configure a projection builder that tags each build and a capacity adapter that records the tag it receives and allows one protected socket.

- **core-config-4.** Hold one push in preparation and time out its caller and a second caller, then stage a third push: each new socket's connection call carries the tag of the build that started it, and the second protected socket is denied. After a timed-out build commits, a stale revision, an invalid provider and two builder failures are rejected, and requests still carry the committed tag. Twelve pushes that fail after preparing leave only the acknowledged projection alive. A request held on the preceding generation keeps its tag through failover while the next build is acknowledged and another prepares, and its projection is gone once it finishes. Preflight keys a malformed document, a provider error and a scope change by profile ID, and rejects duplicate IDs and slug collisions for the whole fleet.
