# core-routing-19

- `core-routing-19` A request whose URL names no strategy uses the `strategy` its chain sets, else its profile's, else the node's default, over HTTP, WebSocket, batches and subscriptions, and its Outcome reports the one used. A strategy in the URL wins, and a URL pinned to a provider ignores the setting. A reload changes it for open WebSocket connections too, and an unknown value fails the reload while the last valid configuration keeps serving. A host admission grant with no strategy gets the one its profile and chain set.

[Area and shared preconditions](README.md).

Guard: `harness/test/default_strategy_test.exs` uses real HTTP and WebSocket RPC and owned fixture upstreams.

## Driving it through surfaces

Configure an owned file profile with fixture upstreams `own`, at priority 1, and `backup`, at priority 2. On each URL send one read and a batch of two over HTTP and over WebSocket, and one `eth_subscribe`.

- **core-routing-19.**
  - With no `strategy`, `/rpc/profile/$PROFILE/$CHAIN` reports the node's default. With `strategy: priority` on the profile it reports `priority`, and `own` serves every read. Adding `strategy: round-robin` on the chain, it reports `load_balanced`.
  - With `strategy: priority` on the chain, `/fastest/$CHAIN` reports `fastest`, and `/provider/backup/$CHAIN` is served by `backup` and reports the node's default.
  - Every strategy slug in a profile-scoped WebSocket URL reports its own strategy.
  - With `strategy: load-balanced` on the chain, one open WebSocket's reads and batch items reach both upstreams. After a reload to `priority`, all of them reach `own`.
  - With a host adapter granting `strategy: nil` for the connection and each message, on a chain set to `priority`, a read reports `priority`, a subscription is accepted, and a message granted another profile uses that profile's strategy.
  - On one open WebSocket, reads follow each reload. `strategy: cheapest` fails the reload with an error naming `chains.anvil.strategy`, and reads keep reporting the previous strategy.
