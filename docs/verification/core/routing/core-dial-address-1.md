# core-dial-address-1

- `core-dial-address-1` With `:lasso, :custom_origin_resolver` set and the built-in HTTP client in use, every upstream HTTP send dials the address it returns: routed requests, identity probes, config connectivity checks and discovery. The hostname stays the `Host` header, the TLS SNI and certificate name and the admission key, and shares no pool with another hostname. A refused or failed HTTP resolution sends nothing, routing tries the next candidate and no circuit records a failure. Pool startup stays inside the request deadline, an origin that changes address keeps no older pool once its requests finish, and Lasso's evidence, `lasso_meta` and metric labels never carry the dialed address.

[Area and shared preconditions](README.md).

Guard: `harness/test/pinned_origin_test.exs` uses real HTTP and HTTPS upstreams whose `.invalid` hostnames only the resolver can answer.

## Driving it through surfaces

Run Lasso with a resolver that returns a loopback address for chosen `.invalid` hostnames and refuses or raises for others. Point fixture upstreams at those hostnames, over IPv4, IPv6 and TLS with a certificate for one of the names.

- Read through a profile whose first two upstreams are refused and whose third is allowed. Every read is served by the third after one send, and the refused fixtures receive nothing.
- Change one hostname's answer many times across sends that succeed, fail and are refused. After each successful send Finch holds one pool. A request held on the old address finishes, and its pool is stopped afterwards.
- Suspend Finch's pool supervisor and send with a short deadline. The send returns a timeout at the deadline.
- Read `lasso_meta`, `/metrics` and request terminal telemetry after a pinned read. None contains the address.
- Send to two hostnames that resolve to one address. Each fixture request carries its own `Host`, and a full admission limit for one leaves the other open.
- Send over TLS to a name the certificate covers, written in capitals with a trailing dot, then to one it does not cover. The first succeeds with the lowercase name as SNI; the second fails before any request arrives.

The oracle is each fixture's received requests, `Host` headers and SNI, the client replies, Finch's pool count and the request terminal telemetry.
