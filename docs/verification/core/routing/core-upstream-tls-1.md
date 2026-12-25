# core-upstream-tls-1

- `core-upstream-tls-1` Upstream HTTPS and WSS connections verify the upstream's certificate chain and hostname against the operating system's root store, as OTP's `public_key` loads it, including roots an administrator added and roots only OTP's lenient decoder reads. Lasso passes no root list of its own. A chain that ends at a root missing from the store, an expired certificate and a certificate for another hostname are refused before any request is sent. An empty or unreadable store never yields an unverified connection: with `public_key`'s `cacerts_path` set Lasso refuses to start, and otherwise verification falls back to the castore bundle until the operating system's store can be read.

[Area and shared preconditions](README.md).

Guard: `harness/test/upstream_tls_trust_test.exs` makes real TLS handshakes through an upstream HTTP pool built as Lasso builds it and through Lasso's upstream WebSocket client, and boots Lasso in a separate VM for the `cacerts_path` refusal.

## Driving it through surfaces

Load test roots as the system store with `:public_key.cacerts_load/1`, or point `public_key`'s `cacerts_path` at an empty or missing file and clear the store. Serve HTTPS on the loopback with test certificates for `localhost` and send a JSON-RPC request through the pool.

- Trust a store holding the upstream's root and an unrelated one. The request succeeds.
- Trust a store without the upstream's root while the upstream sends that root in its chain. The handshake fails with `unknown_ca`.
- Serve an expired certificate from a trusted root. The handshake fails with `certificate_expired`.
- Serve a certificate for another hostname from a trusted root. The handshake fails with a hostname-verification alert.
- Trust a root whose country name is a UTF-8 string, which `:plain` decoding rejects. The request succeeds.
- Make the store empty, then unreadable. The handshake fails with `unknown_ca` each time.
- Open a WSS connection to an upstream whose root is in the store, then to one whose root is missing while the upstream sends it, then to one with a certificate for another hostname. The first connects; the second fails with `unknown_ca` and the third with a hostname-verification alert.
- Start Lasso with `-public_key cacerts_path` naming an empty file, a missing one and a directory with no `.pem` files. Lasso refuses to start and names the path; for the directory the reason reads `no root certificates found`.

The oracle is the client result and whether the fixture received a request.
