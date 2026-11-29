# core-routing-4

- `core-routing-4` Balanced-fast weights reliable providers by their mean latency, timeouts included, ranks providers without current latency evidence after them and measures one of them with a hedge once a replay-safe read has its answer, and unreliable ones last; latency-weighted is its alias.

[Area and shared preconditions](README.md).

Guard: `harness/test/fastest_unproven_share_test.exs` uses real HTTP RPC and owned fixture upstreams. Its balanced-fast cases check the hedge and the unreliable-last order, a read served at the node's last admission slot while its hedge hangs, a stale HTTP route hedged beside its upstream's measured WebSocket route, one claim per transport, and logs hedges only for block-number ranges; latency weighting among several measured upstreams stays covered by selection tests.

## Driving it with the harness

Use two healthy fixture upstreams returning distinct results, with the primary at
priority 1. `$RPC` is `$BASE/rpc/profile/$PROFILE`, `$CHAIN` is `31337`, and
`$PROVIDER` is the primary ID. Before comparing latency strategies, qualify
client evidence in the requested method family with controlled fixture rounds.
For provider exclusion, make the selected upstream unavailable and require no
send to its sibling. Distribution needs a recorded series, not one request.

- **core-routing-4.** Require the provider choice or exclusion named above, with fixture sends and response metadata recorded.

  ```bash
  curl -sS -i -H 'content-type: application/json' --data @read.json "$RPC/balanced-fast/$CHAIN"
  ```
