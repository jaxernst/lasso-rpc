# core-routing-18

- `core-routing-18` A polled head more than an hour of blocks above the upstream's own last polled head, credited with the blocks made since, while above every other upstream's fresh head, or more than an hour above all of those heads, asks for a chain identity probe while it counts as usual. A probe naming another chain stops the upstream within one HTTP head poll plus the check, also when client `eth_blockNumber` reads report the tall head and when two of three upstreams switch together; one naming the configured chain is not asked again while the head stays ahead, though a later jump is; one without a verdict is asked again at a later head, at the probe backoff's pace.

[Area and shared preconditions](README.md).

Guard: `harness/test/far_ahead_head_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with one, two or three fixture upstreams under `priority`, background observations on, `block_time_ms: 2000` and `monitoring.http_heads_interval_ms: 1000`, each answering `eth_blockNumber` with 1,000. On a 2 s chain an hour is 1,800 blocks. The first upstream, the switcher, serves `latest` reads first by priority. One head poll plus the check is 1 s plus the 5 s probe timeout.

- Switch the switcher to chain 137 with a head of 60,000,000, from `eth_blockNumber` and `eth_getBlockByNumber`, and a distinct balance. Read the balance every 100 ms for 12 s: the last read that returns the switcher's balance lands within one poll plus the check, every read after it returns the other upstream's balance, and with no other upstream no read after the window returns the switcher's.
- With one upstream and client `eth_blockNumber` reads between the balance reads, the same holds. With three upstreams and the first two switching together, the last wrong balance lands within one poll plus the check.
- With the default head poll interval, 5 s on this chain, the last switcher balance lands within 5 s plus the probe timeout.
- With `head_policy: local` and the same switch, `eth_blockNumber` reads return the other upstream's 1,000 within one poll plus the check plus the floor lifetime, 2 s plus one block time.
- With the head of 60,000,000 on the configured chain, one `eth_chainId` reaches the switcher, and 10 s of head polls later none has followed. Switching it then to chain 137 with a head of 120,000,000 stops its balances within one poll plus the check.
- With the head of 60,000,000 and `eth_chainId` answered with `null`, a second `eth_chainId` reaches the switcher within twice one poll plus the check, with one upstream and with two, and at most two more follow in the next 4 s.

The vectors in `test/lasso_core/vectors/identity_check.vectors` pin the credit for gaps, outages and halts, and the comparison skipped at or below a fresh peer.

The oracle is which fixture receives each request and each read's answer.
