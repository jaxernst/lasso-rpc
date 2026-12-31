# Configuration Reference

Lasso is configured via YAML profile files in `config/profiles/`. Each profile defines chains, providers, routing policy, and dashboard tester settings. Multiple profiles provide separate routing configurations for different environments. Identical upstreams can share connections, health, and observations; profiles are not authentication boundaries.

## Profile File Structure

```yaml
# config/profiles/<slug>.yml

# --- Frontmatter (YAML document separator) ---
---
name: "My Profile"           # Display name
slug: "my-profile"           # URL identifier (used in /rpc/profile/:slug/...)
rps_limit: 100               # Dashboard tester maximum RPS
burst_limit: 500             # Metadata; not enforced by OSS
---

# --- Body: Chain configurations ---
chains:
  ethereum:
    chain_id: 1
    providers:
      - id: "my_provider"
        url: "https://..."
```

**Frontmatter fields:**

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | Human-readable profile name |
| `slug` | string | Yes | URL-safe identifier. Must be unique across profiles |
| `rps_limit` | integer | No | Maximum RPS offered by dashboard tester controls (default: 100) |
| `burst_limit` | integer | No | Profile metadata (default: 500); no OSS ingress enforcement |

OSS does not authenticate clients or enforce per-client request quotas. Configure authentication and inbound rate limiting at your reverse proxy. Provider quota and circuit-breaker backoff are separate routing controls.

Unknown YAML fields and invalid types are rejected. Use booleans (`false`), not quoted strings (`"false"`). A failed reload keeps the previous active configuration. Errors identify the field without printing credential values.

Profile slugs must match their `.yml` filenames. Files beginning with `_` or `.` are skipped. Keep a `public.yml` profile: routes without a profile use `public`, and it is required at startup. `unlisted: true` hides a profile from the selector; its endpoints remain accessible.

## Chain Configuration

Each chain is a key under `chains:` with the following structure:

```yaml
chains:
  ethereum:
    chain_id: 1
    name: "Ethereum Mainnet"
    block_time_ms: 12000

    monitoring:
      probe_interval_ms: 12000
      lag_alert_threshold_blocks: 5


    websocket:
      subscribe_new_heads: true
      new_heads_timeout_ms: 35000
      failover:
        max_backfill_blocks: 100
        backfill_timeout_ms: 30000

    ui-topology:
      color: "#627EEA"
      size: xl

    providers:
      - id: "ethereum_drpc"
        # ...
```

