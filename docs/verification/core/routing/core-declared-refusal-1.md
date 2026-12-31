# core-declared-refusal-1

- `core-declared-refusal-1` When declarations rule out every candidate, Lasso answers locally, with zero upstream attempts and no `request_budget` token spent. An excessive `eth_getLogs` range returns `-32005`, `data.reason: log_range_too_large`, and the largest declared range in `data.max_block_range`. A read known to predate every method-capable candidate’s declared `history_from` returns `-32000` and `data.reason: archive_required`. A method every provider declares unsupported, or leaves out of its `supported_methods`, returns `-32601`, for each batch entry on its own. A declared refusal still applies with open circuits. A compatible but temporarily unavailable provider keeps the refusal from answering. Strict pins use the pinned provider’s declarations. Pins with failover can use peers. Probe observations keep a route available as a last resort.

[Area and shared preconditions](README.md).

Guard: `harness/test/declared_refusal_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with fixture upstreams in priority order. Every case reads the fixture ledgers to see which upstreams a request reached.

- **core-declared-refusal-1.**
  - With `node` declaring `max_block_range: 1000` and `indexer` declaring `max_block_range: 10000` and a one-token `request_budget`, three 50,000-block `eth_getLogs` reads must each return `-32005` with `data.max_block_range: 10000` and reach no upstream. A 5,000-block read must then be served by `indexer`, whose token is still unspent.
  - Declare `capabilities.limits.history_from: {state: {age: 128}}` on the primary, with an undeclared peer, and corroborate head 1,000. A balance read at block 0 reaches only the peer, while `latest` reaches the primary. Pinning the block 0 read to the primary returns `-32000` with `data.reason: archive_required` and `data.upstream_attempts: 0`. Both bare and object-form block hashes reach the undeclared peer first.
  - With a single uncorroborated head at 1,000 and `history_from: {state: {age: 64}}`, both ordinary and strictly pinned balance reads at block 1 reach the provider.
  - With `history_from: {state: {block: 128}}` on the primary and `eth_getBalance` declared unsupported by its peer, both ordinary and strictly pinned balance reads at block 1 return `-32000`, `data.reason: archive_required`, and `data.upstream_attempts: 0`, even without a head reference.
  - With three upstreams declaring `unsupported_categories: [trace, debug]`, a `trace_filter` through each of the `priority`, `load-balanced`, `fastest` and `balanced-fast` URLs must return `-32601` and reach no upstream.
  - With `listed` declaring `supported_methods: [eth_getLogs, eth_getBlock*]` beside an undeclared `rest`, `eth_getLogs` and `eth_getBlockByNumber` must reach only `listed`, and `eth_getBalance` only `rest`.
  - With both upstreams declaring `supported_methods: [eth_get*]` and `unsupported_methods: [eth_getProof*]`, `eth_gasPrice`, `eth_getProof` and `foo_bar` must return `-32601` and reach no upstream. An HTTP batch and a WebSocket batch of `eth_getBalance`, `eth_gasPrice` and `eth_chainId` must return a result, `-32601` and the chain ID in that order, and `eth_gasPrice` must reach no upstream. With `listed` allowing only `eth_gasPrice` beside an undeclared `rest`, both with live WebSockets, a client `eth_subscribe` must reach only `rest`.
  - With background observations on, a provider allowing only `eth_gasPrice` and `eth_blockNumber` must get no `eth_subscribe`, at start or after its WebSocket reconnects, while its head polls and chain identity probes continue. An undeclared peer must get one each time. When two profiles share an upstream and one leaves out `eth_subscribe`, the other's subscription must continue; once both leave it out, it must end and head polls return to their normal interval, until a reload allows it again.
  - With `listed` allowing only `eth_gasPrice`, `eth_chainId` pinned to it must return `-32601` over HTTP, alone and in a batch, and the configured chain ID over WebSocket, alone and in a batch, with no send.
  - With `capped` declaring `max_block_range: 10` and `open` declaring nothing behind an open HTTP circuit breaker, a 100-block `eth_getLogs` must reach no upstream and must not return `reason: log_range_too_large`.
  - With `capped-a` and `capped-b` both declaring `max_block_range: 10` and both HTTP circuit breakers open, a 100-block `eth_getLogs` must return `-32005` with `reason: log_range_too_large` and `max_block_range: 10`, and reach no upstream.
  - With `capped` declaring `max_block_range: 10` and `trace` unsupported beside an undeclared `open`, `?provider=capped` must answer a 100-block `eth_getLogs` with `reason: log_range_too_large` and a `trace_filter` with `-32601`, both without a send, while a 5-block read reaches `capped`.
  - With `pin` declaring `unsupported_methods: [eth_getCode]` beside an undeclared `peer`, an internal `eth_getCode` pinned to `pin` with `failover_on_override: true` must be served by `peer` alone.
  - With one upstream whose only capability facts are a probe observation, `unsupported_methods: [eth_getCode]` or `max_block_range: 10`, an `eth_getCode` read or a 100-block `eth_getLogs` read must be sent to it and return its answer.
  - `harness/test/request_sampling_test.exs` drives the mixed case: two upstreams whose declared cap refuses the range around one whose budget is empty must return the budget error, with no send.

Before this behaviour Lasso sent such a request to the refusing upstreams anyway: a range read spent a budget token and failed upstream, and an unsupported method reached every provider before returning `-32601`.
