# Lasso RPC Architecture

## System Overview

Elixir/OTP application providing RPC provider orchestration and routing for blockchain applications.

Domain terms are defined in [CONTEXT.md](../CONTEXT.md).

### Core Capabilities

- **Multi-profile isolation**: Independent routing configuration and metrics per profile; profiles that reference the same upstream share its health and circuit breakers
- **Transport-agnostic routing**: Unified pipeline routes across HTTP and WebSocket based on real-time performance
- **Provider orchestration**: Pluggable selection strategies (`:fastest`, `:balanced_fast`, `:load_balanced`, `:priority`)
- **WebSocket subscription management**: Intelligent multiplexing with automatic failover and gap-filling
- **Circuit breaker protection**: Per-provider, per-transport breakers prevent cascade failures
- **Method-specific benchmarking**: Passive latency measurement per-chain, per-method, per-transport
- **Request observability**: Request telemetry with optional client-visible metadata
- **Cluster aggregation**: Optional BEAM clustering for aggregated observability across geo-distributed nodes

## Running Lasso inside a host application

Add `{:lasso, path: "../lasso-rpc"}` to the host's Mix dependencies and add
`:lasso` to the host's `included_applications`. In the host's application
callback, start Lasso's dependencies with
`Application.ensure_all_started(Application.spec(:lasso, :applications))`.
Including `:lasso` lets the host start `Lasso.Supervisor` in its own tree
before its endpoint, bypassing the standalone application callback.
Configure `:lasso` with a `node_id`, an `http_pool: [size: 256, count: 1]`
(or values sized for the host), and a `backend_config` pointing
`Lasso.Config.Backend.File` at a `profiles_dir` that contains a `public`
profile. Lasso starts its own `Lasso.PubSub`. Use one engine per BEAM node.
If the host enables durable block publication, call
`Lasso.BlockPublication.Operator.quiesce_local()` in the host's
`Application.prep_stop/1` to retire the local serving grants before shutdown.
A host that writes the journal itself wraps each write in
`Lasso.BlockPublication.Runtime.announce(key, result)`, or broadcasts the topic and
message `Runtime.wake/0` returns after it commits, so every runtime installs the change without
waiting for its next inventory. A runtime that manages no scope reads the
journal every `reconcile_interval_ms` (default: the 1 s progress tick). Inventories start that
interval apart, counted from the previous start; one that takes longer is followed at once.

Require `LassoWeb.RPCIngress` in a Phoenix router and call `http_routes()`
on it to mount HTTP and batch under `/rpc`. Import `Phoenix.Controller.accepts/2`
in the router. In the endpoint, require the same module and call
`websocket_routes()` to mount `/ws/rpc`. The host endpoint runs
`Plug.RequestId` and `LassoWeb.Plugs.PrepareRequest` before routing HTTP
requests. Pass the endpoint's parser options, such as `parsers: [:json]` and
`pass: ["*/*"]`, to `PrepareRequest`. Set the endpoint's JSON
error renderer to `LassoWeb.ErrorJSON`.

The [downstream fixture](../fixtures/downstream_host) shows the host config,
profile and ingress setup, and exercises both transports against a local upstream.

A host that loads profiles itself pushes complete snapshots through
`Lasso.Fleet.Source.push/2`. `Lasso.Fleet.Source.preflight/1` runs the same
validation without publishing and returns each document's result keyed by exact
profile ID, including provider errors and scope changes on live IDs. The host can
keep the last acknowledged version of a rejected document and push the rest. The
push still rejects the whole fleet for duplicate IDs, scoped slug collisions or a
global head policy without durable block publication.

Set `:lasso, :fleet_projection` to a module implementing `Lasso.Fleet.Projection`
to attach host facts to each generation. The Publisher calls its `build/1` with
the validated fleet before the build starts any provider worker. The input lists
each profile's scope and slug, each finalized instance ID with its chain, capacity
targets, physical socket and referencing profiles, and each profile's provider
reference with its descriptor. `{:ok, projection}` attaches the value to that
generation. An error, raise or invalid return, including `{:ok, nil}` since nil
means no builder, rejects the build: nothing is published and the revision stays
available. Rebuilding or recovering a committed
generation reuses its projection without calling `build/1`. The callback runs
inside the Publisher with no deadline, so it must do only local, non-blocking work
and return immutable data. The provider capacity adapter receives the value as
`facts.projection`. Each acquisition takes its channel and projection from one
capture of the committed publication, and a failover that refreshes a stale plan
takes both from the fresh capture. Work a request starts, such as a transaction
confirmation, a stale-read hedge or a stream backfill read, makes its own
acquisition under the publication current when it runs and is refused if that
publication no longer holds its instance. A new upstream subscription is likewise
refused for an instance the committed publication no longer attaches to its
socket, and the stream subscribes on a current one. A stream backfill then
replans the remaining range onto a current instance, still skipping a source that
failed while its provider ID names the instance that failed; with no current
source the range waits until the stream's recovery deadline, after which the
stream ends continuity as it does for any unrecoverable gap. A lease already held
keeps the facts it was acquired with. A build may start a physical socket's
workers before it commits, but the socket connects only once the committed
publication holds it, and every connect, including a restart, acquires under that
publication's projection. A request pinned to one provider that can use only
WebSocket waits within its deadline for a committed socket's first connect, and a
new upstream subscription retries until the socket is ready; a pinned request that
can also use HTTP goes over HTTP, and unpinned selection considers only connected
sockets. Core keeps no table of projections: each one lives in its
publication and the captures of work still running under it, and is reclaimed with
them. A failed or rejected build leaves nothing behind, whether or not its caller
timed out.

---

## Geo-Distributed Proxy Design

Lasso is designed for geo-distributed deployments where each node operates independently while optionally sharing observability data.

### Deployment Model

```
┌─────────────────────────────────────────────────────────────┐
│ Application (US-East)                                       │
│ └─> Lasso Node (US-East)                                   │
│     └─> Routes to fastest providers for this region        │
├─────────────────────────────────────────────────────────────┤
│ Application (EU-West)                                       │
│ └─> Lasso Node (EU-West)                                   │
│     └─> Routes to fastest providers for this region        │
├─────────────────────────────────────────────────────────────┤
│ Cluster Aggregation (optional)                              │
│ ├─> Topology monitoring (node health across regions)       │
│ ├─> Regional metrics aggregation for dashboard             │
│ └─> No impact on routing hot path                          │
└─────────────────────────────────────────────────────────────┘
```

### Key Principles

**Independent Node Operation**

- Each Lasso node runs a complete, isolated supervision tree
- Routing decisions are based on local latency measurements only
- No cluster consensus or coordination in the request hot path
- A single node works standalone without clustering

**Regional Latency Awareness**

- Passive benchmarking reveals which providers are fastest from each region
- Applications connect to their nearest Lasso node for region-optimized routing
- Provider performance varies significantly by geography

**Observability-First Clustering**

- Clustering aggregates metrics for dashboards and operational visibility
- View the cluster as a unified whole or drill into individual regions
- Identify providers struggling in specific regions
- No routing impact: clustering is purely for observability

### Configuration

**Single node (default)**: No additional configuration needed.

**Multi-node cluster**:

```bash
# Enable clustering with DNS-based node discovery
export CLUSTER_DNS_QUERY="lasso.internal"
export CLUSTER_NODE_BASENAME="lasso"

# Unique identifier for this node (typically a region name for geo-distributed deployments)
export LASSO_NODE_ID="us-east-1"
```

---

## Profile System Architecture

Profiles select routing configurations, chains, and provider credentials. Profile names are routing namespaces, not authentication boundaries. Profile rate settings configure the dashboard tester; enforce incoming client quotas at the reverse proxy.

### Profile Structure

```yaml
# config/profiles/public.yml
---
name: "Lasso Public"
slug: "public"
rps_limit: 100
burst_limit: 500
---

chains:
  ethereum:
    chain_id: 1
    monitoring:
      probe_interval_ms: 12000
    providers:
      - id: "ethereum_drpc"
        url: "https://eth.drpc.org"
        ws_url: "wss://eth.drpc.org"
```

See `config/profiles/public.yml` for complete configuration reference.

### Profile-Scoped Supervision

Each `(profile, chain)` pair owns its routing configuration and profile metrics. Profiles referencing the same upstream instance share instance health, circuit breakers, and transport state; separate credentials identify separate upstream instances.

### URL Routing

```
# Profile-aware routes
/rpc/profile/:profile/:chain
/rpc/profile/:profile/fastest/:chain

# Default route (uses the included "public" profile)
/rpc/:chain
/rpc/fastest/:chain
```

---

## OTP Supervision Architecture

The supervision tree is profile-scoped. Upstream instances, with their health, circuit breakers and transports, are shared by every profile that references them:

```
Lasso.Application (:rest_for_one)
├── Lasso.Supervisor (:one_for_one, also started directly by hosts)
│   ├── Phoenix.PubSub
│   ├── Finch (HTTP pool)
│   ├── Task.Supervisor (async operations)
│   ├── ControlSupervisor (observers)
│   │   └── Observability.Supervisor, one ControlSupervisor per observer
│   │       ├── Cluster.Supervisor (libcluster node discovery)
│   │       ├── Lasso.Cluster.Topology (cluster membership & health)
│   │       ├── Telemetry, Prometheus, ErrorClassificationStore, CredentialHealth
│   │       └── Lasso.Benchmarking.Persistence
│   ├── Lasso.Benchmarking.BenchmarkStore
│   ├── Lasso.Providers.InstanceDynamicSupervisor
│   │   ├── InstanceSupervisor {instance_id}
│   │   │   └── CircuitBreaker {instance_id, :http}
│   │   └── SocketSupervisor {socket_id}
│   │       ├── CircuitBreaker {socket_id, :ws}
│   │       ├── InstanceSubscriptionManager {socket_id}
│   │       └── WSConnection {socket_id}
│   ├── Lasso.Providers.ProbeSupervisor
│   │   └── ProbeCoordinator {chain}
│   ├── Lasso.BlockSync.DynamicSupervisor
│   │   └── BlockSync.Worker {chain, instance_id}
│   ├── Lasso.ProfileChainSupervisor
│   │   └── ChainSupervisor {profile, chain}
│   │       ├── TransportRegistry
│   │       ├── ClientSubscriptionRegistry
│   │       ├── UpstreamSubscriptionPool
│   │       └── StreamSupervisor
│   │           └── StreamCoordinator (per subscription key)
│   ├── Lasso.Fleet.Tables (commit serializer)
│   ├── ControlSupervisor (publication)
│   │   └── Publisher.Supervisor
│   │       └── Fleet.Publisher
│   └── ControlSupervisor (source)
│       └── Source.Supervisor
│           ├── Source.Tasks
│           └── ConfigStore
├── LassoWeb.Endpoint
├── Plug.Cowboy.Drainer
└── LassoWeb.Dashboard.Supervisor
    ├── TrafficCounters
    ├── MetricsStore
    ├── StreamRegistry
    ├── StreamSupervisor
    │   └── EventStream {profile}
    └── VMMetricsCollector
```

### Key Components

A fleet source loads documents off the request path and pushes a complete snapshot with its
source identity and an ordered revision. The Publisher rejects stale revisions and invalid
documents before changing the committed snapshot. Identical documents build the same fleet
independently of source revisions. The Publisher starts missing workers before exposing the
ConfigStore read view and catalog through one pointer, then retires removed attachments.
A source can wait for acknowledgement of the withdrawals pending at its commit. The wait
has a deadline, and later commits add no work to it.

The source and Publisher have separate restart budgets outside the routing workers' budget.
So do the observers: cluster discovery, metrics export, evidence stores and snapshot
persistence. Routing never reads them, so their crashes cannot restart the engine or the
listener after it. Each observer restarts on its own budget, so a crash loop in one, such
as the metrics exporter, leaves the others running. An observer that cannot start at boot
still fails boot. One that exits after it was running restarts after a delay of 1 s
doubling to 30 s, and each wait emits `[:lasso, :observability, :observer_unavailable]`
rather than the fleet configuration signal.
The engine supervisor owns the ETS read views for immutable config and catalog rows.
A persistent-term pointer selects one publication and supplies its routing plans. Requests
retain only the entries they use, including the selected chain’s plan.
A successor Publisher reads through the commit serializer to wait behind queued commits,
then reconciles workers and unfinished withdrawals. Routing and readiness survive an exit
of the serializer. If a control subtree exhausts its budget, it restarts after a delay and
health reports configuration availability while routing continues.

The instance subscription manager owns live membership for pool attachments and BlockSync
consumers. A manager restart ends its upstream socket generation. The manager retries
unfinished unsubscribes independently of the source's acknowledgement deadline. Withdrawal covers the attachment's consumers and any upstream subscriptions they
alone held. An already idle subscription on an instance another profile still uses remains
subject to the instance's 60-second grace period. WebSocket workers connect asynchronously,
so publication depends on local worker startup.

**Lasso.Providers.Catalog** (Module, not GenServer)

- Maps profiles to shared provider instances
- Reads immutable catalog indexes from the committed fleet snapshot
- Provides O(1) lookups: instance config, instance refs, profile providers

**Lasso.Providers.InstanceSupervisor**

- Per-instance supervisor for the instance's shared HTTP circuit breaker
- One supervisor per unique `instance_id` (derived from chain + URL + WS URL + auth)
- Started under `InstanceDynamicSupervisor`
- Children: CircuitBreaker (HTTP), when the instance has an HTTP URL

**Lasso.Providers.SocketSupervisor**

- Owns one physical upstream WebSocket, its WS circuit breaker and its subscription
  manager
- One supervisor per unique `socket_id` (derived from chain + WS URL + auth and the
  same isolation boundary as the instance, but not the HTTP URL)
- Instances that differ only in their HTTP URL attach to one socket. Routing, health,
  HTTP circuits and accounting stay on each instance ID. The socket stores its
  connection status once under its socket ID; `InstanceState.read_ws_status/1`
  resolves an attached instance to it. An instance's subscriptions move with the
  socket on failover
- The socket's WS breaker judges the one connection for every attached instance.
  Readers holding an instance ID (selection and failover, reconnect admission,
  Prometheus circuit gauges, diagnostics and the dashboard) resolve it with
  `CircuitBreaker.owner/1`, and its transition telemetry and circuit events name each
  attached instance, so metric labels stay per instance. Withdrawing one attachment
  leaves the breaker and the connection status as they were; both clear when the
  socket retires
- Retiring an instance releases only its own subscription members. The socket closes
  when its last attached instance is retired
- `Lasso.Providers.Catalog.physical_sockets/0` returns each socket ID with its
  attached instance IDs from the committed fleet

**Lasso.Providers.ProbeCoordinator**

- Per-chain health probe coordinator (one per unique chain)
- 200ms tick cycle, probes one instance per tick with exponential backoff
- Writes results to `:lasso_instance_state` ETS

