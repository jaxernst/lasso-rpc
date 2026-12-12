# core-routing-16

- `core-routing-16` A request's `exclude_providers` keeps those providers out of its selection, failover and declared-refusal evaluation without widening its route. A pin with failover to an excluded provider is served by its peers. A strict pin to an excluded provider is refused with `-32602` and `reason: provider_excluded`, and excluding every provider returns the non-retriable `providers_excluded` error; neither sends upstream. An empty list routes as before.

[Area and shared preconditions](README.md).

Guard: `harness/test/excluded_providers_test.exs` uses owned fixture upstreams and calls `RequestPipeline.execute_via_channels/4` with `RequestOptions`, the surface a host application uses.

## Driving it through surfaces

Configure an owned file profile with fixture upstreams in priority order. Every case reads the fixture ledgers to see which upstreams a request reached.

- **core-routing-16.**
  - With `first`, `second` and `third`, and `second` answering `eth_getBalance` with HTTP 503, a read excluding `first` must never reach `first` under `priority`, `load_balanced`, `fastest` or `balanced_fast`, and must be answered by `third`. Under `priority` it reaches `second` and then `third`. A read pinned to `first` with `failover_on_override: true` and `first` excluded reaches `second` and then `third`.
  - Excluding both upstreams must return an error with `reason: providers_excluded` that is not retriable, with no send.
  - A strict pin to `first` with `first` excluded must return `-32602` with `reason: provider_excluded`, with no send.
  - An empty list, and the default, must send the read to `first` alone.
  - With `wide` declaring `max_block_range: 10000` and `narrow` declaring `1000`, a 5,000-block `eth_getLogs` must reach `wide`. Excluding `wide`, the same read must return `-32005` with `max_block_range: 1000` and no send.
