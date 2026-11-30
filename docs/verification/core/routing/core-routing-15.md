# core-routing-15

- `core-routing-15` A chain's `routes` narrow who serves a request before any strategy, retry or failover runs. A route is keyed by a JSON-RPC method name or `sends`, and a method route beats the `sends` route. `only` keeps a request on the listed providers, in written order, and `prefer` tries them first and then the general pool. A provider with `role: reserved` leaves the general pool and serves only the routes that name it; a direct pin to it for anything else is refused. Every JSON-RPC batch entry takes its own route. A provider whose declared capabilities refuse a routed method is never sent it. A learned last resort never crosses an `only` route or reaches a reserved provider. A reload that takes an active subscription's provider out of the `eth_subscribe` route stops that provider serving it: the subscription fails over inside the route, or ends when it was pinned there. A reload fails, naming the field, when `routes` is not a mapping, when a route names a provider the chain does not have or one whose declared capabilities refuse the route, when a reserved provider has no route, when a route key is unknown, and when a chain still writes `transactions`, whose error names the `routes` and `role` that replace it. The last valid configuration keeps serving.

[Area and shared preconditions](README.md).

Guard: `harness/test/routes_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with two or three fixture upstreams under `priority`, in the order named. Every case reads the fixture ledgers to see which upstreams a request reached.

- **core-routing-15.**
  - With `routes: {eth_getLogs: {only: [paid]}}` behind `own`, an `eth_getLogs` must reach `paid` alone, also when `paid` fails. An `eth_getBalance` must reach `own` alone, and `?provider=own` on `eth_getLogs` must be refused with reason `pin_outside_route`.
  - With `routes: {eth_call: {prefer: [paid]}}`, an `eth_call` must reach `paid` first and reach `own` only when `paid` fails.
  - With `indexer` reserved and `routes: {eth_getLogs: {prefer: [indexer]}}`, logs must reach `indexer` first and then `node`. An `eth_getBalance` that `node` fails must never reach `indexer`, and `?provider=indexer` on `eth_getBalance` must be refused with reason `provider_reserved`.
  - Teach Lasso that `spare` and `outside`, after `listed` in priority, refuse `eth_getCode` through four pinned refusals each, then make them answer and make `listed` fail. With no route, a read must reach `listed` and then `spare`, the first learned refuser. With `routes: {eth_getCode: {only: [listed]}, sends: {only: [spare]}}` and `spare` reserved, the read must reach `listed` alone. With only the `sends` route, it must reach `listed` and then `outside`, never `spare`.
  - A batch of an `eth_getLogs` under `{only: [paid]}` and an `eth_call` must send the first to `paid` and the second to `own`.
  - With `node` declaring `unsupported_categories: [mempool]` and `sends: {prefer: [relay]}`, an `eth_callBundle` that `relay` fails must reach `paid`, never `node`. A `sends` route naming a relay that declares only `eth_callBundle` and the `trace` category unsupported must load.
  - With WebSocket fixtures, a `newHeads` subscription pinned to `paid` must stop delivering `paid`'s heads once a reload reserves `paid` for sends. An unpinned subscription on `paid` must fail over to `own` and deliver `own`'s heads, never `paid`'s.
  - Reloads must fail, with a read still served, for `routes: false`, a reserved provider no route names, a route naming a missing provider, a route naming a provider whose `limits.methods_blocked` holds the route's method, a route naming a provider that declares `mempool` unsupported for `eth_callBundle`, a route key `reads`, a `role` other than `reserved`, and a chain `transactions` block, whose error names `routes: {sends: {only: [relay]}}` and `role: reserved`.