**Lasso.Providers.CandidateListing** (Module, not GenServer)

- Pure ETS reads for provider selection
- Candidate listing checks declared history, transport availability, WebSocket liveness, circuit and rate-limit state, subscription requirements, explicit exclusions and method support

**ProfileChainSupervisor** (`Lasso.ProfileChainSupervisor`)

- Top-level dynamic supervisor managing `(profile, chain)` pairs
- Enables independent lifecycle per configuration

**ChainSupervisor** (`Lasso.RPC.ChainSupervisor`)

- Per-(profile, chain) supervisor providing policy isolation
- Starts no per-provider processes; health, circuit breakers, WebSocket connections and BlockSync are shared at instance level
- Children: TransportRegistry, ClientSubscriptionRegistry, UpstreamSubscriptionPool, StreamSupervisor

**CircuitBreaker** (`Lasso.Core.Support.CircuitBreaker`)

- GenServer tracking failures per `{instance_id, :http}` or per `{socket_id, :ws}`
- Implements open/half-open/closed state machine
- Writes its snapshot on every transition; circuit readers use the snapshot
- Shared across all profiles using the same upstream

**WSConnection** (`Lasso.RPC.Transport.WebSocket.Connection`)

- GenServer managing one physical upstream WebSocket
- Started under SocketSupervisor with the socket configuration supplied by the fleet
- Shared across all profiles and instances attached to the same socket

**BlockSync.Supervisor** (`Lasso.BlockSync.Supervisor`)

- Singleton interface to `BlockSync.DynamicSupervisor`
- Manages one Worker per `(chain, instance_id)` pair
- Workers track block heights via HTTP polling or WebSocket subscriptions
- Broadcasts block updates to all profiles referencing that instance

**BlockSync.Worker** (`Lasso.BlockSync.Worker`)

- Per-(chain, instance_id) GenServer tracking block heights
- Polls via HTTP when its chain's round asks, or subscribes via WS, depending
  on provider capabilities
- Fan-out broadcasts to all profiles using this instance

**TransportRegistry** (`Lasso.RPC.TransportRegistry`)

- Registry for discovering available HTTP/WS channels per provider
- Caches channel references in `:transport_channel_cache` ETS

**InstanceSubscriptionManager** (`Lasso.Core.Streaming.InstanceSubscriptionManager`)

- Per-socket GenServer managing upstream WebSocket subscriptions for every attached instance
- Handles subscription lifecycle (`eth_subscribe`, `eth_unsubscribe`) with the upstream provider
- Opens one upstream subscription per key per socket and tracks members by instance
- Dispatches events to consumers via `InstanceSubscriptionRegistry` (duplicate-key Registry),
  addressing each event to every attached instance
- Detects stale `newHeads` at the shortest `new_heads_timeout_ms` among the profiles attached
  through its instances, read from the socket's fleet row

**UpstreamSubscriptionPool** (`Lasso.Core.Streaming.UpstreamSubscriptionPool`)

- Per-(profile, chain) GenServer multiplexing client subscriptions to minimal upstream connections
- Resolves `provider_id` → `instance_id` via Catalog
- Acquires and releases subscriptions through `InstanceSubscriptionManager`, which owns shared
  upstream subscriptions and retries unfinished unsubscribes
- Registers in `InstanceSubscriptionRegistry` to receive events

**StreamCoordinator** (`Lasso.Core.Streaming.StreamCoordinator`)

- Per-subscription-key GenServer managing continuity and gap-filling

**ClientSubscriptionRegistry** (`Lasso.Core.Streaming.ClientSubscriptionRegistry`)

- Registry for fan-out of subscription events to connected clients

---

## Cluster Topology & Aggregation

When BEAM clustering is enabled, Lasso nodes form a topology-aware cluster for aggregated observability.

### Topology Module

**Topology** (`Lasso.Cluster.Topology`)

Single source of truth for cluster membership and node health:

```
Lasso.Cluster.Topology (GenServer)
├── :net_kernel.monitor_nodes/1  (only subscriber in codebase)
├── Periodic health checks (15s intervals via :rpc.multicall)
├── Region discovery with retry/backoff
└── PubSub broadcasts → "cluster:topology"
```

All cluster-aware modules subscribe to the `"cluster:topology"` PubSub topic rather than monitoring nodes directly.

**Node Lifecycle States:**

| State           | Description                                       |
| --------------- | ------------------------------------------------- |
| `:connected`    | Erlang distribution connection established        |
| `:discovering`  | Region identification via RPC in progress         |
| `:responding`   | Passes health checks, region known                |
| `:unresponsive` | Connected but failing health checks (3+ failures) |
| `:disconnected` | Previously connected, now offline                 |

### Dashboard Event Streaming

**EventStream** (`LassoWeb.Dashboard.EventStream`)

Per-profile GenServer aggregating real-time events for dashboard LiveViews:

- Subscribes to: topology changes, routing decisions, circuit events, block sync
- Batches events (50ms intervals, max 100 per batch)
- Computes per-provider metrics grouped by region
- Broadcasts to LiveView subscribers

**Subscriber Messages:**

- `{:metrics_update, %{metrics: provider_metrics}}`
- `{:events_batch, %{events: recent_events}}`
- `{:cluster_update, %{connected: n, responding: n, regions: [...]}}`
- `{:circuit_update, %{provider_id: id, region: region, circuit: state}}`

### Cluster-Wide Metrics

**MetricsStore** (`LassoWeb.Dashboard.MetricsStore`)

Caches aggregated metrics from all cluster nodes using stale-while-revalidate:

```elixir
# Queries all responding nodes, aggregates results
MetricsStore.get_provider_leaderboard("public", "ethereum")
# => %{data: [...], coverage: %{responding: 2, total: 3}, stale: false}
```

- **Cache TTL**: 15 seconds
- **RPC timeout**: 5 seconds
- **Invalidation**: Automatic on node connect/disconnect
- **Aggregation**: Weighted averages by call volume across nodes

Dashboard coverage is responding nodes out of expected nodes. The total uses
`:expected_cluster_nodes` when configured (at least the connected node count),
so a missing configured node does not shrink the denominator. Without that
setting, the total remains the connected node count. Traffic summaries require
responses from every expected node before treating the figures as complete.

### Node Identity

Each node has a unique `LASSO_NODE_ID` (convention: use geographic region names like `"us-east-1"`). State is partitioned by `{provider_id, node_id}` keys for per-node latency comparison, circuit breaker visibility, and traffic analysis.

---

## Transport-Agnostic Request Pipeline

Routes JSON-RPC requests across HTTP and WebSocket transports based on real-time performance.

`Lasso.Core.Request.TransactionConfirmation` confirms rejected raw transactions
by hash lookup on the route that answered last and on every earlier send that may
have broadcast them, and decorates transaction send errors before terminal projection.

### Request Flow

```
Client Request
     ↓
RequestPipeline.execute_via_channels/4 (execute_owned/5 with an owned scope)
     ↓
RequestRunner.run/1
     ├─ RequestPipeline.prepare/1, then select_channels/1: ordered candidate channels
     └─ LassoCore.Engine.step/4 loop: one attempt at a time, failover to the next channel
     ↓
TransactionConfirmation.confirm/6 (acts only on raw transaction sends)
     ↓
Response; each attempt records metrics per provider, transport and method
```

### Request Engine

`Lasso.RPC.RequestRunner` runs every request through the pure `LassoCore.Engine`
(`step(state, event, now_us, now_ms)`, described in
[the pure request core](verification/core/pure-request/README.md)). The Engine's commands are
dispatch, cancel, timer and finish, and its events are start, result, timeout and abort.

- `{:dispatch, id, role, binding, :request, deadline_us}` sends attempt `id` as `:primary`
  or `:retry`. The binding is `:next` or `{:next, action}`; the runner applies the action
  (demote, pass over, walk on, discard or retry passed-over candidates, fallback, or
  missing-block recovery) to its candidate cursor before it pops the next candidate.
  If a catalog swap invalidates that cursor, the request shell captures the route again
  against the new catalog and skips attempts already in the request ledger. Its deadline
  and remaining dispatch budget still apply. Past the deadline it captures nothing: a read
  that was sent gets the answer fallback chooses when no provider is left, usually its last
  attempt's error. That request's internal `terminal_reason` is `providers_exhausted`, while
  its request terminal is still a deadline when the answer is `-32007 Request timeout`.
- `{:cancel, id, reason}` gives `:winner`, `:deadline`, `:caller` or `:revoked`.
- `{:timer, at_us}` stays in the vocabulary; the Engine never emits it.
- `{:finish, %{v: 1, reply: reply, sends: sends, ending: ending}}` names the answer (an
  attempt to serve, a held error, a stop or a local error), the number of sends and why the
  request ended.
- The events are `{:start, %{}, scope, beliefs}`, `{:result, id, result}`, `:timeout` and
  `{:abort, :caller_gone | {:revoked, binding}}`.

