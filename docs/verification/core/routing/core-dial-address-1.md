# core-dial-address-1

- `core-dial-address-1` With `:lasso, :custom_origin_resolver` set when Lasso starts, every new upstream HTTP connection dials an address it returns, whatever the send: routed requests, identity probes, config connectivity checks and discovery. The hostname stays the `Host` header, the TLS SNI and certificate name, the pool key and the admission key, and shares no pool with another hostname. A send that reuses a pooled hostname connection calls nothing, and that connection keeps the address it was dialed with. An IP-literal origin is checked on every send and dialed only when the resolver's current answer contains its address. The resolver runs on the send path and should return promptly: a send whose connect timeout or deadline passes while the resolver is still answering is refused like a refused resolution, for a hostname and a literal alike. A refused or failed resolution fails the connection before anything is sent, routing tries the next candidate even if the dispatch tracker restarts during the refusal, no circuit records a failure, and refused identity probes and head polls leave provider health unchanged, while head polls that fail a TLS handshake still count against it. Lasso's evidence, `lasso_meta` and metric labels never carry the dialed address, and Finch telemetry carries only the configured host.

[Area and shared preconditions](README.md).

Guard: `harness/test/pinned_origin_test.exs` and `harness/test/resolver_stall_test.exs` use real HTTP and HTTPS upstreams whose `.invalid` hostnames only the resolver can answer.

## Driving it through surfaces

Run Lasso with a resolver that returns a loopback address for chosen `.invalid` hostnames and refuses or raises for others. Point fixture upstreams at those hostnames, over IPv4, IPv6 and TLS with a certificate for one of the names.

- Read through a profile whose first two upstreams are refused and whose third is allowed. Every read is served by the third after one send, and the refused fixtures receive nothing.
- Read through a profile whose first upstream is an IPv4 literal the resolver answers with another address, then send to it and to an IPv6 literal the resolver refuses. Reads are served by the allowed upstream, the other sends are refused, and neither literal fixture receives anything.
- Send to an IP literal while its answer flips between refused and allowed. Each send follows the answer current when it is made.
- Probe a refused upstream for several probe intervals. Its HTTP availability and circuit are unchanged.
- Let the resolver stall past the send deadline for a hostname and for an IP literal. Each send is refused as a dial, not timed out, while a send an upstream accepts and never answers still times out.
- Let the resolver stall past the connect timeout on a routed read with a longer deadline. The read is served by the next upstream, the stalled fixture receives nothing and its circuit stays closed.
- Poll the heads of a refused upstream and of an upstream whose TLS handshake fails, three times each at a one-second interval. The refused upstream's fixture receives nothing and its HTTP availability stays up with its circuit closed; the TLS upstream's availability drops.
- Send a signed transaction under an unlisted method through a refused upstream whose resolver restarts the dispatch tracker before refusing. The next upstream serves it rather than the request ending indeterminate.
- Send twice to one hostname. The resolver is called once and both requests arrive from one address.
- Hold a request on that connection, change the answer and send again. The new request arrives at the new address. Then refuse the hostname: sends still succeed on the pooled connections.
- Answer with two live addresses, in each order. The first address in the answer takes the connection.
- Answer with an address nothing listens on, then a live one. The live one serves.
- Read `lasso_meta`, `/metrics`, request terminal telemetry and Finch request telemetry after a pinned read. None contains the address.
- Send to two hostnames that resolve to one address. Each fixture request carries its own `Host`, and a full admission limit for one leaves the other open.
- Send over TLS to a name the certificate covers, then to one it does not cover. The first succeeds with that name as SNI; the second fails with a hostname-verification alert before any request arrives.

The oracle is each fixture's received requests, peer addresses, `Host` headers and SNI, the resolver's calls, the client replies and the request terminal and Finch telemetry.
