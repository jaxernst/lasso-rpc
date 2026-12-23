# core-failover-13

- `core-failover-13` An upstream whose HTTP identity probe names another chain is refused on its WebSocket route as well as its HTTP route, even when its WebSocket address serves the right chain, and its `newHeads` head stops answering head rounds. A later matching probe restores both without a restart.

[Area and shared preconditions](README.md).

Guard: `harness/test/identity_rejection_test.exs` uses real HTTP RPC and owned fixture upstreams with WebSocket routes and a `newHeads` feed.

## Driving it through surfaces

Configure an owned file profile with three fixture upstreams under `priority`. The chain's `monitoring` sets `chain_identity_interval_ms` and `http_heads_interval_ms` to 1000. The first two have WebSocket routes and background observations on, and the first subscribes to `newHeads`. The third has background observations off, so it takes no part in head rounds. Every upstream's polls report block 10,000. The first answers HTTP `eth_chainId` with `0x1` and WebSocket `eth_chainId` with the configured chain.

- Once a probe has rejected the first upstream, a read pinned to its WebSocket route is refused with no send, and an unpinned WebSocket read is served by the second upstream's WebSocket route.
- Its `newHeads` feed then reports block 11,000. For 3 s every `latest` read is served by the second upstream, never the third, so no round measured the second against that head.
- When the first upstream answers `eth_chainId` with the configured chain again, the next probe restores it: a read pinned to its WebSocket route is served there. Its feed then reports block 9,950, and a round defers it, so `latest` reads go to the second upstream.

The oracle is which fixture received each read and over which transport.
