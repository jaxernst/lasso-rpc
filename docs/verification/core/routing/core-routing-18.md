# core-routing-18

- `core-routing-18` A head, polled or from `newHeads`, more than an hour of blocks above the last head the upstream fed, credited with the blocks made since, or above every other upstream's fresh head, asks for a chain identity probe while it counts as usual. A probe naming another chain stops the upstream within one head poll plus the check, also when client `eth_blockNumber` reads report the tall head and when two upstreams switch together; one naming the configured chain is not asked again while the head stays ahead, though a later jump is; one without a verdict is asked again at a later head. An upstream back from an outage or a shared network loss asks for nothing and is served again.

[Area and shared preconditions](README.md).

Guard: `harness/test/far_ahead_head_test.exs` uses real HTTP and WebSocket RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with one or two fixture upstreams under `priority`, background observations on, `block_time_ms: 2000` and `monitoring.http_heads_interval_ms: 1000`, each answering `eth_blockNumber` with 1,000. On a 2 s chain an hour is 1,800 blocks. The first upstream, the switcher, serves `latest` reads first by priority. One head poll plus the check is 1 s plus the 5 s probe timeout.

- Switch the switcher to chain 137 with a head of 60,000,000, from `eth_blockNumber` and `eth_getBlockByNumber`, and a distinct balance. Read the balance every 100 ms for 12 s: the last read that returns the switcher's balance lands within one poll plus the check, every read after it returns the other upstream's balance, and with no other upstream no read after the window returns the switcher's.
- With one upstream and client `eth_blockNumber` reads between the balance reads, and with both upstreams switching together, the same holds.
- With the default head poll interval, 5 s on this chain, the last switcher balance lands within 5 s plus the probe timeout.
- With `head_policy: local` and the same switch, `eth_blockNumber` reads return the other upstream's 1,000 within one poll plus the check plus the floor lifetime, 2 s plus one block time.
- With the switcher subscribed to `newHeads`, a notified head of 60,000,000 after switching its chain sends an `eth_chainId` to it, and reads that ask for HTTP return the other upstream's balance within the probe timeout. Its WebSocket route keeps serving, since an identity rejection stops only the HTTP route.
- With the head of 60,000,000 on the configured chain, one `eth_chainId` reaches the switcher, and 10 s of head polls later none has followed. Switching it then to chain 137 with a head of 120,000,000 stops its balances within one poll plus the check.
- With the head of 60,000,000 and `eth_chainId` answered with `null`, a second `eth_chainId` reaches the switcher within twice one poll plus the check, with one upstream and with two.
- On a fixture chain that makes a block every 200 ms with `block_time_ms: 200` and `monitoring.evidence_freshness_ms: 1000`: drop every connection to both upstreams for 4 s and bring back one or both; halt the switcher's head for 6 s while its peer climbs; or set `block_time_ms: 2000`. Reads succeed once the upstreams are back, and no `eth_chainId` follows. The vectors in `test/lasso_core/vectors/identity_check.vectors` pin the credit for longer gaps.

The oracle is which fixture receives each request and each read's answer.
