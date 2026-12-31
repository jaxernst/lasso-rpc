# core-websocket-8

- `core-websocket-8` In a `logs` subscription filter, a `null` listed beside valid topics matches any topic in that position, and a malformed topic listed beside a `null` still reaches the upstream to be refused.

[Area and shared preconditions](README.md).

Guard: `harness/test/logs_topic_filter_test.exs` subscribes over real WebSockets against an owned fixture upstream that decodes topics as go-ethereum does.

## Driving it through surfaces

Configure an owned file profile with one fixture upstream that records
`eth_subscribe` and refuses topics that are not 32-byte hex. Open two clients on
the profile's WebSocket URL pinned to that upstream.

- **Malformed.** Subscribe with `["0xzz", null]` in a topic position, in either
  order. The client must receive an error and no subscription ID, and the
  upstream must see the malformed topic, not a bare `null`.
- **Valid.** Subscribe one client with `[null, <topic>]` and the other with a
  bare `null` in that position. The upstream must see one subscription with
  `null` there. Emit a log whose topic neither client listed; both must
  receive it.

```json
{"jsonrpc":"2.0","id":1,"method":"eth_subscribe","params":["logs",{"topics":[["0xzz",null]]}]}
{"jsonrpc":"2.0","id":2,"method":"eth_subscribe","params":["logs",{"topics":[[null,"0xa1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"]]}]}
```

The oracle is the filter recorded upstream together with each client's frames.
