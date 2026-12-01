# core-failover-2

- `core-failover-2` Unknown methods, and unregistered methods carrying signed bytes, receive at most one upstream dispatch.

[Area and shared preconditions](README.md).

Guard: `harness/test/retry_decision_test.exs` uses real HTTP RPC and owned fixture upstreams. An unknown method answered with an internal error or a malformed reply ends `-32000 "Upstream dispatch outcome is indeterminate"`; one refused with `-32005` or `-32601` returns that refusal. An unregistered method carrying signed bytes, held by its upstream, ends indeterminate after 60% of its method deadline. Each makes one send. `harness/test/adapter_dispatch_gate_test.exs` holds the same signed request in a configured HTTP client that never reports when it writes; it still ends indeterminate after one submission. `harness/test/send_cutoff_race_test.exs` holds the same signed request, with the first upstream never answering and a working second upstream, at offsets from 20 ms before to 20 ms after its attempt cutoff, through the default HTTP client, a configured HTTP client and WebSocket. It counts arrivals at both upstreams. Every sample makes at most one send: a send that reached only the first upstream ends indeterminate, one that reached no upstream ends `-32000 "Upstream dispatch outcome is indeterminate"`, and only the default client, which marks its own send, fails over. A transport worker held before its send gate until past its cutoff fails over on all three paths, with one send to the second upstream and its answer returned.

## Driving it with the harness

Use the priority profile and two owned upstreams. For 1, queue an HTTP 503 on
the primary, then a success on the alternate. For 2, return an error after
receiving an unknown method or signed bytes and drain both fixture ledgers;
require exactly one dispatch. For 3, return `-32601` on the primary and a success
on the alternate for a replay-safe read. For 4, drive real primary failures
until the operator circuit event closes the action, then observe backup routing;
after recovery evidence, prove admission through a request. Each action has
unique params and its own acknowledged fleet cursors.

For each numbered journey, send the specific payload (`read.json`,
`unknown.json` or `signed.json`), then record the response and drained sends:

```bash
curl -sS -i -H 'content-type: application/json' --data @read.json "$RPC/priority/$CHAIN"
curl -sS -i -H 'content-type: application/json' --data @unknown.json "$RPC/priority/$CHAIN"
curl -sS -i -H 'content-type: application/json' --data @signed.json "$RPC/priority/$CHAIN"
```

The recurring shared guard for **core-routing-1** and **core-failover-1** is:

```bash
scripts/verify-harness harness/test/core_routing_test.exs
```

In the companion repository its runner is `scripts/verify test harness/test/core_routing_test.exs`.
The scenario file is byte-identical; only tenant provisioning and credentials differ.
