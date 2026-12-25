# core-head-policy-1

- `core-head-policy-1` Local protected head choices preserve the height floor until it expires while accepting an equal-height revision only from the establishing upstream against the exact captured floor revision.

[Area and shared preconditions](README.md).

Guard: `harness/test/local_head_reorg_test.exs` uses real HTTP RPC and owned fixture upstreams. Provider order and explicit overrides make selection deterministic. `harness/test/head_policy_floor_cap_test.exs` observes head reports and protected JSON-RPC replies during a burst.

## Driving it through surfaces

Configure an owned file profile with `head_policy: local` and two fixture upstreams in priority order. Accept `(H, A)`, then have the preferred upstream return `(H, B)` while the fallback still returns `(H, A)`. Require B and a successful `eth_call` pinned to its hash with `requireCanonical: true`. A conflicting fallback cannot restore A during failover; once it agrees with B it may serve it. Both providers below H must fail.

Repeat with every upstream already at B, and reject an alternate upstream's conflicting B before the establishing source reports it. Hold an A response across acceptance of B and require that old response to fail. Finally, let an alternate upstream advance to H+1: it becomes the source allowed to revise that height, while a different upstream cannot do so.

The oracle is the returned block, canonical state response, and attributed RPC failure. This establishes provider continuity and height ordering, not independent proof of chain canonicality or atomicity between separate requests.

During a block burst, pin a protected read to one upstream before an independent report supports the new height. Require a refusal, then wait for that report and require a pinned read to a second upstream at the same height to succeed. A third upstream far ahead of both is refused even after its own report arrives.

With a slow configured block time, a syncing upstream's cadence window alone cannot widen the response band. After three independent upstreams report agreeing fast windows, a local answer inside the wider band is served. The catch-up journey uses `harness/test/head_band_catchup_test.exs`.

The expiry journey in `harness/test/head_policy_expiry_test.exs` holds a protected reply across reference expiry, holds another across corroborator expiry while the reference stays fresh, and starts a request after reference expiry. The JSON-RPC result, refusal reason and provider send distinguish policy decisions from timeouts.

The floor lifetime journey in `harness/test/head_policy_floor_lifetime_test.exs` uses protected
HTTP reads on both 200 ms and 12 s chains. Reads below a live floor retry, and reads below an
expired floor retry if the lower head is stale and its timestamp has not advanced. Rollbacks
and corrections can recover after the lifetime when the lower head is fresh or its timestamp
has advanced. A future-dated floor ages from installation and requires a strictly newer timestamp to reseat.
On chain 42161 with `block_time_ms` unset, and again with it set to 250, an agreed rollback heals
once the 2.25 s lifetime from the shipped 250 ms block time ends.
