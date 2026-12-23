# core-upstream-tls-1

- `core-upstream-tls-1` Upstream HTTPS connections verify the upstream's certificate chain and hostname against the operating system's root store, as OTP's `public_key` loads it, including roots an administrator added and roots only OTP's lenient decoder reads. Lasso passes no root list of its own. A chain that ends at a root missing from the store, an expired certificate and a certificate for another hostname are refused before any request is sent. An empty or unreadable store never yields an unverified connection: verification falls back to the castore bundle.

[Area and shared preconditions](README.md).

Guard: `harness/test/upstream_tls_trust_test.exs` makes real TLS handshakes through an upstream HTTP pool built as Lasso builds it.

## Driving it through surfaces

Load test roots as the system store with `:public_key.cacerts_load/1`, or point `public_key`'s `cacerts_path` at an empty or missing file and clear the store. Serve HTTPS on the loopback with test certificates for `localhost` and send a JSON-RPC request through the pool.

- Trust a store holding the upstream's root and an unrelated one. The request succeeds.
- Trust a store without the upstream's root while the upstream sends that root in its chain. The handshake fails with `unknown_ca`.
- Serve an expired certificate from a trusted root. The handshake fails with `certificate_expired`.
- Serve a certificate for another hostname from a trusted root. The handshake fails with a hostname-verification alert.
- Trust a root whose country name is a UTF-8 string, which `:plain` decoding rejects. The request succeeds.
- Make the store empty, then unreadable. The handshake fails with `unknown_ca` each time.

The oracle is the client result and whether the fixture received a request.
