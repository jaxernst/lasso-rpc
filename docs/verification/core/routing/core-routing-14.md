# core-routing-14

- `core-routing-14` A provider entry whose `request_budget` is below one request per second sends no periodic head polls, chain-identity probes or `newHeads` observation unless that entry asks, so its tokens serve client requests. A head interval written on the entry brings head polls back without identity probes; `background_observations: true` on the entry, or a budget of 1 or more, keeps both. A reference to the same upstream that declares no budget keeps observing. Such a provider's `[]` to an `eth_getLogs` range ending within the agreement band of a current peer's head gets one extra send to that peer; an empty answer for an older range costs nothing more.

[Area and shared preconditions](README.md).

Guard: `harness/test/small_budget_idle_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

For the idle cases, configure an owned file profile with one fixture upstream and no peer. The chain's `monitoring` sets `http_heads_interval_ms` and `chain_identity_interval_ms` to 1000, and the provider entry leaves `background_observations` unwritten.

- **core-routing-14.** With `request_budget: {requests_per_second: 0.0833, burst: 1}`, reads every 4.5 s for 18 s must be served at 0 s and 13.5 s and refused otherwise, and the upstream must see no `eth_blockNumber`, `eth_chainId` or `eth_subscribe`. With `{requests_per_second: 0.5, burst: 5}` and `observation_overrides.http_heads_interval_ms: 1000`, the upstream must see `eth_blockNumber` but no `eth_chainId` over 5 s. With `{requests_per_second: 1, burst: 10}`, or `{0.5, 5}` plus `background_observations: true`, it must see both. With `{0.5, 5}` it must see neither, until a second profile adds an unbudgeted reference to the same upstream, after which it sees both.

For the log case, put a primary with `request_budget: {requests_per_second: 0.0833, burst: 2100}` and `background_observations` unwritten first under `priority`, ahead of a peer with `background_observations: true`, on a chain with `block_time_ms: 12000` (an agreement band of one block) and 1000 ms head polls. The primary's `eth_blockNumber` would say 9,950, but it is never polled, and it answers every `eth_getLogs` with `[]`. The peer reports 10,000, serves logs for its last 128 blocks and answers older ranges with error `4444` `pruned history unavailable`.

- A read of `[10000, 10000]` must return the peer's log after one send to each.
- A read of `[1000, 1999]` must return `[]` after one send to the primary only.
- With eight further peers ahead of that one at 10,130, which no longer keep block 10,000, a read of `[10000, 10000]` must return the log from the peer at 10,000, the tenth candidate, after one send to the primary and one to that peer, and none to the peers at 10,130.
- Over 1,000 reads with 900 ranges ending at block 10,000 or 9,999 and 100 ranges of old history, the peer must receive 900 log requests; over 1,000 reads of old history it must receive none. The primary receives every read.
