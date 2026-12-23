# core-failover-13

- `core-failover-13` An upstream whose HTTP identity probe names another chain is refused on its WebSocket route as well as its HTTP route, even when its WebSocket address serves the right chain. Its `newHeads` head stops answering head rounds and voting in the head snapshot, and new client subscriptions open on another upstream. While rejected it is rechecked every 5 minutes even with periodic identity probes off, and a matching probe restores it without a restart.

[Area and shared preconditions](README.md).

Guard: `harness/test/identity_rejection_test.exs` uses real HTTP and WebSocket RPC and owned fixture upstreams with WebSocket routes and a `newHeads` feed. Each refusal is matched to request terminal telemetry whose `exhaustion_cause` is `chain_identity_rejected`.

## Driving it through surfaces

**WebSocket route and head rounds.** Configure an owned file profile with three fixture upstreams under `priority`. The chain's `monitoring` sets `chain_identity_interval_ms` and `http_heads_interval_ms` to 1000. The first two have WebSocket routes and background observations on, and the first subscribes to `newHeads`. The third has background observations off, so it takes no part in head rounds. Every upstream's polls report block 10,000. The first answers HTTP `eth_chainId` with `0x1` and WebSocket `eth_chainId` with the configured chain.

- Once a probe has rejected the first upstream, a read pinned to its WebSocket route is refused with no send, and an unpinned WebSocket read is served by the second upstream's WebSocket route.
- Its `newHeads` feed then reports block 11,000. For 3 s every `latest` read is served by the second upstream, never the third, so no round measured the second against that head.
- When the first upstream answers `eth_chainId` with the configured chain again, the next probe restores it: a read pinned to its WebSocket route is served there. Its feed then reports block 9,950, and a round defers it, so `latest` reads go to the second upstream.

**Recheck and new subscriptions.** Configure two upstreams with WebSocket routes and background observations off, so neither gets periodic identity probes, and set the recheck interval to 1 s for the test. The first holds one HTTP read until it times out, which asks for its probe, and the probe gets `0x1`.

- A read pinned to the first upstream's WebSocket route is then refused, and a client `eth_subscribe` to logs opens its upstream subscription on the second.
- Once the first answers the configured chain again, reads pinned to its HTTP and WebSocket routes are served there within the recheck, and a new `eth_subscribe` opens on it.

**Head snapshot.** Configure four upstreams with background observations on, 1000 ms head polls, backup polls and identity probes, and a 12 s block time, so heads agree within one block. The first declares `history_from: {logs: {age: 128}}`. The first two report block 10,000 and the third 9,998. The fourth reports 10,000 and has a `newHeads` feed.

- A read of logs `[1000, 1999]` skips the first upstream and is served by the second.
- The fourth's feed and an HTTP poll then report block 11,000, the snapshot no longer qualifies, and the same read reaches the first upstream.
- Once a probe rejects the fourth, while its HTTP head is still fresh, the snapshot qualifies again and the read goes back to the second.

The oracle is which fixture received each read or subscription and over which transport.
