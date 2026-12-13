# core-config-4

- `core-config-4` A host fleet source can preflight documents and attach a projection to each prepared generation. Preflight returns per-document results keyed by profile ID while whole-fleet checks still reject duplicate IDs and slug collisions. Each provider capacity acquisition carries the projection of the committed publication it captured when it ran, and a failed or rejected build leaves no projection behind.

[Area and shared preconditions](README.md).

Guard: `harness/test/fleet_projection_test.exs` uses fleet pushes, real HTTP RPC, upstream WebSocket connections and owned fixture upstreams.

## Driving it through surfaces

Configure a projection builder that tags each build and a capacity adapter that records the tag it receives and allows one protected socket.

- **core-config-4.** Hold a push in preparation after timing out its caller: the socket it adds makes no connection call until the push commits, then connects under that build's tag and is denied as the second protected socket. A socket started by a build that is abandoned before commit never connects, and a restarted socket connects under the committed tag. After a timed-out build commits, a stale revision, an invalid provider and two builder failures are rejected, and requests still carry the committed tag. Twelve pushes that fail after preparing leave only the acknowledged projection alive. A request held across two later publications fails over under the tag current at failover, and its first projection is gone once it finishes. A transaction confirmation runs under the tag current when it runs and still asks the reserved relay that holds the transaction. A subscription queued for an instance that a commit withdrew from a retained socket, for a socket a commit removed, or for a provider a commit moved while another profile keeps its old instance, subscribes on the current instance under the new tag. A transaction confirmation whose profile dropped the chain asks no upstream. A backfill moves to a same-ID replacement of a source that failed earlier, and to the replacement of a source withdrawn mid-read. A pinned request that may use HTTP answers over HTTP while its socket still connects, and a pinned WebSocket-only request and a subscription right after a commit wait for the first connect. Preflight keys a malformed document, a provider error and a scope change by profile ID, and rejects duplicate IDs and slug collisions for the whole fleet.
