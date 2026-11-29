# core-routing-14

- `core-routing-14` A provider entry whose `request_budget` is below one request per second sends no periodic head polls, chain-identity probes or `newHeads` observation unless that entry asks, so its tokens serve client requests. A head interval written on the entry brings head polls back without identity probes; `background_observations: true` on the entry, or a budget of 1 or more, keeps both. A reference to the same upstream that declares no budget keeps observing.

[Area and shared preconditions](README.md).

Guard: `harness/test/small_budget_idle_test.exs` uses real HTTP RPC and an owned fixture upstream.

## Driving it through surfaces

Configure an owned file profile with one fixture upstream and no peer. The chain's `monitoring` sets `http_heads_interval_ms` and `chain_identity_interval_ms` to 1000, and the provider entry leaves `background_observations` unwritten.

- **core-routing-14.** With `request_budget: {requests_per_second: 0.0833, burst: 1}`, reads every 4.5 s for 18 s must be served at 0 s and 13.5 s and refused otherwise, and the upstream must see no `eth_blockNumber`, `eth_chainId` or `eth_subscribe`. With `{requests_per_second: 0.5, burst: 5}` and `observation_overrides.http_heads_interval_ms: 1000`, the upstream must see `eth_blockNumber` but no `eth_chainId` over 5 s. With `{requests_per_second: 1, burst: 10}`, or `{0.5, 5}` plus `background_observations: true`, it must see both. With `{0.5, 5}` it must see neither, until a second profile adds an unbudgeted reference to the same upstream, after which it sees both.
