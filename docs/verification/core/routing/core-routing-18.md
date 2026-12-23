# core-routing-18

- `core-routing-18` A head more than an hour of blocks above every other upstream's fresh head, or above the upstream's own last head credited with the blocks made since when no other head is fresh, asks for one chain identity probe while it counts as usual. A probe naming another chain rejects the upstream within seconds of the switch; one naming the configured chain is not asked again while the head stays ahead; one without a verdict is asked again at a later head. An upstream back from an outage, a halt, a shared network loss or under a profile block time ten times too slow asks for nothing and loses no reads.

[Area and shared preconditions](README.md).

Guard: `harness/test/far_ahead_head_test.exs` uses real HTTP and WebSocket RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with one or two fixture upstreams under `priority`, background observations on, `block_time_ms: 2000` and `monitoring.http_heads_interval_ms: 1000`, each answering `eth_blockNumber` with 1,000. On a 2 s chain an hour is 1,800 blocks. The first upstream, the switcher, serves `latest` reads first by priority.

- Switch the switcher to chain 137 with a head of 60,000,000, from `eth_blockNumber` and `eth_getBlockByNumber`, and a distinct balance. Read the balance every 100 ms for 12 s: the last read that returns the switcher's balance lands under 10 s after the switch, and afterwards reads return the other upstream's balance, or an error with no other upstream.
- With `head_policy: local` and the same switch, `eth_blockNumber` reads return the other upstream's 1,000 within 10 s.
- With the switcher subscribed to `newHeads`, a notified head of 60,000,000 after switching its chain sends an `eth_chainId` to it, and reads that ask for HTTP return the other upstream's balance within 10 s. The switcher's WebSocket route keeps serving, since an identity rejection stops only the HTTP route.
- With the head of 60,000,000 on the configured chain, one `eth_chainId` reaches the switcher, and 66 s of head polls later none has followed.
- With the head of 60,000,000 and `eth_chainId` answered with `null`, a second `eth_chainId` reaches the switcher within 12 s, with one upstream and with two.
- On a fixture chain that makes a block every 200 ms with `monitoring.evidence_freshness_ms: 1000`: drop every connection to both upstreams for 4 s and bring back one or both; halt the switcher's head for 6 s while its peer climbs; or set `block_time_ms: 2000`. Reads succeed once the upstreams are back, and at most two `eth_chainId` follow a return, none a halt or the slow block time.

The oracle is which fixture receives each request and each read's answer.
