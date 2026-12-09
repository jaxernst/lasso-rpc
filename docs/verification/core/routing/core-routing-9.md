# core-routing-9

- `core-routing-9` Under fastest, an upstream without latency evidence and an upstream with current unreliable client evidence receive no client reads while a measured upstream answers, and every read is served.

[Area and shared preconditions](README.md).

Guard: `harness/test/fastest_unproven_share_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with three fixture upstreams. Measure one with three successful `eth_getBalance` reads pinned to it with `?provider_override=`. Give the second current unreliable client evidence with three pinned reads it answers with HTTP 503, fewer than its circuit's server-error threshold, so its circuit stays closed. Script the third to answer every `eth_getBalance` with `-32000 "internal server error"`, an unclassified error that records no evidence, so it stays unproven.

- **core-routing-9.** Send 200 unpinned `fastest` state reads. Each must return the measured upstream's answer, and every client send counted between cursors must reach the measured upstream. The unproven upstream must receive no `eth_getBalance`, and the unreliable one none beyond its three pinned reads.
