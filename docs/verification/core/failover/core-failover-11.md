# core-failover-11

- `core-failover-11` Requests that time out on an upstream that keeps answering identity probes ask for at most one identity probe per window, where the window is the chain-identity interval, at least 2 s and at most 60 s. An upstream that hangs after a successful scheduled probe leaves the route once the probe a read timeout asks for times out too, and one that hangs after a successful timeout-triggered probe leaves it within one window plus two probe timeouts.

[Area and shared preconditions](README.md).

Guard: `harness/test/due_probe_spacing_test.exs` uses real HTTP RPC and owned fixture upstreams that hold reads, identity probes or both unanswered.

## Driving it through surfaces

Configure an owned file profile with two fixture upstreams under `priority`, with background observations on for the first and a chain-identity interval in the chain's monitoring. HTTP `eth_chainId` is answered by Lasso, so every `eth_chainId` a fixture receives is an identity probe.

- Hold every `eth_getBalance` on the first upstream and answer reads on the second. With a 5 s interval, keep two clients reading for 17 s. Any three consecutive identity probes to the first upstream span at least 5 s. Then hold its `eth_chainId` too: its HTTP circuit opens within 18 s.
- With a 120 s interval and the same held reads, the first identity probe after the reads start arrives within 5 s of them, and the next arrives 60 s after it.
- With a 120 s interval, after the first upstream's scheduled probe is answered, hold its `eth_getBalance` and `eth_chainId` and keep reading. Its HTTP circuit opens within 15 s.

The oracle is when each fixture received an identity probe and the circuit-open telemetry for the first upstream.
