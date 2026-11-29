# core-routing-9

- `core-routing-9` Under fastest, an upstream without latency evidence receives no client reads while a measured upstream answers, and one hedge per evidence lifetime measures it; an upstream with current unreliable client evidence is never hedged, and every read is served.

[Area and shared preconditions](README.md).

Guard: `harness/test/fastest_unproven_share_test.exs` uses real HTTP RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with three fixture upstreams. Measure one with three successful `eth_getBalance` reads pinned to it with `?provider_override=`. Give the second current unreliable client evidence with three pinned reads it answers with HTTP 503, fewer than its circuit's server-error threshold, so its circuit stays closed. Script the third to answer every `eth_getBalance` with `-32000 "internal server error"`, an unclassified error that records no evidence, so it stays unproven.

- **core-routing-9.** Send 200 unpinned `fastest` state reads. Each must return the measured upstream's answer, and every client send counted between cursors must reach the measured upstream. The unproven upstream must receive exactly one `eth_getBalance`, the hedge, and the unreliable one none beyond its three pinned reads. `Lasso.Diagnostics.hedges/2` must report one hedge in the window for the unproven upstream and none for the other two.

A hedge's answer is never returned to the client, so the unproven upstream's error cannot reach a read. Its claim holds the route for the evidence lifetime, so 200 reads send it once.
