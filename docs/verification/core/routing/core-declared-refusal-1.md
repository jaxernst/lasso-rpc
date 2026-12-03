# core-declared-refusal-1

- `core-declared-refusal-1` When operator-declared capabilities rule out every candidate, Lasso refuses the request locally: no upstream is sent it and no `request_budget` token is spent. The error carries the declared fact: a log range every `max_block_range` refuses returns `-32005` with `reason: log_range_too_large` and the largest declared cap, a block older than every `max_block_age` returns `reason: archive_required` with the largest declared age, and a method every provider declares unsupported returns `-32601`. A provider the route allows that declares nothing against the request, such as one behind an open circuit breaker or an empty budget, keeps the declared refusal from answering. The refusal is decided before selection, so it holds when every circuit is open, and a direct pin is refused the same way against its provider's declarations. A pin that allows failover goes on to its peers rather than send its provider a method that provider declares unsupported. A probe observation never refuses a request, and its method scope never widens a provider's declared limit: its provider remains a last resort.

[Area and shared preconditions](README.md).

Guard: `harness/test/declared_refusal_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with fixture upstreams in priority order. Every case reads the fixture ledgers to see which upstreams a request reached.

- **core-declared-refusal-1.**
  - With `node` declaring `max_block_range: 1000` and `indexer` declaring `max_block_range: 10000` and a one-token `request_budget`, three 50,000-block `eth_getLogs` reads must each return `-32005` with `data.max_block_range: 10000` and reach no upstream. A 5,000-block read must then be served by `indexer`, whose token is still unspent.
  - With two upstreams declaring `max_block_age: 100` for `eth_getBalance` at head 1000, a balance read at block 1 must return `data.reason: archive_required` with `data.max_block_age: 100` and reach no upstream, while a `latest` read is served.
  - With three upstreams declaring `unsupported_categories: [trace, debug]`, a `trace_filter` through each of the `priority`, `load-balanced`, `fastest` and `balanced-fast` URLs must return `-32601` and reach no upstream.
  - With `capped` declaring `max_block_range: 10` and `open` declaring nothing behind an open HTTP circuit breaker, a 100-block `eth_getLogs` must reach no upstream and must not return `reason: log_range_too_large`.
  - With `capped-a` and `capped-b` both declaring `max_block_range: 10` and both HTTP circuit breakers open, a 100-block `eth_getLogs` must return `-32005` with `reason: log_range_too_large` and `max_block_range: 10`, and reach no upstream.
  - With `capped` declaring `max_block_range: 10` and `trace` unsupported beside an undeclared `open`, `?provider=capped` must answer a 100-block `eth_getLogs` with `reason: log_range_too_large` and a `trace_filter` with `-32601`, both without a send, while a 5-block read reaches `capped`.
  - With `declared-a` and `declared-b` declaring `max_block_age: 100` for no method and a probe observation of `max_block_age: 100` for `eth_getBalance` on both, a balance read at block 1 at head 1000 must be served by one upstream.
  - With `pin` declaring `unsupported_methods: [eth_getCode]` beside an undeclared `peer`, an internal `eth_getCode` pinned to `pin` with `failover_on_override: true` must be served by `peer` alone.
  - With one upstream whose only capability facts are a probe observation, `unsupported_methods: [eth_getCode]` or `max_block_range: 10`, an `eth_getCode` read or a 100-block `eth_getLogs` read must be sent to it and return its answer.
  - `harness/test/request_sampling_test.exs` drives the mixed case: two upstreams whose declared cap refuses the range around one whose budget is empty must return the budget error, with no send.

Before this behaviour Lasso sent such a request to the refusing upstreams anyway: a range read spent a budget token and failed upstream, and an unsupported method reached every provider before returning `-32601`.
