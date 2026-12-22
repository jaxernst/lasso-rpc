# Block regression protection

Set `head_policy: local` in an existing chain's file-profile configuration.
Lasso protects successive latest-block responses and shares progress across
connected instances. `off` is the default; Local needs no publication database.

Applies to:

- `eth_blockNumber` with `[]`.
- `eth_getBlockByNumber` with `["latest", false]` or `["latest", true]`.

## What to expect

Protected responses on the same server stay at or above the live floor, even
when the upstream changes. The floor expires when its block age exceeds the
agreement window plus one block time: the chain's `block_time_ms`, else the
value Lasso ships for the chain, else 12 s. After expiry, a lower head can be served
if it is younger than that window or its timestamp is strictly newer than
the floor's. A floor with a missing timestamp or a timestamp that was in the
future at installation ages from installation. A future-dated floor requires
a strictly newer timestamp before it can accept a lower head. Overlapping
requests can finish out of order.

All callers using the same profile and chain share this protection. After a
server switch or restart, recovery is **best effort**: a lower height remains
possible.

Provider lag, stale blocks or reorganizations can cause retries or errors.
Retries and connection setup can add latency. Protected blocks must be within
**60 seconds or four configured block intervals**, whichever is greater;
protection does not promise the newest block or finality.

A fresh qualified reference limits how far a local answer can advance. The
reference must still be fresh when the answer arrives. The limit includes
the agreement band and elapsed-block credit based on the configured cadence.
Three independent upstreams with recent, agreeing measured cadence windows
can widen the response band on a fast chain. Lasso counts windows as agreeing
when the slowest block time is at most twice the fastest. It uses the slowest
of those windows and caps the band at 20 blocks.

A block burst can push a valid answer above the response limit. Lasso refuses
that answer with `head_above_reference` until a fresh report from an independent
upstream supports it within the same band and elapsed-block allowance. The
report must exist by the time the answer arrives. HTTP
and WebSocket reports can both corroborate an answer. An upstream cannot
corroborate itself. Two different endpoint URLs on the same vendor cluster
can still corroborate each other. The refusal's JSON-RPC error data includes
the answered height, reference height, band, and `reference_credit`, the
number of elapsed blocks allowed by that decision.

## Reading state

Ordinary `latest` balance and contract calls remain unpinned. Explicit block
targets stay unchanged through retries, including older blocks. To read several
values at one block, follow [Read at one block](READ_AT_ONE_BLOCK.md); that works
with protection Off too.

[Routing metadata](OBSERVABILITY.md#block-protection-metadata) is optional.
For the separate durable `global` contract, see [fleet operations](BLOCK_CONTINUITY_OPERATIONS.md).
Enrolled Global scopes require coordinated disablement before changing modes.
