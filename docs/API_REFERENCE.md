# API Reference

Complete reference for Lasso's HTTP and WebSocket JSON-RPC endpoints.

## HTTP Endpoints

All HTTP RPC endpoints accept `POST` requests with `Content-Type: application/json`.

### Base Endpoint

```
POST /rpc/:chain
```

Routes using the [`strategy`](CONFIGURATION.md#setting-the-default-strategy) the chain or profile sets, else the node's default (`:balanced_fast` unless configured).

**Example:**

```bash
curl -X POST http://localhost:4000/rpc/ethereum \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'
```

### Strategy Endpoints

```
POST /rpc/fastest/:chain
POST /rpc/load-balanced/:chain
POST /rpc/balanced-fast/:chain
POST /rpc/priority/:chain
POST /rpc/round-robin/:chain
```

`round-robin` is an alias of `load-balanced`: it randomizes provider order per request rather than rotating strictly, and response metadata reports the strategy as `load_balanced`. See [load balanced](ROUTING.md#load-balanced).

### Provider Override

```
POST /rpc/provider/:provider_id/:chain
POST /rpc/:chain/:provider_id
```

Route directly to a specific provider, bypassing strategy selection.

### Profile-Scoped Endpoints

All routes above are available under a profile namespace:

```
POST /rpc/profile/:profile/:chain
POST /rpc/profile/:profile/fastest/:chain
POST /rpc/profile/:profile/load-balanced/:chain
POST /rpc/profile/:profile/balanced-fast/:chain
POST /rpc/profile/:profile/priority/:chain
POST /rpc/profile/:profile/provider/:provider_id/:chain
```

Without an explicit profile, requests use the included `"public"` profile. `default` remains a compatibility alias for `public`.

### Chain Identifier

The `:chain` parameter accepts either:
- **Chain name** (string): `ethereum`, `base`, `arbitrum`
- **Chain ID** (numeric): `1`, `8453`, `42161`

---

## WebSocket Endpoints

WebSocket endpoints use raw JSON-RPC protocol (not Phoenix Channels). Connect via standard WebSocket clients.

### Connection URLs

```
ws://host/ws/rpc/:chain
ws://host/ws/rpc/:strategy/:chain
ws://host/ws/rpc/provider/:provider_id/:chain
ws://host/ws/rpc/:chain/:provider_id
```

### Profile-Scoped

```
ws://host/ws/rpc/profile/:profile/:chain
ws://host/ws/rpc/profile/:profile/:strategy/:chain
ws://host/ws/rpc/profile/:profile/provider/:provider_id/:chain
```

### WebSocket Protocol

**Client sends:**

```json
{"jsonrpc":"2.0","method":"eth_subscribe","params":["newHeads"],"id":1}
```

**Server responds:**

```json
{"jsonrpc":"2.0","id":1,"result":"0xabc123..."}
```

**Server pushes (subscription events):**

```json
{"jsonrpc":"2.0","method":"eth_subscription","params":{"subscription":"0xabc123...","result":{...}}}
```

### Supported Subscription Types

| Type | Params | Description |
|------|--------|-------------|
| `newHeads` | `["newHeads"]` | New block headers |
| `logs` | `["logs", {"address":"0x...", "topics":["0x..."]}]` | Log events matching filter |

### Subscription Errors

When no provider can start an `eth_subscribe`, Lasso returns `-32000` with one of these reasons:

| `data.reason` | Meaning | Retry |
|---------------|---------|-------|
| `no_websocket_provider` | No provider the chain uses for `eth_subscribe` has a WebSocket URL. A provider the [`eth_subscribe` route](ROUTING.md#routes) leaves out doesn't count, nor does a reserved one no such route names. Lasso replies at once. | No. It is permanent until the configuration changes. |
| `timeout` | No provider started the subscription within about four seconds. | Yes |

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "error": {
    "code": -32000,
    "message": "No provider this chain uses for eth_subscribe has a WebSocket URL, so subscriptions aren't available.",
    "data": {"reason": "no_websocket_provider"}
  }
}
```

`no_websocket_provider` depends on configuration only, never on a provider's
health. While a WebSocket provider is connecting, refused, resting or behind an
open circuit, Lasso keeps trying to start the subscription and returns `timeout`
if none starts in time.

When every WebSocket provider declares `eth_subscribe` unsupported or leaves it
out of `supported_methods`, Lasso returns `-32601` at once. When a route covers
`eth_subscribe`, those providers are left out of it, and the reply is
`no_websocket_provider` if no other one has a WebSocket URL. A subscription pinned
to one of them still returns `-32601`.

A subscription pinned to a provider without a WebSocket URL returns `-32602`.

### Unsubscribe

```json
{"jsonrpc":"2.0","method":"eth_unsubscribe","params":["0xabc123..."],"id":2}
```

### Connection Lifecycle

- **Heartbeat**: Server sends ping every 30 seconds
- **Timeout**: Pong must be received within 5 seconds
- **Max missed**: Connection closed after 2 missed heartbeats
Lasso OSS does not provide client authentication. Put it behind reverse-proxy authentication or a private network boundary before exposing it outside a trusted environment. See [SECURITY.md](../SECURITY.md).

---

## Request Headers

| Header | Description |
|--------|-------------|
| `Content-Type` | Must be `application/json` |
| `X-Lasso-Provider` | Override provider selection (same as `/provider/:id` route) |
| `X-Lasso-Transport` | Force transport: `http` or `ws` |
| `X-Lasso-Include-Meta` | Request observability metadata: `headers` or `body` |
| `X-Lasso-Timeout-Ms` | Shorten the request's timeout, in whole milliseconds. See [Client timeout](#client-timeout) |

---

## Query Parameters

| Parameter | Values | Description |
|-----------|--------|-------------|
| `include_meta` | `headers`, `body` | Return routing metadata with response |
| `transport` | `http`, `ws` | Force transport selection |
| `provider_override` or `provider_id` | provider ID | Override provider selection |
| `timeout_ms` | whole milliseconds | Shorten the request's timeout. See [Client timeout](#client-timeout) |

### Client timeout

A client that won't wait as long as Lasso does can say so with the `timeout_ms` query parameter or the `X-Lasso-Timeout-Ms` header:

```
POST /rpc/ethereum?timeout_ms=800
```

- **It only shortens.** Each method has its own timeout, and the smaller of the two applies. It covers the whole request, failover included, and when it runs out the client gets a `-32007` timeout error. If a provider has already refused an `eth_getLogs` range by then, the client gets that `-32005` [range error](#error-codes) instead, because its advice is more useful.
- **Some timeouts answer `-32000` instead of `-32007`**, with the message `Upstream dispatch outcome is indeterminate`. This happens when the time runs out after the request went to a provider, which may have acted on it, for `eth_sendRawTransactionSync` and for any method Lasso doesn't recognize, whether or not its params carry a signed transaction. Other sends, such as `eth_sendRawTransaction` and `eth_sendBundle`, normally get `-32007`, and that doesn't mean the send had no effect either. After either error, resending the same signed transaction is safe, but check its hash before signing a replacement. See [route errors](#route-errors-and-metadata).
- **In a batch**, it applies to each item, counted from when the batch arrives, not from when the item starts. An item that waited 700 ms under an 800 ms timeout has 100 ms left. One still waiting when the time runs out is not sent and gets the same timeout error. The items already answered keep their answers.
- **On a WebSocket**, put `timeout_ms` in the connection URL. It covers the requests on that connection, in batches too. The header isn't read there. `eth_subscribe` and `eth_unsubscribe` keep their normal timeouts. Clients setting up the same subscription can share one upstream attempt, and one client's short timeout would end it for the others.
- **It shortens each provider's share too.** When another provider can take over, the first one gets only part of the request's time. Under a shorter timeout that part is shorter as well, so Lasso can leave a provider that would have answered in time, and the request can then fail later than that answer would have come. Leave room for a second attempt.
- **It can shorten a log check.** With [`verify_logs: after`](LOG_VERIFICATION.md#answer-first-check-afterwards), a timeout below 550 ms leaves less time to check an answer after it's sent, so more checks can end unverified. The answer itself doesn't change. With `verify_logs: full`, the check comes before the answer and uses the request's own time, so a short timeout can change the result: see [what a short timeout costs](LOG_VERIFICATION.md#costs-of-turning-it-on). With `verify_logs: light`, a short timeout can only end the wait for a second answer sooner. The first answer is then served, 50 ms before the request runs out of time.
- **If both are sent**, the query parameter is used. A value that isn't a positive whole number is ignored.
- **Browsers** should use the query parameter on cross-origin requests, because the header isn't in the default [CORS](#cors) list.
- **It doesn't lower a provider's ranking.** When the client's timeout is below the method's, a provider that runs out of time isn't counted as failing or slow, nothing is learned about it from that timeout, and its circuit doesn't change. Its other errors still count.
- **Late [batch](#batch-requests) items follow a 90% rule.** The batch's 8-second limit, or a client timeout equal to or above the method's, can still cut a late item short. If the item started with less than 90% of its method's timeout, running out of time doesn't count against the provider. With at least 90% it counts as usual, even though the item was cut slightly short, and a log check that runs out of time then counts against the provider it asked, except at `light`. This applies to batches with no client timeout too.
- **If every client uses a short timeout**, a provider that connects but hangs can keep getting first tries until an ordinary request or one of Lasso's own checks shows the problem, and [neither is certain to](ARCHITECTURE.md#shortened-deadlines). Each request then loses part of its time to that provider before it can fail over. If the next provider needs more time than is left, the read can fail on every request.

---

## Response Headers

Standard responses include:

| Header | Description |
|--------|-------------|
| `Content-Type` | `application/json` |
| `X-Request-Id` | Phoenix request ID |

With `include_meta=headers`:

| Header | Description |
|--------|-------------|
| `X-Lasso-Request-ID` | Lasso request tracking ID |
| `X-Lasso-Meta` | Base64url-encoded JSON with routing metadata |

---

## Observability Metadata

Request `include_meta=headers` or `include_meta=body` to receive routing metadata.

### Headers Mode

```bash
curl -X POST 'http://localhost:4000/rpc/ethereum?include_meta=headers' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' -i
```

Response headers include `X-Lasso-Request-ID` and `X-Lasso-Meta` (base64url-encoded JSON).

Both modes report the request's [execution class](RPC_STANDARDS.md#execution-classes) as `execution_safety` (`replay_safe`, `raw_transaction_broadcast`, `subscription` or `unknown`) and how it was chosen as `classified_by` (`registry`, `signed_bytes` or `default`).

### Body Mode

```bash
curl -X POST 'http://localhost:4000/rpc/ethereum?include_meta=body' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'
```

Response body includes a `lasso_meta` field:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": "0x8471c9a",
  "lasso_meta": {
    "request_id": "abc-123",
    "strategy": "fastest",
    "selected_provider": {"id": "ethereum_drpc"},
    "upstream_latency_ms": 45,
    "end_to_end_latency_ms": 48,
    "lasso_overhead_ms": 3,
    "retries": 0,
    "circuit_breaker_state": "closed"
  }
}
```

### Batches

Each batch entry carries the metadata of its own request, including the
`route` it took. Body mode adds `lasso_meta` to every routed entry. Header mode
puts a JSON array in `X-Lasso-Meta` with one item per response entry, in
response order, and `null` for an entry answered without routing;
`X-Lasso-Request-ID` lists the routed entries' request IDs, separated by
commas. The array falls under the same size limit as a single response's
metadata, which a batch of three or more entries usually exceeds; Lasso then
omits `X-Lasso-Meta` and keeps the request IDs. Use body mode for route
evidence on larger batches. See
[Observability](OBSERVABILITY.md#response-metadata).

Timing is measured through the end of routing, before the response is encoded.
`upstream_latency_ms` is the time spent waiting on providers,
`end_to_end_latency_ms` is the time from receiving the request until routing
finishes, and `lasso_overhead_ms` is the difference: routing time not spent
waiting on providers.

### WebSocket Metadata

Add `"lasso_meta": "notify"` to your request to receive metadata as a separate frame:

```json
{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1,"lasso_meta":"notify"}
```

The server sends two frames:
1. The RPC response (unmodified)
2. A metadata notification:

```json
{"jsonrpc":"2.0","method":"lasso_meta","params":{"request_id":"...","upstream_latency_ms":45}}
```

---

## Batch Requests

HTTP and WebSocket requests require `"jsonrpc":"2.0"` and a string `method`.
The optional `id` is a string, number, or `null`; omitting it creates a
notification, which has no response. `params` may be an array or object and
defaults to an empty array when absent. Scalar and explicit `null` parameters
return `-32602`, while an invalid envelope or ID returns `-32600`. Valid
notifications remain silent even when their method parameters are invalid.

Core validates EIP-1898 block selectors on applicable methods: a selector
cannot include both `blockNumber` and `blockHash`. For `eth_getLogs`, `blockHash`
cannot be combined with `fromBlock` or `toBlock`. These errors are local
`-32602` responses, before upstream dispatch. WebSocket `eth_subscribe` accepts
`["newHeads"]`, `["logs"]`, or `["logs", filter_object]`;
`eth_unsubscribe` accepts one string subscription ID.

HTTP endpoints support JSON-RPC batch requests (arrays). A batch holds at most 100 items by default (`LASSO_MAX_BATCH_REQUESTS`). A larger one gets HTTP status 400 and one `-32600` error that gives the limit, also in `data.max_batch_size`.

```bash
curl -X POST http://localhost:4000/rpc/ethereum \
  -H 'Content-Type: application/json' \
  -d '[
    {"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1},
    {"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":2}
  ]'
```

Response preserves request order as a JSON array.

Each item is validated and routed independently with its own execution deadline, which starts when the item starts running. At most four items run inside their deadlines at once. An item past its deadline frees its slot and still returns an answer that arrived in time. No deadline is later than 8 seconds after the batch arrived, or than its method's own timeout from then if that is longer, and none passes a [client timeout](#client-timeout). An item still waiting at the batch's limit is not sent and gets a retryable `-32005` error with `data.reason` `deadline_expired`; one still waiting when a shorter client timeout runs out gets `-32007`. The finished answers are returned with it. A batch does not imply one provider or an atomic state snapshot. Valid notifications produce no response item; an all-notification batch returns HTTP 204.

### WebSocket batches

Send a JSON-RPC array in one text frame. The same limit and deadlines
apply, and a batch over the limit gets the same error in one frame. Lasso
returns one array in request order and omits
notification entries. A batch of only notifications produces no reply frame.
`eth_subscribe` and `eth_unsubscribe` require unary messages and return a
per-item error inside a batch. WebSocket runs one item at a time per batch
and stays available for other messages while the batch runs. HTTP runs up
to four items at a time per batch. A large WebSocket batch at a slow provider
can therefore lose its last calls to the 8-second limit: 100 calls at 100 ms
each need 10 seconds. Send smaller batches, or single messages, there.

```json
[{"jsonrpc":"2.0","method":"eth_chainId","id":1},{"jsonrpc":"2.0","method":"eth_blockNumber","id":2}]
```

---

## Supported Methods

### Read-Only Methods (HTTP + WebSocket)

| Method | Description |
|--------|-------------|
| `eth_blockNumber` | Latest block number |
| `eth_getBlockByNumber` | Block by number |
| `eth_getBlockByHash` | Block by hash |
| `eth_getLogs` | Historical log queries |
| `eth_getBalance` | Account balance |
| `eth_getTransactionCount` | Account nonce |
| `eth_getCode` | Contract bytecode |
| `eth_call` | Read-only contract call |
| `eth_estimateGas` | Gas estimation |
| `eth_gasPrice` | Current gas price |
| `eth_maxPriorityFeePerGas` | EIP-1559 priority fee |
| `eth_feeHistory` | Historical fee data |
| `eth_chainId` | Chain ID (served locally, no upstream call) |
| `eth_getTransactionByHash` | Transaction by hash |
| `eth_getTransactionReceipt` | Transaction receipt |
| `eth_getStorageAt` | Storage slot value |

### Subscription Methods (WebSocket Only)

| Method | Description |
|--------|-------------|
| `eth_subscribe` | Create subscription (newHeads, logs) |
| `eth_unsubscribe` | Cancel subscription |

### Unsupported Methods

Sends follow [transaction sends](RPC_STANDARDS.md#transaction-sends). `eth_sendTransaction`, `eth_accounts`, `eth_sign`, `eth_signTransaction`, and `personal_sign` are globally disallowed. Provider capability policy can impose additional restrictions. Subscription methods are rejected over HTTP with a WebSocket URL hint. See [Method support](RPC_STANDARDS.md) for the released Core contract.

---

## Error Responses

All errors follow JSON-RPC 2.0 format:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "error": {
    "code": -32601,
    "message": "Method not supported over HTTP. Use WebSocket connection for subscriptions.",
    "data": {"websocket_url": "/ws/rpc/ethereum"}
  }
}
```

The `websocket_url` mirrors the HTTP request path — for example, a request to
`/rpc/profile/public/fastest/ethereum` returns `/ws/rpc/profile/public/fastest/ethereum`.

### Error Codes

| Code | Meaning |
|------|---------|
| `-32700` | Parse error (malformed JSON) |
| `-32600` | Invalid Request (missing required fields, batch too large) |
| `-32601` | Method not found, not supported on this transport, or rejected by every upstream the request reached |
| `-32602` | Invalid params (unsupported chain, missing chain_id) |
| `-32603` | Internal error |
| `-32000` | Server error (for example, upstream rate limiting or exhausted routing), or a transaction send under a `sends` route that was sent to no upstream (`data.reason: "transaction_providers_unavailable"`); see [route errors](#route-errors-and-metadata). For `eth_subscribe`, `data.reason` says whether a retry can help; see [subscription errors](#subscription-errors) |
| `-32005` | All eligible routes exhausted their configured outbound request budgets (`data.reason: "upstream_request_budget_exhausted"`, `data.retry_after_ms` gives the earliest refill; a raw, private or bundle send under a `sends` route returns `-32000` instead, see [route errors](#route-errors-and-metadata)), a local response-size/framing limit, or a known `eth_getLogs` range/result limit. The latter returns `data.reason: "log_range_too_large"` and `data.action: "reduce_block_range"`; retry with a narrower range. When Lasso's own response-size cap refuses a one-block or `blockHash` read, the action is `"narrow_filter"`; retry with a narrower address or topics filter. An upstream's refusal of such a read returns `-32006` without this advice, or the upstream's own error when its plan refuses it. Exhaustion preserves the range advice across later timeouts and rate limits, without their retry delays. `data.max_block_range` is a cap measured as `toBlock - fromBlock`, like `capabilities.limits.max_block_range`, or `null` when none is known; a `narrow_filter` error has no `max_block_range` key. Lasso's own response-size cap adds `data.limit_fired: "response_volume"`. When every provider's declared cap refuses the range and Lasso answers without a send, it is the largest declared cap, the widest range any provider serves. When upstreams refused the range after it was sent, it is the widest cap a refusing upstream stated, named only when narrower than the request; see [log range exhaustion](RPC_STANDARDS.md#log-range-exhaustion). These limits do not penalize upstream reliability. |
| `-32007` | The request timed out, under its method's timeout or a shorter [client timeout](#client-timeout) |
| `-32008` | Local transport capacity unavailable before dispatch; eligible routes may be retried |

With `include_meta=body` or WebSocket metadata enabled, `budget_refusals` lists
locally refused routes (`provider_id`, `transport`, `reason`, `retry_after_ms`).
These routes sent no request and are separate from `attempted_channels`.
A successful fallback still identifies the serving provider.

### Upstream rate limits

RPC Core has no built-in client authentication or incoming per-client quotas.
Provider rate limits can cause cooldowns, failover, or an RPC error. Provider
[`request_budget`](CONFIGURATION.md#outbound-request-budget) caps outbound work
on each node before dispatch; local budget refusals do not create cooldowns. Configure
incoming admission at your reverse proxy. Profile `rps_limit` controls the
dashboard tester maximum; `burst_limit` is metadata, not ingress enforcement.

---

## Non-RPC API Endpoints

### Health Check

```
GET /api/health
```

Returns process liveness and cluster topology; it does not check upstream routing.
`cluster.enabled` reflects configured clustering (expected peers or libcluster topologies)
or connected peers, independently of cached topology snapshots.
The response keeps HTTP 200 when cluster diagnostics are stale or unavailable.
`cluster.snapshot_status` is `current`, `stale`, `unavailable`, or `standalone`,
and `cluster.snapshot_age_ms` is the age of the last local topology publication
or `null` when none exists. `cluster.nodes_configured` is the optional
`LASSO_EXPECTED_CLUSTER_NODES` value; `cluster.nodes_total` uses that expected
fleet size when set, and `cluster.status` compares responding nodes with the
expected count. A missing configured peer is therefore visible in diagnostics
without changing this node's liveness result.

### Readiness

```
GET /api/ready
GET /api/ready?profile=public&chain=ethereum
```

Without parameters, returns HTTP 200 once this replica can serve as well as its
peers: configuration loaded, catalog published, and distribution running when
clustering is configured. The body lists each check and a reason when one
fails. Upstream state is not consulted.

With `profile` or `chain`, returns HTTP 200 when each selected chain has an
eligible HTTP upstream and a fresh head observation from that candidate set;
otherwise it returns HTTP 503 with a per-chain reason. Omit `chain` to check
all configured chains in the selected profile. Omit `profile` to use `public`.
The check reads local state without issuing a new upstream request.

### Chain Status

```
GET /api/chains
```

Returns the configured chains in the included `public` profile.

### Metrics

```
GET /api/metrics/:chain
```

Returns node-local upstream attempt metrics for a configured chain in the `public`
profile, including provider and per-method latency and success data. These are
upstream attempt measurements, not end-to-end client request counts.

`chain_performance.total_providers` counts configured providers, including those
without traffic, and `providers` lists each of them once. A provider with no retained
call reports `total_calls: 0`, `calls_last_minute: 0` and `null` score, success rate and
latency. Every row carries the provider's current `http_circuit_state` and
`ws_circuit_state` (`closed`, `open`, `half_open` or `unavailable`), `head_lag` and
`blocks_behind`, or `null` when the node could not read that state. The chain totals
still include retained calls of providers removed from the configuration, so
`chain_performance.total_calls` can exceed the sum over `providers`.

`success_rate` and `error_rate_percent` are percentages and are `null` before any
observations. Provider and per-method success rates are fractions
between 0 and 1. Latency percentiles use retained samples from provider/method
entries updated within five minutes.

The response retains `failovers_last_minute`, `recent_activity`, and
`rpc_calls_per_second` as `null`: this endpoint does not collect those measurements.
The dashboard provides live client traffic counters.

---

## CORS

All origins are allowed (`*`) unless [`LASSO_CORS_ORIGINS`](CONFIGURATION.md#browser-origins) names the ones that are. Allowed headers:

- `Content-Type`
- `Authorization`
- `X-Requested-With`
- `X-Lasso-Provider`
- `X-Lasso-Transport`
- `X-Lasso-Include-Meta`

Preflight responses are cached for 24 hours.

## Route errors and metadata

Every response to a request under a [route](CONFIGURATION.md#routes-and-reserved-providers) includes `route: {key: "sends", mode: "only", providers: [provider_id]}` in opt-in `lasso_meta`. Send-class error data carries the same object, and selected-provider metadata names the provider that received the send. When a listed provider is missing from the providers captured for the request, because the chain's published configuration does not hold it or its declared capabilities refuse the method, `route` also reports `unavailable_providers: [provider_id]`. The field does not report health: a listed provider with an open circuit or a rate limit stays out of it and is skipped by selection.

When every provider a `sends` route allows declares the method unsupported or leaves it out of `supported_methods`, the request returns `-32601` with no send, and Lasso doesn't try a provider outside the route. For example, a relay whose list has `eth_sendRawTransaction` but not `eth_sendPrivateTransaction` refuses the second one this way.

When no send could be dispatched under a `sends` route for any other reason, the request returns JSON-RPC `-32000` with `reason: "transaction_providers_unavailable"`, `error_type: "transaction_provider_unavailable"`, `retryable: true` and `upstream_attempts: 0`. `retry_after_ms`, when present, is the soonest time a provider the route allows on the requested transport may take the send again: a circuit recovering or a `request_budget` refilling. When any budget refused the send, it is the soonest refill among the refusing budgets, even if a circuit would recover sooner.

When dispatched sends fail and no hash lookup finds the transaction, the request returns the last upstream error, with `route` in its data under a route. After an ambiguous outcome, a send classified only by its signed bytes returns `-32000` with the message `Upstream dispatch outcome is indeterminate` instead, as does an `eth_sendRawTransactionSync` that timed out after dispatch and an `eth_sendRawTransaction` whose earlier send may have broadcast the transaction when a required lookup stayed unknown and none found the hash (`null` from every required lookup keeps the rejection); `data.upstream_message`, when present, is a shortened copy of the upstream message. A pin to a provider an `only` route does not list returns `-32602` with `pin_outside_route`; a pin to a reserved provider the request's route does not name returns `-32602` with `provider_reserved`.

## Runtime provider management

`Lasso.Providers.add_provider(chain, provider)` accepts the same provider fields,
defaults and validation as profile YAML, with atom or string keys (including nested
settings). For example:

```elixir
Lasso.Providers.add_provider(1, %{
  id: "local",
  url: "http://127.0.0.1:8545",
  background_observations: false,
  request_budget: %{requests_per_second: 10, burst: 20}
})
```

`name` defaults to `id`; either an HTTP `url` or a `ws_url` is required.
`update_provider(chain, id, updates)` merges partial updates before validation,
preserving omitted settings. Patches must be plain maps; structs return
`{:error, :invalid_provider_updates}`. The caller parses the merged replacement,
and publication returns `{:error, :provider_changed}` if the stored provider has
changed in the meantime. Explicit `nil` deletes an optional setting, such as
`%{ws_url: nil}` when an HTTP endpoint remains; removing every endpoint is rejected.
Both functions reject unknown keys, including nested keys, and validate the full
candidate catalog (including shared upstream budget conflicts) before publication.
Invalid input returns `{:error, reason}` without changing the active configuration.
Neither accepts `role`: a reservation is published with the routes that name the
provider, so it is declared in the chain's routing. Both refuse a change the
chain's routes contradict, such as declaring `eth_getLogs` unsupported on the only
provider an `eth_getLogs` route names. A chain's routes and provider
reservations come from its profile document.
YAML reload uses the same candidate catalog checks. WebSocket-only providers are
supported in both paths, and existing WebSocket connections use the current
published upstream budget on every send.
Schema validation applies even with `validate: false`. The test adapter's
`__mock__` marker remains available for mock providers.
