# Observability

Lasso exposes dashboard measurements, opt-in JSON-RPC response metadata, BEAM
telemetry events, and operational logs. These signals describe different units:
a client request can produce several upstream attempts during failover.

Optional [OpenTelemetry tracing](TRACING.md) adds HTTP, routed-request and
upstream-attempt spans, W3C propagation across workers and JSON-log correlation.
It is disabled by default; metrics and JSON logs do not require a collector.

## Dashboard and metrics API

The dashboard shows provider connectivity, circuit state, block freshness,
upstream attempt rates, success rates, and latency distributions. Measurements
are local to the selected node and available observation window. Missing
observations display as unavailable rather than a measured zero.

`GET /api/metrics/:chain` reports node-local upstream attempt metrics for the
`public` profile. It is a JSON endpoint. See [API Reference](API_REFERENCE.md#non-rpc-api-endpoints)
for its fields and units.

`GET /metrics` exposes exact per-route request totals, bounded sampled
routed-completion latency histograms, non-success attempt diagnostics, sampled
completion failovers, circuit recovery, routing's per-transport head lag,
WebSocket continuity budgets and BEAM pressure. Successful request diagnostics
sample above 256/s per profile, chain and origin; the `lasso_rpc_route_*`
totals do not.
Existing request/circuit/head metric names remain compatible.

Import [Lasso — Operator Overview](grafana/lasso-core-v1.json) into Grafana.
See the [Prometheus operator guide](PROMETHEUS.md) for metric semantics, limits,
scrape setup, filters, queries and incident runbooks. Scrape each node separately.
Keep `/metrics` private or protect it at your ingress: it has no application
authentication and reports configured provider identifiers.

The browser request tester generates real upstream traffic. Its HTTP success,
error, and latency counters describe that browser's run. WebSocket connection
counts describe open sockets; they do not prove every subscription succeeded.
The activity feed records subscription confirmations and errors separately.

The dashboard VM collector is disabled by default. Set `LASSO_VM_METRICS_ENABLED=true`
to collect and display its VM metrics. Prometheus BEAM totals are available
without this flag or a dashboard session. Protect dashboard and operational endpoints
at your ingress if the deployment is reachable by untrusted clients.

## Missing-block decisions

The `lasso.rpc.missing_block.decision.count` telemetry counter uses
`[:lasso, :rpc, :null_recovery, :decision]` for numeric-block failover and
held-answer recovery. Decisions are attributed to the first missing answer.
On an error's `proposed` decision, `steered_next` is `true` when the next
candidate is the same as in ordinary failover and `false` when it had a
known laggard ahead of it in the original source order.
Other decisions, including the recovery of a held null or empty answer,
carry `none` for `steered_next`.

## Response metadata

HTTP clients can opt in with `?include_meta=headers`, `?include_meta=body`, or
`X-Lasso-Include-Meta: headers|body`:

```bash
curl -X POST 'http://localhost:4000/rpc/fastest/ethereum?include_meta=body' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'
```

Body mode adds `lasso_meta` to the JSON-RPC response. Header mode adds
`X-Lasso-Request-ID` and base64url-encoded JSON in `X-Lasso-Meta`.
In a batch, each entry carries its own metadata. Body mode adds `lasso_meta`
to every entry Lasso routed. Header mode encodes a JSON array with one item per
response entry, in response order, holding `null` for an entry answered
without routing, such as an invalid one. `X-Lasso-Request-ID` then lists the
routed entries' request IDs, separated by commas.
The metadata contains available request, chain, strategy, selected-provider,
retry, and timing fields. It contains provider identifiers rather than upstream
URLs or authentication headers. Do not put secrets in provider identifiers.

```elixir
config :lasso, :observability, max_meta_header_bytes: 4096
```

This limit applies to the encoded metadata header. If the payload exceeds it,
Lasso omits `X-Lasso-Meta` and retains the request ID header. A batch's array
counts as one payload, and one entry with two candidate providers encodes to
about 1.7 KB, so the default limit usually holds two entries and drops the
header from a batch of three or more. Use body mode to see route evidence for
larger batches. Body metadata is not limited by this setting. WebSocket metadata uses the separate notification
contract described in [API Reference](API_REFERENCE.md).

## Telemetry

The request pipeline emits `[:lasso, :rpc, :request, :stop]` with:

- Measurement: `duration` in milliseconds.
- Metadata: `chain_id`, `method`, `strategy`, `provider_id`, `transport`,
  `result`, and `failovers`.

This event describes routed request completion. Locally handled methods,
invalid requests, and failures before dispatch have separate paths; do not use
this event alone as a complete ingress request counter.

An embedding deployment can attach a handler:

```elixir
:telemetry.attach(
  "lasso-request-observer",
  [:lasso, :rpc, :request, :stop],
  fn event, measurements, metadata, _config ->
    send(observer_pid, {event, measurements, metadata})
  end,
  nil
)
```

Set `observer_pid` to your collector process first. Telemetry handlers run
synchronously in the emitting process: keep them short and offload blocking
work. Detach with `:telemetry.detach("lasso-request-observer")`.

A head policy emits `[:lasso, :rpc, :head_policy, :refused]` once for each
upstream answer it refuses, and once when it refuses to choose a block at all.
It counts refusals, not requests a client sees refused: a request that a later
upstream answers still counts each earlier refusal. The measurement is
`count: 1`. Metadata holds `reason` (the same string as the error's
`data.reason`), `mode` (the chain's configured policy: `local`, `global` or
`off`), `profile` and `chain_id`. `mode: "off"` appears while a publication
still guards a chain whose policy is off. The event is not exported on
`/metrics`; attach a handler to count it.

HTTP head polling emits `[:lasso, :block_sync, :poll, :completed]` once for
each poll confirmed dispatched to its planned route, with `duration_ms` and the
route's `chain_id`, `instance_id`, `profile`, `provider_id`, `outcome`, the
error's category as `error_category` and the decoded `height`. A poll refused locally or
cancelled emits nothing, so a handler can record what each node saw of each
upstream's head.

HTTP identity probes emit `[:lasso, :provider, :health_probe, :stop]` once for each
`eth_chainId` request that an upstream answered or that was confirmed written to
it, with `duration` in native time units and the probe's `chain_id`,
`instance_id`, `outcome` (`:success`, `:rate_limited`, `:auth_failed` or
`:failure`) and a bounded `error_category`. A probe that was skipped, deferred,
refused locally or never connected emits nothing, and neither does the probe a
read's timeout asks for over a WebSocket.

Profiles that share an upstream share its polls and probes, so neither event
belongs to one profile. Both carry `profiles`, every profile that referenced the
upstream when the check started; a poll's `profile` is only the route it used. A
handler that must not report some profiles' upstreams drops an event when
`profiles` names one of them. Neither event carries a URL, a credential or the
provider's text, but an `instance_id` includes a short hint of the upstream's
host.

The [pipeline observability module](../lib/lasso/core/request/request_pipeline/observability.ex)
and [circuit breaker](../lib/lasso/core/support/circuit_breaker.ex) define
additional failure, exhaustion, slow-request, and state-transition events.

## Operational logs

Production enables `Lasso.TelemetryLogger` for slow requests, failover, and
circuit transitions. Set `LOG_LEVEL=debug|info|warning|error` to control the
container/release console level (`info` by default). Set `LOG_FORMAT=json` for
one JSON object per line; text remains the default. JSON entries include UTC
time, severity, message, and an allowlist of route/request identifiers such as
`request_id`, `chain_id`, and `provider_id`. The formatter masks embedded
upstream URL paths and queries and common labeled credential assignments; do
not put secrets in arbitrary freeform log messages or provider identifiers.
The proxy does not emit a JSON `rpc.request.completed` log for every request,
and there is no request-log sampling configuration.

## Operator diagnostics

`Lasso.Diagnostics` holds the node-local calls an operator or a test harness
uses to act on, or read, a running engine. `reload_profiles/0` and
`retire_tenant/1` change the runtime: a reload can start provider processes
and open upstream connections. The other calls read or wait on existing state.

- `reload_profiles/0` reloads the configured profiles and publishes them. An
  `:ok` reply means the committed fleet already carries the new configuration,
  so there is no separate publication to wait for. A host fleet source gets the
  same acknowledgement from `Lasso.Fleet.Source.push/2`.
- `drain_projections/1` waits, up to a timeout that defaults to five seconds,
  until no execution projection lane on the node holds queued work: attempt
  diagnostics, learned provider feedback and client-served heads. A lane empties
  by applying a fact or by dropping it (on expiry, sink failure or worker
  restart, as projection delivery is lossy), so `:ok` means the queues are
  empty, not that every fact was applied. On timeout it returns
  `{:error, {:timeout, lanes}}` with the item count each unfinished lane still
  holds, or `:unavailable` for one that did not answer within the timeout.
- `retire_tenant/1`, `credential_health/0`, `credential_health_stats/0`,
  `hedges/2` and `provider_knowledge/3` are described with the features they
  report on.

`Lasso.Providers.list_providers(profile, chain)` lists the providers the
committed fleet publishes for a profile's chain, each with its `instance_id`,
health `status` and per-transport circuit states.

## Upstream credential health

Three dispatched authentication failures from the same configured upstream
within two minutes activate a credential alert, even when client requests
succeed after failover. `Lasso.Diagnostics.credential_health()` returns active
provider and profile identifiers, affected chain count, and first-seen Unix
milliseconds. A successful upstream attempt resolves that instance's alert.
Connected nodes share active state for operator views; a disconnected node's
last report expires after three minutes.

Transitions emit `[:lasso, :provider, :credential_health]` telemetry and an
operational log. Dispatched HTTP 401 responses also count when their body does
not contain JSON-RPC error data; arbitrary error text does not. The observation
queue is bounded. `Lasso.Diagnostics.credential_health_stats()` reports local
pending and dropped failures, and drops emit
`[:lasso, :provider, :credential_health, :dropped]` telemetry and a log.
Only dispatched owner requests through the routing pipeline supply failures and
same-instance recovery. HTTP head polling through that pipeline participates;
identity probes and WebSocket subscription establishment do not. A credential
rejection confined to those other paths may not appear here. This signal does
not change routing. Investigate and
replace a deactivated upstream key in the deployment's configuration; no
credential value is retained in the alert.

## WebSocket close evidence

`Lasso.RPC.Transport.WebSocket.Connection.status/1` and
`Lasso.Providers.InstanceState.read_ws_status/1` retain one bounded `last_close`
fact: code, redacted reason, recovery disposition, observation time, and whether
reconnection was scheduled at that close. Its `matched` field says which of the
wordings below the reason used: `auth`, `capacity`, or `unmatched` when Lasso
didn't recognize it. The `[:lasso, :websocket, :disconnected]` event and the
"WebSocket close recovery" log carry it too, so a provider whose wording Lasso
doesn't know can be found before it matters. The fact survives reconnection and
resets when the connection owner is replaced.

Protocol and authentication refusals park the connection. Code 1013, with the
idle-timeout exception below, and codes
1003 and 1008 whose reason mentions a rate limit, "limit exceeded", "too
many", a connection limit, capacity, overload or throttling, in any case, wait
the existing 60-second delay before reconnecting. A 1003 or 1008 whose reason
Lasso doesn't recognize, such as "Policy violation", is retried every 5 to 5.5
minutes with recovery `slow_retry`, since it may be a passing limit in words
Lasso doesn't know. Codes 3000 and above that name a limit,
and code 4429 with any reason, an empty one included, wait that delay only when
the socket closes before its 5-second stability mark: the provider is refusing
the connection. A close after the mark reconnects at once, so a subscription on
a lone provider usually survives it. An authentication refusal parks the
connection on any of these codes except 1013, before the mark or after, even
when the reason also names a capacity limit, such as 4008 "Unauthorized: too
many connections". Code 1013 asks for a later try, so it waits the
60-second delay, even with a reason such as "Missing API token". The one
exception is an idle timeout: when the reason contains "connection timeout
exceeded", in any case, and the socket is past its stability mark with no request
waiting on it, Lasso reconnects with the ordinary backoff and records the
recovery as `idle_timeout`. An
authentication refusal is a reason that says unauthorized, forbidden, authentication,
authorization or auth failed, denied, rejected or required, an invalid,
expired, missing or required API key, API token or token, or access denied. Other
recoverable closes use the ordinary reconnect backoff, whose first reconnect is
immediate, the same whether or not the circuit is open. A provider that accepts
each connection and closes it just after the 5-second mark is redialled 11 to 12
times a minute. An oversized message remains nonretryable as an RPC but allows
future WebSocket traffic to reconnect. Logs and telemetry use the same bounded,
redacted reason.

A provider can also refuse the WebSocket upgrade itself, before there is a close.
After HTTP 403, which a bot check or an IP rule can answer and later lift, Lasso
dials again every 5 to 5.5 minutes. Publishing a configuration doesn't shorten
that wait, but one that changes the provider's WebSocket URL or credentials
opens a new socket, which dials at once. After 401 and most other 4xx answers
Lasso waits for a new configuration. A 408, a 429 or a 5xx is retried sooner.

A socket waiting out a slow-down close comes back after about 60 seconds. Until
then, Lasso moves each subscription on it to another WebSocket provider for the
chain if there is one. If there is none, Lasso retries the same provider for 30
seconds and then closes each client WebSocket subscribed through it with code
1011 "Lasso subscription continuity exhausted", before the socket returns; the
client has to reconnect and subscribe again.

## Block freshness

The local registry retains the latest HTTP and WebSocket head fact per physical
upstream. A profile snapshot gives each active upstream one vote. It qualifies a
reference only when at least two upstreams agree and form a strict majority;
the reference is an observed height, not a projected or final block. HTTP lag
uses the reference captured when its poll began, while WebSocket lag uses the
current qualified reference. Missing, stale, conflicting, or wrong-profile
evidence is unknown. The dashboard calls a provider lagging only when every
assessable transport exceeds its threshold. Request routing reads the same
observations but judges them per request and only reorders routes; see
[Head freshness](ROUTING.md#head-freshness). This local evidence does not prove
fleet-wide agreement. See [Configuration](CONFIGURATION.md) for the operator
knobs and [Architecture](ARCHITECTURE.md#block-height-monitoring) for the
comparison rules.

## Block protection metadata

These optional fields help diagnose [Block regression protection](BLOCK_CONTINUITY.md).
They are not required to enable protection or read several values at one block.
When `head_policy.policy` is `local`, a protected latest-block response can include:

| Field in `head_policy` | Meaning |
| --- | --- |
| `block_number`, `block_hash`, `block_age_ms` | The accepted block and its age. |
| `instance`, `generation` | The serving Lasso instance and application lifetime. A replacement application starts a new generation. |
| `minimum_height` | The local floor captured when the request started. |
| `recovery_height` | A best-effort recovery height hint, or `null` if none was available. |
| `recovery_gap_blocks` | The gap below the recovered height. A nonzero gap is allowed; hints are not mandatory minimums. |

Compare nonoverlapping requests within the same service profile, chain, instance
and generation to assess local protection. These fields do not prove that a
particular number of peers received an update or predict recovery time.
Global policies report `policy=global` and can include attributed
chain-change observations. Their retained number/header responses have no
executing upstream provider.

Explicit-number/hash requests can legitimately have no `head_policy` object.
State-read results do not independently attest which block the provider used
to execute them. For correlation, use `x-lasso-request-id`, or `x-request-id`
when no routing context was created. `service_profile_id` identifies the service profile and `profile_id` identifies
the effective route. Core currently uses the same file-profile identity for
both fields; treat them as opaque values.

HTTP batch metadata follows the response array, one item per entry. Header mode
omits `X-Lasso-Meta` when the batch's metadata is over the header limit; body
mode carries every entry's metadata at any batch size.