`start` accepts only the policy the runner sends: `settle: :first_accepted`, a positive
`max_sends` (the request's dispatch limit), `hedge_after_us: :none` and an optional
`dispatched_error` (`:replay_safe`, `:broadcast` or `:captured_broadcast`), with an empty
request map in the start event. A request therefore runs one attempt at a time, every dispatch
is a plain request, and the runner delivers the deadline as `:timeout`; the Engine emits no
timer. Any other policy or start fails its function clause. A later budgeted hedge design
widens the policy again with its own transcripts.

A plain read takes two steps: `:start` dispatches the first attempt as `:primary`, or
finishes at once when the deadline has already passed, and its `{:ok, route}` result finishes
with that attempt as the answer.

The runner is inline. It calls `Engine.step/4` in the caller's process, and each attempt runs
in a task under `Lasso.Core.Request.RequestOwner.execute/4` that the runner waits on. Nothing
else holds the Engine state between steps.

Before each send the runner checks the live gates in order: the caller and deadline
(`RequestPipeline.caller_and_deadline/2`), a learned method refusal (which demotes the
candidate while another remains), the candidate budget (`LassoCore.Budget.admit_candidate/2`),
admission and the circuit breaker (`RequestPipeline.admit/2`), and the send reservation
(`LassoCore.Budget.reserve_dispatch/5`). A closed gate comes back as
`{:result, id, {:predispatch, binding, reason, retry_after_ms}}`, and the Engine returns the
send it reserved. A route or quota refusal moves to the next candidate without spending an
attempt or recording an upstream failure; a request refusal (caller gone, deadline or budget)
ends the request. An empty cursor reports `:no_candidate`. A sent
attempt whose refusal should not use up a send carries `budget_effect: :exclude` and raises
the send cap by one, up to 16: a qualifying history refusal on a state, proof, trace or logs
read, a quota answer to a registered transaction send, or a `-32601` answer to
`eth_sendRawTransaction`. Logs are included because an old logs read behind three shallow
upstreams used to fail at the send cap even when an archive upstream could answer. Block and
receipt reads stay out until a case shows they need it. For `eth_getLogs`, only a recognized
execution-client pruned-history error or an exact old-block-window refusal earns an extra send
(`LassoCore.Classify.exact_history_refusal?/1`), because broad history wording also appears in
range and plan limits that an archive would not lift. A history refusal also removes that
provider's other channels from the walk, so each provider that refuses for history is asked at
most once; one provider reachable over HTTP and WebSocket would otherwise refuse twice and use
two of the cursor's channels. A state read's refusal that is also `:block_not_available` takes
the steered missing-block path, which rebuilds the remaining candidates without this exclusion.
An HTTP timeout leaves the provider's WebSocket channel eligible if the read still has send
budget. The exclusion is by provider id, while upstream identity is per
instance, so every instance configured under that provider id is skipped.
Learned historical depth moves shallow providers later in the walk. If every provider refuses,
an old logs read can still send once per provider ID it reaches, until its deadline expires or
the cursor's `@max_channel_candidates` limit of 10 channels runs out; only a catalog change that
rebuilds the cursor mid-read takes it further, to the 16 sends `@max_candidate_admissions`
allows. A read whose refusals are slow can run out its deadline before its candidates and answer
a deadline error rather than the last refusal.

A block-hash read needs no head reference. For a read at a fixed height, an exact refusal
qualifies without a head reference. If the head is qualified, the requested height must be at
or below it. For state, proof and trace reads, broader archival wording such as geth's
`missing trie node` also qualifies on a block hash or at a fixed height strictly below a
qualified head.
A syncing node can report the same error for a recent block. For logs, only an exact refusal
qualifies. When a pruned-history message gives both the requested height and the earliest
served height, `LassoCore.Classify.exact_history_refusal?/1` requires the requested height to
be lower. The refusal lets the runner try another provider. It supplies no independent evidence
that the block exists.

For a valid range, `Lasso.RPC.RequestFacts.history_block?/2` uses the start height. A range
starting at a fixed height can qualify even when it ends at `safe` or `finalized`. A point read
or range starting at a moving tag keeps the ordinary send cap.

**Error choice and settlement.** Settlement is first-accepted: the first success finishes
the request. The runner reports an upstream error as `{:failure, route, category, kind,
evidence}`. A failure that is not eligible for fallback, such as a non-retriable
application or revert error, finishes the request at once with its own error. A
fallback-eligible failure is held and the next candidate is tried. When the request runs out
of candidates, sends or time, `choose_error` in the Engine picks, in order:

1. a held `eth_getLogs` range-limit error, keeping the one with the widest stated range cap;
2. for candidate or send exhaustion, a held typed head-policy rejection;
3. the latest held error in a definitive client or revert category (`:execution_revert`,
   `:invalid_params`, `:invalid_request`, `:parse_error`, `:client_error` or `:user_error`);
4. at the send cap, when a fallback finds no candidate, or when every sent attempt answered
   method-not-found, the last dispatched upstream error; at the send cap a replay-safe request
   clears its retry flag;
5. otherwise a typed local error: `:admission_unavailable` when nothing was sent,
   `:upstream_attempts_exhausted` when candidates ran out after a send, the deadline, or an
   upstream request budget exhaustion with the earliest retry time.

The `dispatched_error` policy changes this for transaction sends: `:broadcast` keeps the
upstream's retry flag at the send cap, and `:captured_broadcast` answers with the last
dispatched error whenever candidates or sends run out, ahead of steps 2 to 4, unless a mix of
method-not-found and other answers decides. A held error keeps its attempt ID, and the runner
renders it from that attempt's original code and data, so upstream error codes and revert data
reach the caller unchanged except for credential masking. Hex data in an execution revert
stays decodable because the bytes of a matched value are replaced with `*`. Elsewhere, matched
values in the message and data become `<redacted>`. `Lasso.Core.Support.ConfiguredValues`
defines which values and encodings are covered. `LassoCore.Request.ErrorChoice` names the
rendered choice: a held
error as it is or with its retry flag cleared, an error Lasso makes, or a log read's range
advice replacing any error Lasso makes.

After the runner, `TransactionConfirmation` looks the transaction up by hash for a rejected
raw transaction send (`LassoCore.Request.Confirmation`). A lookup that returns the exact
submitted hash turns the send into a success with that hash. When no lookup finds it, a lookup
that could not answer leaves a send that may have broadcast indeterminate; otherwise the error
stands.

### Log filter check

For an `eth_getLogs` request, each attempt checks the returned rows against the filter it
sent (`LassoCore.LogFilter`): the address alternatives, each topic position's alternatives,
and either the block hash or each numeric block bound. The envelope decoder reads each row
as it is decoded and folds it into a bounded summary, never storing the rows: the distinct
addresses and the distinct topics at each named position, kept as bytes so hex spellings
count once, the fewest topics any row has, the lowest and highest block number and up to
two distinct block hashes. HTTP knows the filter before it parses, so it keeps only what
the filter needs, at most its alternatives plus one at each field; one more distinct value
already proves a mismatch. An upstream WebSocket decodes a frame before identifying the
request, so it keeps at most 1,025 distinct addresses and 129 distinct topics at each
position, enough to judge a filter of 1,024 addresses or 128 topic alternatives. Beyond that
limit a field is left unchecked unless a retained value already proves a mismatch. Each new
value is decoded once and remembered in the spelling it arrived in, so a repeated value costs
a map lookup.

A row breaks the filter when its address or a topic at a position that names values is
outside the alternatives, when it has fewer topics than the last position that names values,
when its block number is below a numeric `fromBlock` or above a numeric `toBlock`, or when it
names another block hash than the requested `blockHash`. Rows marked `removed: true` are
judged like any other: the flag says the block was reorganized away, not that the row
belongs to a different filter, and exempting it would let a wrong row through. One broken
constraint disqualifies the whole reply, whatever else was left unchecked. The attempt
releases its capacity, reports `log_filter_mismatch` as an invalid upstream response and
counts as a reliability failure, which ranks the route lower for `eth_getLogs` in the caller's
profile. It never touches the route's circuit breaker, which every method and caller shares,
because a mismatch depends on one caller's filter. Failover stays within the request's
existing candidates, pins and send budget, and costs no extra provider call. If every attempt
breaks the filter, the client receives an error. Lasso never trims the result or substitutes an empty array.

A constraint that mainstream clients could read differently is left unchecked and never
penalizes a provider:

- another spelling of a filter key that a case-insensitive reader could take for it, or
  string and atom keys with different values;
- a topic position whose alternatives are an empty list or include null;
- a block hash beside a block bound;
- a value that is not hex of the right size, more than four topic positions, or criteria
  that are not an object;
- a tag such as `latest` or a missing bound, never turned into a height;
- a row short only of trailing positions that name no values.

A missing, null or empty address filter and a null topic position admit everything. On
replies, every key a case-insensitive reader could take for a log field counts, so a wrong
value under any of them rejects the reply, while the field is no longer fully checked.
Missing or unreadable row fields and non-array results leave that constraint unchecked.
When a reply value left a checkable constraint unchecked, Lasso emits an `:unverified`
event on `[:lasso, :upstream, :log_filter_check]`; a rejection emits `:mismatch` with the
broken `constraint`. This check covers `eth_getLogs` replies only, not subscription
notifications.

Each kept reply carries its own verdict, so a refused attempt cannot lend its verdict to the
reply that is served. A successful `eth_getLogs` Outcome records it as `log_filter_check`:
`:matched` when every constraint was checked on every row, `:partial` when some constraint,
such as a tag bound, was not, and `:unverified` when none was, also for an answer no check
reached. Other methods, errors and answers replaced by a delivered error carry no such fact.
Client metadata projects it as `log_check`, with `filter_match` set to the verdict.
`completeness` and `log_contents` say whether the served answer is verified, `checked_blocks`
lists the checked blocks' hashes, and `evidence_basis` says whose operator key their evidence is
credited to, `same_source` or `independent`. [Log verification](LOG_VERIFICATION.md) says when
each holds, what it claims and how operator keys are inferred (`SiblingLast.operator/1`).
`verify_logs` names the level
the request was sent under, and is absent at `off`, so a request there gets the same `log_check`
as without the check, and the ordinary row filter check still runs. At `after` it doesn't say the
answer was checked: the answer left first, and may not have been drawn or may have been dropped.
At `after` and `light`, `completeness` and `log_contents` are `unverified`, and `checked_blocks` and
`evidence_basis` absent. An answer at `full` can be unverified too.
`canonicality` stays `unverified`. Any other answer,
including a held answer served after its alternates failed, keeps all three `unverified`. A
matched empty result shows only that no returned row broke the filter, not that the range has
none. The projection names no address, topic, log or rejected attempt. When the
[reply callback](#reply-projection) replaces the answer, client metadata describes what the
client received: a replaced result is `unverified` and a replaced error has no `log_check`,
while the Outcome keeps the served reply's verdict.

### Log proofs

`LassoCore.LogProof` decides whether an `eth_getLogs` answer omits, adds, reorders or
alters logs, given block headers and receipts. `Lasso.RPC.LogEvidence` calls it on the
request path. A header is bound when its fields hash to its own `hash`, and its receipts
when they rebuild its `receiptsRoot`. The bound block keeps its hash, number, receipt count
and ordered logs, with transaction and log indexes derived from receipt order. Unknown header fields, unknown receipt types,
pre-Byzantium receipts, malformed hex and a wrong root leave the block unverified with a
named reason.

Keccak is a native function outside the core's allowed list, so the core returns the
header's RLP encoding and the receipts trie as a plan of nodes with holes for child
hashes. `Lasso.RPC.LogProof` hashes them and hands the results back for the decision.

`compare/3` reads the criteria through `LassoCore.LogFilter`, the same reading as the
[Log filter check](#log-filter-check), with Geth's semantics, and needs one bound block for
each selected height. A proof is stricter than the filter check: a key other than Geth's five
in any spelling, and any constraint `LogFilter` leaves unchecked, leave the answer unverified,
never contradicted. It returns `:matched`, `:contradicted` with `:missing`, `:altered`,
`:extra` or `:order`, `:different_block` when a row in a range names another hash at a
covered height (possibly an honest fork), or `:unverified` with a reason. Moving bounds, a null or
empty list of topic alternatives and missing proofs are unverified. Transaction hashes
are not committed by the receipts root, so a row's `transactionHash` is compared with the entry
at its `transactionIndex` in the `transactions` list that came with the header, never with the
receipts' own names. That list is unproven too, so a disagreeing row is counted and never
convicts; the answer is unverified as `transaction_hash_mismatch`. A missing or malformed list, or one
of another length than the receipts, leaves an answer with rows that otherwise matches unverified
as `transactions_unlisted`; receipts still contradict one that doesn't. A bound header is not shown to be canonical.

A header's bloom can rule a filter out for its block without receipts; a positive bloom proves
nothing. `LassoCore.LogBloom` decides that for any 256-byte bloom, bound to a header or not:
`Lasso.RPC.LogProof.compile_bloom/1` hashes the filter's values once, and `match/2` then only
tests bits, so one filter can be read against many blocks. An all-zero bloom is unknown to it.
A log that satisfies every topic position it has but has fewer topics than the filter has
positions, short only of trailing null ones, is returned by some clients and not by others,
so an answer may return it or leave it out, each such log on its own; returned, it must be
the block's log in its place like any other. `selects?/2` says whether a bound block holds a
log the filter selects that every answer must return.

The proof judges the answer as clients read it. Decoders differ on a repeated key: JavaScript,
Go and Python keep its last value, Jason and OTP's `:json` its first. A row that repeats a key is
judged on the last value: a contradiction is refused, and a match leaves the answer unverified
as `malformed_answer`, held like any other. Response validation has already refused,
for every method and whatever `verify_logs` says, a reply whose envelope has another
spelling of `jsonrpc`, `id`, `result`, `error` or `method`, which Go's case-insensitive decoder
would read as that member. It is an invalid upstream response, like a repeated member. A row with
a key that a case-insensitive reader could take for a field the proof reads (`address`,
`topics`, `data`, `blockNumber`, `blockHash`, `transactionIndex`, `logIndex`, `removed`,
`transactionHash`), or with such a field it cannot read, such as bad hex, a null `blockHash`,
a JSON number or a nested topic, leaves the answer unverified as `malformed_answer`, unless its
rows name another block, which is then `different_block`. Extra
keys, upper-case hex digits and leading zeros in quantities read alike everywhere and are
judged as written. A row marked `removed: true` is altered, since an `eth_getLogs` answer never
holds a log reorganized away.

### Log answer comparison

`LassoCore.LogCompare` says where two `eth_getLogs` answers to the same numeric range differ,
block by block, without either answer's rows. Nothing on the request path calls it yet. Asked
for it, the envelope decoder's pass that folds rows into the filter summary also folds them
into one entry per block (`Lasso.Core.Transport.LogBlocks`): its number, the 32 bytes of its
hash, its `blockTimestamp`, its row count and a SHA-256 over its rows in order. A row
contributes `logIndex` and `transactionIndex` as integers, `address`, `topics`, `data` and
`transactionHash` as lower-case hex, and `removed` only when true; other keys and key order are
left out. For otherwise comparable entries with the same block hash, different timestamps count
as a content difference when both sides supply one. Each is read as seconds first: a value
above 99,999,999,999 is in milliseconds and keeps its whole seconds. A timestamp omitted by one
side does not by itself make the entries differ. Unasked, the pass computes nothing more than
before.

`compare/3` takes both lists and the range the request named. Within it, a block is
`:content` (same hash, other rows), `:fork` (another hash), `{:only, side}`, `:order` (out of
ascending order or given twice) or `:unread`. A row spelling the digest does not read, such as
a case variant of a field name, a repeated key, a quantity that is no hex string or has
leading zeros, or more than four topics, makes its block `:unread`, never equal, so it can cost a proof of that block but
cannot hide a difference. A side is cut short when it is a per-block prefix of the other. The
comparison never says which side is right; proving the differing blocks
([Log proofs](#log-proofs)) does. Rows outside the range are the filter check's to catch: an
answer is compared only after passing it, and one that fails it is a failed attempt.

### Log gap check

`verify_logs: light` looks at a client's `eth_getLogs` answer beside held headers
([HeldHeaders](#blocksync-components)), before the runner accepts it. `LassoCore.LogGap` decides: `first/3`
serves the answer or asks about it, `may_answer?/4` says which operators could settle it, and
`second/5` picks the answer to serve. It compares each row both answers have as the whole decoded
object, so any field or spelling that differs keeps the first. `Lasso.RPC.LogGap` looks up the
headers, decodes the two answers once a second has come, and hashes. It
finds the heights without a row by scanning the answer's bytes for the block number, so an answer
with rows at the newest two heights costs that scan and no lookup or decoding.

To ask, the runner holds the answer as it holds a `full` one, and the Engine sends the second
question as a retry, under the request's send limit and a deadline capped at the 500 ms wait. The
wait starts with the look at the first answer, so a look that takes all of it asks nobody. The
runner first narrows the walk to candidates of other operators that could be sent it now
(`RequestPipeline.ready_candidates/3`). It looks first at channels already open, as HTTP head polls
usually leave them in the profile they go out under. With none, it opens HTTP channels in the
request's order, within the same 500 ms, until one fits; that sends nothing to the provider. It
never waits for a WebSocket. With nobody to ask, the answer is served. A candidate refused before
its send gives way to the next, and none follows a send. If every one is refused, the first answer
goes on as if none had been found. A provider publication after the request's routing capture ends
the search, with no recapture, so the question never goes to a provider the current configuration
may not allow. The question uses the `:log_evidence` observation activity, so it needs a closed
circuit and its outcome is neutral to it. An attempt its deadline ends also leaves the route's
record alone, since the short wait is Lasso's own; an error or a rate limit counts as usual. The
headers are looked up again for the second answer.

When the missing-block rule would ask about the same answer, it does, under its own deadline, and
`light` only reports, unless `RequestPipeline.recovery_blocked?/2` knows that the provider the rule
would pick can't be sent the request now. That look follows the rule's own order over its own
routes, opens no channel and takes no circuit trial or budget. If a channel it needs isn't open, it
can't tell, and the rule keeps its turn. The rule picks by block height and routing order alone, so
its pick may not serve logs, may refuse the range, or may be rate limited. `off` would still try a
rate-limited pick, as a last resort. `light` asks a provider that is ready instead of one that
probably isn't, and the missing-block rule doesn't run after a question that was sent. When none was,
the rule runs as it does at `off`, but with what is left of the request's time and its 16 candidate
admissions. Each provider refused before the send used one, so after many refusals the rule may have
none left and send nothing.

A pick on a half-open circuit is left to the rule while the circuit's one trial is free. The rule's
question reports to the circuit, so it can close it, and `light`'s can't. Over a WebSocket, little
else would. The look doesn't reserve the trial: if another request takes it first, the rule is
refused it and the first answer is served, as at `off`.

Each answer looked at emits `[:lasso, :rpc, :log_gap]` once, with its result, reason, chain, the
provider that gave it, the profile it was routed in, whether a second provider was asked, and the
wait. A host that exports it can bound provider names by profile. A served second answer is
`replaced`; a question that changed nothing is `gap` with the reason, and the request ends as
the first answer's, with the other replies released. A question no provider was sent is
`no_candidate` and doesn't count as asked.
[Log verification](LOG_VERIFICATION.md#the-light-level) says what the level claims and misses.

### Log evidence check

At `verify_logs: full` the check runs before the answer is served, as this section describes. At
`after` the same check runs behind the answer, as the end of the section says.

The check is opt-in per chain of a profile: it runs only when the chain of the profile a
request is routed under sets `verify_logs` to `after` or `full`, read once, by `LogEvidence.decide/1`, from the
routing plan captured when the request sends its first logs attempt, so a reload after that
changes neither the check nor the level its metadata names.
`off` is the default, and no bundled profile sets another level. With it off, a logs request
looks at no held header, makes no evidence read, starts no fetch, writes no cache or ETS entry, waits for nothing and
emits no evidence telemetry; it is served as before, and its Outcome and client metadata omit
`verify_logs`. The ordinary row filter check still runs, and `log_check` keeps its usual fields.

`Lasso.RPC.LogEvidence` checks a client's `eth_getLogs` answer against block evidence before
the runner accepts it, through `Lasso.RPC.LogProof`. `LassoCore.LogEvidence` decides coverage and
the verdict. A request is covered when its filter names one `blockHash`, or an
inclusive numeric range covering one or two blocks, and `LogProof` can read its criteria. Any
other filter is served as before and reported unverified. System reads (gap filling, probes,
host reads) are not checked. Setting `:lasso, :log_evidence` to `false` stops the check on every
profile, whatever `verify_logs` says, and never turns it on; it is read per request, so it takes
effect on a running node.

When the request sends its first logs attempt, each covered block missing from the cache gets
one fetch process, claimed per chain, profile and block in ETS. A request wanting a block joins
its fetch while the fetch is younger than 500 ms and watches the fetch's process; an older fetch
is left to fill the cache and the request reports `evidence_late` without waiting on it, as it
does at once when a fetch it joined ends without evidence for it. A claim whose process died is
taken over by the next request that finds it. The fetch takes the routes a system selection
returns for the block's `eth_getBlockReceipts`, from one capture of the profile in the scope the
request was admitted with, narrowed to the providers the profile's routes allow for all three
evidence methods (`Selection.route_all/2`), under the request's exclusions and the routes'
declared history. So an upstream the profile never asks for logs can still supply evidence. The
selection uses HTTP unless the request pins a transport, so a provider reachable only over
WebSocket supplies evidence only as the answering route, and a socket that is down is not asked
for on each fetch. It ranks with `:priority` for a priority request and as load balancing
otherwise, which spreads the reads. A read is pinned to the channel the selection
chose and can only be refused, never moved to another provider. A profile whose routes leave no
provider for all three methods gets no evidence. A request pinned to a provider takes, in place
of the selection, those of its next three candidates that the same narrowed capture holds, so a
strict pin reads only its provider, and not even that where an evidence method's `only` route
leaves the provider out or it is reserved for other methods. It then sends no evidence request,
but the cache is read before any route is chosen, so a search by block hash can still be verified
against a block already held; a numbered block always needs a header read. A fetch takes its
routes once, when it starts, so after a route reload one under way finishes on the old routes: a
provider the new ones exclude can be the second route, asked for the header at about 2 s and sent
a receipts read until the fetch ends, about 4 s after it began. Opening channels before the first
route's turn can add up to 500 ms. A request joining it has the same pin, so a strict
one still reaches only its own provider. The attempt's own route is
added when the narrowed capture still holds its instance, one route per upstream instance,
opening a channel no request has used yet for at most 500 ms, and the fetch reads the other
instances in the selection's order, then the answering route, and last, in the same order, every
instance whose reads failed in the profile within ten seconds
(`LassoCore.LogEvidence.source_order/3`). Reads fail when the upstream answers with an error (an
HTTP error, a 429 or a method refusal among them), with something unreadable, with a header for
another block, or with evidence that does not hash to what it claims, when they run out of the
route's time, or when an otherwise successful evidence read takes more than 500 ms from the start
of that route's turn (`LassoCore.LogEvidence.failed?/2`). A successful read within that time
clears the record. Some free providers fail every evidence read,
and without the record they would take a fetch's two routes on every block. A method refusal
learned from client traffic never covers these reads, since a refusal for a fixed block cannot
show the method fails at head. A header for another block is the upstream's fault even across a
fork, as an honest node answers a number with its block at that number. Lasso's own refusal of a
read (its capacity or response byte budget), a read that never left the node, a crash of the
read's process, a block the upstream does not have yet and evidence in a format Lasso cannot read
change nothing. When every route has failed, the order stays as selected and the usual limit
of two routes still applies.

The fetch skips a route that refuses `eth_getBlockByNumber`, `eth_getBlockByHash` or
`eth_getBlockReceipts`, by declaration or as
learned for system reads, and any provider with a declared `request_budget` in every role, the
answering one included, whether its spec spells the key as an atom or a string. With no route left the answer is served unverified with `no_evidence_route`. It
reads from the first route, and from the second only when the first lacks the block, fails,
runs out of time or returns evidence that does not verify, and a request it serves is still
running. Once they have all ended, the first route's reads finish for the cache and no other route
is read. A numbered block above the chain's consensus height gets no second route, so polling for a block that does not exist yet costs one
header read. One route's reads get at most 2 s together, so a fetch holds its slot for about
4 s at worst, and reads still out on the first route are stopped when the fetch moves on. The
fetch reads the header first, as a system request pinned to its route, outside the request's
send budget, with the `:log_evidence` observation activity, which reports to the route's breaker
as neutral and asks for no probe. Every evidence read is admitted only through a closed, healthy
circuit, so none takes a recovering provider's half-open attempt from a request that could settle
it. A verified header counts only for the block the request names,
by hash or number, and only then is its bloom read. Receipts are read, by the header's hash so
that they are that block's even if the upstream moves to another at its height, once the header
shows that any waiting filter's bloom admits the block, unless the node already holds a verified block
under the header's hash, which is then used and credited to the route that named the hash.
Evidence is credited to the route that supplied it when it arrives. A node runs at most 32
fetches, and each header read made for one answer, to name, cross-check or back its block, counts
as one until it ends. With none free the read is not made: the header is missing, as if it had
not come in time, but its provider is not marked as failed. Verified headers and blocks are cached by hash, shared by the chain's profiles, and
evicted oldest first past 64 MB for the node. A header is kept only when nothing is cached
under its hash, so polls of one block neither rewrite nor recount it. An entry is found only by hash, since a header
proves only its own hash: a numbered block always reads its header from a route, and a verified
block already held under that hash is then used and credited to the route that named it, with the
list of transactions that route's header came with: a cached list may be the answering upstream's
own. A read by hash is credited to the instance whose bytes the cache holds, since the caller, not an
upstream, chose the hash. The cache lives in
`Lasso.RPC.LogEvidence.Cache`, which stores each entry encoded with `term_to_binary` and counts
its size, so the bound covers the memory held; decoded, a response's strings can be slices of
the whole response. A match without rows on a block the caller named by hash stands whoever supplied
it. Any other match credited to the answering upstream's operator, for this request or an earlier
one, is served as a match but unverified (`own_evidence`): the block a number means, and the
transactions rows name, would rest on that operator's word. It needs no extra send, starts no
failover and is never held. For each such numbered block, Lasso attempts a header read from another
eligible instance of another known operator within the remaining wait, and a different verified hash
at that height records `sources_disagree`. The headers for both blocks of a range are read at once,
and a route whose reads failed in the last ten seconds is not asked, since every such match would
wait on it. The basis records which instance the evidence is credited to, not every one that agreed
with it. Requests share a fetch only within one routing scope: the same pin, failover setting,
upstream transport (HTTP unless the request names one) and exclusions, so a pinned or excluding
request reads only within its scope, and joins only requests that have the same one.

An accepted answer waits for missing evidence at most 500 ms per request, and never closer
than 50 ms to the request deadline. A bloom that rules the filter out proves an empty answer
for its block without receipts, but never judges rows. A header's hash binds its bloom but not
the bloom to its receipts, so an all-zero bloom rules the filter out only when the receipts root
is the empty one, and otherwise the receipts are read. A bloom with some bits set is trusted to
hold every log's bits, so on a chain whose blooms leave some logs out, a matching log can still
hide behind a bloom that rules the filter out. Rows are never judged by a bloom: when rows name a block whose only
evidence is its bloom, the block is fetched again within the same wait with a filter that
admits every log, an empty bloom included, so its receipts judge the rows, and without them in
time the answer is unverified (`bloom_only`). Rows naming a verified block at a transaction
index past its last receipt are not committed by its receipts root, as with logs some chains add
outside their receipts, and leave the answer unverified (`beyond_receipts`) unless the rest of
the answer contradicts the evidence. Otherwise `LogProof.compare` judges the answer. In a range
of two blocks each block gets its own verdict, from its own evidence and the rows at its number,
and the range takes the first in this order: a contradiction, rows naming another block, a log
missing where the answer has no row, a row Lasso can't read, missing evidence, a match. When both
blocks' evidence is in hand the whole answer is judged too, for its order across the blocks and
for rows outside them. So while the other block's evidence is missing, a conflict at one block
opens a dispute, a contradiction there refuses the answer, and a row Lasso can't read there holds
it. A row whose block number `LogProof` does not read, or that has a miscased `blockNumber` or
`blockHash` key, may be in either block, unless its numbers, or its hashes, all name the other block
and nothing in it names this one: a log is not called missing while such a row may be it, unless the
rows there that do read, up to the last receipt, are altered or extra. While the other block's
evidence is missing, rows past the last receipt, or whose transaction hashes the header's list
disagrees with, do not hold the answer: it is served unverified. A match on another operator's evidence still
needs the answering
upstream to name each numbered block its rows leave out, since an empty answer names no block:
its own header, read within the remaining wait, must report the evidence's hash. Another hash, a
null block, a late or failed read, or a route that cannot serve headers leaves the match served
as it is and unverified (`unnamed`). That header is not read from a route whose reads failed in
the last ten seconds, and a header read that errs or runs late marks the route so, as an
evidence fetch does. Rows in a block name its hash, so a block with a returned row needs no such
read. Only receipts refuse rows. Rows at a numbered height that name another hash than
the evidence's are judged by that block's receipts, read by hash within the same wait; the
header hash commits the receipts root, so any route may serve them, and the instance whose header
named the evidence's block is asked last. An answer with no row in a numbered block whose
receipts hold a log the filter selects is `omitted`. It names no block there, and a header read
separately, even from its own upstream, does not say which block it came from: near the tip the
answer can be right and the logs an abandoned block's. So neither is served and no other
candidate is tried when it is the request's first answer: the request ends in the dispute error, whatever `on_dispute/0` says and
whatever the rows at a range's other height show, unless rows contradict the receipts of the
block they name. As an alternate it is only refused. This gives up replacing an answer that left out a whole block's logs. A block
the caller named by hash has no such doubt, so a log missing there refuses the answer. What
refuses, backs or holds an answer once upstreams name different blocks is described in
[When providers disagree](LOG_VERIFICATION.md#when-providers-disagree); a backed answer is served
unverified (`sources_disagree`), and an unbacked one is held as `sources_disagree`.
A contradiction (an omitted, altered, extra or
reordered row) releases the answer and fails over like a typed head-policy rejection, within the
request's pins, deadline and send budget, and exhaustion answers
`-32000 Upstream logs contradict block evidence`. A `sources_disagree` or
`transaction_hash_mismatch` answer is held, unreleased, and the request's other
candidates are tried within its pins, deadline and send budget. So is a `malformed_answer`: its
blocks are proven, but a row the proof cannot read cannot be shown to match them. A held answer
with no row in a numbered block whose evidence has not come tries no alternate, since that
evidence could come later and show logs there. When it has none at a height where an alternate has
rows, and the alternate's blocks stay in dispute at either height, the request ends in the dispute
error, even if a header backs those rows: an abandoned block's logs would otherwise replace a
right silence there.
While an answer is held, a history refusal spends one of those sends, so a caller who already has an
answer does not wait on every provider that pruned the block. An answer with
rows past the last receipt (`beyond_receipts`) is held too, since one provider can add such a
row. It gives way only to an alternate that matches the same blocks' evidence, whoever supplied
that evidence: the rows name the block's hash and the evidence is bound to it, so a matched
alternate holds exactly the logs that block commits to. It is served unverified
(`beyond_receipts`), since the rows it lacks may be logs the chain keeps outside its receipts.
Completeness covers only what the block's header commits to, so on a chain whose nodes return
logs outside the receipts, a first answer without those logs still counts as complete, and Lasso
cannot tell they are missing. An alternate with such rows as well
ends the walk and the held answer is served, so such a chain pays one extra logs call for such
an answer rather than a walk over every candidate. Any other alternate is released and the walk
goes on. For an answer held for another reason, the first alternate that
matches the evidence is served, as is one that holds every log the evidence has
(`beyond_receipts`, `bloom_only`) or that no check judged (`disabled`); any other is released
and the walk goes on. An alternate whose final verdict is `transactions_unlisted` never replaces
a held answer, since nothing was compared with its transaction hashes. Nor does a
`beyond_receipts` or `bloom_only` one with such hashes or a repeated key: its verdict names its
other rows, and the plan's `unproven_rows?` tells the runner about these. One that backs a disputed
block ends as `sources_disagree` instead, so it can be served, unverified, without a usable list. A checked alternate replaces a `transaction_hash_mismatch`
hold only when its evidence is `independent`, so a provider, or another endpoint of its operator,
whose answer matches a block it invented itself never does. Such a replacement, and any
alternate served after a header in the request named another block, is served unverified (`sources_disagree`): the held answer's upstream was never
shown to hold the same block, and a block that hashes correctly is not shown to be on the chain.
The runner retains the provisional answer and its evidence, and the Engine
drives the alternate client sends through the existing retry path. If no eligible alternate
replaces the held answer, the runner serves it unverified to a live caller. A held
`sources_disagree` answer is the exception: upstreams name different blocks at one height and none of the others
settled it, so the caller gets the retryable `-32000 Upstreams disagree about this block, retry`
instead, its Outcome carries `log_dispute: true`, and `[:lasso, :rpc, :log_evidence, :dispute]`
counts it. Before that, the other candidates are tried, and only one that backs the disputed
blocks settles it, by its rows or, where the held answer has no rows either, by its own header.
`LassoCore.LogEvidence.on_dispute/0` holds the choice of the error;
`:serve_marked` serves the answer unverified as for any other hold. Missing evidence alone leaves
an answer unverified. Once the providers have named conflicting blocks, an unfinished check can
leave that dispute unresolved. With the default policy, the caller then receives the retryable
dispute error. The check's limits are listed in [Log verification](LOG_VERIFICATION.md#limits).
If the caller has gone, the runner releases the answer. Outside a hold, late, failed or unreadable evidence, a crash, or a full
node leaves the answer's bytes unchanged and unverified. `own_evidence` and `unnamed`
are matches for serving. They and `transactions_unlisted` leave `completeness` and `log_contents` unverified and do not themselves
start failover. A matched answer skips missing-block recovery, one of these included. Neither the check nor a gap in evidence reports to the answering upstream's breaker.
Setting `:lasso, :log_evidence` to `false` also leaves a request already running unverified
(`disabled`); its fetches finish for the cache. Each check emits `[:lasso, :rpc, :log_evidence]`
with its verdict, reason, evidence basis and wait, and each evidence read emits
`[:lasso, :rpc, :log_evidence, :read]` once, with its method. Every `:log_evidence` event names the
provider and the profile it was routed in, so a host's `:metrics_scope` can bound both. The basis is
`:same_source` when any block's evidence, fetched or cached, is credited to the answering
upstream's operator or to an unknown one, `:independent` when it is all credited to other known
operators, and `:none` without evidence. `:independent` does not mean the block is canonical: two upstreams that invent the same
block vouch for each other.
The request keeps the verdict, basis and verified block hashes for client log metadata.

At `verify_logs: after` the runner makes no check. `LogEvidence.decide/1` also draws one request in
`verify_logs_sample`. Where the pipeline ends a drawn request with an upstream's answer, restored or
not, `LogEvidence.check_after/3` starts a task for it and returns, so the answer waits for that
start, but for no evidence. The task gets only what the check reads of the request, never the
routing plan it captured, since the answer waits while that is copied. It runs the check described
above, from its first evidence read to its verdict, with the request's own time limit counted from
then and the same fetches, cache and 32 fetch slots. `Lasso.LogCheckSupervisor` runs at most 8 of
them, and a reply over 2 MB gets none, so they hold at most 16 MB of replies. An answer past either
limit, or one that comes while that supervisor is down, is dropped from checking and
`[:lasso, :rpc, :log_evidence, :dropped]` counts it, since a queue would hold memory that grows with
load. A request pinned to a provider isn't checked. Client metadata names the level and stays unverified. The
verdict isn't kept for the client to ask for: that would hold a result per request, and an answer
not drawn or dropped has none.

Only a contradiction, which receipts prove, is logged, with the blocks that prove it and whose evidence
that was. Every other verdict says nothing about the provider, and none changes a route or reports to the
breaker.

### Transport Implementations

**HTTP Transport** (`Lasso.RPC.Transports.HTTP`)

- Uses Finch connection pools for HTTP/2 multiplexing
- Per-provider circuit breaker wraps all requests

**WebSocket Transport** (`Lasso.RPC.Transports.WebSocket`)

- Uses persistent WSConnection GenServers
- Supports both unary calls and subscriptions
- Correlation ID mapping for request/response

---

## WebSocket Subscription Management

WebSocket subscriptions with multiplexing and automatic failover.

### Architecture

```
Client (Viem/Wagmi)
     ↓
RPCSocket (Phoenix Channel)
     ↓
SubscriptionRouter
     ↓
UpstreamSubscriptionPool (multiplexing)
     ↓
WSConnection (upstream provider)
     ↓
StreamCoordinator (per-subscription key)
     ↓
├─→ Backfill → GapFiller (HTTP backfill)
└─→ ClientSubscriptionRegistry (fan-out)
```

### Multiplexing

100 clients subscribing to `eth_subscribe("newHeads")` share a single upstream subscription.

### Failover with Gap-Filling

On provider failure mid-stream:

1. StreamCoordinator detects failure
2. Computes gap: `last_seen_block` to current head
3. Backfill reconciles missed blocks and logs via GapFiller HTTP requests
4. Injects backfilled events into stream
5. Subscribes to new provider

Replay fills gaps where it can; see the `logs` limits in [CONFIGURATION.md](CONFIGURATION.md#websocket).

---

## Block Height Monitoring

Lasso tracks blockchain state using HTTP polling as a reliable foundation with optional WebSocket subscription.

### BlockSync System Architecture

**Dual-Strategy Design:**

**HTTP Polling** (Always Running):

- Bounded observation delay (`probe_interval_ms`)
- Polls every upstream on a chain in the same round, so heights describe the
  same moment apart from when each answer lands
- Captures available reference evidence before HTTP polls
- Resilient to WebSocket failures

**WebSocket Subscription** (Optional):

- Sub-second block notifications when healthy
- Degrades gracefully to HTTP on failure

HTTP polling provides predictable observation delay, enabling fair lag comparison across providers. WebSocket subscriptions can stale unpredictably (network issues, rate limits, provider cleanup), causing unbounded observation delay.

### BlockSync Components

**BlockSync.Worker** (`Lasso.BlockSync.Worker`)

Per-provider GenServer managing block height tracking:

```
┌─────────────────────────────────────┐
│      BlockSync.Worker               │
├─────────────────────────────────────┤
│  HTTP: eth_blockNumber polling      │
│  WS (optional): newHeads events     │
└─────────────────────────────────────┘
           ↓
    BlockSync.Registry (ETS)
```

**Operating Modes**:

- `:http_only` - HTTP polling only
- `:http_with_ws` - HTTP + WebSocket subscription

**BlockSync.Round** (`Lasso.BlockSync.Round`)

- Per-chain GenServer under `Lasso.BlockSync.RoundSupervisor` that asks every
  Worker on the chain for its head in the same tick: its `newHeads` head while
  that feeds it, otherwise an HTTP poll
- Closes each round at its own poll deadline, so rounds overlap, and judges
  each profile with at least two of its head-observing upstreams in the round,
  recording their lags for that profile; other profiles keep the lags they have
- Measures each lag against the round's mark, crediting an upstream that
  answered before the mark with the whole blocks its head-comparison block
  time fits in between; measured cadence is not consulted
- Starts a round at once when an upstream's head feed switches or its
  `newHeads` head moves backward
- Sends no requests itself; each poll runs in its Worker's disposable owner
  process, so one upstream's failure costs only that upstream's answer

A Worker checks each HTTP head it polls before handing it on
(`LassoCore.Head.identity_check/7`), against its own last polled head, kept with
when it was first seen so that a head a client read reports never stands in for
it. A head more than an hour of blocks above that head, credited with the blocks
made since, or above every other upstream's fresh head whose identity is not
rejected, asks the probe coordinator for an identity probe without its due
spacing, and still counts as usual. Each far head asks again, paced by the
coordinator's backoff, until a verdict from a probe captured after the first
ask; meanwhile the last head stays the one from before the jump. An answered
upstream is not compared with its peers again until one of its heads is no
higher than a peer's, but a further jump above its own last head asks again. A
rejection refuses the provider's HTTP and WebSocket reads as any identity
probe's does. Without the check,
a provider that switches to a taller chain sets the round's mark until its next
scheduled identity probe (30 minutes apart by default) and makes healthy peers
look behind. Asking at once cuts that to one HTTP head poll plus the probe's
answer, and leaving the head and the provider's place untouched means a right
chain that is merely ahead loses nothing while it waits. Comparing with the
upstream's own last head as well as its peers keeps two providers that switch
together from hiding each other.

**BlockSync.Registry** (`Lasso.BlockSync.Registry`)

The local ETS registry keeps the compatibility latest-height row and at most one
validated HTTP fact and one validated WebSocket fact per physical upstream.
The HTTP fact carries any qualified profile references captured before that
poll began. Removing the final profile reference to an upstream clears its
retained facts; a profile reload does not leave a removed upstream voting.

**BlockSync.HeldHeaders** (`Lasso.BlockSync.HeldHeaders`)

Keeps the last 64 `newHeads` headers of each upstream whole, enough for the newest 32 heights
when blocks are replaced, so a caller can read a recent block's logs bloom without a request. The registry's facts keep only a head's height, hash and
time. Holding a header means hashing it, so a chain's headers are held only from the first time
someone asks for them, and a header that doesn't hash to its own `hash`, or has a field over its
size, is never held. A head that can't be held still shows its upstream moved on: its height
counts towards the newest, but no block leads back from it. `at/2` returns every header held at a
height with the upstream that sent it, since upstreams can name different blocks there, and
includes blocks since replaced; `named/2` returns those of one block. `on_chain?/2` says whether held parent links lead from the newest
block back to a given one, so it says no while no head at the newest height could be held. An
upstream that disconnects or lags keeps its last head until every chain that uses it sleeps, so a
yes means "on the newest chain held", not "current now". Neither shows that a block is canonical.

**Profile-scoped reference** (`Lasso.Providers.HeadEvidence` and
`Lasso.Observations.HeadComparison`)

A snapshot contains only the active physical upstreams for one `(profile,
chain)` pair. Each upstream has one vote, even when it has both transport
facts or is shared by several profiles. Recent WebSocket evidence represents
an upstream when it is close enough to the latest observation; otherwise the
latest fact does. The comparison aligns observation times only to decide
whether votes agree. Its reference height always comes from a concrete
upstream observation, never from a projected block.

At least two agreeing upstreams and a strict majority of current voters are
required for a **qualified** reference. A single voter is uncorroborated;
conflicting heads are ambiguous, and no voters means unavailable. The
reference freshness window is bounded from the head-comparison block time
(30–60 seconds): the profile's `block_time_ms`, else the value
`config/profiles/public.yml` ships for the chain ID, read when Lasso is built,
else 12 s. The head policy's floor lifetime uses the same block time. Head
polling, observation freshness and the head policy's maximum head age read only
the profile's own value. The
agreement window is 2 seconds. These are local observations, not fork finality or
fleet-wide consensus.

Head comparison falls back to the shipped block time because a profile that
leaves `block_time_ms` out on a fast chain otherwise compares heads at 12 s
blocks. That makes an upstream polled a moment ago look behind for blocks it
already has, so an upstream that is never observed wins reads of new blocks.
Head polling stays on the profile's own value so that the fallback never
changes how often Lasso calls an upstream.

When recent WebSocket facts report different concrete hashes at the same
height, height alignment cannot qualify them. A strict physical majority must
report the same hash at that height; unknown hashes cannot break the tie. This
detects an observed branch conflict, not canonical ancestry across heights.

**Request and operator assessment**

Selection captures each route's latest observation once per request and judges
it against what the request needs: a numeric block, the moving head, or
nothing. A route with no fresh observation of its own is judged by its
instance's fresh observation from the other transport, because a WebSocket
route without a live `newHeads` feed has no head evidence of its own while its
HTTP polls keep measuring the same upstream; stale evidence is never borrowed,
and at a fixed block a route borrows nothing once its own observation reached
the block, nor evidence below its own last height, which most likely comes from
a different backend.
For the moving head, a route is deferred when the latest head round
that judged its profile found its upstream more than the agreement band behind
that round's mark; passive observations never change that verdict. For a
numeric block, a route is deferred when its fresh observation stays short of
the block even after crediting the blocks the chain could have produced since;
a route whose round lag exceeds the band and whose observation stays more than
the band below the height that round said it should have reached gets no credit.
A route fresh at the qualified reference height on a different hash is
deferred too. A height-only report at the stored height renews the height
and keeps the stored block hash, which still expires on the clock of the
header that brought it. Deferral stays within the route's health tier and never excludes
it; see [Head freshness](ROUTING.md#head-freshness). Operator
assessment is separate: the dashboard compares HTTP observations with the
reference captured before their poll and WebSocket observations with the
current qualified reference, using `monitoring.lag_alert_threshold_blocks`. A
stale fact, missing poll reference, wrong scope, or unqualified snapshot is
**unknown**, not a lagging verdict, and a same-height hash conflicting with the
qualified majority is also unknown to operators. For its lag component, any eligible
transport means synced; all assessable transports must lag before it reports
lagging. Circuit, rate-limit, and connection states still affect overall
provider status. The Prometheus head lag gauge reports the round lag selection
uses for the moving head, so it does not depend on a qualified reference: with
two upstreams that disagree, the snapshot is ambiguous but each round still
measures the lower one's lag.

Declared age limits use a fresh, qualified head from the request's own profile.
An uncorroborated, ambiguous, missing, or stale head leaves the age unknown.
Absolute block floors still apply to known block heights. For block-hash reads,
providers with full or undeclared history for the resource go first within the
availability tier, with finite-depth providers still eligible as fallbacks.
An explicit provider pin still goes first when eligible, including when the pin
allows failover.

The older chain-wide `ChainState.consensus_height/1` remains available for
compatibility callers. It derives a P75 height from fresh observations
(maximum with fewer than four providers), with bounded time alignment for HTTP
samples. `BlockTimeMeasurement` tracks a dynamic interval for that older
optimistic calculation. This chain-wide height does not qualify a
profile-scoped routing or dashboard verdict.

### Health Probing

**Lasso.Providers.ProbeCoordinator**

Per-chain health probe coordinator (one per unique chain):

- 200ms tick cycle, probes one instance per tick
- Periodic `eth_chainId` probes (health check + version detection)
- Exponential backoff on failure (2s base, 30s max, ±20% jitter)
- Probes an instance on the next tick after a request to it times out, beside the scheduled visit, with at most one probe of an instance in flight
- After such a probe succeeds, the next one waits the instance's chain-identity interval, at least 2s and at most 60s, so an upstream that answers probes while its reads time out is not probed every few seconds
- Reports chain identity and probe health; two consecutive timeouts open the HTTP circuit: two probes, or an HTTP request and a probe that ends after it
- After a request over a WebSocket times out, probes the instance over that socket instead, and opens the socket's circuit if the provider replies to nothing on it for 5 s. The probes then go on until one is answered, which closes the circuit
- Probes an instance on the next tick after its BlockSync Worker polls a far head, without the spacing that follows a due probe's success
- Writes health status to `:lasso_instance_state` ETS

**Configuration**:

```yaml
chains:
  ethereum:
    block_time_ms: 12000 # Head agreement band and block credit
    monitoring:
      lag_alert_threshold_blocks: 5
```

Note: `probe_interval_ms` is no longer configurable per profile. ProbeCoordinator uses a fixed 200ms tick interval with per-instance exponential backoff.

### Health Probe Backoff

ProbeCoordinator implements exponential backoff for degraded instances to reduce probe load:

| Consecutive Failures | Backoff |
|---------------------|---------|
| 0-1 | 0 (probe on next tick) |
| 2 | 2 seconds |
| 3 | 4 seconds |
| 4 | 8 seconds |
| 5 | 16 seconds |
| 6+ | 30 seconds (capped) |

- Backoff uses monotonic time to avoid wall-clock jump issues
- ±20% jitter prevents synchronized probe storms across instances
- Backoff resets immediately on success
- Each instance tracks its own backoff state independently
- Probes are dispatched as async Tasks to prevent slow instances from blocking the cycle

---

## Provider Selection

### Available Strategies

**:load_balanced**

- Distributes requests across healthy providers with health-aware tiering

**:fastest**

- The balanced-fast permutation at exponent 8: the quickest measured upstream takes nearly all traffic, and unmeasured upstreams follow the measured ones while a stale-route hedge measures them
- Reads published routing-evidence summaries rather than BenchmarkStore lifetime averages

**:balanced_fast** (default)

- Scale-free relative latency weights with exponential-race permutation
- Reliable upstreams are weighted on their mean latency, timeouts included; unmeasured ones follow, then unreliable ones
- For 10 seconds after a capacity refusal to a request sent through the request pipeline on this profile and chain, measured routes within four times the quickest mean of those not resting get equal latency weights. A route at five times that mean gets about a ninth of that weight, and one at eight times gets about a thousandth. The quickest mean is taken over routes that aren't resting, or over all of them when every one rests. This spreads reads among quick routes so the fastest one is less likely to hit its limit next.

**:priority**

- Tries upstreams in their configured priority order
- With the profile's `try_hung_providers_last`, off by default, a route that hangs on a method steps back for that method, on every client read this strategy orders, whichever URL it came by. Two client reads in a row that time out there, each after at least half the method's timeout, and get a result from another route put it behind the others for 10 seconds, also when the method's `routes` entry lists it first. If the other route returns an error, such as a revert, that hang isn't counted and the count isn't reset. Nor is a timeout under a [shortened deadline](#shortened-deadlines). Under `verify_logs: full` or `light`, a hang also isn't counted when the read ends by serving an answer the check had held, or, at `full`, in an error from the check: the dispute error, or the one returned when it refused every answer. While every `eth_getLogs` read ends in one of these ways, a provider that hangs on the method doesn't step back, and each read still waits out its share of the timeout. Then one client read tries it first: any answer, an error included, brings it back, and another hang holds it for 10 more seconds. The read is chosen when its candidates are ordered, so one that never reaches the route, or whose client leaves, costs another 10 seconds. An answer outweighs every hang whose try began before it. The route still serves when the others can't, but as a last resort: a send to a route that hasn't stepped back keeps no time for those that have. It splits its time as usual while another route that hasn't stepped back can serve the read, and only when none is left does a slow answer get all the time left. A send to a stepped-back route, the read that tries it again included, splits its time as usual. The cost is a read whose first route hangs while a stepped-back one, its only alternative, has recovered: it fails, where the configured order would have served it. A read marks its stepped-back routes once, when its candidates are ordered. Each read takes the setting from its routing plan, so one that recaptures the plan after a reload may switch for its remaining tries. A read that runs with it off throughout keeps the configured order and writes nothing; one under way when it is turned off may still count a hang it saw before. The counts belong to the route, so the profiles with the setting on share them, and turning it off leaves them in place. Without this, every read of that method would first wait out its share of the timeout, because a circuit opens for a whole route and other methods' answers keep it closed. Only an answer within its try counts, over HTTP and WebSocket alike, because Lasso never uses a later one. So an upstream whose answers always come after the try steps back like one that hangs, and is still tried again every 10 seconds. Only client reads count or clear: Lasso's own requests, such as block polls and gap filling, do neither. Those, pinned reads, other strategies, sends and subscriptions are never reordered ([`Lasso.RPC.ReadStepBack`](../lib/lasso/core/selection/read_step_back.ex)).

Each strategy has a URL preset: `/fastest`, `/balanced-fast` (alias `/latency-weighted`),
`/load-balanced` (alias `/round-robin`) and `/priority`, under both `/rpc/` and
`/rpc/profile/:profile/` (`LassoWeb.Router`).

A URL that names no strategy uses the one its chain or profile sets with `strategy`, else the
node's default, so a configured provider order holds without a special URL. The file loader
stores the profile's value on each chain that sets none, and `Strategies.Registry.default_strategy/3`
reads it from the published chain for every HTTP request and WebSocket message, so a reload
reaches open connections. A pinned request keeps the node's default, since it has no upstream to
choose. Upstream subscriptions are always placed by `:priority`.

### Selection API

[`Lasso.RPC.Selection`](../lib/lasso/core/selection/selection.ex) holds the
selection API and its types. `select_channels/4` returns a plain list of
[`Channel`](../lib/lasso/core/transport/channel.ex) structs.

---

## Circuit Breaker System

Per-instance HTTP circuit breakers and per-socket WS circuit breakers. Instances
attached to one physical socket share its WS breaker, because one connection's
failures say the same thing about each of them.

### State Machine

- **:closed** → **:open**: After `failure_threshold` counted failures since the
  count was last cleared. A client success clears it; a system success clears it
  only if no client request has failed since the last success
- **:open** → **:half_open**: After `recovery_timeout`
- **:half_open** → **:closed**: On one successful half-open attempt
- **:half_open** → **:open**: On any counted failure, for the same
  `recovery_timeout`. If a request holding the half-open lease times out, it
  releases the lease and the circuit stays half-open. This keeps one caller's
  short budget from restarting the cooldown for everyone. A dispatched client
  request or head poll that times out asks for an `eth_chainId` probe over the same
  transport, unless a [shortened deadline](#shortened-deadlines) cut it off, and that
  probe's timeout opens that transport's circuit.

The cooldown is `recovery_timeout`, 1 second by default, plus up to 5% jitter.
Every open starts the same cooldown. Half-open admits one leased attempt at a
time, from a client request or a head poll. If each trial promptly returns a
counted failure, the provider receives about one trial per cooldown per node and
circuit. Profiles that share the upstream share the breaker. When every
candidate's circuit is open, the request is refused with the shortest remaining
cooldown; the next request after it expires makes the half-open attempt, so the
next eligible request after the cooldown can test recovery. An open that
interrupts a half-open attempt, such as a probe timeout, drops that attempt's
report as stale, and its lease gives way to the next half-open attempt. A breaker
process that restarts during one does the same, so the route does not wait for an
attempt whose result it would drop. The interrupted attempt still runs to its own
deadline, so the upstream can see more than one attempt in flight for that long,
and only the newest one's report counts.

Proven pre-send HTTP connection failures, a connect timeout included, open the
circuit after three failures. While a connection-class circuit is half-open with
its lease free, the route keeps its normal priority position, so ordinary requests
can recover it even with background observations disabled. A refused connection
says nothing about how the provider behaves once connected, so a half-open trial
that connects and times out ends that priority, as it did when that timeout
reopened the circuit, unless a [shortened deadline](#shortened-deadlines) cut it
off. The route then ranks like any other half-open route, behind closed peers,
until a success closes the circuit or
refused connections reopen it. An open the probe coordinator requests keeps the
mark, so gap filling still retries that provider for a backfill it refused. Rate
limits never open a circuit, and they leave the success score alone. The rules a
rest keeps, and the faults they rule out, are in [Rests](RESTS.md). A refused
transport rests for the wait the reply states, up to 10 minutes, else for 250 ms. Each refusal after
that rest ends, with no answer in between, rests for the longer of its stated wait and
a doubling rest of 500 ms, then 1 s, 2 s and so on up to 10 minutes. A refusal to a
request that was already out when the newest refusal arrived rests at the current step and
does not double, so one burst counts once. A refusal's stated wait is the first above zero
from the `Retry-After` header, a body field or the message, whatever the HTTP status, for
reads, signed sends, head checks and probes alike. [Rests](RESTS.md) lists the gaps. A server error whose body is not a
refusal keeps counting against the circuit, `Retry-After` or not. Stated waits are capped
at 10 minutes.
HTTP 402, or wording that plainly says a day's, a month's or a plan's allowance or the
credits are spent, rests it for an hour when it states no wait, even if it also names a
plan tier. A per-second or per-minute capacity refusal other than HTTP 402, or a quota
refusal with no clear sign that the plan is spent, uses the ordinary rest schedule. A
limit on one request's size, range or result count alone leaves the route available.
A refusal during a rest can extend it, including when a spent plan calls for an
hour. It does not advance the doubling schedule. An answer on the same instance and
transport, to any request sent through the request pipeline (client requests, head checks,
backfills and Lasso's other own reads), ends the rest and resets the schedule if its
request started after the newest refusal arrived. The start is taken before the request
checks whether its provider rests: when a client request arrives, for a head check just
before its schedule looks for a rest, and for Lasso's other own reads when each one starts. So an answer already in flight when a refusal lands
never ends that rest, and neither does a later attempt of a request that began before it. A chain identity probe's refusal, HTTP 402
included, rests the provider by the same rule, also while the instance's circuit breaker is
restarting or not yet started, and a probe's answer ends nothing. A rest carries no breaker
epoch: a breaker restart or a socket reconnect leaves it as it was, and removing the
instance deletes it. A reply to a request sent before the instance was added, or one that
arrives after it was removed, writes no rest. `LassoCore.Rest.next/4` decides each change, and
`InstanceState.rest/4` keeps the result in one row per instance and transport on each
node, which every profile, route, head check, probe schedule and dashboard reads. While it
rests, the provider ranks after every provider that is not resting, and it still serves
when no other route remains. The rest covers that transport of that instance only, so the
provider's other transport and its other chains keep serving. A WebSocket circuit that went
half-open stays half-open until a WebSocket read succeeds, because head checks are HTTP only
and a probe closes a circuit only after a silent one, as described below, so that transport
may serve only one read at a time after its rest. Scheduled HTTP head checks and probes
requested after a timeout skip a resting route. Periodic chain-identity probes can still run
during the rest. A refusal the probe reads as capacity (HTTP 402, 403 or 429, or a JSON-RPC
error or 5xx body the shared classifier calls a rate limit) makes those probes back off for
at least 30 seconds. A successful identity probe alone does not clear the routing rest.

A brief rest gives a busy provider time to recover. Repeated refusals space out later
attempts, and an exhausted plan can need much longer to refill. Keeping the route
available as a last resort lets a read discover a top-up before the rest expires.

A closed-state request timeout is neutral to the circuit, because it shows only
that a provider was slower than that attempt's share of one request's budget. It
asks the probe coordinator to probe the instance instead, over the transport the
request used. The request's timeout is the first in a row and a probe's the second,
which opens that transport's circuit, so an upstream that accepts requests and never
answers still has its circuit opened. On HTTP that probe may already have been waiting
when the request timed out: a read and a probe both went unanswered, which is enough. A
caller with a short budget opens nothing by itself, because the probe waits its own 5
seconds. HTTP probes sent on schedule, or for a head far ahead, open the HTTP circuit at
the second timeout in a row. The breaker drops an open if it has changed state or
restarted since the coordinator read its snapshot, and the next probe timeout reads it
again. An answered probe resets only that count. Except on a WebSocket after a silent
probe, probes never close a circuit or count toward its recovery, and no other probe
outcome reaches the breaker.
Routed request outcomes drive circuit recovery, and those include head polls and the
other system requests sent through the request pipeline.

The cost of opening at one probe timeout falls on a slow but working provider: an
`eth_chainId` over 5 s right after a read timeout now opens the circuit, where it took
two such probes in a row.

Over a WebSocket, silence is judged for the whole socket. While the probe waits, any reply
on that socket keeps the circuit closed, a late one or an error too. A subscription event
is not a reply, so a socket that sends blocks and holds every request still opens. If the
probe was never written, or so late that the provider had less than 5 seconds, or Lasso's
own connection process is too busy to say, nothing opens. A socket that answers
`eth_chainId` but holds reads keeps its circuit closed, as on HTTP. An open circuit does
not cut the socket's subscriptions.

A provider that answers one request at a time, in order, loses its circuit when one slow
read holds the socket for the probe's whole 5 seconds, although it is working. This is
deliberate: a read had already timed out and then nothing at all came back, so new reads
on that socket would wait too. If no other route is left, its reads are refused during the
cooldown, about a second by default, and then admitted one at a time until the circuit
closes.

Head checks bring back an HTTP route. None runs over a WebSocket, and a half-open circuit
ranks behind every closed peer, so no read might ever reach a recovered socket. After a
silent probe the socket is therefore probed again 2 seconds after each unanswered probe,
or once its route no longer rests, and the first reply to a probe closes the circuit. An
error is a reply. So is a refusal for capacity, which rests the route as well. A probe
closes a circuit only after a silent one, and only once, so a socket that answers probes
but holds reads does not open and close over and over. An answer to a probe sent before the
circuit's last change closes nothing, and the probes go on. They end once reads have closed
the circuit, and a silent probe sent before that does not open it again. A silent socket
gets at most 9 of these probes a minute while it stays connected. If it also keeps dropping
its connection it gets about 13 with the default reconnect settings, and never more than 30.

A provider that recovers from a hang on both addresses takes reads over its WebSocket again
once a probe is answered: within about 2 seconds, or about 7 if a probe was waiting that is
never answered. Its HTTP circuit closes when a head check succeeds, up to one
`http_heads_interval_ms` later, even while its socket sends blocks.

A request can reach a half-open provider with little time left after trying a
closed peer. Counting that timeout previously let short-budget callers repeatedly
reopen a working provider's circuit before a head poll could take the lease. A
request timeout now releases the lease so another caller or poll can try.

With steady demand and no other eligible route, a provider that accepts reads and
then hangs can keep one caller per node and circuit waiting through its attempt
budget. For a fixed budget of B milliseconds, the half-open lease can admit about
60,000 / B such callers per minute while the circuit stays half-open. When each
timeout reopened the circuit, the corresponding rate was about
60,000 / (B + 1,000), ignoring default cooldown jitter. At 3 seconds those rates are about 20
and 15 callers a minute. At 150 milliseconds they are about 400 and 52. Time spent
open after probe failures reduces the rate. A closed peer that ranks first and
answers the request spares that caller the wait.

If the HTTP circuit opened on server errors and the provider then answers probes
but hangs on reads, successful probes clear the probe-timeout count. If there is
no successful trial, including a head poll, and no further counted failure, the
circuit stays half-open. Under the previous rule the cooldown occupied about a
quarter of each wait-and-cooldown cycle at 3 seconds and most of it at 150
milliseconds. With no peer, the neutral rule can therefore admit about a third
more waiting callers at 3 seconds and about 7.7 times as many at 150 milliseconds,
ignoring jitter. If the reads start hanging while the circuit is closed, read
timeouts alone leave it closed under either rule.

Under steady traffic with probes eligible, one unanswered probe can open a fully hung
provider's circuit about 5 seconds after the first request timeout on that transport.
The request may already have spent its attempt budget before asking for a probe. Probe
timing has no fixed worst case. Ordinary failure backoff can delay the next probe by up to
36 seconds, an authentication refusal sets a 120-second backoff, and a rate limit can defer
probes until its cooldown expires. Over a WebSocket none of that backoff applies: the
probe goes out at once unless one ended in the last 2 seconds or was answered in the
last 60. A successful request-triggered probe can also
space the next such probe up to 60 seconds from its start. A probe needs an
observation-policy reference and admission. With the default recovery timeout, the
circuit becomes eligible for another trial about a second after each open.

If a live WebSocket hangs while its circuit is half-open, request timeouts leave it
half-open until the probe they ask for reopens it. On a profile with no other eligible
route, one leased request at a time can wait out its attempt budget on that socket.

One successful half-open attempt closes the circuit, whatever opened it. Profiles
share the trial lease, and callers have different budgets. A trial whose budget
expires releases the lease. The first trial that succeeds closes the circuit, so a
recovered provider can serve ordinary traffic immediately after that success. The
cost falls on callers whose budget is shorter than that provider's latency: once
the circuit is closed, such a caller spends its attempt's share of the budget
there and fails unless another provider answers in time, where an open circuit
would have refused it at once. Closed-state timeouts are neutral, so those callers
do not reopen the circuit. The probe coordinator's `eth_chainId` success closes no
circuit but a WebSocket's after a silent probe, because that answer says little about
whether the provider can serve reads.

System requests must still close a circuit. While a peer's circuit is closed and
not rate-limited, a half-open HTTP route ranks behind it
(`Lasso.RPC.Selection.CandidateCursor`, `LassoCore.Rank`), so client requests
reach the half-open route only when that peer fails; the exception is a
connection-class route with its lease free. Without head-poll closes, a recovered
provider would stay out of service for as long as its peer stayed healthy, and on
`/priority` the operator's first choice would not come back.

System requests cannot hold a failing circuit closed, though. A closed breaker
remembers whether a client request has failed since the last success. A client
success clears the failure count and that mark. A system success, such as a head
poll's, clears the mark and keeps the count if the mark was set; otherwise it
clears the count too. Answering `eth_blockNumber` says little about whether the
provider serves reads, so failed reads that keep arriving between polls reach the
threshold however often polls succeed. Without the mark, a provider that answered
every poll while failing every read would never open while fewer than the
threshold's worth of reads fell between two polls. Once client failures stop, the
second successful poll after the last one clears the count. So on an idle provider
failed polls never add up across successful ones, and a failed poll cannot join
failed reads from before the last two successful polls to open the circuit.

When failed reads arrive less often than successful polls, an interval with no
failed read clears the accumulated count at its closing poll. The circuit can
still open if enough failures arrive before the next reset. In one-minute CI runs
with a successful poll every second and a five-failure threshold for server
errors, one failing read per second opened the circuit 10 times (50 failed reads).
One failing read every 1.5 seconds produced 40 failed reads and no opens.

The mark does not say which request failed. A backup that receives only the
failovers of a request every provider fails, such as one returning -32603
everywhere, gets no client success to clear its count, so while that request keeps
arriving the backups can open together even though they serve other reads well.
If the primary then fails as well, reads can go unserved while every route is
open. Client reads do reach a half-open backup once no closed route is left, one at
a time, and the first success closes it. In CI runs with good reads every 100 ms
and that request every 300 ms, 10 or 11 good reads went unserved in the first
second after the primary failed, all within one cooldown of the backups opening,
and every read after that was served; with the same workload, main served them all.
A backup that still receives only that request keeps reopening while it lasts.
While that backup is open, other reads have one fewer failover route. The count is
also shared across error types and methods, so a provider that keeps failing one
method opens for all of them.

One success is a thin signal, and a provider that answers it and then misbehaves
makes the circuit flap:

- **Fails after one success.** The circuit closes and callers send it attempts
  until failures reopen it. Each time failures reopen the circuit, at least five
  server-error attempts or three connection-failure attempts have failed. Attempts
  already in flight can add further failures. When client traffic reaches the
  half-open route, the next attempt closes it again a cooldown later, so a cycle
  takes about one second; beside a healthy peer the cycle is the head poll
  interval, as below.
- **Fails reads while head polls succeed.** While failed reads arrive between
  every two polls, successful polls keep them counted and the circuit opens at the
  threshold; when they arrive less often than polls, it opens late or not at
  all, as above.
  Once it is open, a head poll that finds the circuit half-open closes it, failed
  reads reopen it, and client requests skip the half-open route until the next
  poll. If each successful head poll closes the
  circuit and enough reads fail to reopen it before the next poll, the five-error
  threshold costs at least 25 failed attempts per minute at a 12-second interval
  (the default for an unknown block time), 60 at 5 seconds (the floor of the
  default interval), and 300 at 1 second (a configured `http_heads_interval_ms`).
  The three-failure threshold gives 15, 36, and 180 respectively under the same
  conditions. A connection-class route with a free lease can also recover through
  client traffic between polls.
- **Hangs after one success.** Closed-state timeouts are neutral, so callers wait
  out their attempt's share of the budget on it until the probe their timeout asks
  for times out too and reopens the circuit. An upstream that keeps answering `eth_chainId`
  while it hangs on reads is never reopened that way.

A failed read on a failover route goes on to the next provider. If the next
provider answers within the remaining budget, the caller sees the added latency
rather than the failure. A request pinned to one provider gets the
failure, and so does a method Lasso sends only once: `eth_subscribe`,
`eth_unsubscribe`, and methods outside its registry (`LassoCore.MethodKind`,
`LassoCore.Budget`). `eth_sendRawTransaction` and the other registered send
methods fail over.

A WebSocket reconnects on the same backoff whether or not its circuit is open:
none for the first reconnect after a drop, then `reconnect_interval` times the
reconnects already tried, at most 10 seconds, with each wait drawn between three
fifths of that delay and the full delay (`LassoCore.Reconnect`). An attempt that
comes due while the circuit is open is skipped and the next one scheduled. At the
cap a socket whose upstream stays down waits 6 to 10 seconds between attempts,
at most 10 a minute. At the cap, the next reconnect is scheduled within 10
seconds. With a `recovery_timeout` under about 5.7 seconds, so that the cooldown
and its 5% jitter end within 6 seconds, the circuit is no longer open when that
reconnect comes due; a longer cooldown can skip attempts and add waits.
Resubscription requires a successful connection, and a fresh circuit open or the
rate-limited wait can still delay it. The cap applies to any `reconnect_interval`, so an interval
above 10 seconds waits at most 10. The draw spreads sockets that lost the same
upstream across two fifths of the delay. A rate-limited reconnect waits at least
30 seconds.

### Shortened deadlines

A timeout under a [client's own shorter timeout](API_REFERENCE.md#client-timeout), or in
a batch item left under 90% of its method's timeout, only frees the half-open lease. It
asks for no probe, the route keeps the rank it had, and `try_hung_providers_last` doesn't
count it as a hang. So one client's short timeout can't move a provider behind its peers
for everyone.

A client timeout below the method's is always neutral. Otherwise a batch item can still
be cut short, by the batch's 8-second limit or by a client timeout equal to or above the
method's, because both count from the batch's arrival. An item that starts with at least
90% of its method's timeout is treated as a full test of the provider: a timeout counts as
usual, and a log check that runs out of time marks the route it asked as failed, except at
`verify_logs: light`, which never marks it for that.

The cost falls on clients with short timeouts. If every client uses one, a provider that
refused connections and now connects but hangs can keep getting first tries, one request
at a time. Each of those requests loses the first provider's share of its time, then
fails over if there's time left and another provider is eligible.

An ordinary request that takes the lease and times out ends the priority. So does a head
poll, if it takes the lease, is sent and times out. Neither is certain: background checks
can be off, a poll can be skipped, and a client request can hold the lease when the poll
arrives. Two probe timeouts in a row only rest the provider for one cooldown and keep
its priority. A provider can also answer Lasso's identity probes or head polls and still
hang on the client's method. Those answers don't show the hang, and short timeouts don't
lower its rank, so it can keep its place while every caller uses a short timeout.

### Configuration

```elixir
config :lasso, :circuit_breaker,
  failure_threshold: 5,
  recovery_timeout: 1_000
```

### Integration

- Selection excludes providers with open breakers
- Automatic recovery probing in half-open state
- Telemetry events for state transitions

### Telemetry Schema

All circuit breaker events use consistent metadata:

| Event | Required Metadata | Optional Metadata |
|-------|-------------------|-------------------|
| `[:lasso, :circuit_breaker, :open]` | chain, provider_id, transport, from_state, to_state, reason | error_category, failure_count, recovery_timeout_ms |
| `[:lasso, :circuit_breaker, :close]` | chain, provider_id, transport, from_state, to_state, reason | - |
| `[:lasso, :circuit_breaker, :half_open]` | chain, provider_id, transport, from_state, to_state, reason | - |
| `[:lasso, :circuit_breaker, :proactive_recovery]` | chain, provider_id, transport, from_state, to_state, reason | - |
| `[:lasso, :circuit_breaker, :failure]` | chain, provider_id, transport, error_category, circuit_state | - |

**Reason values:**

- `:failure_threshold_exceeded` - Opened due to consecutive failures
- `:reopen_due_to_failure` - Re-opened from half_open after failure
- `:recovered` - Closed after successful recovery
- `:attempt_recovery` - Transitioning to half_open to test recovery
- `:proactive_recovery` - Timer-based recovery attempt
- `:manual_open` / `:manual_close` - Manual intervention

---

## Request Observability

### RequestContext Lifecycle

Each request carries a
[`Lasso.RPC.RequestContext`](../lib/lasso/core/request/request_context.ex);
the struct and its type list the current fields.

### Request Telemetry

The pipeline emits `[:lasso, :rpc, :request, :stop]` with a `duration`
measurement in milliseconds and chain, method, provider, strategy, transport,
result, and failover metadata. Operational logs cover failures and state
transitions. See [Observability](OBSERVABILITY.md) for the supported signals.

### Terminal Outcome

`LassoCore.Outcome` records one terminal result per admitted JSON-RPC request and
per item in a parsed batch. Rejections before or during HTTP parsing,
response-format negotiation failures, and empty or over-limit batches use one
envelope Outcome with the JSON-RPC error code. An HTTP envelope carries the
HTTP status, and a WebSocket envelope has no HTTP status. Parsed items
rejected for a missing profile or unsupported chain still get one request
Outcome apiece. Envelope Outcomes have no method or batch item count and are
never billable. Version 1 carries the operation ID, batch position, method,
chain, request origin and ingress transport,
ending, selected upstream result kind and provider, error code and category,
capability exhaustion, billable status, attempts, retries, an optional host-supplied
compute-unit estimate, normalized routing and timing facts, and for a successful
`eth_getLogs` answer the [filter check](#log-filter-check) on the served reply.
Execution returns the versioned plain map in the response context. Built-in HTTP and WebSocket
adapters call the configured `:lasso, :outcome_callback` synchronously before
replying. The hook may only do local, non-blocking work (an ETS or atomics write,
a cast, or a telemetry event), never I/O or a call. It must not link, trap exits,
or send exit signals. Only catchable failures are isolated. Each admitted item
whose owning process lives to finish it produces an Outcome and is billable
when its answer is handed to the transport or, for a notification, when the
item completes. A notification keeps its dispatch facts and sends no reply.
If the owner ends first, it
publishes `:caller_gone` when it can still publish. A pending WebSocket item
keeps its admission operation ID and reports unknown attempts, retries, and
dispatch certainty. An untrappable kill yields no Outcome. Core emits hook
duration and result on
`[:lasso, :rpc, :outcome, :hook]` and counts hook failures on
`[:lasso, :rpc, :outcome, :hook, :failure]`. System requests skip the host callback.

### Reply projection

Set `:lasso, :reply_callback` to a two-arity function to rewrite client
replies before they are serialized. Core calls it once for each reply to a
request: HTTP and WebSocket requests, and each answered item of an HTTP or
WebSocket batch. Subscription notifications, JSON-RPC notifications and
envelope rejections (parse errors, non-object bodies, empty or oversized
batches, unknown chains or profiles) are not projected. The callback receives
`{:ok, result}` or `{:error, %Lasso.JSONRPC.Error{}}`, where an upstream result
arrives undecoded as a `Lasso.RPC.Response.Success`, and a body-free context:
the JSON-RPC request id, method, chain ID, the Outcome's origin, ingress
transport, batch position, the profile the request path named (nil when it
named none), the service and effective profiles, `provider_id` for the provider
that produced the reply, and `relayed?`, true when the reply is the upstream's
own answer and false when Lasso built it.

The callback returns one of three shapes: the reply it received, unchanged;
`{:ok, value}` with a JSON-encodable value that is not a struct, delivered as
the result under the request's id; or `{:error, %Lasso.JSONRPC.Error{}}` with
an integer code, a binary message and data that is not a struct. A returned
value or error data is encoded once, inside the callback's protection, and
those bytes are delivered. Values must be plain JSON terms: a nested
`Jason.Fragment` or custom encoder is emitted as it encodes. It runs after the
terminal answer and its Outcome are fixed, so it cannot change routing,
attempts, billing facts or the Outcome; only client metadata's `log_check` follows a
replaced answer. It runs inline under the same limits as
the Outcome hook. A projected reply keeps the original reply's response-byte
lease until it is handed off, so a batch of projected replies is charged and
refused like one without projection. A refused WebSocket batch answers each
item with the `-32000` owner error without calling the callback again; each
Outcome keeps its upstream facts and records that error, so the read is not
billable. A settled WebSocket batch whose owner exits before the socket adopts
its bytes is answered the same way, so a projection is not proof of delivery.
If the callback raises, returns any other shape or returns a value
that fails to encode, an error reply is
delivered as `Internal error` with its original code and no data, a result is
delivered unchanged, and Core emits `[:lasso, :rpc, :reply, :hook, :failure]`.
Every call emits its duration on `[:lasso, :rpc, :reply, :hook]`. When the key
is unset, replies and their bytes are unchanged.

### Host admission

An embedded HTTP endpoint can admit requests in a host plug after request
preparation. Set `:lasso_effective_profile`, `:lasso_effective_strategy` and
`:lasso_actor_scope` in the connection's private fields. The host owns refusals
and can add its own response headers with `Plug.Conn.register_before_send/2`.
The opaque scope has an external term size of at most 128 bytes. Core carries
it to the terminal Outcome without exposing it in client metadata or telemetry.

Set `:lasso, :admission` to a module implementing `LassoWeb.RPC.Admission` to
authorize WebSocket upgrades, validated inbound messages, and subscription
delivery. Upgrades and messages both grant `{:ok, route, actor_scope}`. A route
with `strategy: nil` uses the one its profile and chain set, else the node's default. A
message grant applies to the whole batch and leaves the connection scope and
route intact. Subscribe and unsubscribe require the connection route.
Core selects the admission module at upgrade. Configuration changes apply
to new connections. A catchable callback failure refuses admission.
A connect route can include a `:notify` PID. Core
sends it `{:lasso_socket_connected, socket_pid, actor_scope}` after upgrade so
the host can revoke access via `LassoWeb.RPCSocket.close/3`. A host close, or a
delivery refusal `{:close, reason, opts}`, closes with 1008 unless `code:` names
another close code, and `frame:` sends one text frame to the client before CLOSE.
The callback runs inline and must limit itself to local, non-blocking work
without linking, trapping exits, or sending exit signals.

```elixir
defmodule LocalAdmission do
  @behaviour LassoWeb.RPC.Admission
  @route %{profile: "example", strategy: :priority}

  def admit({:connect, _transport_info}), do: {:ok, @route, :example_actor}
  def admit({:message, _methods, _count, scope}), do: {:ok, @route, scope}
  def admit({:delivery, _subscription_id, _scope}), do: :ok
end
```

The example assumes the `example` profile is configured. The callback types
document the HTTP upgrade refusal, JSON-RPC message refusal, and delivery
close shapes.

### Upstream address pinning

Set `:lasso, :custom_origin_resolver` to choose the address dialed for every
upstream connection. It is a function of the hostname that returns
`{:ok, [ip_address]}` or `{:error, reason}`. Every new upstream HTTP connection
calls it, whatever the send (routed requests, block polls, identity probes,
config connectivity checks and discovery), and so does every upstream WebSocket
connection. It runs on the send path, while a send waits for its connection, so
it must only read local state and return promptly. A send that times out
waiting for the resolver is charged as an upstream timeout, for a hostname and
an IP literal alike. Set it before Lasso starts: HTTP pools
take it up at boot. It requires OTP's default `inet` socket backend, and Lasso
refuses to start with a resolver set under the `socket` backend. Unset,
addresses resolve as usual. A host that replaces `:http_client` dials whatever
Lasso sends through that client. Identity probes, connectivity checks and
discovery's limit probes always use the built-in client, so they call the
function either way.

For a hostname, HTTP resolves per connection, not per request. The function
receives the hostname as written in the URL, and the connection tries the answer's addresses
in order. The hostname stays the pool key, the upstream admission key, the
`Host` header, TLS SNI and certificate name, so hostnames sharing an address
share none of these. A resolver's decision applies when a connection opens;
pooled connections are reused without re-checking. A pooled connection keeps its
validated address until it closes. When a request takes a connection from the
pool, Lasso doesn't pick one that has been idle for more than 2 seconds: it
closes it and uses another, opening a new one if none is fresh. The resolver is
asked again only when a new one opens. Finch's `pool_max_idle_time` stops a pool,
closing its connections, after 60 seconds without a checkout; otherwise the
upstream or an error closes it. Lasso keeps no answer between calls.

OTP connects to an IP-literal origin, such as `http://192.0.2.1`, without asking
the resolver, so Lasso asks it before every send to one, within that send's
deadline, even when a pooled connection is idle. The literal is dialed only when
the current answer contains its address; otherwise that send is refused as below.

Lasso's Prometheus labels, attempt evidence, `lasso_meta` and dashboard identify
the configured provider and never carry the dialed address. Finch's
`[:finch, :request, :start]` and `[:finch, :connect, :start]` telemetry report
the configured host: the hostname, or a literal origin's own address. No
separately resolved address appears.

On HTTP, an error, an invalid answer or a raised exception fails the new
connection with `:dial_refused`, before anything is sent: routing tries the next
candidate and no circuit records a failure. A send that finds an idle pooled
connection uses it, so a refusal takes effect for a hostname as its connections
are replaced, and for a literal origin on its next send. Identity probes and
head polls count a refusal as local, so it leaves provider health and readiness
unchanged; a failed connect or TLS handshake, or a head poll whose deadline has
also passed, still counts against the upstream.
When the resolver refuses a WebSocket connection, no circuit records a failure
either, and the connection retries on its reconnect schedule.

### Shared provider capacity

Configure `:lasso, :provider_capacity` with a `Lasso.RPC.ProviderCapacity`
adapter for dispatch, upstream WebSocket connections and subscriptions, and discovery. A
dispatch denial skips the binding before a send is reserved. It records no
upstream failure. A connection denial delays the socket open by the host's
retry interval, so its HTTP routes stay available. Each physical open, including
a reconnect, requires a new grant. The connection owner releases the grant
when that socket generation ends or its open fails.
The subscription manager acquires a lease only when opening a physical
upstream subscription. The same lease covers shared members and retirement.
An unconfirmed unsubscribe keeps the lease until a successful retry or
definitive connection loss. A timed-out subscribe keeps its lease until the
connection is lost, since the upstream subscription ID is unknown.
An acquire callback failure is counted and routing proceeds without a lease.
Each acquire receives a `target` in its facts. Routed work uses
`{:instance, instance_id, transport}`. A physical socket takes one connection
lease however many instances attach to it. Connection and subscription
acquires add a `socket` fact with the socket ID, and their target names an
attached instance. Unresolved discovery uses
`{:endpoint, url, transport}`, using the run's input URL without Basic
credentials and the transport indicated by its scheme. Discovery acquires
one lease before a run and holds it across all of its HTTP and WebSocket
probes. A denial returns `{:deny, retry_after_ms, reason}` before any probe
is sent and produces no provider evidence or configuration recommendation.
Owners release acquired leases when the work ends if they are alive to do
so. The host monitors the owner PID received at acquire and reclaims the
lease if that owner is killed. With a `Lasso.Fleet.Projection` builder
configured, dispatch, connection and subscription facts also carry the
`projection` of the publication the acquisition captured.

### Client-Visible Metadata (Opt-in)

**Query parameter**: `?include_meta=headers|body`

**Headers mode**:

```
X-Lasso-Request-ID: uuid
X-Lasso-Meta: eyJ2ZXJzaW9u... (base64url JSON)
```

**Body mode**:

```json
{
  "jsonrpc": "2.0",
  "result": "0x8471c9a",
  "lasso_meta": {
    "request_id": "uuid",
    "strategy": "fastest",
    "selected_provider": { "id": "ethereum_drpc" }
  }
}
```

A successful `eth_getLogs` answer also carries `log_check` (see
[Log filter check](#log-filter-check)) in headers, body, each batch item and the
WebSocket `lasso_meta` notification. Metadata whose encoding exceeds
`max_meta_header_bytes` (4,096 by default) drops the `X-Lasso-Meta` header, so a batch of
more than two or three items usually needs body mode.

---

## Provider Capabilities System

Adapters validate requests before sending upstream to prevent rejections and unnecessary failovers.

### Lazy Parameter Validation

1. Filter candidates by method support
2. Select ordered channels
3. Validate params for selected channel
4. On validation failure: failover to next channel

### Declarative Capabilities

Provider capabilities are declared in YAML and evaluated by a single engine (`Lasso.RPC.Providers.Capabilities`):

```yaml
providers:
  - id: "ethereum_drpc"
    url: "https://eth.drpc.org"
    capabilities:
      unsupported_categories: []
      unsupported_methods: []
      limits:
        max_block_range: 10000
      error_rules:
        - code: 30
          message_contains: "timeout on the free tier"
          category: rate_limit
        - code: 35
          category: capability_violation
```

When `capabilities` is omitted, defaults to permissive behavior (only `:local_only` methods blocked).

The capabilities engine handles:
- **Method filtering**: `unsupported_categories`, `unsupported_methods` and the allow list `supported_methods`. In the two method lists, a name ending in `*` matches by prefix
- **Parameter validation** uses `max_block_range` for `eth_getLogs`.
- **Declared history** uses `limits.history_from` to exclude requests known to
  predate the resource's depth. Selection captures the block selector and one
  qualified head reference per phase. Hash reads keep every otherwise eligible
  provider and use the existing deferred tier for finite depths. A resource
  declaration takes precedence over learned refusal evidence. Without one,
  learned refusals can move a provider back in the order.
- **Error classification**: `error_rules` evaluated top-to-bottom, first match wins

---

## Error Classification

Composable error categorization with per-provider overrides via capabilities.

### Classification Flow

```elixir
# 1. Try per-provider error_rules from capabilities
case Capabilities.classify_error(code, message, capabilities) do
  {:ok, category} -> category
  :default -> ErrorClassification.categorize(code, message)
end

# 2. Derive behavior from category
%{
  category: category,
  retriable?: retriable?(category),
  breaker_penalty?: breaker_penalty?(category)
}
```

### Categories

**Retriable** (triggers failover):

- `:rate_limit`, `:network_error`, `:server_error`
- `:capability_violation`, `:method_not_found`, `:method_error`
- `:auth_error`, `:internal_error`, `:chain_error`, `:block_not_available`

**Non-retriable**:

- `:invalid_params`, `:invalid_request`, `:parse_error`, `:user_error`, `:client_error`

A JSON-RPC error with code 429 is `:rate_limit` whatever its message, since it
carries HTTP 429 in the error envelope; a message about some other failure would
otherwise count a provider's own throttling against its circuit. Explicit
execution-revert and invalid-argument wording still outranks the code, because the
caller caused that error. The whole message `request limit reached` is `:rate_limit`
under any code that is not definitive. It is matched only whole, ignoring case,
surrounding whitespace and one trailing period, because the same words also end
block-range and gas-limit refusals.

**No circuit breaker penalty**:

- `:rate_limit` - Temporary backpressure with known recovery
- `:capability_violation` - Permanent constraint, not transient failure
- `:block_not_available` - Provider healthy but slightly behind chain head
- `:client_error` - Client fault, not a provider failure

---

## Configuration Management

### ConfigStore

ConfigStore reads configuration from the committed fleet snapshot.

```elixir
{:ok, chain_config} = ConfigStore.get_chain(profile, "ethereum")
{:ok, provider_config} = ConfigStore.get_provider(profile, "ethereum", "alchemy")
```

### Profile Loading

**Two-phase initialization**:

1. After the worker supervisors start, bootstrap asks the built-in source to load the profile
   documents and submit a revision.
2. The Publisher validates the documents, builds the fleet and indexes, and commits the
   snapshot. Phoenix starts after publication and bootstrap complete.

**Configuration backend abstraction**:

- File backend: Loads from `config/profiles/*.yml`

---

## JSON-RPC Compatibility

Drop-in replacement for existing RPC URLs.

### Supported Transports

- **HTTP**: Unary JSON-RPC methods
- **WebSocket**: Both unary calls and subscriptions (`eth_subscribe`)

### Method Support

**Read-only methods** (full support):

- Block queries: `eth_blockNumber`, `eth_getBlockByNumber`
- State queries: `eth_getBalance`, `eth_call`, `eth_getLogs`
- Gas queries: `eth_gasPrice`, `eth_estimateGas`

**Subscriptions** (WebSocket):

- `eth_subscribe("newHeads")`
- `eth_subscribe("logs", filter)`
- `eth_unsubscribe(subscription_id)`

WebSocket batches run one item at a time in a socket-owned batch worker using the same bounded executor, deadlines and 8-second cap as HTTP, so a large batch at a slow provider can lose its last items.

**Batch Requests** (HTTP):

- JSON-RPC batch arrays supported, up to 100 items per batch by default (`LASSO_MAX_BATCH_REQUESTS`); a larger batch gets HTTP 400 and one error
- Each item is routed, and fails over, on its own; up to four run at once
- An item's deadline starts when the item starts, so waiting behind other items doesn't use it up. It is never later than 8 seconds after the batch arrived, or than the method's own timeout from arrival if that is longer. Answers go out together, so a batch without that cap could outlast its client's timeout or Cowboy's idle timeout and lose every answer
- Responses preserve request order

**Transactions**:

- `eth_sendRawTransaction` is supported. A registered send makes up to three sends to distinct upstreams, one at a time within the request deadline; a refused dispatch (a quota answer, or a `-32601` to `eth_sendRawTransaction`) does not count. With a chain `sends` route, sends go only to the providers it allows. A hash lookup decides a rejected `eth_sendRawTransaction`'s outcome. See [RPC Standards](RPC_STANDARDS.md#transaction-sends).
- Methods that need node-held keys, such as `eth_sendTransaction`, are rejected.

---

## Pure Core and Checks

### Purity

The request core lives in `lasso_core/lib/lasso_core/`, under the `LassoCore.` namespace, in
the `lasso_core` Mix project that the OTP shell takes as a path dependency.
`LassoCore.Purity` (`lasso_core/tools/core_purity.ex`) is a compiler tracer, enabled in
`lasso_core/mix.exs` and the root `mix.exs`, that lets a core module call only other core
modules and a fixed list of functions. Clocks, processes, ETS, persistent terms,
configuration, logging, telemetry, randomness, atom creation, term-order sorting and open
protocol conversion are not on the list, so a clock reaches the core only as an integer
argument. A core module may not
call a function value, call a module known only at runtime, or dispatch on a protocol, so it
can neither call nor dispatch on its inputs. `Mix.Tasks.Compile.CorePurity` checks the compiled
modules as well, and requires each file in `lasso_core/lib/lasso_core/` to hold one module. A
violation fails the build; `test/lasso_core/purity_test.exs` plants each kind and checks the
build refuses it.

### Shared runtime modules

`lasso_shared/` is a second Mix project beside `lasso_core/`, taken by the shell the same way.
It holds the modules that use processes, ETS or a library, or a struct the purity tracer
refuses, and call nothing in the router: the continuity budget, publication gate, probe engine
and URL masking among them. They keep their `Lasso.` names, read configuration from the
`:lasso` application, and are started by the shell. The project starts no processes of its own.
It depends on Hex packages only, not on `lasso_core`, so another application can take the
folder as a sparse Git dependency.

### Engine evidence

- `test/lasso_core/vectors/engine.transcripts` holds Engine transcripts: a policy, a deadline
  and a list of `{now, event, commands}` steps. `test/lasso_core/engine_test.exs` replays each
  one and compares the commands exactly.
- The same test runs 4,000 seeded serial walks through `Lasso.Test.EngineSimulation` and
  checks, on every seed, that the request finishes once by its deadline, every dispatch is
  reported or cancelled, the send count matches and stays within `max_sends`, no timer is
  emitted, and the first accepted result is the answer.
- `scripts/mutation/mutate.exs` mutates one core module at a time and, with `--expect`, fails
  when a mutant survives that the module's list in `scripts/mutation/` does not name. `engine.tsv` and
  `request_error_choice.tsv` list the Engine's and the error choice's surviving mutants. The
  sweep runs by hand, outside `mix test` and CI.

### scripts/check

`scripts/check` is the local and CI gate. It runs the
format check, the test, `lasso_core` and `lasso_shared` compiles with warnings as errors, a
check that no compile-connected cycle runs through `lasso_core/`, Credo, the `test/lasso_core` suite and
`scripts/request-cost --check`. `--full` adds the dev compile, Dialyzer, the full and tagged
suites, the harness and the distribution tests. CI runs each part of `--full`
(`--part static|suite|tagged|harness`) as its own job and splits the tagged suites and the
harness across runners with `mix test --partitions`.

`scripts/request-cost` serves read, failover, batch and WebSocket request shapes through the
harness on one scheduler and counts reductions and allocated words per request. `--check` compares each
count with `scripts/request_cost/baseline.json` and fails when one exceeds its shape's
tolerance. When the runtime (OS, architecture, OTP or Elixir version) differs from the
baseline's, the comparison is printed as advisory and does not fail.

`scripts/certify-request-cost [BASELINE]` measures CPU per request on Linux. It loads the
baseline and candidate builds in one BEAM pinned to one core, alternates them over eight
pairs of read and failover blocks, and fails when the candidate's median CPU exceeds the
baseline's by more than 3 percent or its p99 by more than 5 percent. It runs from the manual
dispatch of the CI workflow, not on every change, and its header marks the result advisory.

`.agents/uphill/` scores simplicity (source lines, locked dependencies and xref cycles)
outside the gate.

## Performance Characteristics

Capacity depends on upstream limits, request mix, subscriptions, instrumentation,
and node resources. BEAM processes and ETS support concurrent routing, but do not
establish a throughput or latency guarantee. Benchmark representative workloads
on the intended deployment; no reproducible capacity benchmark is published here.

---

## Summary

Core architectural properties:

- **Geo-distributed proxy**: Each node routes independently based on local latency measurements
- **Multi-profile isolation**: Independent supervision trees per (profile, chain)
- **Transport-agnostic routing**: Unified pipeline across HTTP and WebSocket
- **WebSocket multiplexing**: N:1 client-to-upstream subscription ratio
- **Cluster aggregation**: Optional BEAM clustering for unified observability without routing impact
- **Request observability**: Request telemetry with optional client metadata
- **BEAM concurrency**: Requests use lightweight processes