### Chain Fields

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `chain_id` | integer | Yes | EIP-155 chain ID |
| `name` | string | No | Display name (defaults to chain key) |
| `head_policy` | string | No | `off` (default), `local` (one running instance), or `global` ([durable fleet setup](BLOCK_CONTINUITY_OPERATIONS.md)). Covers block choice, not automatic pinning of state reads. |
| `verify_logs` | string | No | `off` (default) or `full`, which checks `eth_getLogs` answers against block evidence. See [Log verification](#log-verification). |
| `block_time_ms` | integer | No | Average block time in milliseconds. Head comparison uses it to credit observations and size the head band and reference window, and with `head_policy` on it sets the floor lifetime (2 s plus one block time). Without it, all of these use the value for the chain ID in the copy of `config/profiles/public.yml` that Lasso was built with (a `public.yml` edited or mounted later does not change it), or 12000 for a chain Lasso does not ship. In that last case a chain with at least two upstreams gets a warning, logged when the node first publishes the chain and again after its configuration changes or the node restarts. An explicit value always wins. Head-poll intervals and observation freshness read only this field, never the shipped value. See [Head freshness](ROUTING.md#head-freshness). |

### Log verification

`verify_logs` is `off` by default. Each profile sets the level per chain, and no bundled profile
turns it on. With `full`, Lasso checks client `eth_getLogs` requests whose filter names one block hash,
or an inclusive numeric range of one or two blocks, against those blocks' headers and receipts.
Wider ranges and Lasso's own reads are never checked.

`verified` means the logs match the block's receipts and two providers run by different operators, as far as their addresses show, named that block, or the caller named it by hash. It doesn't mean every provider was asked, or that the block is final: near the tip, two providers can both be on a block that is later replaced.

A first answer with no logs for a numbered block whose receipts hold a matching one gives the client a
retryable error, since Lasso can't tell whether the answer left them out or the block was replaced.
The same error ends a request when a later provider has logs for a block where the answer being held has
none, and the two can't be settled. A retry can give the same error.

Evidence reads count against your provider plans, and an answer can wait up to 500 ms for them.
[Log verification](LOG_VERIFICATION.md) says what each verdict means, how Lasso tells operators
apart, and the limits; [Log evidence check](ARCHITECTURE.md#log-evidence-check) says how evidence
is read.

### HTTP chain identity

The configured `chain_id` is the expected identity of every provider on that
chain. A background HTTP `eth_chainId` probe that returns a readable, different
chain ID rejects the provider. An empty, null or malformed answer is an ordinary
probe failure and leaves identity as it was. Once observed, a rejection blocks the
provider's HTTP and WebSocket dispatch even while its circuits are closed; requests
can fail over to another eligible route.
A later matching probe clears the identity rejection without resetting circuit
state. Transport errors, rate limits, and JSON-RPC errors cannot clear it.
While a provider is rejected, Lasso rechecks its identity every 5 minutes, or at
its `chain_identity_interval_ms` when that is shorter. This one check runs even
when periodic identity probes are off (`background_observations: false`, a
reserved provider or a small request budget): a refused provider sends nothing,
so no timed-out request would ask for a probe, and without the recheck the
refusal could not end. It costs at most about 290 `eth_chainId` calls a day per
rejected provider.

Identity observations are local to the physical endpoint (chain, URLs, and
authentication). Rejection survives unrelated configuration changes; stale probe
completions cannot clear it. A changed or newly configured endpoint has no identity
verdict and keeps normal admission behavior until observed. This is protection
against observed misconfiguration, not mandatory verification before first use.
The probe runs over HTTP, and its rejection also refuses a separate WebSocket URL
that serves the right chain, since a refused read is safer than a wrong answer. A
matching HTTP probe does not verify a separate WebSocket URL.

A provider that switches to a different chain while Lasso is running is caught
at its next identity probe: the scheduled one every `chain_identity_interval_ms`
(30 minutes by default), or sooner if a routed request to it times out and
schedules one. A switch to a taller chain is caught sooner. Lasso compares each
HTTP head it polls from a provider with the provider's last polled head, credited
with the blocks the chain made (from `block_time_ms`) since that head was first
seen, and with every other provider's fresh head on the chain (observed within
`monitoring.evidence_freshness_ms`) whose identity is not rejected. A head more
than an hour of blocks above the first, or above all of the second, asks for an identity probe at once,
without the spacing that follows a due probe. Heads that client reads report
never stand in for the provider's last polled head. Nothing else changes: the
head counts and the provider keeps its place until the probe answers.

A switch is stopped within one HTTP head poll plus the check. The next poll
comes within `http_heads_interval_ms` (by default `max(2 × block_time_ms, 5 s)`),
or, while the provider's `newHeads` evidence is fresh, within
`http_backup_interval_ms` (three times the normal interval when unset, and a
minute on chains created with current defaults). With
`http_backup_interval_ms: 0` and fresh `newHeads` evidence there is no early
check, only the scheduled one. The check
normally answers in under a second, up to the 5 s probe timeout, and still waits
for the probe coordinator's 2 s floor between probes of a provider, its failure
backoff and any rate-limit cooldown.

A different chain rejects the provider as above. A matching chain is not asked
about its peers again until one of its heads is no higher than a peer's; a
further jump of more than an hour above its own last head asks again. A probe
without a verdict (a rate limit, an error or a timeout) is asked again at the
provider's next far head, paced by the probe backoff. A provider back from an
outage is credited with the blocks made meanwhile. A switch to a shorter chain needs no
probe: the provider reads as lagging and its peers serve the head. With
`chain_identity_interval_ms: 0` scheduled probes stop, but a far head still asks.

Limits:

- Only HTTP polls are checked; a `newHeads` head does not trigger the check. A
  rejection stops the provider's HTTP and WebSocket reads and its HTTP head
  polls, keeps its `newHeads` head out of head rounds and the head snapshot, and
  starts a new upstream subscription on another provider. Subscriptions already
  running on the provider stay there, and a subscription's failover can still
  choose it.
- Until the check answers, the head counts. In a profile with two
  head-observing upstreams, a taller wrong chain sets the mark the other is
  measured against, so Lasso treats the right provider as behind and can send
  `latest` reads to the wrong chain. With three or more, a head more than the
  agreement band (at most 20 blocks) above their lower median cannot set the mark.
- A right chain can be checked again and again: a provider catching up over
  several polls asks at each far step; a chain
  much faster than its `block_time_ms`, polled every minute while `newHeads` is
  fresh, asks every other poll; and a provider whose head flaps to `0x0` and back
  is compared with its peers again at each return.
- A far-ahead provider whose `eth_chainId` keeps failing is probed about every
  30 s, and each failure counts toward its health, so it reads as unhealthy
  after about a minute.
- Under `head_policy: local`, a tall block served before the check raises the
  profile's floor; after the rejection it gives way to a younger head once its
  block is older than the agreement window (2 s) plus one block time.
- After a rejection, the healthy providers' lags measured against the tall head
  stay until they go stale, which reorders reads but refuses none.
- Behind a gateway that balances across backends, the probe can reach a backend
  on the right chain and verify while reads reach one on another chain; Lasso
  cannot tell them apart.
- A client that read the wrong chain's higher `latest` before the check may keep
  waiting for that height until the client restarts.

A shorter `chain_identity_interval_ms` narrows the scheduled window at the cost
of one `eth_chainId` call per upstream per interval: 48 a day at the default, 288
a day at 5 minutes, plus any probes that request timeouts or far heads ask for.

### Monitoring

Controls probe frequency and the dashboard lag status threshold. Shared upstreams use the shortest configured probe interval across profiles; HTTP polling slows while WebSocket block updates are active.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `probe_interval_ms` | integer | `max(2 * block_time_ms, 5000)`, or 12000 without `block_time_ms` | Legacy fallback for the HTTP head-poll interval. |
| `lag_alert_threshold_blocks` | integer | 3 | Dashboard lag status threshold for qualified profile-scoped transport evidence; this setting does not emit lag warning logs. |
| `background_observations` | boolean | true | Enable periodic head polling, chain-identity probes, and configured `newHeads` observation. Client requests remain separate, and a routed request that times out still schedules one probe of that upstream. A provider with a `request_budget` below one request per second, or with `role: reserved`, gets none of this unless its own entry asks; see [Small request budgets](#small-request-budgets). |
| `http_heads_interval_ms` | integer | `probe_interval_ms` | Normal HTTP head-poll interval; `0` disables periodic head polling. A chain polls its upstreams together in one round at the shortest interval its upstreams request, and each upstream polls in the rounds where its own interval is due. An upstream fed by `newHeads` answers each round with its latest head instead of polling. |
| `http_backup_interval_ms` | integer | 3 × normal interval | HTTP head-poll interval while WebSocket head evidence is fresh; `0` disables backup polling. |
| `chain_identity_interval_ms` | integer | 1800000 (30 min) | Interval for `eth_chainId` probes; `0` disables periodic identity probes. A routed request that times out still schedules one probe of its upstream, so liveness does not wait for this interval. |
| `evidence_freshness_ms` | integer | 30000–60000 from block time | Freshness window for retained head evidence. |
| `subscribe_new_heads` | boolean | WebSocket setting | Override automatic `newHeads` observation for the chain. |

Routed client `eth_blockNumber` and `eth_getBlockByNumber("latest")` responses
are head observations for the transport that served them. An `eth_blockNumber`
answer counts whenever it is higher than that transport's last observation; a
`latest` block response is sampled at most every 250 ms per transport. A provider
with background observations off keeps head evidence while it serves those reads.

The new intervals accept `0` to disable that activity, or at least 1000 ms. When profiles share a physical upstream, Core uses the shortest positive interval requested by an enabled reference. A disabled reference does not turn off another profile's observations. After a YAML reload, the worker applies the new demand without restarting client requests.

#### Small request budgets

A head poll every 12 s alone spends a budget of five requests a minute, leaving
nothing for client requests. So a provider entry whose own `request_budget`
declares `requests_per_second` below 1 gets no periodic head polls, no
chain-identity probes and no `newHeads` observation, whatever the chain's
`monitoring` defaults say. Only settings written on that provider entry bring
work back:

| Written on the provider entry | Effect |
|-------------------------------|--------|
| `background_observations: true`, at provider level or in `observation_overrides` | All background observation, at the resolved intervals, as for any other provider |
| A positive `observation_overrides.http_heads_interval_ms`, or the legacy `block_poll_interval_ms` | Head work: HTTP head polls at that interval, backup polling, and `newHeads` observation if the chain or provider enables it. A legacy interval is never shorter than the chain's `probe_interval_ms` |
| `subscribe_new_heads: true`, at provider level or in `observation_overrides` | The same head work, with HTTP polls at the resolved head interval |
| A positive `observation_overrides.chain_identity_interval_ms`, or the legacy provider `chain_identity_interval_ms` | Chain-identity probes at that interval. A legacy interval is never shorter than the chain's `probe_interval_ms` |

Head settings never bring identity probes back, and an identity interval never
brings head work back. Chain-level `monitoring.background_observations: false`
still turns everything off. A budget of exactly 1, or none, keeps the usual
behaviour. The provider still learns its height from the head reads routed to
it, as with `background_observations: false`.

Without a fresh head, such a provider keeps its strategy position for block
reads even while it lags. Its `[]` answer to a numeric-range `eth_getLogs` gets
one extra send to a provider whose fresh head has reached `toBlock`, while
`toBlock` is within the [agreement band](ROUTING.md#head-freshness) of that
head; an empty answer for an older range stands, so history reads stay at one
request.

A routed request that times out still schedules one probe of that upstream. The
probe draws on the same budget: it is sent when a token is available and
skipped when the budget is spent, without counting as a provider failure.

The rule reads each reference's own declaration. When several profiles share
the upstream, a reference without a `request_budget` inherits the shared bucket
but not this default, so it keeps observing and its polls and probes spend the
budget another profile declared. Declare the same budget on every reference, or
set `background_observations: false` on the others, to keep the upstream idle.

### WebSocket

Controls upstream WebSocket subscription behavior.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `subscribe_new_heads` | boolean | true | Enable `newHeads` block tracking and eligibility for client `newHeads` subscriptions |
| `new_heads_timeout_ms` | integer | 42000 | Timeout before marking subscription stale (~3x block time) |
| `failover.max_backfill_blocks` | integer | 100 | Minimum block allowance during subscription failover; fast chains may expand to cover the recovery horizon |
| `failover.backfill_timeout_ms` | integer | 30000 | Timeout for backfill HTTP requests |

Failover limits are captured from the active profile at the beginning of each recovery, including after YAML reload. An in-progress recovery keeps its captured limits. The effective block allowance is the greater of `max_backfill_blocks` and the blocks expected during one backfill-timeout horizon, with time-derived expansion capped at 2048 blocks. The backfill timeout is also bounded by the overall 30-second recovery deadline. Gaps beyond the effective allowance terminate continuity rather than silently skipping missing blocks. A replacement upstream behind the last head or log the client received is not spliced in early: Lasso drops its older heads, waits for it to reach that height, and resumes once the block it serves there has the hash the client already received. A different hash at that height is replayed as a reorg. The wait ends at the backfill timeout or the recovery deadline, whichever comes first, and a replacement that never catches up closes the subscription with code `1011`.

After a `logs` replacement confirms its subscription, Lasso reads that upstream's head once with one `eth_blockNumber` request over its WebSocket, within that method's own request deadline. The subscription delivers every block above that head, so the head, raised to the last delivered block and to the highest block of any event dropped from a replacement attempt that failed, is a fixed boundary where replay ends; it stays the boundary when backfill moves to another HTTP source. When the read fails, times out or returns no block number, replay ends at the HTTP source's head once it reaches those blocks. A replay that then holds a log event, addition or removal, above the HTTP head it replayed to runs once more from the same first block through the whole block of the highest such event, which stands in for the replacement's head. A `newHeads` replacement makes no such read: its replay ends at the HTTP source's head once it reaches those blocks, and the heads it holds above that head link to it or fill a height gap as below. Lasso waits for the HTTP source to reach the boundary, then replays from the last delivered block through it. Heads and logs the replacement announces meanwhile are held and merged once after replay through the same duplicate suppression; they don't move the boundary. A held head past a height gap above the replayed head makes Lasso replay the missing heights by number from HTTP, through at least the block below it, and then merge the rest, without spending a recovery attempt. A held head that doesn't link by parent hash to the replayed head below it starts a repair that spends one. A held head at a height already merged, replayed or held, is dropped when its hash matches and starts a repair that spends one when it differs. A `logs` stream that has delivered no log replays from the first head the HTTP source reports during that replacement attempt, or from the effective block allowance below the boundary when that first head is lower. A repair of a reorg on the stream's own upstream keeps its subscription, so it ends replay at the HTTP source's head, which must reach the highest block of the events that revealed the reorg. Logs among those events are held and merged after replay, since HTTP may not serve their branch yet, including when recovery moves to another provider; heads are read again from HTTP.

Log replay fetches its range in one `eth_getLogs` request. When the upstream refuses that range as too wide, including a plan restriction that names a block range, Lasso fetches it in halves, halving again whatever is still refused, under the same recovery deadline. The halves together may hold no more response bytes than one `eth_getLogs` response (`LASSO_UPSTREAM_RESPONSE_BYTE_LIMIT`, 16 MiB by default); past that, replay fails as one oversized response would. Each half's raw response counts on its own, envelope included, so a split result can reach the cap slightly before one combined response would. Every log response stays charged to the node's upstream response-byte admission until replay has handed its logs to the subscription, or discarded them. Lasso reads the hash of the range's last block before the halves and again after them, and uses the halves only when both reads return the same hash. A changed hash fetches the whole range again at once. A missing block, as when a tip reorg shortens the chain, makes recovery wait 100 ms and then for the HTTP source to reach the boundary again before replaying the same range. Both repeat until the recovery deadline, and replay stays subject to the buffer, byte, history and ingress limits below. These limits apply:

- If the HTTP source doesn't reach a `logs` replacement's head before the recovery deadline, the subscription closes with `1011` rather than skip the logs between the two. The `[:lasso, :subs, :failover, :degraded]` telemetry event reports that close with reason `boundary_unreached`, and other closes at the recovery deadline with `recovery_deadline`. The reason records that the close came while recovery waited at the boundary before replay sent anything, so a source that reaches the boundary and then stalls on its `eth_getLogs` replay also reports `boundary_unreached`.
- A source that reports a block before it serves that block's logs can answer `eth_getLogs` for it with no logs, and replay then misses those logs without closing the subscription.
- Replay starts at the block of the last log the stream delivered, not at the block where its upstream dropped. A `logs` stream whose last log is more blocks back than the effective allowance therefore closes with `1011` at a failover, however short the outage, so a filter that rarely matches can close at every failover.
- A `logs` stream that has delivered no log can miss logs from before the first head the HTTP source reports, and a replacement attempt that fails starts the next one from that attempt's own first head.
- A reorg of blocks at or below the replayed head after replay read them shows when the next held head doesn't link. The repair spends a recovery attempt, so a replacement that keeps doing it exhausts the budget and closes the subscription with `1011`.
- A `logs` replacement whose socket reports no head, and that holds no log above the HTTP head it replayed to when replay ends, can miss logs between the HTTP source's head and the block where its subscription began.
- Held logs at or below the boundary are merged too, so a removal the replacement sent after replay read its block still reaches the client.
- A reorg that leaves a split range's last block with the same hash at both reads, by moving the chain away and back between them, can mix branches across the halves.
- Reconciling against retained history can replay a fork log's addition and removal that recovery already holds. Clients that apply additions and removals idempotently in arrival order end in the same state.

Log delivery is not exactly-once. Lasso suppresses a repeated addition while that log is still in active history, which covers the effective `failover.max_backfill_blocks` window (100 blocks by default, wider on fast chains) and holds at most 4,096 logs. It suppresses a repeated identity while it is in a cache of the 256 most recently seen `{blockHash, logIndex, removed}` identities, whose entries expire after 30 seconds. Outside both, a repeat can be delivered again. A log whose block leaves and rejoins the canonical chain is delivered again as a new addition, even inside them. Apply additions and removals idempotently, in arrival order for each log, rather than discarding every identity you have seen, because a re-added log is valid. If more than 4,096 logs fall inside the window, recovery closes the subscription with code `1011` until they age out.

Logs are not dropped by height: during or after failover, a log from below the last delivered block can arrive after it, so sort by block number and log index if you need block order. A removal announced only by a replacement that fails mid-recovery is lost when replay cannot rebuild it from active history, for example when its block is older than that history.

RPC socket notifications also have a node-local
delivery bound: 16 MiB and 32 queued notifications per client, within 128 MiB
across the node. A client that cannot keep up loses its subscription and its
WebSocket closes with code `1013`; the `[:lasso, :stream, :slow_consumer]`
telemetry event names the reason. Reservations are reclaimed when a socket
dies. These are runtime defaults, not profile YAML settings. Connected-reorg
repair remains tracked under [issue #186](https://github.com/jaxernst/lasso-rpc/issues/186).

Lasso also admits incoming upstream frames and instance fanout
before they enter recipient mailboxes. The node-local ingress envelope is
128 MiB, with 32 MiB and 128 queued messages per recipient. Exhaustion
invalidates only the affected subscriptions, which recover through the continuity
path or close with code `1011` on continuity failure. Unrelated RPC requests
and subscriptions retain their shared upstream connection. RPC responses apply
backpressure while the connection owner drains its mailbox. The pool-to-coordinator
mailbox uses the same envelope. If
its reservation fails, the affected pool key stops delivering and its clients
receive a continuity failure. Coordinator-to-client fanout uses the same
envelope; exhaustion terminates continuity without advancing the stream marker.
Backfill events use the same ingress envelope. The backfill owner waits for
each coordinator acknowledgement within the recovery deadline, and admission
failure or a missed acknowledgement terminates recovery rather than reporting
success for an undelivered event. Live events buffered during recovery have a
100-event count limit and also reserve from the 16 MiB per-stream and 128 MiB
node continuity envelope, with a 4 MiB per-event limit. Exhaustion terminates
continuity and releases the reservation. Recent heads and logs are retained
within the effective replay horizon and charged to the same per-stream and node
continuity envelope. History exhaustion terminates downstream continuity and
releases its reservation. Connected-reorg repair remains under issue #186, so
these defaults do not establish full streaming continuity qualification.

### UI Topology

Dashboard visualization settings.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `color` | string | - | Hex color for the chain node in the dashboard topology |
| `size` | string | `md` | Node size: `sm`, `md`, `lg`, `xl` |

## Provider Configuration

Each provider is an entry in a chain's `providers` list.

```yaml
providers:
  - id: "ethereum_drpc"
    name: "dRPC Ethereum"
    priority: 2
    url: "https://eth.drpc.org"
    ws_url: "wss://eth.drpc.org"
    subscribe_new_heads: true
    capabilities:
      limits:
        max_block_range: 100
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `id` | string | Yes | Unique provider identifier within the chain |
| `name` | string | No | Display name (defaults to `id`) |
| `priority` | integer | No | Lower = higher priority. Used by `:priority` strategy and as tiebreaker |
| `url` | string | Yes* | HTTP RPC endpoint URL |
| `ws_url` | string | No | WebSocket RPC endpoint URL. Required for subscriptions |
| `subscribe_new_heads` | boolean | No | Override chain-level `subscribe_new_heads` for this provider |
| `request_budget` | map | No | Per-node outbound JSON-RPC token bucket: `requests_per_second` is a number from 1/86400 (one request a day) to 1000000, such as `5` or `0.0833` (one request every 12 s); optional `burst` is an integer from 1 to 1000000 and defaults to the rate rounded up. Values outside these bounds fail the load or reload with an error naming the field. Shared by HTTP, WebSocket, client attempts and background work; omitted means unlimited unless another reference to the same upstream declares a budget. Below one request per second, this reference gets no background observations by default; see [Small request budgets](#small-request-budgets) |
| `background_observations` | boolean | No | `false` removes this provider reference's periodic identity checks, block-height polls, and `newHeads` demand (default: true). Shared upstreams may still observe for another enabled reference; client requests and subscriptions remain available, and a routed request that times out still schedules one probe of that upstream |
| `observation_overrides` | map | No | Sparse per-provider overrides for `background_observations`, `subscribe_new_heads`, and the HTTP head, backup, and chain-identity intervals |
| `capabilities` | map | No | Provider capabilities (see Capabilities below) |
| `sharing_mode` | string | No | `auto` shares identical upstream runtime; `isolated` separates it by profile |
| `api_key` | string | No | Sends `Authorization: Bearer <value>` |
| `headers` | map | No | HTTP request and WebSocket handshake headers, overriding defaults |
| `auth_headers` | map | No | Headers with precedence over `headers` and `api_key` |

*At least one of `url` or `ws_url` is required. WebSocket-only providers are supported; omit `url` rather than setting it to null in YAML.

`observation_overrides` is sparse: an omitted field keeps the provider's legacy preference, then the chain setting. An explicit override wins. The chain-wide `background_observations: false` switch still disables periodic work for that chain reference.

### Outbound request budget

```yaml
providers:
  - id: metered
    url: https://rpc.example.com/${RPC_KEY}
    request_budget:
      requests_per_second: 3
      burst: 20
```

A bucket starts full, refills continuously, and admits at most `burst +
requests_per_second * elapsed_seconds` requests over an interval. This is a
sustained-rate/burst allowance, not a fixed or rolling one-second window.
One outbound JSON-RPC item costs one token: every HTTP attempt (including
retry/fallback), WebSocket request, subscribe/resubscribe/unsubscribe, head
poll and identity observation. Incoming subscription notifications, WebSocket
upgrades, and protocol ping/pong/close frames cost nothing. An admitted attempt
keeps its charge if cancelled or failed before sending; tokens are not refunded.

The bucket is shared across profiles and transports with the same canonical
upstream identity (chain, normalized HTTP and WS URLs, authentication), even
with `sharing_mode: isolated`. An omitted declaration inherits another
reference's explicit budget. Conflicting explicit budgets reject startup or
reload without replacing the active configuration. Different endpoint identities
and different nodes have separate buckets; this is not an account-wide quota.
Unchanged reloads reuse the bucket; a changed budget or node restart starts a
fresh bucket. Removing all declarations disables enforcement.

A spent budget skips dispatch and tries another eligible provider within the
ordinary routing and transaction-provider boundaries. Background work skips
that tick. Refusals do not open circuits, create learned cooldowns, or count as
provider failures. If every eligible route is budget-refused, JSON-RPC returns
`-32005` with `data.reason: "upstream_request_budget_exhausted"` and
`data.retry_after_ms` for the earliest refill. Mixed failures retain the ordinary
error rules, including log-range advice. Opt-in `lasso_meta.budget_refusals`
identifies refused provider/transport routes separately from dispatched attempts.
Provider details show this node's rate/burst and admitted/refused totals per
upstream. Counts reset with a fresh bucket.

## Environment Variable Substitution

Provider URLs also accept percent-encoded Basic credentials (`https://user:password@host/rpc` or `wss://user:password@host/ws`); a username alone sends an empty password. Credentials apply only to that URL and cannot be combined with an explicit Authorization header (including `auth_headers`) or `api_key`.

Provider URLs support `${ENV_VAR}` substitution. Unresolved variables reject a profile at startup or reload. Substitution also applies to `api_key`, `headers`, and `auth_headers`.

```yaml
providers:
  - id: "alchemy_ethereum"
    url: "https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
    ws_url: "wss://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
```

## Routing Strategies

Strategies control how providers are selected for each request. Set via URL path segment.

| Strategy | URL Slug | Description |
|----------|----------|-------------|
| **Priority** | `/rpc/priority/:chain` | Select by `priority` field (lowest first) |
| **Fastest** | `/rpc/fastest/:chain` | Lowest recent mean latency among reliability-qualified upstreams |
| **Load Balanced** | `/rpc/load-balanced/:chain` | Randomized order with a bounded distinct-instance first pass for replay-safe fallback |
| **Balanced Fast** | `/rpc/balanced-fast/:chain` | Weighted permutation over each reliable provider's best latency evidence |

### When to Use Each Strategy

**Priority** — Predictable routing order. Use when you have a preferred provider (e.g., your own node) with public providers as fallback.

**Fastest** — Optimal latency among upstreams with qualified recent evidence. It never ranks from lifetime averages. If none qualifies, all live candidates remain available and the engine emits an explicit degradation.

**Load Balanced** — Randomized ordering with health-aware tiering, deferring routes
whose recent failure rate is clearly worse than their peers' until they recover. For replay-safe
fallback, distinct physical instances receive a bounded first pass before sibling
transports within a tier. It does not guarantee exact shares, capacity-aware
balancing, or independent operators. See [Routing](ROUTING.md#load-balanced)
for the dispatch-budget and recovered-head-preference boundaries.

For upgrades from v0.5.1, rename `LW_BETA` to `BALANCED_FAST_BETA` (application key `:balanced_fast_beta`); the old variable is no longer read, and startup logs a warning when it is set. Existing `latency-weighted` URLs and `strategy` values remain permanent aliases.

**Balanced Fast** — Weighted random ordering of reliable upstreams by their best latency evidence: client samples in the method family, else the same family's system prior. An upstream without current latency evidence follows the measured ones, and a [stale-route hedge](ROUTING.md#stale-route-hedge) beside a client read measures it again; upstreams with recent failures come last. It sits between load-balanced and fastest: load stays spread while the quickest providers receive more of it. See [balanced fast](ROUTING.md#balanced-fast). `latency-weighted` is an alias.

### Health-Based Tiering

All strategies are subject to health-based tiering after initial ranking. The pipeline reorders providers into 4 tiers based on circuit breaker state and rate limit status:

1. **Tier 1**: Closed circuit + not rate-limited (preferred)
2. **Tier 2**: Half-open circuit + not rate-limited
3. **Tier 3**: Closed circuit + rate-limited
4. **Tier 4**: Half-open circuit + rate-limited

Open-circuit providers are excluded entirely. Within each tier, the strategy's ranking is preserved; load-balanced replay-safe fallback gives distinct physical instances a first pass before alternate transports, subject to the cursor's candidate bound and explicit recovered-head preference. See [load-balanced semantics](ROUTING.md#load-balanced) for limits and tradeoffs.

Exception: a connection-class HTTP circuit in half-open with its lease free and no rate limit keeps its ordinary strategy ranking instead of being deferred behind closed circuits.

This ensures healthy providers receive traffic first while allowing recovering providers to gradually reintegrate. See [ROUTING.md](ROUTING.md#health-based-tiering) for detailed behavior and examples.

### Provider Override

Route directly to a specific provider, bypassing strategy selection:

```
POST /rpc/provider/:provider_id/:chain
```

## Provider Capabilities

Capabilities declare what a provider supports and its limits. Validated at boot time.

```yaml
capabilities:
  unsupported_categories: [debug, trace]
  limits:
    max_block_range: 10000
    history_from: {state: {age: 1000}, logs: genesis}
  error_rules:
    - code: 35
      category: capability_violation
    - message_contains: "timeout on the free tier"
      category: rate_limit
```

| Field | Type | Description |
|-------|------|-------------|
| `unsupported_categories` | list | Method categories this provider doesn't support (e.g., `debug`, `trace`) |
| `unsupported_methods` | list | Specific methods this provider doesn't support |
| `limits.max_block_range` | integer | Max block range for `eth_getLogs` |
| `limits.history_from` | depth or map | Earliest available history for each declared resource |
| `error_rules` | list | Provider-specific error classification overrides (first match wins) |

When `capabilities` is omitted, defaults to permissive (only `local_only` methods blocked, no limits).

Unsupported methods and categories and declared limits keep a provider out of
every request they rule out. When they rule out every candidate, Lasso refuses
the request itself without sending it upstream or spending a `request_budget`
token, and the error names the declared fact; see
[declared capabilities](ROUTING.md#declared-capabilities). A wrong declaration
refuses requests the provider could serve, so correct the declaration rather
than relying on a fallback.

`history_from` accepts one depth for every resource, or a map with entries for
`state` (including proofs), `logs`, `blocks` (including receipts), `trace`, and
`debug`. Use `genesis` for full history, `{block: N}` for block N onward,
or `{age: N}` for a window extending N blocks behind the qualified head.

An explicit depth excludes reads known to be older than that depth. For a
block-hash selector, the age is unknown. Within each availability tier,
history ranking defers providers with finite history behind otherwise
equivalent peers with full or undeclared history. An explicit provider pin
still goes first when eligible, including when the pin allows failover. For
an undeclared resource, refusals can move a provider behind its peers.

Existing YAML can still use `selection.archival_threshold`, `archival`, and
`max_block_age` with `block_age_methods`. At config load, an explicit
`history_from` takes precedence for the whole provider. Otherwise,
`archival: false` sets an age limit on every resource using the chain's
`selection.archival_threshold` (default 128 blocks). A true or omitted flag
leaves history undeclared unless a method limit supplies a depth. When
`block_age_methods` covers every legacy method for a resource, the loader
applies `max_block_age` or the chain cutoff, whichever is stricter. Partial
coverage clears even the chain cutoff for that resource and logs a warning
showing how to declare the depth explicitly.

## One-line provider setup

One line sets up every chain an account serves:

```sh
LASSO_PROVIDERS="alchemy://${ALCHEMY_API_KEY},drpc://${DRPC_KEY}"
```

With `LASSO_PROVIDERS` set, the public profile, which the default routes such as `/rpc/base` use, serves only the providers it names, on every chain each one serves. Add `public` to the list to keep the shipped free providers too. The providers the public profile file lists are not used; Lasso logs a warning at load, and `check-config` prints it, naming the ids it leaves out that the shipped public profile doesn't have, such as your own node. Unset or blank, nothing changes.

A profile file takes the same line as a top-level `providers` list, next to `chains`. An entry can be a mapping with `url` and `only` to choose its chains:

```yaml
---
name: Keyed
slug: keyed
---
providers:
  - url: alchemy://${ALCHEMY_API_KEY}
    only: [base, ethereum]
  - infura://${INFURA_API_KEY}
  - public
chains:
  base:
    block_time_ms: 2000          # your own chain settings win
    providers:
      - id: my_node              # and so do your own providers
        url: http://my-node:8545
        priority: 0
```

In a one-line YAML list, quote entries that use `${...}`, since YAML reads an unquoted `{` there as the start of a mapping: `providers: ["alchemy://${ALCHEMY_API_KEY}"]`.

The line becomes ordinary provider entries when the profile loads, and again on every reload. A reload keeps the `LASSO_PROVIDERS` the node started with, so restart the node after changing it; `check-config` reads the variable from the shell it runs in.

The line expands by these rules:

- Each entry adds a provider named after it, such as `alchemy`, on each chain. Priority follows the order of the list, from 1 on each chain, and `public` adds the free providers in their shipped order. A hand-written provider without a `priority` ranks after the line's. The priority strategy uses it (see [Priority routing](ROUTING.md#priority)); other strategies choose as they do for any provider.
- Providers are matched to a chain by its chain id. A chain the profile writes with a `chain_id` gets the line's providers for that id, under its own name; without one, it takes the id of the shipped chain with its name. The line adds a chain of its own only when the profile writes no chain with that id or name. Two networks that share an id can't be told apart: a profile's Wanchain Testnet, which uses HyperEVM's 999, would get the line's HyperEVM providers, so give each entry an `only` list without `hyperevm` there.
- Chain settings, such as `chain_id`, block time, monitoring and WebSocket settings, come from the shipped chain with that id. A chain the profile writes keeps its own settings over them, and a provider with the same `id` replaces the line's.
- The line fills in no `capabilities` or `request_budget`. Declared limits refuse requests no provider can serve, and a provider's published limits depend on the account's plan.
- `lasso check-config --expand` prints each profile's chains with the line expanded, endpoints cut to their scheme and host, and keys, headers and `api_key` values replaced by `<redacted>`.

The address with the key reaches the HTTP client, so a handler attached to Finch's own telemetry sees full addresses, as it does for hand-written providers.

### Sleeping chains

A chain whose providers all come from the line sleeps until a client needs it: every chain `LASSO_PROVIDERS` sets up, and a profile's chains that list no providers of their own. A chain written in a profile with its own providers never sleeps. Asleep, the chain gets no block checks, chain identity checks or `newHeads`, and holds no WebSocket connection to its providers unless an awake chain uses the same upstream, so one key on many chains spends its plan and its connections only where it's used. Readiness stays ready, and the dashboard shows the chain as asleep. For 15 seconds after a wake, readiness stays ready while the first block checks run, then reports as for any chain. The first request or subscription wakes it: the request is routed at once over HTTP, and the checks and WebSocket connections start alongside it. A subscription that wakes the chain waits for the connection, as on a chain that has just started; other wakes spread their connections over the first few seconds. The dashboard, metrics, readiness checks, `check-config` and `eth_chainId`, which Lasso answers itself, don't wake it. A chain goes back to sleep after 30 quiet minutes: no request running or arriving and no client subscription open, counted from the last request or the last subscription's close. Heights seen before a sleep are forgotten when the chain falls asleep, unless an awake chain shares the upstream, so none counts as fresh after it wakes; a provider's rest and a used-up allowance are kept. For the first moments after a chain wakes, Lasso can't tell which provider is behind.

Errors name the entry by its position, such as `LASSO_PROVIDERS[2]` or `profile.keyed.providers[1].only[2]`, and never print its text: an unknown provider (with the known names), an empty key, a key under 16 characters or made only of letters and `-`, `_` or `.` (Lasso couldn't hide it), a chain the provider doesn't serve, a provider listed twice, or an unresolved `${VAR}`. A key is percent-encoded into the address, so `/`, `+` and other reserved characters are safe.

With a Chainstack multichain auth token, each chain needs a node attached to the token's endpoint; a chain without one answers `401`.

Each provider covers the chains below with one key. A chain or WebSocket address is listed only when it is shown in the provider's docs or listed there under an address pattern they document; `lib/lasso/config/provider_table.ex` records the pages and the date they were read. Providers that issue one address per endpoint, such as QuickNode, keep a hand-written entry.

Beyond the 12 chains of the shipped public profile, a line also sets up the chains in `config/line_chains.yml`: polygon, avalanche, linea, monad, mantle, plasma, sonic, berachain, hyperevm, etherlink, megaeth, arc, ronin, plume, pharos, abstract, adi, anime, apechain, bob, boba, celo, citrea, flow, frax, gensyn, gnosis, ink, lens, metis, mode, opbnb, rise, rootstock, sei, shape, soneium, stable, story, zksync, zora, astar, and the testnets bsc-testnet, polygon-amoy, avalanche-fuji, abstract-testnet, adi-testnet, alpen-testnet, arc-testnet, berachain-bepolia, bob-sepolia, boba-sepolia, celo-sepolia, citrea-testnet, ethereum-hoodi, flow-testnet, gnosis-chiado, hyperevm-testnet, ink-sepolia, lens-sepolia, linea-sepolia, mantle-sepolia, megaeth-testnet, mode-sepolia, monad-testnet, opbnb-testnet, optimism-sepolia, plasma-testnet, rise-testnet, robinhood-testnet, ronin-saigon, rootstock-testnet, sei-testnet, shape-sepolia, soneium-minato, sonic-testnet, stable-testnet, story-aeneid, tempo-moderato, unichain-sepolia, zksync-testnet, zora-sepolia. Lasso ships no free providers for them, so they appear only on a profile whose line names a provider that serves them, never for `public`. Each one's chain id and block time come from the chain's own docs, its block explorer or its block timestamps, recorded in that file. No entry's `block_time_ms` is above 12000: a slower chain, or one that makes blocks only when it has traffic, keeps 12000, with its measured time beside it. A profile that writes one of these chains itself keeps its own settings and providers.

| Name | Chains of the public profile | Other chains | WebSocket |
|------|------------------------------|--------------|-----------|
| `alchemy` | all 12 | polygon, avalanche, linea, monad, mantle, plasma, sonic, berachain, hyperevm, megaeth, arc, ronin, pharos, bsc-testnet, polygon-amoy, avalanche-fuji, abstract, adi, anime, apechain, bob, boba, celo, citrea, flow, frax, gensyn, gnosis, ink, lens, metis, mode, opbnb, rise, rootstock, sei, shape, soneium, stable, story, zksync, zora, astar, abstract-testnet, adi-testnet, alpen-testnet, arc-testnet, berachain-bepolia, bob-sepolia, boba-sepolia, celo-sepolia, citrea-testnet, ethereum-hoodi, flow-testnet, gnosis-chiado, hyperevm-testnet, ink-sepolia, lens-sepolia, linea-sepolia, mantle-sepolia, megaeth-testnet, mode-sepolia, monad-testnet, opbnb-testnet, optimism-sepolia, plasma-testnet, rise-testnet, robinhood-testnet, ronin-saigon, rootstock-testnet, sei-testnet, shape-sepolia, soneium-minato, sonic-testnet, stable-testnet, story-aeneid, tempo-moderato, unichain-sepolia, zksync-testnet, zora-sepolia | all but pharos, polygon-amoy and rootstock-testnet |
| `infura` | ethereum, ethereum-sepolia, base, base-sepolia, arbitrum, arbitrum-sepolia, optimism, bsc, unichain, robinhood | polygon, avalanche, linea, monad, mantle, hyperevm, megaeth, arc, bsc-testnet, polygon-amoy, avalanche-fuji | all but unichain, monad and bsc-testnet |
| `ankr` | ethereum, ethereum-sepolia, base, arbitrum, optimism, bsc, world, robinhood | polygon, avalanche, linea, mantle, plasma, sonic, etherlink, bsc-testnet, polygon-amoy, avalanche-fuji | the 8 of the public profile, and plasma |
| `drpc` | all 12 | the 18 above, and abstract, adi, apechain, bob, boba, celo, frax, gnosis, ink, lens, metis, mode, opbnb, rootstock, sei, soneium, stable, story, zksync, zora, astar, abstract-testnet, alpen-testnet, arc-testnet, berachain-bepolia, celo-sepolia, ethereum-hoodi, gnosis-chiado, hyperevm-testnet, ink-sepolia, lens-sepolia, linea-sepolia, mantle-sepolia, mode-sepolia, monad-testnet, opbnb-testnet, optimism-sepolia, plasma-testnet, robinhood-testnet, rootstock-testnet, sei-testnet, soneium-minato, tempo-moderato, unichain-sepolia, zora-sepolia | all but etherlink, plasma, ronin, bob, boba, opbnb, story, alpen-testnet, berachain-bepolia, plasma-testnet and zora-sepolia |
| `tenderly` | ethereum, ethereum-sepolia, base, base-sepolia, arbitrum, arbitrum-sepolia, optimism, unichain, tempo | polygon, avalanche, linea, monad, mantle, plasma, sonic, megaeth, arc, ronin, polygon-amoy, avalanche-fuji | all |
| `blockpi` | ethereum, ethereum-sepolia, base, base-sepolia, optimism, bsc, unichain, robinhood | polygon, avalanche, linea, monad, mantle, plasma, berachain, hyperevm, etherlink, arc, polygon-amoy | the 8 of the public profile |
| `dwellir` | ethereum, ethereum-sepolia, base, base-sepolia, arbitrum, optimism, bsc, world, tempo, robinhood | polygon, avalanche, linea, monad, mantle, plasma, sonic, berachain, hyperevm, etherlink, megaeth, arc, ronin, bsc-testnet, polygon-amoy | all but avalanche |
| `thirdweb` | ethereum, ethereum-sepolia, base, base-sepolia, arbitrum, arbitrum-sepolia, optimism, bsc, unichain | none | none |
| `chainstack` | ethereum, ethereum-sepolia, base, arbitrum, optimism (multichain auth token) | polygon, avalanche, plasma, hyperevm | ethereum, base |

## Provider Credentials

Use your own provider API keys alongside public providers:

```yaml
chains:
  ethereum:
    chain_id: 1
    providers:
      # Your own node (highest priority)
      - id: "my_erigon"
        url: "http://my-erigon:8545"
        priority: 1

      # Paid provider with your API key
      - id: "alchemy"
        url: "https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
        priority: 2

      # Free public fallback
      - id: "publicnode"
        url: "https://ethereum-rpc.publicnode.com"
        priority: 10
```

### Provider templates

`config/examples/` holds provider-specific profiles. Each keeps the provider at `priority: 1` with keyless public fallbacks at lower priority, copied from `config/profiles/public.yml` with their capabilities and error rules, so rate limits, outages, range limits, and archive reads still have somewhere to fail over. The default `balanced_fast` strategy orders by measured latency and ignores `priority`, so keep the provider primary with the priority strategy. A template copied as its own profile is addressed by its slug: route through `/rpc/profile/<slug>/priority/:chain`, or through `/rpc/profile/<slug>/:chain` after setting the node-wide default `config :lasso, :provider_selection_strategy, :priority`. Unscoped routes such as `/rpc/priority/:chain` use the `public` profile, so they apply only when you merge the template's providers into `public.yml`. See [Priority routing](ROUTING.md#priority).

#### Chainstack

[`config/examples/chainstack.yml`](../config/examples/chainstack.yml) is a profile template for Chainstack Global Nodes on Ethereum, Base, and Arbitrum, with dRPC, PublicNode, Pocket, and thirdweb fallbacks. It uses one [multichain auth token](https://docs.chainstack.com/docs/multichain-api) for every chain, so a single credential covers the whole profile:

1. In the Chainstack console, create a multichain endpoint and attach a Global Node for each chain you keep. Nodes that are not attached answer `401`.
2. Set `CHAINSTACK_MULTICHAIN_TOKEN` to the endpoint's `mt_` token.
3. Copy the template into your profiles directory, or merge its provider entries into an existing profile, and reload.
4. Send requests to `/rpc/profile/chainstack/priority/:chain`. For merged entries, use `/rpc/profile/<slug>/priority/:chain` with the receiving profile's slug, or `/rpc/priority/:chain` for `public`.

```yaml
- id: "ethereum_chainstack"
  priority: 1
  url: "https://ethereum-mainnet.core.chainstack.com/${CHAINSTACK_MULTICHAIN_TOKEN}"
  ws_url: "wss://ethereum-mainnet.core.chainstack.com/${CHAINSTACK_MULTICHAIN_TOKEN}"
```

Other chains use the same token with their `<protocol>-<network>` host, for example `polygon-mainnet` or `ethereum-sepolia`, and need their own fallback providers. Adjust these Chainstack defaults to your plan and nodes:

| Setting | Template value | When to change |
|---------|----------------|----------------|
| `limits.max_block_range` | `100` (Developer plan `eth_getLogs` cap) | Set `10000` on Growth and higher plans |
| `limits.history_from` | Ethereum uses `{age: 128}` and Base uses `{age: 750}` for all resources. Arbitrum uses `{age: 6000}` for blocks, logs and state. | Set each resource to the depth verified for the attached node. Omit unverified resources. |
| `error_rules` | `-32612` → `capability_violation` | Keep: Chainstack returns it for disabled tracers, so the request fails over to another provider when one supports it |

For a Dedicated Node, use the node's own HTTPS and WSS URLs from its connection details; the multichain token works in the same URL position when the node is attached.

## Multiple Profiles

Create separate profiles for different environments or use cases:

```
config/profiles/
├── public.yml       # Included free public providers
├── production.yml   # Credentialed providers + own nodes
└── staging.yml      # Subset for testing
```

The dashboard lists configured profiles and links to this guide. To add a profile, create its YAML file in the profiles directory on each node and reload Lasso. For containers, follow the [deployment instructions](DEPLOYMENT.md#custom-profiles-and-credentials). v0.3.5 supports new profiles reusing connected WebSocket upstreams after reload. On v0.3.4, restart after adding a profile to avoid unavailable subscriptions.

For Core v0.5 and later, validate edited files before applying them to the
running release:

```bash
_build/prod/rel/lasso/bin/lasso check-config
_build/prod/rel/lasso/bin/lasso reload
```

`reload` reaches the running node over Erlang distribution, so start the release
with `RELEASE_COOKIE` set and run `reload` with the same value. `check-config`
needs neither.

From source, run the same commands in the IEx session started with
`iex -S mix phx.server`:

```elixir
Lasso.Operator.Commands.check_config!()
Lasso.Operator.Commands.reload!()
```

`check-config` reads the existing file profiles without changing disk or the
active routes. Both commands exit nonzero on invalid configuration. A rejected
reload keeps the active configuration, but a later cold start cannot recover it
from invalid files. On v0.4.x, use `bin/lasso rpc 'IO.inspect(Lasso.Config.ConfigStore.reload())'`
for reload. After a successful reload, refresh the dashboard. Each node reads
its own files; distribute the same configuration to every node.

Access via URL: `/rpc/profile/:slug/:chain`

```bash
# Included public profile
curl -X POST http://localhost:4000/rpc/ethereum ...

# Production profile
curl -X POST http://localhost:4000/rpc/profile/production/ethereum ...
```

## Application-Level Configuration

Set in `config/runtime.exs` or via environment variables. Application configuration changes require a restart; edits to existing profile YAML use the reload command above:

| Environment Variable | Description | Default |
|---------------------|-------------|---------|
| `LASSO_NODE_ID` | Stable unique node identifier, required in production when Erlang distribution is on | `local` |
| `CLUSTER_DNS_QUERY` | DNS name for cluster node discovery | (disabled) |
| `PHX_HOST` | Hostname for the Phoenix endpoint | `localhost` |
| `PORT` | HTTP port | `4000` |
| `SECRET_KEY_BASE` | Phoenix secret key, required in production when Erlang distribution is on | Generated per boot without distribution |
| `LASSO_OTEL_ENABLED` | Enable optional tracing (`true`, `false`, `1`, or `0`); invalid values fail startup. See [Tracing](TRACING.md). | `false` |
| `LASSO_HTTP_RESPONSE_HEAP_TUNING_ENABLED` | Use a larger short-lived heap while validating completed HTTP upstream responses; useful for CPU-bound, high-concurrency deployments | `false` |
| `LASSO_HTTP_POOL_SIZE` | Maximum HTTP/1 connections per upstream host and pool | `256` |
| `LASSO_HTTP_POOL_COUNT` | Independent Finch pools per upstream host | `1` |
| `LASSO_UPSTREAM_ADMISSION_SHARDS` | Shards for the upstream admission ledger | `32` |
| `LASSO_UPSTREAM_INFLIGHT_NODE_LIMIT` | Maximum concurrent upstream HTTP requests on this node | `512` |
| `LASSO_UPSTREAM_INFLIGHT_ORIGIN_LIMIT` | Maximum concurrent requests to one physical upstream origin | `192` |
| `LASSO_UPSTREAM_INFLIGHT_RESPONSE_BYTE_LIMIT` | Aggregate retained upstream HTTP response budget, in bytes | `134217728` (128 MiB) |
| `LASSO_UPSTREAM_RESPONSE_BYTE_LIMIT` | Maximum upstream HTTP response size, in bytes | `16777216` (16 MiB) |

Upstream HTTP responses are streamed under these limits. The byte budget initially charges twice the received body size to cover a conservative in-memory copy during validation and delivery. Retained JSON-RPC errors also reserve decoded heap and restored response bytes until serialization or discard; a small wire response can therefore exhaust retention capacity if its decoded representation is large. An oversized or compressed response is rejected locally; it does not penalize upstream reliability. The origin limit must be divisible by the shard count, no greater than the node limit or Finch pool capacity. The aggregate byte budget must cover twice the maximum response size. Invalid combinations fail application startup.

### Circuit Breaker Defaults

```elixir
config :lasso, :circuit_breaker,
  failure_threshold: 5,    # Aggregate failure threshold; category thresholds also apply
  recovery_timeout: 1_000  # Cooldown in ms before an open circuit admits one attempt
```

`recovery_timeout` is one flat cooldown, plus up to 5% jitter. It applies after the circuit opens and again after every failed half-open attempt; it does not grow with repeated failures. A provider that stays down therefore takes about one attempt per cooldown from each breaker on each Lasso node. A rate limit never opens the circuit: until its `Retry-After` expires, the provider ranks after every provider that is not rate-limited, and it still serves when no other route remains. One successful half-open attempt closes the circuit. `success_threshold`, `category_recovery_timeouts` and `max_recovery_timeout` have no effect, and Lasso does not warn when they are set.

Circuit settings take effect when provider instances start; restart Lasso after changing application configuration. YAML reload does not restart existing circuit breakers.

### Head recovery scan

For an embedding host only, typically a test harness that drives head observations itself:

```elixir
config :lasso, Lasso.RPC.HeadRecovery, scan: false
```

With the scan off, this node never copies its accepted floors into the recovered-heads table or broadcasts them. Peers stop receiving this node's heights, a restarting peer's repair request goes unanswered, and stale hints are never pruned. The node still merges hints broadcast by peers. Nothing hangs: local head policy only loses the recovered height it would otherwise prefer. Logs, telemetry and diagnostics do not report that the scan is off. The default is `scan: true`; any other key or value fails startup.

### Default Strategy

Routes that name no strategy, such as `/rpc/:chain` and `/ws/rpc/:chain`, use `:balanced_fast`. To change the node-wide default:

```elixir
config :lasso, :provider_selection_strategy, :load_balanced
```

## Learned routing

Four routing effects learned from traffic are enabled by default:

| Environment variable | Default | Accepted values |
| --- | --- | --- |
| `LASSO_PROVIDER_KNOWLEDGE_METHOD_REFUSAL_MODE` | `on` | `on`/`off`, `true`/`false`, `1`/`0`, any case |
| `LASSO_PROVIDER_KNOWLEDGE_HISTORICAL_DEPTH_MODE` | `on` | `on`/`off`, `true`/`false`, `1`/`0`, any case |
| `LASSO_PROVIDER_KNOWLEDGE_SPAN_LIMIT_MODE` | `on` | `on`/`off`, `true`/`false`, `1`/`0`, any case |
| `LASSO_PROVIDER_KNOWLEDGE_FAILURE_RATE_DEFERRAL_MODE` | `on` | `on`/`off`, `true`/`false`, `1`/`0`, any case |

Set a variable to `off` and restart to keep that effect from reordering routes.
Other values fail startup. Disabling an effect does not erase its observations;
inspection remains available. Application configuration uses
`:provider_knowledge_effect_modes`, a map with `:method_refusal`,
`:historical_depth`, `:span_limit` and `:failure_rate_deferral` keys.
Failure-rate deferral is the `load-balanced` weighting described in
[routing](ROUTING.md#load-balanced); off, that strategy shares load equally. Runtime environment values populate
that map at boot. No profile schema or database migration is required.

The quota-exhaustion effect remains off. The four settled effects accept no
`shadow` mode. Knowledge uses node-local memory, no durable knowledge store, and
no background model service.
See [routing](ROUTING.md#learned-provider-limits) for evidence and safety rules.

## Routes and reserved providers

A chain's `routes` say who serves one kind of request, and a provider's
`role: reserved` takes it out of the chain's general pool. A chain that keeps
history only on one provider routes its log reads there:

```yaml
chains:
  ethereum:
    routes:
      eth_getLogs: {only: [archive]}
    providers:
      - id: node
        url: https://node.example
      - id: archive
        url: https://archive.example
```

- A route key is a JSON-RPC method name Lasso knows, or `sends`, which covers
  every request that carries a signed transaction: the registry's send methods
  and unknown methods whose params hold signed bytes. A method's own route
  beats `sends`.
- `only` sends the request to the listed providers, in the order written.
  `prefer` tries them first, in the order written, then the general pool in the
  URL strategy's order.
- A reserved provider serves only the routes that name it. Every other provider
  is in the general pool, which serves requests no route covers.
- A reserved provider gets no head polls, chain-identity probes or `newHeads`
  observation, whatever the chain's `monitoring` defaults say, and its height
  comes from the head reads routed to it. Settings on its own entry bring work
  back as for a [small request budget](#small-request-budgets). HTTP head polls
  go through the router as a pin, so they reach a reserved provider only when an
  `eth_blockNumber` route names it; a `newHeads` subscription does not need one.
- A provider whose declared capabilities refuse a routed request is never sent
  it, and a learned refusal only moves it back.

A load or reload fails, naming the field, on a `routes` value that is not a
mapping, an unknown route key, a route that does not set exactly one of `only`
and `prefer`, an empty list, a provider named twice, a `role` other than
`reserved`, a route naming a provider the chain does not have or one
whose declared capabilities refuse the route's requests, and a reserved
provider no route names, which would serve nothing.

That refusal covers the whole load, not one chain. At startup, a misspelled
provider ID in one route stops every profile from loading, including chains
and profiles that are valid, and Lasso does not start. A hot reload with the
same mistake fails and keeps the current configuration serving. Check a
changed profile with a reload before restarting on it.

Runtime provider changes and chains registered at runtime go through the same
checks; see [runtime provider management](API_REFERENCE.md#runtime-provider-management).

To keep signed transactions on private relays, reserve them and route `sends`
to them, as in [the private-send example](../config/examples/private-sends.yml):

```yaml
    routes:
      sends: {only: [relay_a, relay_b]}
    providers:
      - id: relay_a
        role: reserved
      - id: relay_b
        role: reserved
```

`prefer` instead of `only` lets a send reach the general pool once the relays
are exhausted, within the same deadline and dispatch budget. Relays and their
downstream builders still see every transaction sent to them, and a wallet that
rebroadcasts through another endpoint bypasses the boundary. The general pool
normally broadcasts what it receives to the public mempool.

Reads stay outside a `sends` route. `eth_call` and `eth_estimateGas` send their
calldata to a pool provider, so simulating through Lasso shows that provider
your intent before you sign; simulate locally when that matters. Polling a
private transaction's hash through a pool provider ties the hash to your
connection and timing.

A chain `transactions` block fails to load. Replace
`transactions: {providers: [relay], fallback: none}` with
`routes: {sends: {only: [relay]}}` and `role: reserved` on each listed provider;
`fallback: read_providers` becomes `prefer` in place of `only`. See
[routing](ROUTING.md#routes) for how requests use routes.
